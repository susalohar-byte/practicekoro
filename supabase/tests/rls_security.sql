-- ============================================================================
-- PRACTICEKORO RLS/SECURITY ASSERTION SUITE (plain SQL, no pgTAP required)
-- ============================================================================
-- Runs against any Supabase Postgres (production included) with psql.
-- Usage:
--   SUPABASE_DB_PASSWORD=... ./scripts/supabase-sql.sh -f supabase/tests/rls_security.sql
-- Every block is wrapped in begin/rollback: zero writes persist.
-- Output: a single JSON row of named assertions; verify all are true (ci: true).

begin;

-- ------------------------------------------------------------------
-- 1. RLS enabled on every table in the public schema
-- ------------------------------------------------------------------
select jsonb_build_object(
  'rls_enabled_all_public_tables', (
    select bool_and(relrowsecurity)
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind = 'r'
  ),
  -- Named spot-checks (fail loudly if a new table was added without RLS)
  'rls_profiles',        (select relrowsecurity from pg_class where oid='public.profiles'::regclass),
  'rls_user_roles',      (select relrowsecurity from pg_class where oid='public.user_roles'::regclass),
  'rls_exams',           (select relrowsecurity from pg_class where oid='public.exams'::regclass),
  'rls_subjects',        (select relrowsecurity from pg_class where oid='public.subjects'::regclass),
  'rls_chapters',        (select relrowsecurity from pg_class where oid='public.chapters'::regclass),
  'rls_test_series',     (select relrowsecurity from pg_class where oid='public.test_series'::regclass),
  'rls_tests',           (select relrowsecurity from pg_class where oid='public.tests'::regclass),
  'rls_questions',       (select relrowsecurity from pg_class where oid='public.questions'::regclass),
  'rls_test_questions',  (select relrowsecurity from pg_class where oid='public.test_questions'::regclass),
  'rls_subscription_plans', (select relrowsecurity from pg_class where oid='public.subscription_plans'::regclass),
  'rls_payments',        (select relrowsecurity from pg_class where oid='public.payments'::regclass),
  'rls_subscriptions',   (select relrowsecurity from pg_class where oid='public.subscriptions'::regclass),
  'rls_test_attempts',   (select relrowsecurity from pg_class where oid='public.test_attempts'::regclass),
  'rls_attempt_answers', (select relrowsecurity from pg_class where oid='public.attempt_answers'::regclass),
  'rls_test_results',    (select relrowsecurity from pg_class where oid='public.test_results'::regclass),
  'rls_mistakes',        (select relrowsecurity from pg_class where oid='public.mistakes'::regclass),
  'rls_bookmarks',       (select relrowsecurity from pg_class where oid='public.bookmarks'::regclass),
  'rls_test_exams',      (select relrowsecurity from pg_class where oid='public.test_exams'::regclass),
  'rls_payment_gateways',(select relrowsecurity from pg_class where oid='public.payment_gateways'::regclass)
) as rls_enabled;

-- ------------------------------------------------------------------
-- 2. Ownership scoping: sensitive tables carry auth.uid() policies
-- ------------------------------------------------------------------
select jsonb_build_object(
  'payments_owner_policy',     exists(select 1 from pg_policies where schemaname='public' and tablename='payments' and qual ilike '%auth.uid()%'),
  'subscriptions_owner_policy',exists(select 1 from pg_policies where schemaname='public' and tablename='subscriptions' and (qual ilike '%auth.uid()%' or with_check ilike '%auth.uid()%')),
  'attempts_owner_policy',     exists(select 1 from pg_policies where schemaname='public' and tablename='test_attempts' and (qual ilike '%auth.uid()%' or with_check ilike '%auth.uid()%')),
  -- Accepts both the plain and the initplan form "( SELECT auth.uid() AS uid)" (20261029100000).
  'answers_owner_policy',      exists(select 1 from pg_policies where schemaname='public' and tablename='attempt_answers'
                                 and (qual ilike '%user_id = auth.uid()%' or qual ilike '%user_id = ( SELECT auth.uid() AS uid)%')),
  'results_owner_policy',      exists(select 1 from pg_policies where schemaname='public' and tablename='test_results' and qual ilike '%auth.uid()%'),
  'mistakes_owner_policy',     exists(select 1 from pg_policies where schemaname='public' and tablename='mistakes' and qual ilike '%auth.uid()%'),
  'bookmarks_owner_policy',    exists(select 1 from pg_policies where schemaname='public' and tablename='bookmarks' and qual ilike '%auth.uid()%'),
  'questions_admin_only',      exists(
                                 select 1 from pg_policies
                                 where schemaname='public' and tablename='questions'
                                   and cmd='SELECT' and policyname ilike '%admin%'
                               ),
  -- Only admins may SELECT questions directly. A student policy here (the old
  -- "bookmarked questions" one) exposes correct_option before a test is submitted.
  'questions_select_admin_only', not exists(
                                 select 1 from pg_policies
                                 where schemaname='public' and tablename='questions'
                                   and permissive = 'PERMISSIVE'
                                   and cmd in ('SELECT','ALL') and policyname not ilike '%admin%'
                               ),
  'bookmarks_rpc_authenticated_only', (
                                 has_function_privilege('authenticated', 'public.get_my_bookmarks()', 'EXECUTE')
                                 and not has_function_privilege('anon', 'public.get_my_bookmarks()', 'EXECUTE')
                               ),
  -- 20261224090000: a student cannot set their own Live Test score or rank
  'live_participant_result_guarded', exists(
                                 select 1 from pg_trigger
                                 where tgrelid = 'public.live_test_participants'::regclass
                                   and tgname = 'guard_live_participant_result'
                                   and tgenabled <> 'D'
                               ),
  'questions_no_anon_policy',  not exists(
                                 select 1 from pg_policies
                                 where schemaname='public' and tablename='questions'
                                   and cmd='SELECT' and qual ilike '%auth.role() = ''authenticated''%'
                               )
) as ownership_policies;

