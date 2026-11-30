-- Read-only postflight checks for ALBUKHR Global Treasury Stage 1C.
-- Run against the linked ALBUKHR Mainnet project only.

-- 1. Registry tables and RLS posture.
SELECT n.nspname AS schema_name, c.relname AS table_name,
       c.relrowsecurity AS rls_enabled, c.relforcerowsecurity AS force_rls
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'albukhr_security'
  AND c.relname IN (
    'global_receiving_wallet_registry',
    'global_receiving_wallet_registry_events'
  )
ORDER BY c.relname;

-- 2. No address is assumed, inserted, or activated by Stage 1C.
SELECT 'registry' AS object_name, count(*) AS row_count,
       count(*) FILTER (WHERE status = 'active') AS active_rows
FROM albukhr_security.global_receiving_wallet_registry
UNION ALL
SELECT 'events', count(*), 0
FROM albukhr_security.global_receiving_wallet_registry_events;

-- 3. Function execution and ACL checks.
SELECT p.proname, p.prosecdef AS security_definer, p.proconfig AS function_settings,
       has_function_privilege('postgres', p.oid, 'EXECUTE') AS postgres_execute,
       has_function_privilege('authenticated', p.oid, 'EXECUTE') AS authenticated_execute,
       has_function_privilege('anon', p.oid, 'EXECUTE') AS anon_execute
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'albukhr_security'
  AND p.proname IN (
    'get_global_receiving_wallet_registry_status_v1',
    'get_global_treasury_workspace_v1'
  )
ORDER BY p.proname;

-- 4. Direct client table access must remain denied.
SELECT c.relname,
       has_table_privilege('authenticated', c.oid, 'SELECT') AS authenticated_select,
       has_table_privilege('authenticated', c.oid, 'INSERT') AS authenticated_insert,
       has_table_privilege('authenticated', c.oid, 'UPDATE') AS authenticated_update,
       has_table_privilege('anon', c.oid, 'SELECT') AS anon_select
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'albukhr_security'
  AND c.relname IN (
    'global_receiving_wallet_registry',
    'global_receiving_wallet_registry_events'
  )
ORDER BY c.relname;

-- 5. Confirm the existing workspace now reads the registry helper.
SELECT pg_catalog.strpos(
         pg_catalog.pg_get_functiondef('albukhr_security.get_global_treasury_workspace_v1()'::regprocedure),
         'get_global_receiving_wallet_registry_status_v1'
       ) > 0 AS workspace_calls_registry_status;

-- 6. Mainnet source record counts are informational; no writes are performed.
SELECT 'project_treasury' AS object_name, count(*) AS mainnet_rows
FROM public.project_treasury WHERE network = 'mainnet'
UNION ALL SELECT 'internal_project_treasury', count(*)
FROM public.internal_project_treasury WHERE network = 'mainnet'
UNION ALL SELECT 'core_investment_payments', count(*)
FROM public.core_investment_payments WHERE network = 'mainnet'
UNION ALL SELECT 'internal_investment_payments', count(*)
FROM public.internal_investment_payments WHERE network = 'mainnet'
UNION ALL SELECT 'financial_custody_accounts', count(*)
FROM albukhr_security.financial_custody_accounts WHERE network = 'mainnet';

-- 7. These RPC calls should return authorized=false without an authenticated
-- AAL2 Admin context (expected fail-closed result).
SELECT albukhr_security.get_global_receiving_wallet_registry_status_v1() AS unauthenticated_helper_result;
SELECT albukhr_security.get_global_treasury_workspace_v1() AS unauthenticated_workspace_result;
