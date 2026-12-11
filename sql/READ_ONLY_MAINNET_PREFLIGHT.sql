-- ALBUKHR Core Financial Work Package 2 — READ-ONLY Mainnet preflight
-- SELECT-only. Safe for review; does not alter schema, rows, grants or policies.
-- Run against Supabase Mainnet immediately before any separately authorized migration.

-- 1) Confirm the seven Core Mainnet project slots and any non-Core records in scope.
SELECT project_type, core_slot, network, count(*) AS project_count
FROM public.projects
WHERE network IN ('mainnet', 'testnet')
GROUP BY project_type, core_slot, network
ORDER BY network, project_type, core_slot;

-- 2) Current Core Mainnet financial/custody row counts.
SELECT
  (SELECT count(*) FROM public.projects
   WHERE network='mainnet' AND project_type='core' AND core_slot BETWEEN 1 AND 7) AS core_projects,
  (SELECT count(*) FROM albukhr_security.global_receiving_wallet_payment_bindings b
   JOIN public.projects p ON p.id=b.project_id
   WHERE b.network='mainnet' AND b.project_type='core' AND b.action='add_liquidity'
     AND p.network='mainnet' AND p.project_type='core' AND p.core_slot BETWEEN 1 AND 7) AS core_liquidity_bindings,
  (SELECT count(*) FROM public.project_liquidity_payments x
   JOIN public.projects p ON p.id=x.project_id
   WHERE x.network='mainnet' AND p.network='mainnet' AND p.project_type='core' AND p.core_slot BETWEEN 1 AND 7) AS core_liquidity_rows,
  (SELECT count(*) FROM public.withdrawal_requests x
   JOIN public.projects p ON p.id=x.project_id
   WHERE x.network='mainnet' AND p.network='mainnet' AND p.project_type='core' AND p.core_slot BETWEEN 1 AND 7) AS core_withdrawal_requests,
  (SELECT count(*) FROM albukhr_security.financial_custody_accounts x
   JOIN public.projects p ON p.id=x.project_id
   WHERE x.network='mainnet' AND p.network='mainnet' AND p.project_type='core' AND p.core_slot BETWEEN 1 AND 7) AS core_custody_accounts,
  (SELECT count(*) FROM albukhr_security.financial_custody_balance_snapshots x
   JOIN public.projects p ON p.id=x.project_id
   WHERE x.network='mainnet' AND p.network='mainnet' AND p.project_type='core' AND p.core_slot BETWEEN 1 AND 7) AS core_custody_snapshots;

-- 3) Confirm whether proposed tables already exist before designing DDL.
SELECT
  to_regclass('albukhr_security.core_liquidity_capacity_reservations') AS core_liquidity_capacity_reservations,
  to_regclass('albukhr_security.core_withdrawal_liquidity_reservations') AS core_withdrawal_liquidity_reservations,
  to_regclass('albukhr_security.core_treasury_disbursement_requests') AS core_treasury_disbursement_requests,
  to_regclass('albukhr_security.core_treasury_disbursement_events') AS core_treasury_disbursement_events,
  to_regclass('albukhr_security.core_treasury_disbursement_ledger') AS core_treasury_disbursement_ledger;

-- 4) Confirm the exact live financial function signatures before source-matched migration.
SELECT n.nspname AS schema_name, p.proname AS function_name,
       pg_get_function_identity_arguments(p.oid) AS identity_arguments,
       p.prosecdef AS security_definer
FROM pg_proc p
JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE (n.nspname, p.proname) IN (
  ('public','settle_project_liquidity_payment'),
  ('public','create_my_withdrawal_request'),
  ('albukhr_security','get_withdrawal_review_queue'),
  ('albukhr_security','review_withdrawal_request'),
  ('albukhr_security','reserve_core_liquidity_capacity_v1'),
  ('albukhr_security','get_core_withdrawal_review_queue_v1'),
  ('albukhr_security','review_core_withdrawal_request_v1')
)
ORDER BY n.nspname, p.proname, identity_arguments;

-- 5) RLS / FORCE RLS / policy / direct SELECT privilege inspection.
SELECT n.nspname AS schema_name, c.relname AS table_name,
       c.relrowsecurity AS rls_enabled,
       c.relforcerowsecurity AS force_rls,
       count(DISTINCT pol.oid) AS policy_count,
       has_table_privilege('anon', c.oid, 'SELECT') AS anon_select,
       has_table_privilege('authenticated', c.oid, 'SELECT') AS authenticated_select,
       has_table_privilege('service_role', c.oid, 'SELECT') AS service_role_select
FROM pg_class c
JOIN pg_namespace n ON n.oid=c.relnamespace
LEFT JOIN pg_policy pol ON pol.polrelid=c.oid
WHERE n.nspname IN ('public','albukhr_security')
  AND c.relname IN (
    'project_treasury','project_treasury_transactions','project_liquidity_payments',
    'withdrawal_requests','withdrawal_payout_attempts',
    'financial_custody_accounts','financial_custody_balance_snapshots',
    'financial_custody_evidence','financial_custody_review_events',
    'global_receiving_wallet_payment_bindings','core_liquidity_capacity_reservations'
  )
  AND c.relkind IN ('r','p','v','m')
GROUP BY n.nspname,c.relname,c.relrowsecurity,c.relforcerowsecurity,c.oid
ORDER BY n.nspname,c.relname;

-- 6) Verify API feature-gate/source state separately from SQL (do not inspect secret values).
-- Expected operational release state remains closed until approved:
-- CORE_LIQUIDITY_U2A_ENABLED=false
-- MAINNET_A2U_ENABLED=false (source-level Pi support gate also remains false)
-- TREASURY_DISBURSEMENT_EXECUTION_ENABLED=false
-- allow_overfunding=false