-- ------------------------------------------------------------------
-- 3. Privilege hardening: gateway table + webhook function locked down
-- ------------------------------------------------------------------
select jsonb_build_object(
  'gateway_mutation_blocked',  not has_table_privilege('authenticated','public.payment_gateways','INSERT,UPDATE,DELETE'),
  'gateway_anon_read_blocked', not has_table_privilege('anon','public.payment_gateways','SELECT'),
  -- 20261029120000: no API role may TRUNCATE (it skips RLS) or use REFERENCES/TRIGGER
  'api_roles_no_truncate', not exists (
    select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind in ('r', 'p')
      and (has_table_privilege('anon', c.oid, 'TRUNCATE,REFERENCES,TRIGGER')
        or has_table_privilege('authenticated', c.oid, 'TRUNCATE,REFERENCES,TRIGGER'))),
  -- 20261030120000: signed-out visitors cannot write to any table, whatever RLS says
  'anon_no_table_writes', not exists (
    select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind in ('r', 'p')
      and has_table_privilege('anon', c.oid, 'INSERT,UPDATE,DELETE')),
  -- 20261029120000: secrets are service_role-only; no hard-coded admin email in policies
  'gateway_secrets_client_unreadable', not has_column_privilege('authenticated','public.payment_gateways','key_secret','SELECT')
                                   and not has_column_privilege('authenticated','public.payment_gateways','webhook_secret','SELECT')
                                   and not has_column_privilege('anon','public.payment_gateways','key_secret','SELECT')
                                   and not has_column_privilege('anon','public.payment_gateways','webhook_secret','SELECT'),
  'gateway_secrets_service_readable', has_column_privilege('service_role','public.payment_gateways','key_secret','SELECT')
                                   and has_column_privilege('service_role','public.payment_gateways','webhook_secret','SELECT'),
  'gateway_no_email_policy',   not exists(select 1 from pg_policies where schemaname='public' and tablename='payment_gateways'
                                 and (coalesce(qual,'') || coalesce(with_check,'')) ilike '%email%'),
  'cutoff_one_permissive_select_per_role', not exists(
                                 select 1 from unnest(array['anon','authenticated']::name[]) r
                                 join pg_policies p on p.roles && array[r, 'public']::name[]
                                 where p.schemaname='public' and p.tablename='cutoff_records'
                                   and p.permissive='PERMISSIVE' and p.cmd in ('SELECT','ALL')
                                 group by r having count(*) > 1),
  'webhook_execute_blocked',   not has_function_privilege('authenticated','public.reconcile_razorpay_webhook(text,text,numeric,text,text)','EXECUTE'),
  'webhook_anon_execute_blocked', not has_function_privilege('anon','public.reconcile_razorpay_webhook(text,text,numeric,text,text)','EXECUTE'),
  'webhook_service_role_allowed',  has_function_privilege('service_role','public.reconcile_razorpay_webhook(text,text,numeric,text,text)','EXECUTE'),
  'series_analytics_authenticated_allowed', has_function_privilege('authenticated','public.get_test_series_analytics(text)','EXECUTE'),
  'series_analytics_anon_blocked', not has_function_privilege('anon','public.get_test_series_analytics(text)','EXECUTE')
) as privileges;

