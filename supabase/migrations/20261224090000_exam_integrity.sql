-- ============================================================================
-- Exam integrity: server-side deadline, server-side time, locked live results
-- ============================================================================
-- Three gaps, all on the student's side of the exam:
--
-- 1. live_test_participants: the UPDATE/INSERT policies let a student write
--    their own row, score, accuracy, time_taken and rank included. A trigger now
--    takes those columns from the student's own completed attempt on the live
--    test's paper, or clears them. Staff and the service role are not affected.
--
-- 2. submit_test_attempt() graded whatever answers arrived, whenever they
--    arrived, and stored the time the client reported. It now:
--      * locks the attempt row, so two submits cannot grade it twice;
--      * refuses an attempt that is already closed as abandoned;
--      * measures the time taken from start_time on the server;
--      * past the deadline (duration + 5 minutes) grades the answers the server
--        autosaved before the deadline and ignores the ones sent with the
--        submit, so extra time earns nothing but saved work is not lost;
--      * records the result on the student's live_test_participants row when
--        the attempt was started inside a Live Test window (first result wins).
--
-- 3. start_test_attempt() handed back an in-progress attempt however old it
--    was, so reopening a test left days ago started with the timer already at
--    zero and the apps submitted it at once. An attempt past its deadline is now
--    closed first (graded if it has saved answers, otherwise abandoned) and a
--    fresh one starts. A live-only paper can be taken once per Live Test window.
--
-- Signatures and grants do not change; the submit result gains "late_submission".

-- ----------------------------------------------------------------------------
-- 1. Live Test result columns come from the attempt, never from the student
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.guard_live_participant_result()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_actor uuid := auth.uid();
    v_result RECORD;
BEGIN
    -- Migrations, the service role and staff keep full control of the row.
    IF v_actor IS NULL
       OR coalesce(auth.role(), '') = 'service_role'
       OR private.has_role(v_actor, 'admin') THEN
        RETURN NEW;
    END IF;

    NEW.updated_at := now();

    IF TG_OP = 'UPDATE' THEN
        NEW.live_test_id := OLD.live_test_id;
        NEW.user_id := OLD.user_id;
        NEW.rank := OLD.rank;

        -- A recorded result is final for the student.
        IF OLD.attempt_id IS NOT NULL THEN
            NEW.attempt_id := OLD.attempt_id;
            NEW.status := OLD.status;
            NEW.score := OLD.score;
            NEW.accuracy := OLD.accuracy;
            NEW.time_taken := OLD.time_taken;
            NEW.completed_at := OLD.completed_at;
            RETURN NEW;
        END IF;
    ELSE
        NEW.rank := NULL;
    END IF;

    IF NEW.attempt_id IS NOT NULL THEN
        SELECT a.score, a.accuracy, a.time_spent_seconds, a.end_time
          INTO v_result
          FROM public.test_attempts a
          JOIN public.live_tests lt ON lt.id = NEW.live_test_id AND lt.test_id = a.test_id
         WHERE a.id = NEW.attempt_id
           AND a.user_id = NEW.user_id
           AND a.status = 'completed'
           AND a.start_time >= lt.start_at;

        IF FOUND THEN
            NEW.status := 'completed';
            NEW.score := v_result.score;
            NEW.accuracy := v_result.accuracy;
            NEW.time_taken := v_result.time_spent_seconds;
            NEW.completed_at := coalesce(v_result.end_time, now());
            RETURN NEW;
        END IF;
    END IF;

    -- No completed attempt of their own on this paper: no result.
    NEW.attempt_id := NULL;
    NEW.score := NULL;
    NEW.accuracy := NULL;
    NEW.time_taken := NULL;
    NEW.completed_at := NULL;
    IF NEW.status = 'completed' THEN
        NEW.status := 'started';
    END IF;
    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.guard_live_participant_result() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS guard_live_participant_result ON public.live_test_participants;
CREATE TRIGGER guard_live_participant_result
    BEFORE INSERT OR UPDATE ON public.live_test_participants
    FOR EACH ROW EXECUTE FUNCTION private.guard_live_participant_result();

