-- ALBUKHR Mainnet: expose durable A2U creation/submission intent timestamps
-- in the read-only reconciliation queue.
-- This migration changes a SECURITY DEFINER read RPC only. It does not alter
-- payout attempts, withdrawal requests, payment state, grants, or A2U gates.

DO $preflight$
DECLARE
  v_oid oid := pg_catalog.to_regprocedure(
    'albukhr_security.get_a2u_reconciliation_queue(integer)'
  );
  v_owner name;
  v_security_definer boolean;
  v_definition text;
BEGIN
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'Preflight failed: expected reconciliation RPC is missing.';
  END IF;

  SELECT pg_catalog.pg_get_userbyid(p.proowner), p.prosecdef, pg_catalog.pg_get_functiondef(p.oid)
    INTO v_owner, v_security_definer, v_definition
  FROM pg_catalog.pg_proc p
  WHERE p.oid = v_oid;

  IF v_owner <> 'postgres' OR v_security_definer IS NOT TRUE THEN
    RAISE EXCEPTION 'Preflight failed: reconciliation RPC owner/security mode differs from reviewed baseline.';
  END IF;

  IF pg_catalog.strpos(pg_catalog.lower(v_definition), 'null::timestamptz as payment_creation_started_at') = 0
     OR pg_catalog.strpos(pg_catalog.lower(v_definition), 'null::timestamptz as submission_started_at') = 0
  THEN
    RAISE EXCEPTION 'Preflight failed: reconciliation RPC body differs from the inspected timestamp-placeholder baseline.';
  END IF;

  IF NOT pg_catalog.has_schema_privilege('authenticated', 'albukhr_security', 'USAGE')
     OR NOT pg_catalog.has_function_privilege('authenticated', v_oid, 'EXECUTE')
     OR pg_catalog.has_function_privilege('anon', v_oid, 'EXECUTE')
     OR pg_catalog.has_function_privilege('service_role', v_oid, 'EXECUTE')
     OR EXISTS (
       SELECT 1
       FROM pg_catalog.aclexplode(
         COALESCE(
           (SELECT p.proacl FROM pg_catalog.pg_proc p WHERE p.oid = v_oid),
           pg_catalog.acldefault('f', (SELECT p.proowner FROM pg_catalog.pg_proc p WHERE p.oid = v_oid))
         )
       ) AS acl
       WHERE acl.grantee = 0
         AND acl.privilege_type = 'EXECUTE'
     )
  THEN
    RAISE EXCEPTION 'Preflight failed: reconciliation RPC execute grants differ from reviewed baseline.';
  END IF;
END;
$preflight$;

CREATE OR REPLACE FUNCTION albukhr_security.get_a2u_reconciliation_queue(
  p_limit integer DEFAULT 50
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_rows jsonb;
  v_limit integer;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'authentication_required';
  END IF;

  IF COALESCE(auth.jwt()->>'aal', '') <> 'aal2' THEN
    RAISE EXCEPTION 'aal2_required';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM albukhr_security.admin_users au
    WHERE au.user_id = v_uid
      AND au.status::text = 'active'
  ) THEN
    RAISE EXCEPTION 'admin_access_required';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM albukhr_security.admin_role_assignments ar
    WHERE ar.user_id = v_uid
      AND ar.active = true
      AND ar.revoked_at IS NULL
      AND ar.role::text IN ('super_admin', 'finance_admin')
  ) THEN
    RAISE EXCEPTION 'finance_authorization_required';
  END IF;

  v_limit := greatest(1, least(coalesce(p_limit, 50), 100));

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.to_jsonb(x)
      ORDER BY x.updated_at ASC, x.withdrawal_id ASC
    ),
    '[]'::jsonb
  )
  INTO v_rows
  FROM (
    SELECT
      wr.id AS withdrawal_id,
      wr.project_code,
      wr.withdrawal_type,
      wr.network,
      wr.status AS withdrawal_status,
      wr.requested_amount,
      wr.fee_amount,
      wr.net_amount,
      wr.wallet_address,
      wr.txid AS withdrawal_txid,
      wr.updated_at,
      a.id AS attempt_id,
      a.status AS attempt_status,
      a.attempt_count,
      a.lease_until,
      a.payment_id,
      a.txid AS attempt_txid,
      a.payment_creation_started_at,
      a.submission_started_at,
      pg_catalog.left(a.last_error, 1000) AS last_error,
      CASE
        WHEN wr.status = 'paid'
          AND (a.status IS DISTINCT FROM 'completed'
            OR a.txid IS DISTINCT FROM wr.txid
            OR wr.txid IS NULL)
          THEN 'paid_request_attempt_mismatch'
        WHEN a.status = 'completed' AND wr.status <> 'paid'
          THEN 'attempt_completed_request_not_paid'
        WHEN a.payment_id IS NOT NULL AND a.txid IS NULL
          THEN 'payment_id_without_txid'
        WHEN a.status = 'processing'
          THEN 'processing_attempt_requires_reconciliation'
        WHEN a.status = 'failed'
          THEN 'failed_attempt_requires_reconciliation'
        WHEN a.txid IS NOT NULL AND wr.status <> 'paid'
          THEN 'txid_present_request_not_paid'
        ELSE 'attempt_requires_review'
      END AS reconciliation_reason
    FROM public.withdrawal_requests wr
    JOIN public.withdrawal_payout_attempts a
      ON a.withdrawal_request_id = wr.id
     AND a.network = 'mainnet'
    WHERE wr.network = 'mainnet'
      AND (
        wr.status <> 'paid'
        OR a.status IS DISTINCT FROM 'completed'
        OR a.txid IS DISTINCT FROM wr.txid
        OR wr.txid IS NULL
      )
    ORDER BY wr.updated_at ASC, wr.id ASC
    LIMIT v_limit
  ) AS x;

  RETURN v_rows;
END;
$function$;

DO $postcheck$
DECLARE
  v_oid oid := pg_catalog.to_regprocedure(
    'albukhr_security.get_a2u_reconciliation_queue(integer)'
  );
  v_owner name;
  v_security_definer boolean;
  v_config text[];
BEGIN
  SELECT pg_catalog.pg_get_userbyid(p.proowner), p.prosecdef, p.proconfig
    INTO v_owner, v_security_definer, v_config
  FROM pg_catalog.pg_proc p
  WHERE p.oid = v_oid;

  IF v_owner <> 'postgres'
     OR v_security_definer IS NOT TRUE
     OR NOT (COALESCE(v_config, ARRAY[]::text[]) @> ARRAY['search_path=""']::text[])
     OR NOT pg_catalog.has_function_privilege('authenticated', v_oid, 'EXECUTE')
     OR pg_catalog.has_function_privilege('anon', v_oid, 'EXECUTE')
     OR pg_catalog.has_function_privilege('service_role', v_oid, 'EXECUTE')
     OR EXISTS (
       SELECT 1
       FROM pg_catalog.aclexplode(
         COALESCE(
           (SELECT p.proacl FROM pg_catalog.pg_proc p WHERE p.oid = v_oid),
           pg_catalog.acldefault('f', (SELECT p.proowner FROM pg_catalog.pg_proc p WHERE p.oid = v_oid))
         )
       ) AS acl
       WHERE acl.grantee = 0
         AND acl.privilege_type = 'EXECUTE'
     )
  THEN
    RAISE EXCEPTION 'Postcheck failed: RPC owner, security mode, fixed search_path or execute grants changed.';
  END IF;
END;
$postcheck$;
