-- ============================================================================
-- start_test_attempt() also returns the server's current time
-- ============================================================================
-- The apps work out the time left as "device clock minus start_time". On a phone
-- or PC whose clock is wrong the countdown is wrong by the same amount: a clock
-- ten minutes fast ends a test ten minutes early, a slow one lets the student
-- run past the deadline, where submit_test_attempt() grades only the autosaved
-- answers. With "server_time" in the result the apps measure the difference
-- between the two clocks once and show the time the server will enforce.
--
-- The body is otherwise the one from 20261224090000_exam_integrity.sql.

CREATE OR REPLACE FUNCTION public.start_test_attempt(p_test_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_user_id UUID;
    v_test RECORD;
    v_has_access BOOLEAN;
    v_live_error TEXT;
    v_attempt_id UUID;
    v_start_time TIMESTAMPTZ;
    v_status TEXT;
    v_time_spent INT;
BEGIN
    v_user_id := auth.uid();
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: User authentication required' USING ERRCODE = '40100';
    END IF;

    SELECT * INTO v_test
    FROM public.tests
    WHERE id = p_test_id
      AND is_active = true
      AND (status = 'published' OR private.has_role(v_user_id, 'admin'));

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Test not found or unavailable' USING ERRCODE = '40400';
    END IF;

    v_has_access := private.has_test_access(v_user_id, p_test_id);
    IF NOT v_has_access THEN
        RAISE EXCEPTION 'Forbidden: Active All-Access Pro Pass required' USING ERRCODE = '40300';
    END IF;

    SELECT id, start_time, status, time_spent_seconds
    INTO v_attempt_id, v_start_time, v_status, v_time_spent
    FROM public.test_attempts
    WHERE user_id = v_user_id AND test_id = p_test_id AND status = 'in_progress'
    ORDER BY created_at DESC
    LIMIT 1
    FOR UPDATE;

    -- Same deadline as submit_test_attempt(): duration plus five minutes.
    IF v_attempt_id IS NOT NULL
       AND COALESCE(v_test.duration_minutes, 0) > 0
       AND NOW() > v_start_time + (v_test.duration_minutes + 5) * INTERVAL '1 minute' THEN
        IF EXISTS (
            SELECT 1 FROM public.attempt_answers
             WHERE attempt_id = v_attempt_id AND selected_option IS NOT NULL
        ) THEN
            PERFORM public.submit_test_attempt(v_attempt_id, '[]'::JSONB, 0);
        ELSE
            UPDATE public.test_attempts
               SET status = 'abandoned',
                   end_time = v_start_time + v_test.duration_minutes * INTERVAL '1 minute'
             WHERE id = v_attempt_id;
        END IF;
        v_attempt_id := NULL;
    END IF;

    v_live_error := public.live_paper_access_error(v_user_id, p_test_id);
    IF v_live_error IS NOT NULL THEN
        RAISE EXCEPTION '%', v_live_error USING ERRCODE = '40300';
    END IF;

    IF v_attempt_id IS NULL THEN
        INSERT INTO public.test_attempts (
            user_id, test_id, status, start_time, time_spent_seconds, score,
            total_marks, correct_count, wrong_count, skipped_count, accuracy
        )
        VALUES (
            v_user_id, p_test_id, 'in_progress', NOW(), 0, 0.00,
            v_test.total_marks, 0, 0, 0, 0.00
        )
        RETURNING id, start_time INTO v_attempt_id, v_start_time;
    END IF;

    RETURN jsonb_build_object(
        'attempt_id', v_attempt_id,
        'test_id', p_test_id,
        'start_time', v_start_time,
        'server_time', clock_timestamp(),
        'duration_minutes', v_test.duration_minutes,
        'total_questions', v_test.total_questions,
        'total_marks', v_test.total_marks,
        'negative_marking', v_test.negative_marking
    );
END;
$$;