-- ----------------------------------------------------------------------------
-- 2. One attempt per Live Test window on a live-only paper
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.live_paper_access_error(p_user_id uuid, p_test_id text)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF private.has_role(p_user_id, 'admin') THEN
    RETURN NULL;
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.test_attempts
     WHERE user_id = p_user_id AND test_id = p_test_id AND status = 'in_progress'
  ) THEN
    RETURN NULL;
  END IF;
  IF EXISTS (SELECT 1 FROM public.tests WHERE id = p_test_id AND is_live_only) THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.live_tests lt
       WHERE lt.test_id = p_test_id AND public.is_live_test_active(lt, true)
    ) THEN
      RETURN 'This Live Test is not open right now';
    END IF;
    IF EXISTS (
      SELECT 1
        FROM public.live_tests lt
        JOIN public.test_attempts a ON a.test_id = lt.test_id
       WHERE lt.test_id = p_test_id
         AND public.is_live_test_active(lt, true)
         AND a.user_id = p_user_id
         AND a.status IN ('completed', 'abandoned')
         AND a.start_time >= lt.start_at
    ) THEN
      RETURN 'You have already taken this Live Test';
    END IF;
    RETURN NULL;
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.live_tests lt
     WHERE lt.test_id = p_test_id
       AND public.is_live_test_active(lt, false)
       AND now() < lt.start_at
  ) THEN
    RETURN 'This test opens when its Live Test starts';
  END IF;
  RETURN NULL;
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. Submit: server deadline, server time, locked row, live result
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.submit_test_attempt(
    p_attempt_id uuid,
    p_answers jsonb,
    p_time_spent_seconds integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_user_id UUID;
    v_attempt RECORD;
    v_test RECORD;
    v_q RECORD;
    v_selected TEXT;

    v_correct_count INT := 0;
    v_wrong_count INT := 0;
    v_skipped_count INT := 0;
    v_score NUMERIC(6, 2) := 0.00;
    v_accuracy NUMERIC(5, 2) := 0.00;
    v_percentage NUMERIC(5, 2) := 0.00;
    v_passed BOOLEAN := FALSE;

    v_negative_marks NUMERIC(6, 2) := 0.00;

    v_rank INT;
    v_total_candidates INT;
    v_percentile NUMERIC(5, 2);
    v_existing_result RECORD;

    v_limit_seconds INT;
    v_elapsed_seconds INT;
    v_time_spent INT;
    v_end_time TIMESTAMPTZ := NOW();
    v_late BOOLEAN := FALSE;
BEGIN
    v_user_id := auth.uid();
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: User authentication required' USING ERRCODE = '40100';
    END IF;

    SELECT * INTO v_attempt FROM public.test_attempts WHERE id = p_attempt_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Attempt not found' USING ERRCODE = '40400';
    END IF;

    IF v_attempt.user_id != v_user_id THEN
        RAISE EXCEPTION 'Forbidden: You do not own this attempt' USING ERRCODE = '40300';
    END IF;

    IF v_attempt.status = 'completed' THEN
        SELECT * INTO v_existing_result FROM public.test_results WHERE attempt_id = p_attempt_id;
        IF FOUND THEN
            RETURN jsonb_build_object(
                'attempt_id', p_attempt_id,
                'test_id', v_attempt.test_id,
                'score', v_existing_result.score,
                'total_marks', v_existing_result.total_marks,
                'percentage', v_existing_result.percentage,
                'accuracy', v_existing_result.accuracy,
                'correct_count', v_attempt.correct_count,
                'wrong_count', v_attempt.wrong_count,
                'skipped_count', v_attempt.skipped_count,
                'time_spent_seconds', v_attempt.time_spent_seconds,
                'rank', v_existing_result.rank,
                'total_candidates', v_existing_result.total_candidates,
                'percentile', v_existing_result.percentile,
                'passed', v_existing_result.passed
            );
        END IF;
    ELSIF v_attempt.status <> 'in_progress' THEN
        RAISE EXCEPTION 'This attempt is closed and can no longer be submitted' USING ERRCODE = '40900';
    END IF;

    SELECT * INTO v_test FROM public.tests WHERE id = v_attempt.test_id;

    v_negative_marks := GREATEST(COALESCE(v_test.negative_marking, 0.00), 0.00);

    -- Time is measured here, from the moment the server started the attempt.
    v_limit_seconds := GREATEST(COALESCE(v_test.duration_minutes, 0), 0) * 60;
    v_elapsed_seconds := LEAST(
        GREATEST(0, FLOOR(EXTRACT(EPOCH FROM (NOW() - v_attempt.start_time)))),
        2000000000
    )::INT;
    IF v_limit_seconds > 0 THEN
        v_late := v_elapsed_seconds > v_limit_seconds + 300;
        v_time_spent := LEAST(v_elapsed_seconds, v_limit_seconds);
        IF v_late THEN
            v_end_time := v_attempt.start_time + (v_limit_seconds * INTERVAL '1 second');
        END IF;
    ELSE
        v_time_spent := LEAST(GREATEST(COALESCE(p_time_spent_seconds, 0), 0), v_elapsed_seconds);
    END IF;

    IF v_late THEN
        -- save_test_answers() stops accepting answers at the deadline, so what is
        -- stored for this attempt is what the student had answered in time.
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object('questionId', aa.question_id, 'selectedOption', aa.selected_option)
        ), '[]'::JSONB)
        INTO p_answers
        FROM public.attempt_answers aa
        WHERE aa.attempt_id = p_attempt_id AND aa.selected_option IS NOT NULL;
    ELSIF jsonb_typeof(p_answers) = 'object' THEN
        SELECT COALESCE(jsonb_agg(
            CASE
                WHEN jsonb_typeof(j.value) = 'object' THEN j.value || jsonb_build_object('questionId', j.key)
                ELSE jsonb_build_object('questionId', j.key, 'selectedOption', j.value)
            END
        ), '[]'::JSONB)
        INTO p_answers
        FROM jsonb_each(p_answers) j;
    ELSIF p_answers IS NULL OR jsonb_typeof(p_answers) != 'array' THEN
        p_answers := '[]'::JSONB;
    END IF;

    FOR v_q IN
        SELECT
            tq.question_id,
            tq.question_order,
            COALESCE(tq.marks, q.default_marks, 1.00) AS marks,
            q.correct_option
        FROM public.test_questions tq
        JOIN public.questions q ON q.id = tq.question_id
        WHERE tq.test_id = v_test.id AND q.is_active = true
        ORDER BY tq.question_order ASC
    LOOP
        SELECT COALESCE(elem->>'selectedOption', elem->>'selected_option')
        INTO v_selected
        FROM jsonb_array_elements(p_answers) elem
        WHERE (COALESCE(elem->>'questionId', elem->>'question_id'))::UUID = v_q.question_id
        LIMIT 1;

        IF v_selected IS NULL OR v_selected = '' THEN
            v_skipped_count := v_skipped_count + 1;

            INSERT INTO public.attempt_answers (
                attempt_id, question_id, selected_option, is_correct, marks_awarded, time_spent_seconds
            )
            VALUES (
                p_attempt_id, v_q.question_id, NULL, FALSE, 0.00, 0
            )
            ON CONFLICT (attempt_id, question_id) DO UPDATE SET
                selected_option = NULL,
                is_correct = FALSE,
                marks_awarded = 0.00;

        ELSIF v_selected = v_q.correct_option THEN
            v_correct_count := v_correct_count + 1;
            v_score := v_score + v_q.marks;

            INSERT INTO public.attempt_answers (
                attempt_id, question_id, selected_option, is_correct, marks_awarded, time_spent_seconds
            )
            VALUES (
                p_attempt_id, v_q.question_id, v_selected, TRUE, v_q.marks, 0
            )
            ON CONFLICT (attempt_id, question_id) DO UPDATE SET
                selected_option = v_selected,
                is_correct = TRUE,
                marks_awarded = v_q.marks;

        ELSE
            v_wrong_count := v_wrong_count + 1;
            v_score := v_score - v_negative_marks;

            INSERT INTO public.attempt_answers (
                attempt_id, question_id, selected_option, is_correct, marks_awarded, time_spent_seconds
            )
            VALUES (
                p_attempt_id, v_q.question_id, v_selected, FALSE, -v_negative_marks, 0
            )
            ON CONFLICT (attempt_id, question_id) DO UPDATE SET
                selected_option = v_selected,
                is_correct = FALSE,
                marks_awarded = -v_negative_marks;

            INSERT INTO public.mistakes (
                user_id, question_id, last_attempt_id, wrong_count, is_resolved
            )
            VALUES (
                v_user_id, v_q.question_id, p_attempt_id, 1, FALSE
            )
            ON CONFLICT (user_id, question_id) DO UPDATE SET
                wrong_count = CASE
                    WHEN public.mistakes.last_attempt_id = p_attempt_id THEN public.mistakes.wrong_count
                    ELSE public.mistakes.wrong_count + 1
                END,
                last_attempt_id = p_attempt_id,
                is_resolved = FALSE,
                updated_at = NOW();
        END IF;
    END LOOP;

    v_score := GREATEST(0.00, v_score);

    IF (v_correct_count + v_wrong_count) > 0 THEN
        v_accuracy := ROUND(((v_correct_count::NUMERIC / (v_correct_count + v_wrong_count)) * 100), 2);
    ELSE
        v_accuracy := 0.00;
    END IF;

    IF v_test.total_marks > 0 THEN
        v_percentage := ROUND(((v_score / v_test.total_marks) * 100), 2);
    ELSE
        v_percentage := 0.00;
    END IF;

    IF v_score >= v_test.passing_marks THEN
        v_passed := TRUE;
    END IF;

    SELECT COUNT(*) + 1 INTO v_rank
    FROM public.test_results
    WHERE test_id = v_attempt.test_id AND score > v_score;

    SELECT COUNT(*) + 1 INTO v_total_candidates
    FROM public.test_results
    WHERE test_id = v_attempt.test_id;

    IF v_total_candidates > 1 THEN
        v_percentile := ROUND((((v_total_candidates - v_rank)::NUMERIC / v_total_candidates) * 100), 2);
    ELSE
        v_percentile := 100.00;
    END IF;

    UPDATE public.test_attempts
    SET status = 'completed',
        end_time = v_end_time,
        time_spent_seconds = v_time_spent,
        score = v_score,
        correct_count = v_correct_count,
        wrong_count = v_wrong_count,
        skipped_count = v_skipped_count,
        accuracy = v_accuracy,
        rank = v_rank,
        percentile = v_percentile
    WHERE id = p_attempt_id;

    INSERT INTO public.test_results (
        attempt_id,
        user_id,
        test_id,
        score,
        total_marks,
        percentage,
        accuracy,
        rank,
        total_candidates,
        percentile,
        passed
    )
    VALUES (
        p_attempt_id,
        v_user_id,
        v_attempt.test_id,
        v_score,
        v_test.total_marks,
        v_percentage,
        v_accuracy,
        v_rank,
        v_total_candidates,
        v_percentile,
        v_passed
    )
    ON CONFLICT (attempt_id) DO UPDATE SET
        score = EXCLUDED.score,
        percentage = EXCLUDED.percentage,
        accuracy = EXCLUDED.accuracy,
        rank = EXCLUDED.rank,
        total_candidates = EXCLUDED.total_candidates,
        percentile = EXCLUDED.percentile,
        passed = EXCLUDED.passed;

    -- An attempt started inside a Live Test window is that student's live result.
    -- The first one recorded stays; guard_live_participant_result re-derives the
    -- numbers from the attempt row updated above.
    IF NOT private.has_role(v_user_id, 'admin') THEN
        INSERT INTO public.live_test_participants (
            live_test_id, user_id, status, joined_at, completed_at,
            attempt_id, score, accuracy, time_taken
        )
        SELECT lt.id, v_user_id, 'completed', v_attempt.start_time, v_end_time,
               p_attempt_id, v_score, v_accuracy, v_time_spent
          FROM public.live_tests lt
         WHERE lt.test_id = v_attempt.test_id
           AND v_attempt.start_time >= lt.start_at
           AND v_attempt.start_time <= lt.start_at + GREATEST(1, COALESCE(
                 NULLIF(v_test.duration_minutes, 0), NULLIF(lt.duration_minutes, 0), 90
               )) * INTERVAL '1 minute'
        ON CONFLICT (live_test_id, user_id) DO UPDATE SET
            status = 'completed',
            attempt_id = EXCLUDED.attempt_id,
            score = EXCLUDED.score,
            accuracy = EXCLUDED.accuracy,
            time_taken = EXCLUDED.time_taken,
            completed_at = EXCLUDED.completed_at
        WHERE public.live_test_participants.attempt_id IS NULL;
    END IF;

    RETURN jsonb_build_object(
        'attempt_id', p_attempt_id,
        'test_id', v_attempt.test_id,
        'score', v_score,
        'total_marks', v_test.total_marks,
        'percentage', v_percentage,
        'accuracy', v_accuracy,
        'correct_count', v_correct_count,
        'wrong_count', v_wrong_count,
        'skipped_count', v_skipped_count,
        'time_spent_seconds', v_time_spent,
        'rank', v_rank,
        'total_candidates', v_total_candidates,
        'percentile', v_percentile,
        'passed', v_passed,
        'late_submission', v_late
    );
END;
$$;

-- ----------------------------------------------------------------------------
-- 4. Start: an attempt past its deadline is closed, not resumed
-- ----------------------------------------------------------------------------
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
        'duration_minutes', v_test.duration_minutes,
        'total_questions', v_test.total_questions,
        'total_marks', v_test.total_marks,
        'negative_marking', v_test.negative_marking
    );
END;
$$;
