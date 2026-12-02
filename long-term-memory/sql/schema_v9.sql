-- Schema migration v8 -> v9.
--
-- 1. A hook injection is not a confirmation.
--
--    The UserPromptSubmit hook wrote result = 'confirmed' for every fact it injected, and 'confirmed'
--    is exactly the predicate the recency bonus reads. A fact that merely shared two words with a prompt
--    permanently climbed the ranking. verification_events.result only allowed 'confirmed' and
--    'superseded', so the hook could not record anything else — a new value failed the check, the insert
--    errored, and the hook swallowed the error. The check now allows 'surfaced', which earns nothing.
--    The scoring functions are untouched: they already award the bonus only for 'confirmed'.
--
-- 2. Synonym words must not be regexes, and synonym linking must survive a second call.
--
--    fn_tag_matches_word concatenated its word straight into a POSIX regex. Only the seeded
--    preference/prefers rows reach it today, but it runs on every store, so a metacharacter in a future
--    row would match the wrong tags. tag_synonyms now rejects anything that is not a plain word, and the
--    function escapes metacharacters anyway so a value that bypasses the check matches literally.
--
--    fn_link_synonym_tags created its temp table without dropping it first. The table only disappears
--    when the surrounding transaction commits, so a second call inside one transaction failed with
--    "relation _synonym_pairs already exists". It now drops the table before creating it.

BEGIN;

DO $$
DECLARE
    v_constraint TEXT;
BEGIN
    SELECT conname INTO v_constraint
    FROM pg_constraint
    WHERE conrelid = 'verification_events'::regclass
      AND contype = 'c'
      AND pg_get_constraintdef(oid) LIKE '%confirmed%';
    IF v_constraint IS NOT NULL THEN
        EXECUTE format('ALTER TABLE verification_events DROP CONSTRAINT %I', v_constraint);
    END IF;
END $$;

ALTER TABLE verification_events
    ADD CONSTRAINT verification_events_result_check
    CHECK (result IN ('confirmed', 'superseded', 'surfaced'));

COMMENT ON COLUMN verification_events.result IS
    'confirmed = someone stood behind this fact, and it earns the recency bonus; superseded = it was contradicted; surfaced = the hook injected it, and it earns nothing.';

ALTER TABLE tag_synonyms
    ADD CONSTRAINT tag_synonyms_term_word CHECK (term ~ '^[a-z][a-z0-9-]*$'),
    ADD CONSTRAINT tag_synonyms_synonym_word CHECK (synonym ~ '^[a-z][a-z0-9-]*$');

-- Escape the word before it becomes part of a regex, so a value that bypasses the check matches
-- literally instead of matching the wrong tags.
CREATE OR REPLACE FUNCTION fn_tag_matches_word(p_tag TEXT, p_word TEXT) RETURNS BOOLEAN AS $$
    SELECT (p_tag ~ ('(^|-)' || regexp_replace(p_word, '([\.\^\$\|\(\)\*\+\?\[\]\{\}\\])', '\\\1', 'g') || '(s|-|$)')
            OR (p_tag ~ ('(^|-)' || regexp_replace(p_word, '([\.\^\$\|\(\)\*\+\?\[\]\{\}\\])', '\\\1', 'g') || '[a-z]*(-|$)') AND length(p_word) + 6 >= length(p_tag)));
$$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION fn_link_synonym_tags() RETURNS INTEGER AS $$
DECLARE
    v_linked INTEGER;
BEGIN
    -- ON COMMIT DROP only removes the table when the surrounding transaction commits, so a second
    -- call inside one transaction would otherwise fail on the create.
    DROP TABLE IF EXISTS _synonym_pairs;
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

COMMIT;

INSERT INTO ltm_initialized (schema_version) VALUES (9) ON CONFLICT DO NOTHING;
