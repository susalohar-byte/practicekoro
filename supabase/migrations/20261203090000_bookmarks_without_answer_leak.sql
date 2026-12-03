-- ============================================================================
-- Bookmarks must not reveal answer keys
-- ============================================================================
-- Policy "Students read own bookmarked questions" (20261029105000) let a student
-- SELECT any questions row they had bookmarked, and a student may bookmark any
-- question id. Bookmarking the ids of a paper in progress therefore exposed
-- correct_option and explanation before submission, live tests included.
--
-- The policy goes away. Saved questions are served by get_my_bookmarks(), which
-- returns the question content only where get_attempt_solutions() would already
-- show it to this student: they have a completed attempt on a test that contains
-- the question, and that test has no Live Test window still open. For every other
-- bookmark the row comes back with "questions": null and the apps fall back to the
-- copy they saved on the device when the student bookmarked it.
--
-- The rows keep the shape of the old PostgREST embed (snake_case columns under
-- "questions") so the client mapping does not change.

DROP POLICY IF EXISTS "Students read own bookmarked questions" ON public.questions;

CREATE OR REPLACE FUNCTION public.get_my_bookmarks()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_user_id uuid := auth.uid();
    v_rows jsonb;
BEGIN
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: User authentication required' USING ERRCODE = '40100';
    END IF;

    SELECT jsonb_agg(
        jsonb_build_object(
            'id', b.id,
            'question_id', b.question_id,
            'note', b.note,
            'created_at', b.created_at,
            'questions', CASE WHEN q.id IS NULL THEN NULL ELSE jsonb_build_object(
                'id', q.id,
                'question_text', q.question_text,
                'question_bengali_text', q.question_bengali_text,
                'option_a', q.option_a,
                'option_b', q.option_b,
                'option_c', q.option_c,
                'option_d', q.option_d,
                'option_a_image_url', q.option_a_image_url,
                'option_b_image_url', q.option_b_image_url,
                'option_c_image_url', q.option_c_image_url,
                'option_d_image_url', q.option_d_image_url,
                'correct_option', q.correct_option,
                'explanation', q.explanation,
                'explanation_bengali', q.explanation_bengali,
                'difficulty', q.difficulty,
                'image_url', q.image_url
            ) END
        ) ORDER BY b.created_at DESC
    ) INTO v_rows
    FROM (
        SELECT * FROM public.bookmarks
        WHERE user_id = v_user_id
        ORDER BY created_at DESC
        LIMIT 2000
    ) b
    LEFT JOIN public.questions q
        ON q.id = b.question_id
       -- Same rule as get_attempt_solutions(): a submitted attempt of the caller on a
       -- test holding this question, whose Live Test window (if any) is over.
       AND EXISTS (
            SELECT 1
            FROM public.test_attempts ta
            JOIN public.test_questions tq
                ON tq.test_id = ta.test_id AND tq.question_id = q.id
            WHERE ta.user_id = v_user_id
              AND ta.status = 'completed'
              AND NOT EXISTS (
                    SELECT 1 FROM public.live_tests lt
                    WHERE lt.test_id = ta.test_id
                      AND public.is_live_test_active(lt, false)
              )
       );

    RETURN COALESCE(v_rows, '[]'::jsonb);
END;
$$;

REVOKE ALL ON FUNCTION public.get_my_bookmarks() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_bookmarks() TO authenticated, service_role;
