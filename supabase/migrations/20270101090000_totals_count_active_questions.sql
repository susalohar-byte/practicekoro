-- ============================================================================
-- A test's totals count only the questions students are given
-- ============================================================================
-- Delivery (get_student_exam_questions) and scoring (submit_test_attempt) skip a
-- question whose is_active is false. tests.total_questions and tests.total_marks
-- still counted it, and nothing recalculated them when a question was archived
-- or set back to draft. A 100-mark test with one archived question was served
-- as 99 questions, could score at most 99, and still showed and graded
-- percentage and pass mark against 100.
--
-- The totals now count active questions only, and are recalculated when a
-- question's is_active changes. No test in production has an inactive question
-- today, so no stored total changes when this is applied.

CREATE OR REPLACE FUNCTION public.sync_test_question_totals()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_test_id TEXT;
    v_total_questions INT;
    v_total_marks NUMERIC(6,2);
BEGIN
    IF TG_OP = 'DELETE' THEN
        v_test_id := OLD.test_id;
    ELSE
        v_test_id := NEW.test_id;
    END IF;

    SELECT COUNT(*), COALESCE(SUM(tq.marks), 0.00)
      INTO v_total_questions, v_total_marks
      FROM public.test_questions tq
      JOIN public.questions q ON q.id = tq.question_id
     WHERE tq.test_id = v_test_id
       AND q.is_active;

    UPDATE public.tests
       SET total_questions = v_total_questions,
           total_marks = v_total_marks,
           updated_at = NOW()
     WHERE id = v_test_id;

    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION private.sync_totals_on_question_active()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
    UPDATE public.tests t
       SET total_questions = s.question_count,
           total_marks = s.marks_sum,
           updated_at = NOW()
      FROM (
            SELECT tq.test_id,
                   COUNT(*) FILTER (WHERE q.is_active) AS question_count,
                   COALESCE(SUM(tq.marks) FILTER (WHERE q.is_active), 0.00) AS marks_sum
              FROM public.test_questions tq
              JOIN public.questions q ON q.id = tq.question_id
             WHERE tq.test_id IN (
                   SELECT test_id FROM public.test_questions WHERE question_id = NEW.id
             )
             GROUP BY tq.test_id
           ) s
     WHERE t.id = s.test_id;
    RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION private.sync_totals_on_question_active() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_sync_totals_on_question_active ON public.questions;
CREATE TRIGGER trg_sync_totals_on_question_active
    AFTER UPDATE OF is_active ON public.questions
    FOR EACH ROW
    WHEN (OLD.is_active IS DISTINCT FROM NEW.is_active)
    EXECUTE FUNCTION private.sync_totals_on_question_active();
