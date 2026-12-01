-- ALBUKHR Stage 1D2 — READ-ONLY Mainnet validation
-- Run against the existing Mainnet project only.
-- This script performs SELECTs only. It does not insert, update, delete, or migrate.

-- 1) Binding table existence, owner, RLS, and direct grants.
SELECT
  c.oid::regclass AS table_name,
  pg_get_userbyid(c.relowner) AS owner_name,
  c.relrowsecurity AS rls_enabled,
  c.relforcerowsecurity AS force_rls,
  has_table_privilege('service_role', c.oid, 'SELECT') AS service_role_select,
  has_table_privilege('service_role', c.oid, 'INSERT') AS service_role_insert,
  has_table_privilege('service_role', c.oid, 'UPDATE') AS service_role_update,
  has_table_privilege('authenticated', c.oid, 'SELECT') AS authenticated_select,
  has_table_privilege('anon', c.oid, 'SELECT') AS anon_select
FROM pg_class c
WHERE c.oid = to_regclass('albukhr_security.global_receiving_wallet_payment_bindings');

-- 2) Service-only resolver, binder and lookup RPCs.
SELECT
  p.oid::regprocedure AS function_signature,
  pg_get_userbyid(p.proowner) AS owner_name,
  p.prosecdef AS security_definer,
  p.proconfig AS function_settings,
  has_function_privilege('service_role', p.oid, 'EXECUTE') AS service_role_execute,
  has_function_privilege('authenticated', p.oid, 'EXECUTE') AS authenticated_execute,
  has_function_privilege('anon', p.oid, 'EXECUTE') AS anon_execute
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'albukhr_security'
  AND p.proname IN (
    'resolve_global_receiving_wallet_service_v1',
    'bind_global_receiving_wallet_payment_v1',
    'get_global_receiving_wallet_payment_binding_v1'
  )
ORDER BY p.proname, p.oid::regprocedure::text;

-- 3) Verify the three settlement functions reference bindings and retain the
-- compatibility fallback. This is definition inspection only.
WITH target AS (
  SELECT p.proname, p.oid, pg_get_functiondef(p.oid) AS definition
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.oid IN (
      'public.create_stake_from_completed_payment(uuid,text,text,numeric,text,text,text,uuid,integer,jsonb)'::regprocedure,
      'public.create_internal_stake_from_completed_payment(uuid,text,text,numeric,text,text,text,uuid,integer,jsonb)'::regprocedure,
      'public.settle_internal_project_liquidity_payment(uuid,text,text,numeric,text,text,text,uuid,jsonb)'::regprocedure
    )
)
SELECT
  proname,
  position('global_receiving_wallet_payment_bindings' IN definition) > 0 AS binding_lookup_present,
  position('global_receiving_wallet_registry_id' IN definition) > 0 AS registry_id_persisted,
  position('global_receiving_wallet_registry_version' IN definition) > 0 AS registry_version_persisted,
  position('global_receiving_wallet_address' IN definition) > 0 AS recipient_persisted,
  position('Legacy payment recipient does not match the project treasury wallet.' IN definition) > 0
    AS legacy_project_wallet_fallback_present
FROM target
ORDER BY proname;

-- 4) Row counts only. Do not interpret zero database rows as proof that the
-- external Pi Platform has no outstanding payment objects.
SELECT
  (SELECT count(*) FROM albukhr_security.global_receiving_wallet_registry)
    AS receiving_wallet_registry_rows,
  (SELECT count(*) FROM albukhr_security.global_receiving_wallet_registry
    WHERE status = 'active') AS active_receiving_wallet_rows,
  (SELECT count(*) FROM albukhr_security.global_receiving_wallet_registry_events)
    AS registry_audit_event_rows,
  (SELECT count(*) FROM albukhr_security.global_receiving_wallet_payment_bindings)
    AS payment_binding_rows,
  (SELECT count(*) FROM public.core_investment_payments)
    AS core_investment_payment_rows,
  (SELECT count(*) FROM public.internal_investment_payments)
    AS internal_investment_payment_rows,
  (SELECT count(*) FROM public.internal_project_liquidity_payments)
    AS internal_liquidity_payment_rows;
