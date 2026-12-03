-- Schema migration v7 -> v8.
--
-- 1. Score recall by how many query terms a fact contains.
--
--    fn_recall_by_text ranked solely by ts_rank, a density measure. A long memory that genuinely
--    covers four of a prompt's terms scored LOWER than a short memory mentioning one of them in its
--    title, so real matches clustered at scores 1-3. The UserPromptSubmit hook then discarded
--    anything below min_score 4, and it issued one single-word query per keyword — a common word can
--    never clear a floor calibrated so that junk maxes out at 3. Measured 2026-12-02: the hook
--    injected a memory on 3 of 54 prompts.
--
--    Recall now adds a fixed weight per distinct query lexeme present in the fact, and the hook sends
--    every term in one call so the coverage accumulates. ts_rank stays as a capped tiebreak. No
--    pg_trgm: fact-level trigram similarity scores 1.0 for any fact that merely contains the query
--    word, which ranks noise above the real match (measured the same day).
--
-- 2. Let a supersession record how understanding changed, not just that it changed.
--
--    fn_supersede_fact took only a new title, stored no evidence, and copied the old body forward,
--    and every one of the 32 succession rows was type 'supersedes'. A refinement could not be told
--    apart from a contradiction. It now takes the succession type, the evidence, and a new body, all
--    optional so existing callers behave exactly as before.

BEGIN;

CREATE OR REPLACE FUNCTION fn_recall_by_text(
    p_query       TEXT,
    p_current_ctx TEXT DEFAULT NULL,
    p_mode        TEXT DEFAULT 'OR'  -- 'AND' or 'OR', defaults to 'OR' for broader recall
) RETURNS TABLE (
    fact_id         INTEGER,
    slug            TEXT,
    title           TEXT,
    body            TEXT,
    is_current      BOOLEAN,
    category        VARCHAR(50),
    relevance_score  INTEGER,
    primary_context TEXT,
    tags            TEXT[]
) AS $$
DECLARE
    v_ctx_key       SMALLINT;
    w_tag_hit       SMALLINT := 30;
    w_ctx_match     SMALLINT := 50;
    w_recency       SMALLINT := 20;
    w_succ_penalty  SMALLINT := -10;
    w_term_coverage SMALLINT := 12;   -- per distinct query lexeme present in the fact
    v_tsquery       tsquery;
