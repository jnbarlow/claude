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

COMMIT;

INSERT INTO ltm_initialized (schema_version) VALUES (8) ON CONFLICT DO NOTHING;