-- ------------------------------------------------------------------
-- 4. Security definer functions: search_path pinned (advisor hygiene)
-- ------------------------------------------------------------------
select jsonb_build_object(
  'helpers_pinned', (
    select bool_and(proconfig::text like '%search_path%')
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.prosecdef
      and p.proname in ('has_role','has_active_subscription','has_test_access',
                        'create_razorpay_order','verify_razorpay_payment',
                        'reconcile_razorpay_webhook','get_student_subscription_details')
  ),
  'engine_pinned', (
    select bool_and(proconfig::text like '%search_path%')
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.prosecdef
      and p.proname in ('start_test_attempt','save_test_answers','submit_test_attempt',
                        'get_student_exam_questions','get_attempt_solutions',
                        'get_test_series_analytics')
  )
) as definer_search_path;

-- ------------------------------------------------------------------
-- 5. Security definer view fixed (migration 013)
-- ------------------------------------------------------------------
select jsonb_build_object(
  'user_test_access_security_invoker', (
    select coalesce(reloptions::text like '%security_invoker=true%', false)
    from pg_class where oid = 'public.user_test_access'::regclass
  ),
  'user_test_access_anon_revoked', (
    not has_table_privilege('anon','public.user_test_access','SELECT')
  ),
  'user_test_access_authed_readable', (
    has_table_privilege('authenticated','public.user_test_access','SELECT')
  )
) as views;

-- ------------------------------------------------------------------
-- 6. SECURITY DEFINER caller checks (20261029110000)
-- ------------------------------------------------------------------
select jsonb_build_object(
  -- any-user helpers answer about the caller only, unless admin / trusted backend
  'has_role_self_or_admin',        pg_get_functiondef('private.has_role(uuid,text)'::regprocedure) like '%has_role(auth.uid(), ''admin'')%',
  'account_is_active_self_or_admin', pg_get_functiondef('private.account_is_active(uuid)'::regprocedure) like '%has_role(auth.uid(), ''admin'')%',
  'has_test_access_self_or_admin', pg_get_functiondef('private.has_test_access(uuid,text)'::regprocedure) like '%p_user_id IS DISTINCT FROM auth.uid()%',
  'coupon_usage_caller_only',      pg_get_functiondef('public.validate_coupon_code(text,text,numeric,uuid)'::regprocedure) like '%p_user_id := auth.uid()%',
  -- RLS policies call has_role / live_paper_visible for anon too: keep EXECUTE
  -- (moved to the non-API schema "private" in 20261029140000)
  'has_role_rls_executable',       has_function_privilege('anon','private.has_role(uuid,text)','EXECUTE')
                                   and has_function_privilege('authenticated','private.has_role(uuid,text)','EXECUTE'),
  'live_paper_visible_rls_executable', has_function_privilege('anon','private.live_paper_visible(text)','EXECUTE'),
  -- caller checks inside client-facing RPCs
  'scheduled_notifications_staff_only', pg_get_functiondef('public.process_scheduled_notifications()'::regprocedure) like '%can_mutate_admin_record(''notifications'')%',
  'exam_questions_published_only', pg_get_functiondef('public.get_student_exam_questions(text)'::regprocedure) like '%status = ''published'' OR private.has_role(v_user_id, ''admin'')%',
  'leaderboard_no_email_names',    pg_get_functiondef('public.get_test_leaderboard(text,text,text,text,integer)'::regprocedure) not like '%split_part%',
  -- definer functions no client/policy calls: not an RPC any more
  'unused_definers_not_rpc', (
    select bool_and(not has_function_privilege('anon', p, 'EXECUTE')
                and not has_function_privilege('authenticated', p, 'EXECUTE')
                and has_function_privilege('service_role', p, 'EXECUTE'))
    from unnest(array[
      'public.sync_admin_profile()', 'public.is_admin()', 'public.is_pk_admin()',
      'public.publish_test(text)', 'public.admin_assign_series_tests(text[],text)',
      'public.get_admin_dashboard_v2_stats()',
      'public.is_live_test_active(public.live_tests,boolean)', 'public.is_test_live_locked(text,boolean)'
    ]::regprocedure[]) p
  ),
  -- every definer function pins search_path, and pg_temp is never searched first
  'definer_search_path_pinned', (
    select bool_and(array_to_string(p.proconfig, ',') ~ '^search_path=("")?' and
                    (array_to_string(p.proconfig, ',') = 'search_path=""'
                     or array_to_string(p.proconfig, ',') like '%pg_temp%'))
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prosecdef
  ),
  -- anon can execute only the public read RPCs (the RLS helpers anon policies
  -- need live in "private" since 20261029140000; see function_security.sql)
  'anon_definer_allowlist', not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prosecdef
      and has_function_privilege('anon', p.oid, 'EXECUTE')
      and p.proname not in ('get_public_seo_question_by_id','get_public_seo_questions')
  )
) as definer_caller_checks;

rollback;

-- ============================================================================
-- POST-MIGRATION STATE PROBE (anon role via PostgREST)
-- Run this against the live API to prove the policy state end-to-end:
--   python3 scripts/prod-anon-probe.py
-- (kept as documentation here; the script is the executable source of truth)
-- ============================================================================
