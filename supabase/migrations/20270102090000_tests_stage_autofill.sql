-- ============================================================================
-- Full Mock / PYQ tests get their Prelims / Mains stage without a manual pick
-- ============================================================================
-- tests.stage (20261123090000) drives the Prelims / Mains filter in the app and
-- on the web. It was filled once from the titles that existed then; after that
-- it is set only when the admin picks it in Create Test. Tests uploaded since
-- (for example "KP Constable Prelim Full Mock Test 01" and "KP Constable Final
-- (Mains) Full Mock Test 01") have no stage, so those exams' Full Mock tests
-- are shown as one undivided list while their PYQ papers are split.
--
-- 1. private.test_stage_from_text(): the rule the first backfill used, as a
--    function: paper_name first, then the title; a text naming exactly one
--    stage decides, one naming both or neither gives NULL.
-- 2. A trigger fills stage for a Full Mock / PYQ test that is saved without
--    one. A stage the admin picked is never changed.
-- 3. The backfill is run again for the rows added since.
--
-- Exams held as a single paper are untouched: their titles name no stage, so
-- stage stays NULL and the apps show no Prelims / Mains filter for them.

CREATE OR REPLACE FUNCTION private.test_stage_from_text(p_paper_name text, p_title text)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT CASE WHEN s.is_prelims THEN 'prelims' ELSE 'mains' END
    FROM (
      SELECT src.ord,
             src.txt ~* '\yprelim(s|inary|inaries)?\y|প্রিলি' AS is_prelims,
             src.txt ~* '\ymains?\y|\yfinal\s+(written|exam)\y|মেইন|মেন্স|ফাইনাল' AS is_mains
        FROM (VALUES (1, NULLIF(btrim(p_paper_name), '')),
                     (2, NULLIF(btrim(p_title), ''))) AS src(ord, txt)
       WHERE src.txt IS NOT NULL
    ) s
   WHERE s.is_prelims <> s.is_mains
   ORDER BY s.ord
   LIMIT 1;
$$;

REVOKE ALL ON FUNCTION private.test_stage_from_text(text, text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION private.fill_test_stage()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
    IF NEW.stage IS NULL AND NEW.test_type IN ('full_mock', 'pyq') THEN
        NEW.stage := private.test_stage_from_text(NEW.paper_name, NEW.title);
    END IF;
    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.fill_test_stage() FROM PUBLIC, anon, authenticated;

-- On UPDATE it runs only when the name, paper or type is part of the change, and
-- only for a test that had no stage before: clearing a stage by hand stays cleared
-- by that save.
DROP TRIGGER IF EXISTS trg_fill_test_stage_insert ON public.tests;
CREATE TRIGGER trg_fill_test_stage_insert
    BEFORE INSERT ON public.tests
    FOR EACH ROW
    EXECUTE FUNCTION private.fill_test_stage();

DROP TRIGGER IF EXISTS trg_fill_test_stage_update ON public.tests;
CREATE TRIGGER trg_fill_test_stage_update
    BEFORE UPDATE OF title, paper_name, test_type ON public.tests
    FOR EACH ROW
    WHEN (OLD.stage IS NULL AND NEW.stage IS NULL)
    EXECUTE FUNCTION private.fill_test_stage();

UPDATE public.tests t
   SET stage = private.test_stage_from_text(t.paper_name, t.title)
 WHERE t.stage IS NULL
   AND t.test_type IN ('full_mock', 'pyq')
   AND private.test_stage_from_text(t.paper_name, t.title) IS NOT NULL;
