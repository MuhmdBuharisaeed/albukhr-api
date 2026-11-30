-- ALBUKHR Mainnet Global Receiving Wallet Registry Stage 1D
-- READ ONLY. Do not edit or execute statements outside SELECT.

-- 1. Applied migration records.
SELECT version, name
FROM supabase_migrations.schema_migrations
WHERE version IN ('20261130071708','20261130071959','20261130072134')
ORDER BY version;

-- 2. Registry rows must remain empty until a genuine public Mainnet address is submitted.
SELECT 'registry' AS object_name, count(*) AS row_count
FROM albukhr_security.global_receiving_wallet_registry
UNION ALL
SELECT 'events', count(*)
FROM albukhr_security.global_receiving_wallet_registry_events;

-- 3. RLS must remain enabled and forced; direct table grants must remain absent.
SELECT n.nspname AS schema_name, c.relname AS table_name,
       c.relrowsecurity AS rls_enabled, c.relforcerowsecurity AS force_rls,
       has_table_privilege('authenticated', c.oid, 'SELECT') AS authenticated_select,
       has_table_privilege('authenticated', c.oid, 'INSERT') AS authenticated_insert,
       has_table_privilege('authenticated', c.oid, 'UPDATE') AS authenticated_update,
       has_table_privilege('anon', c.oid, 'SELECT') AS anon_select
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'albukhr_security'
  AND c.relname IN ('global_receiving_wallet_registry','global_receiving_wallet_registry_events')
ORDER BY c.relname;

-- 4. RPC ACLs and fixed search_path.
SELECT p.proname, p.prosecdef AS security_definer, p.proconfig,
       has_function_privilege('authenticated', p.oid, 'EXECUTE') AS authenticated_execute,
       has_function_privilege('anon', p.oid, 'EXECUTE') AS anon_execute
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'albukhr_security'
  AND p.proname IN (
    'get_global_receiving_wallet_admin_workspace_v1',
    'submit_global_receiving_wallet_candidate_v1',
    'verify_global_receiving_wallet_candidate_v1',
    'activate_global_receiving_wallet_candidate_v1',
    'retire_global_receiving_wallet_v1',
    'reject_global_receiving_wallet_candidate_v1',
    'require_global_receiving_wallet_actor_v1'
  )
ORDER BY p.proname;

-- 5. The lifecycle trigger must be AFTER INSERT/UPDATE/DELETE.
SELECT t.tgname, pg_get_triggerdef(t.oid) AS trigger_definition
FROM pg_trigger t
JOIN pg_class c ON c.oid = t.tgrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'albukhr_security'
  AND c.relname = 'global_receiving_wallet_registry'
  AND NOT t.tgisinternal;

-- 6. The insert version guard must exclude the row being inserted.
SELECT pg_catalog.strpos(
  pg_get_functiondef('albukhr_security.guard_global_receiving_wallet_registry()'::regprocedure),
  'AND r.id <> NEW.id'
) > 0 AS excludes_inserted_row_from_version_max;

-- 7. Existing project/financial records must remain unchanged by registry work.
SELECT 'project_treasury' AS object_name, count(*) AS mainnet_rows
FROM public.project_treasury WHERE network='mainnet'
UNION ALL SELECT 'internal_project_treasury', count(*) FROM public.internal_project_treasury WHERE network='mainnet'
UNION ALL SELECT 'core_investment_payments', count(*) FROM public.core_investment_payments WHERE network='mainnet'
UNION ALL SELECT 'internal_investment_payments', count(*) FROM public.internal_investment_payments WHERE network='mainnet'
UNION ALL SELECT 'project_liquidity_payments', count(*) FROM public.project_liquidity_payments WHERE network='mainnet'
UNION ALL SELECT 'internal_project_liquidity_payments', count(*) FROM public.internal_project_liquidity_payments WHERE network='mainnet'
UNION ALL SELECT 'financial_custody_accounts', count(*) FROM albukhr_security.financial_custody_accounts WHERE network='mainnet'
UNION ALL SELECT 'stakes', count(*) FROM public.stakes WHERE network='mainnet';