BEGIN
    -- Load weights from config table (defaults above used if row missing).
    SELECT weight_value INTO w_tag_hit       FROM recall_weights WHERE signal_name = 'tag_hit';
    SELECT weight_value INTO w_ctx_match     FROM recall_weights WHERE signal_name = 'context_match';
    SELECT weight_value INTO w_recency       FROM recall_weights WHERE signal_name = 'recency_bonus';
    SELECT weight_value INTO w_succ_penalty  FROM recall_weights WHERE signal_name = 'succession_penalty';
    SELECT weight_value INTO w_term_coverage FROM recall_weights WHERE signal_name = 'term_coverage';

    -- Resolve current context if provided.
    IF p_current_ctx IS NOT NULL THEN
        SELECT context_key INTO v_ctx_key FROM dim_context WHERE context_name = p_current_ctx AND is_active = true;
    END IF;

    -- Build tsquery based on mode: OR (default, broader) or AND (strict).
    IF p_mode = 'AND' THEN
        v_tsquery := plainto_tsquery('english', p_query);  -- AND between terms (strict matching)
    ELSE
        -- OR mode: derive each lexeme from its own to_tsvector('english', word), which both
        -- stems the word and quotes it safely. quote_literal() on the resulting lexemes keeps
        -- bare & / | / ( ) etc. as search text rather than tsquery syntax — so "C++ & Rust"
        -- matches those words literally ('c' | 'rust') instead of throwing a tsquery error.
        -- string_agg builds the whole expression and casts ONCE; building incrementally with ||
        -- ' | ' on tsquery values would fail ('syntax error in tsquery: " | "'). NULL when no
        -- words survive -> fall back to a query that matches nothing (see below).
        SELECT string_agg(quote_literal(l), ' | ')::tsquery
          INTO v_tsquery
          FROM unnest(string_to_array(p_query, ' ')) AS value
               , LATERAL (SELECT tsvector_to_array(to_tsvector('english', value)) AS lex) t
               , UNNEST(t.lex) AS l
          WHERE length(trim(value)) > 0;

        -- If no words survived filtering, default to a query that matches nothing.
        IF v_tsquery IS NULL THEN
            v_tsquery := '''nonexistentwordxyz'''::tsquery;
        END IF;
    END IF;

    RETURN QUERY
    WITH hit AS (
        SELECT fm.id  AS fact_id,
               fm.slug::TEXT         AS slug,
               fm.title::TEXT       AS title,
               fm.body             AS body,
               fm.is_current   AS is_current,
               dc.category_name::VARCHAR(50)    AS category,
               dctx.context_name::TEXT          AS primary_context,

               -- Term coverage: how many of the query's distinct lexemes actually occur in this
               -- fact. This is the signal ts_rank throws away — a fact sharing four terms with the
               -- prompt beats one sharing a single term, regardless of how long either fact is.
               (SELECT count(DISTINCT q)::INTEGER
                  FROM regexp_split_to_table(v_tsquery::text, ' & | \| ') AS raw
                       , LATERAL (SELECT btrim(raw, '''') AS q) s
                 WHERE q <> '' AND to_tsvector('english', fm.title || ' ' || fm.body) @@ quote_literal(q)::tsquery)
                 * w_term_coverage

                 -- ts_rank kept as a small tiebreak only (capped), so density never overrides coverage.
             + LEAST((ts_rank(to_tsvector('english', fm.title || ' ' || fm.body), v_tsquery) * 40)::INTEGER, 6)
             + CASE WHEN NOT fm.is_current THEN w_succ_penalty ELSE 0 END
             + CASE WHEN v_ctx_key IS NOT NULL
                        AND (fm.context_key = v_ctx_key OR EXISTS (
                            SELECT 1 FROM fact_memory_contexts_bridge fcbr
                            WHERE fcbr.memory_id = fm.id AND fcbr.context_key = v_ctx_key
                         )) THEN w_ctx_match ELSE 0 END
             + CASE WHEN EXISTS (
                    SELECT 1 FROM verification_events ve
                    WHERE ve.memory_id = fm.id
                      AND ve.recorded_at > NOW() - INTERVAL '90 days'
                      AND ve.result = 'confirmed'
                 ) THEN w_recency ELSE 0 END
             AS relevance_score_final

        FROM fact_memories fm
        JOIN dim_category dc   ON fm.category_key = dc.category_key
        JOIN dim_context dctx  ON fm.context_key   = dctx.context_key
        WHERE fm.is_deleted = false AND to_tsvector('english', fm.title || ' ' || fm.body) @@ v_tsquery
    )
    SELECT h.fact_id, h.slug, h.title, h.body, h.is_current, h.category,
           h.relevance_score_final,
           h.primary_context,
           (SELECT ARRAY_AGG(dt.tag_name::TEXT ORDER BY dt.tag_name)
            FROM fact_memory_tags ft3 JOIN dim_tag dt ON ft3.tag_key = dt.tag_key
            WHERE ft3.memory_id = h.fact_id)

    FROM hit h
    ORDER BY h.relevance_score_final DESC;

END;
$$ LANGUAGE plpgsql;

-- Coverage weight is configurable like the other signals. 12 puts a two-term match (24) just
-- above the hook's single-word noise floor and a four-term match well clear of it.
INSERT INTO recall_weights (signal_name, weight_value) VALUES ('term_coverage', 12)
ON CONFLICT (signal_name) DO UPDATE SET weight_value = EXCLUDED.weight_value;

-- Function: supersede an existing fact and record why.
-- p_succ_type, p_evidence, and p_new_body are all optional. Called with just a slug and a title,
-- this behaves exactly as the v7 function did: type 'supersedes', no evidence, old body copied
-- forward. A blank new body also falls back to the old one, so a title-only correction never
-- stores an empty memory.
CREATE OR REPLACE FUNCTION fn_supersede_fact(
    p_old_slug     TEXT,
    p_new_title    TEXT,
    p_new_body     TEXT DEFAULT NULL,
    p_evidence     TEXT DEFAULT NULL,
    p_succ_type    VARCHAR(30) DEFAULT 'supersedes'
) RETURNS INTEGER AS $$
DECLARE
    v_old_id      INTEGER;
    v_new_id      INTEGER;
BEGIN
    -- Find current fact by slug. If not found, search for an already-versioned successor (_v1 _v2...) that IS current.
    SELECT id INTO v_old_id FROM fact_memories WHERE slug = p_old_slug AND is_current = true;
    IF NOT FOUND THEN
        SELECT id INTO v_old_id FROM fact_memories WHERE slug LIKE p_old_slug || '_v%' AND is_current = true LIMIT 1;
    END IF;

    -- Still not found? Graceful fail — caller can handle without crashing mid-conversation.
    IF NOT FOUND THEN
        RAISE NOTICE 'fn_supersede_fact: no current memory found with slug "%" (it may have been superseded already)', p_old_slug;
        RETURN -1;  -- truly gone or wrong prefix passed in
    END IF;

    -- Reject an unknown succession type rather than storing a value the chain can't interpret.
    IF p_succ_type NOT IN ('supersedes', 'refines', 'contextualizes') THEN
        RAISE NOTICE 'fn_supersede_fact: unknown succession type "%"; expected supersedes, refines, or contextualizes.', p_succ_type;
        RETURN -1;
    END IF;

    -- Mark old as superseded
    UPDATE fact_memories SET is_current = false, updated_at = NOW() WHERE id = v_old_id;

    -- Create new fact with versioned slug to preserve history. Fall back to old body if nothing provided — don't store blank memories.
    INSERT INTO fact_memories (category_key, context_key, slug, title, body, is_current)
    SELECT category_key, context_key, slug || '_v' ||
           (SELECT COUNT(*) FROM fact_memories WHERE slug LIKE p_old_slug || '%'),
           p_new_title, COALESCE(NULLIF(p_new_body, ''), body), true
    FROM fact_memories WHERE id = v_old_id
    RETURNING id INTO v_new_id;

    -- Insert succession chain entry
    INSERT INTO fact_succession (original_fact, new_fact, succession_type, evidence)
    VALUES (v_old_id, v_new_id, p_succ_type, p_evidence);

    -- Copy tags from old to new
    INSERT INTO fact_memory_tags (memory_id, tag_key)
    SELECT v_new_id, tag_key FROM fact_memory_tags WHERE memory_id = v_old_id
    ON CONFLICT DO NOTHING;

    RETURN v_new_id;
END;
$$ LANGUAGE plpgsql;

-- 3. A tag hierarchy Postgres maintains, so topic recall generalizes past the literal tag.
--
--    fn_recall_by_topic walks from a matched tag to its children, but nothing ever set parent_key, so
--    the walk matched exactly what the literal pattern already matched. pg_trgm can't fill this in:
--    similarity scoring ranks a fact that merely contains the word above the fact about it. What does
--    generalize is a small, hand-kept synonym list — preference finds prefers — applied both when a tag
--    is stored and to the tags already there.

-- Words that should recall each other. Deliberately small and hand-kept: a row earns its place when
-- two words mean the same thing here. Matching is on word boundaries within the tag, so "preference"
-- links "user-preference" and "preferences" but not "reference", which merely contains the letters.
CREATE TABLE IF NOT EXISTS tag_synonyms (
    term    VARCHAR(80) NOT NULL,
    synonym VARCHAR(80) NOT NULL,
    PRIMARY KEY (term, synonym)
);

INSERT INTO tag_synonyms (term, synonym) VALUES
    ('preference', 'prefers'),
    ('prefers',    'preference')
ON CONFLICT DO NOTHING;

-- A group member matches a tag on word boundaries, and the shorter form tolerates a suffix so the stem
-- "prefer" matches the tag "preferences". The longer form does not, which is what keeps "preference"
-- from matching "reference": the extra letters would have to be a suffix of the tag, and here they
-- precede it.
CREATE OR REPLACE FUNCTION fn_tag_matches_word(p_tag TEXT, p_word TEXT) RETURNS BOOLEAN AS $$
    SELECT (p_tag ~ ('(^|-)' || p_word || '(s|-|$)')
            OR (p_tag ~ ('(^|-)' || p_word || '[a-z]*(-|$)') AND length(p_word) + 6 >= length(p_tag)));
$$ LANGUAGE sql IMMUTABLE;

-- Link tags that belong to the same synonym group. Both sides of a tag_synonyms row count as one group.
-- Each group hangs off the tag whose name is the group's own word, so the root means something instead
-- of being whichever tag happens to sort first. Tags in a group with no exact root stay unparented but
-- remain reachable, because recall matches the group directly rather than relying on the parent walk.
CREATE OR REPLACE FUNCTION fn_link_synonym_tags() RETURNS INTEGER AS $$
DECLARE
    v_linked INTEGER;
BEGIN
    CREATE TEMP TABLE _synonym_pairs (parent_key SMALLINT, child_key SMALLINT) ON COMMIT DROP;
    INSERT INTO _synonym_pairs
    WITH group_members AS (
        SELECT term AS word, term AS group_name FROM tag_synonyms
        UNION
        SELECT synonym, term FROM tag_synonyms
    )
    SELECT root.tag_key, member.tag_key
    FROM dim_tag member
    JOIN group_members gm ON fn_tag_matches_word(member.tag_name, gm.word)
    JOIN dim_tag root ON root.tag_name = gm.group_name
    WHERE member.tag_key <> root.tag_key
      AND member.tag_name <> gm.group_name;

    UPDATE dim_tag child
       SET parent_key = pairs.parent_key
      FROM _synonym_pairs pairs
     WHERE child.tag_key = pairs.child_key
       AND child.parent_key IS DISTINCT FROM pairs.parent_key;
    -- Only clear parent links this function previously created. Wiping every parent_key that isn't in
    -- the current pair set would erase a group the moment a second synonym group existed, and it would
    -- erase a parent someone set by hand. A link counts as owned when both tags are members of one group.
    UPDATE dim_tag child
       SET parent_key = NULL
      FROM dim_tag parent, tag_synonyms s
     WHERE child.parent_key = parent.tag_key
       AND child.tag_key NOT IN (SELECT child_key FROM _synonym_pairs)
       AND fn_tag_matches_word(child.tag_name, s.term)
       AND fn_tag_matches_word(parent.tag_name, s.synonym);
    GET DIAGNOSTICS v_linked = ROW_COUNT;
    RETURN v_linked;
END;
$$ LANGUAGE plpgsql;

-- Attach synonym links at the moment a tag is created, so a new tag comes back already connected
-- instead of waiting for someone to rebuild the tree.
CREATE OR REPLACE FUNCTION fn_store_memory(
    p_slug        TEXT,
    p_category    TEXT,
    p_context     TEXT,
    p_title       TEXT,
    p_body        TEXT,
    p_tag_names   TEXT[] DEFAULT '{}'
) RETURNS INTEGER AS $$
DECLARE
    v_cat_key     SMALLINT;
    v_ctx_key     SMALLINT;
    v_fact_id     INTEGER;
    v_tag_name    TEXT;       -- iterator for the text array
    v_tk          SMALLINT;  -- resolved tag key after lookup/insert
BEGIN
    -- Resolve category (create if missing) — always SELECT afterward in case row already existed.
    INSERT INTO dim_category (category_name) VALUES (p_category)
    ON CONFLICT (category_name) DO NOTHING;
    SELECT category_key INTO v_cat_key FROM dim_category WHERE category_name = p_category;

    -- Resolve context (create if missing). Upsert pattern matches category table to prevent dimension bloat.
    INSERT INTO dim_context (context_name) VALUES (p_context)
    ON CONFLICT DO NOTHING;
    SELECT context_key INTO v_ctx_key FROM dim_context WHERE context_name = p_context AND is_active = true LIMIT 1;

    -- Guard: refuse duplicate slugs that are still current.
    IF EXISTS (SELECT 1 FROM fact_memories WHERE slug = p_slug AND is_current = true) THEN
        RAISE EXCEPTION 'A current memory with slug "%" already exists. Use fn_supersede_fact() instead.', p_slug;
    END IF;

    -- Insert the fact.
    INSERT INTO fact_memories (category_key, context_key, slug, title, body, is_current)
    VALUES (v_cat_key, v_ctx_key, p_slug, p_title, p_body, true)
    RETURNING id INTO v_fact_id;

    -- Tag bridge: resolve each tag name and insert.
    FOREACH v_tag_name IN ARRAY p_tag_names LOOP
        INSERT INTO dim_tag (tag_name) VALUES (v_tag_name)
        ON CONFLICT (tag_name) DO NOTHING;
        SELECT tag_key INTO v_tk FROM dim_tag WHERE tag_name = v_tag_name;

        INSERT INTO fact_memory_tags (memory_id, tag_key)
        VALUES (v_fact_id, v_tk)
        ON CONFLICT DO NOTHING;
    END LOOP;

    -- Connect any tag just touched to its synonyms, so a new tag is recallable by either word.
    PERFORM fn_link_synonym_tags();

    RETURN v_fact_id;
END;
$$ LANGUAGE plpgsql;

-- Recall a tag's synonyms too, not just its children. The parent walk only travels downward, so a
-- search for the child tag would miss facts tagged with the parent. Matching synonyms in the seed
-- makes the relationship symmetric without depending on which side the link points.
CREATE OR REPLACE FUNCTION fn_recall_by_topic(
    p_tag_pattern   TEXT DEFAULT '%',
    p_current_ctx   TEXT DEFAULT NULL
) RETURNS TABLE (
    fact_id         INTEGER,
    slug            TEXT,
    title           TEXT,
    body            TEXT,
    is_current      BOOLEAN,
    category        VARCHAR(50),
    relevance_score  INTEGER,
    primary_context TEXT,
    tags            TEXT[]
) AS $$
DECLARE
    v_ctx_key       SMALLINT;
    w_tag_hit       SMALLINT := 30;
    w_ctx_match     SMALLINT := 50;
    w_recency       SMALLINT := 20;
    w_succ_penalty  SMALLINT := -10;
    v_pattern       TEXT;
BEGIN
    -- Load weights from config table (defaults above used if row missing).
    SELECT weight_value INTO w_tag_hit      FROM recall_weights WHERE signal_name = 'tag_hit';
    SELECT weight_value INTO w_ctx_match    FROM recall_weights WHERE signal_name = 'context_match';
    SELECT weight_value INTO w_recency      FROM recall_weights WHERE signal_name = 'recency_bonus';
    SELECT weight_value INTO w_succ_penalty FROM recall_weights WHERE signal_name = 'succession_penalty';

    -- Auto-wrap with wildcards if pattern contains no % or _ (substring match is almost always what's wanted).
    v_pattern := p_tag_pattern;
    IF POSITION('%' IN v_pattern) = 0 AND POSITION('_' IN v_pattern) = 0 THEN
        v_pattern := '%' || v_pattern || '%';
    END IF;

    -- Resolve current context if provided.
    IF p_current_ctx IS NOT NULL THEN
        SELECT context_key INTO v_ctx_key FROM dim_context WHERE context_name = p_current_ctx AND is_active = true;
    END IF;

    RETURN QUERY
    WITH RECURSIVE group_members AS (
        -- Both sides of a synonym row are one group, keyed by the row's term.
        SELECT term AS word, term AS group_name FROM tag_synonyms
        UNION
        SELECT synonym, term FROM tag_synonyms
    ),
    matched_tags AS (
        -- Seed: tags whose names match the pattern, plus tags in the same synonym group as a matched
        -- tag. Both sides of a tag_synonyms row form one group, and the match is boundary-aware, so
        -- "preference" catches "user-preference" and the plural but not "reference".
        SELECT tag_key, parent_key FROM dim_tag WHERE tag_name ILIKE v_pattern
        UNION
        SELECT other.tag_key, other.parent_key
        FROM dim_tag matched
        JOIN group_members gm ON fn_tag_matches_word(matched.tag_name, gm.word)
        JOIN group_members go ON go.group_name = gm.group_name
        JOIN dim_tag other ON fn_tag_matches_word(other.tag_name, go.word)
        WHERE matched.tag_name ILIKE v_pattern
          AND other.tag_key <> matched.tag_key

        UNION

        -- Recurse down: children of any matched tag also count.
        SELECT child.tag_key, child.parent_key
        FROM dim_tag child
        JOIN matched_tags mt ON child.parent_key = mt.tag_key
    ),
    hit AS (
        -- Every fact that carries at least one matching tag — joined directly through the bridge.
        SELECT DISTINCT fm.id  AS fact_id,
               fm.slug::TEXT         AS slug,
               fm.title::TEXT       AS title,
               fm.body             AS body,
               fm.is_current   AS is_current,
               dc.category_name::VARCHAR(50)    AS category,
               dctx.context_name::TEXT          AS primary_context,

               -- Relevance score: sum of configurable signals.
               CASE WHEN NOT fm.is_current THEN w_succ_penalty ELSE 0 END
             + CASE WHEN v_ctx_key IS NOT NULL
                        AND (fm.context_key = v_ctx_key OR EXISTS (
                            SELECT 1 FROM fact_memory_contexts_bridge fcbr
                            WHERE fcbr.memory_id = fm.id AND fcbr.context_key = v_ctx_key
                         )) THEN w_ctx_match ELSE 0 END
             + CASE WHEN EXISTS (
                    SELECT 1 FROM verification_events ve
                    WHERE ve.memory_id = fm.id
                      AND ve.recorded_at > NOW() - INTERVAL '90 days'
                      AND ve.result = 'confirmed'
                 ) THEN w_recency ELSE 0 END
             AS base_score

        FROM fact_memories fm
        JOIN dim_category dc   ON fm.category_key = dc.category_key
        JOIN dim_context dctx  ON fm.context_key   = dctx.context_key
        JOIN fact_memory_tags ftag ON fm.id = ftag.memory_id
        JOIN matched_tags mt    ON ftag.tag_key = mt.tag_key
        WHERE fm.is_deleted = false
    ),
    ranked AS (
        SELECT h.*,
               -- Per-tag-hit bonus: how many matching tags does this fact carry?
               (w_tag_hit * (SELECT COUNT(*)::INTEGER FROM fact_memory_tags ft2
                            WHERE ft2.memory_id = h.fact_id
                              AND ft2.tag_key IN (SELECT tag_key FROM matched_tags))
             + h.base_score)::INTEGER AS relevance_score_final

        FROM hit h
    )
    SELECT r.fact_id, r.slug, r.title, r.body, r.is_current, r.category,
           r.relevance_score_final,
           r.primary_context,
           (SELECT ARRAY_AGG(dt.tag_name::TEXT ORDER BY dt.tag_name)
            FROM fact_memory_tags ft3 JOIN dim_tag dt ON ft3.tag_key = dt.tag_key
            WHERE ft3.memory_id = r.fact_id)

    FROM ranked r
    ORDER BY relevance_score_final DESC;

END;
$$ LANGUAGE plpgsql;

-- Backfill: connect the tags that already exist.
SELECT fn_link_synonym_tags();

COMMIT;

INSERT INTO ltm_initialized (schema_version) VALUES (8) ON CONFLICT DO NOTHING;
