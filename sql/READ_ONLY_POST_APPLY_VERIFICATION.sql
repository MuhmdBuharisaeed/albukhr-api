-- ALBUKHR Core Financial WP2 — read-only post-apply verification.
-- Run only after the separately reviewed migration has been applied.
-- All statements below are SELECT-only.

-- 1) New capacity reservation table security posture and direct table privileges.
SELECT n.nspname AS schema_name,c.relname AS table_name,
       c.relrowsecurity AS rls_enabled,c.relforcerowsecurity AS force_rls,
       has_table_privilege('anon',c.oid,'SELECT') AS anon_select,
       has_table_privilege('authenticated',c.oid,'SELECT') AS authenticated_select,
       has_table_privilege('service_role',c.oid,'SELECT') AS service_role_select
FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE n.nspname='albukhr_security'
  AND c.relname='core_liquidity_capacity_reservations';

-- 2) New and existing function signatures, SECURITY DEFINER state and execution ACL.
SELECT n.nspname AS schema_name,p.proname AS function_name,
       pg_get_function_identity_arguments(p.oid) AS identity_arguments,
       p.prosecdef AS security_definer,p.proconfig,
       p.proacl,
       has_function_privilege('anon',p.oid,'EXECUTE') AS anon_execute,
       has_function_privilege('authenticated',p.oid,'EXECUTE') AS authenticated_execute,
       has_function_privilege('service_role',p.oid,'EXECUTE') AS service_role_execute
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE (n.nspname,p.proname) IN (
  ('albukhr_security','reserve_core_liquidity_capacity_v1'),
  ('albukhr_security','validate_core_project_liquidity_binding_v1'),
  ('albukhr_security','get_core_withdrawal_review_queue_v1'),
  ('albukhr_security','review_core_withdrawal_request_v1'),
  ('albukhr_security','get_withdrawal_review_queue'),
  ('albukhr_security','review_withdrawal_request'),
  ('public','settle_project_liquidity_payment'),
  ('albukhr_security','cancel_core_project_liquidity_payment_binding_v1')
)
ORDER BY n.nspname,p.proname,identity_arguments;

-- 3) Core capacity reservation counts by state and project (no payer details).
SELECT p.project_code,p.core_slot,r.state,count(*) AS reservation_count,
       coalesce(sum(r.amount),0) AS reserved_pi
FROM albukhr_security.core_liquidity_capacity_reservations r
JOIN public.projects p ON p.id=r.project_id
WHERE r.network='mainnet' AND p.network='mainnet'
  AND p.project_type='core' AND p.core_slot BETWEEN 1 AND 7
GROUP BY p.project_code,p.core_slot,r.state
ORDER BY p.core_slot,r.state;

-- 4) Confirm generic all-project withdrawal RPCs remain present and authorized as before.
SELECT p.proname,pg_get_function_identity_arguments(p.oid) AS args,p.proacl
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='albukhr_security'
  AND p.proname IN ('get_withdrawal_review_queue','review_withdrawal_request')
ORDER BY p.proname;

-- 5) Confirm the Core-specific review queue is restricted to Core Mainnet slots 1-7.
SELECT p.proname,pg_get_functiondef(p.oid) LIKE '%project_type=''core''%' AS contains_core_scope,
       pg_get_functiondef(p.oid) LIKE '%core_slot BETWEEN 1 AND 7%' AS contains_slot_scope,
       pg_get_functiondef(p.oid) LIKE '%aal2%' AS contains_aal2_check
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='albukhr_security'
  AND p.proname IN ('get_core_withdrawal_review_queue_v1','review_core_withdrawal_request_v1');

-- 6) These flags must remain unchanged/disabled in the API host configuration:
-- CORE_LIQUIDITY_U2A_ENABLED=false
-- MAINNET_A2U_OFFICIALLY_SUPPORTED=false (source-level gate)
-- TREASURY_DISBURSEMENT_EXECUTION_ENABLED=false
