-- ALBUKHR Mainnet: enforce withdrawal payout-attempt safety in the review RPC.
-- Scope: one SECURITY DEFINER review RPC only. No table/data/payment changes.
-- The request row lock serializes this review decision with both the current
-- and legacy A2U claim RPCs, which lock the same withdrawal_requests row
-- before inserting/reclaiming a payout attempt.

DO $preflight$
DECLARE
  v_review_oid oid := pg_catalog.to_regprocedure(
    'albukhr_security.review_withdrawal_request(uuid,text,text)'
  );
  v_review_def text;
  v_owner name;
  v_security_definer boolean;
  v_claim_oid oid;
  v_claim_def text;
  v_claim_name text;
BEGIN
  IF v_review_oid IS NULL THEN
    RAISE EXCEPTION 'Preflight failed: review_withdrawal_request(uuid,text,text) is missing.';
  END IF;

  SELECT pg_catalog.pg_get_userbyid(p.proowner),
         p.prosecdef,
         pg_catalog.pg_get_functiondef(p.oid)
    INTO v_owner, v_security_definer, v_review_def
  FROM pg_catalog.pg_proc p
  WHERE p.oid = v_review_oid;

  IF v_owner <> 'postgres' OR v_security_definer IS NOT TRUE THEN
    RAISE EXCEPTION 'Preflight failed: review RPC owner or SECURITY DEFINER mode differs from the reviewed baseline.';
  END IF;

  IF pg_catalog.strpos(pg_catalog.lower(v_review_def), 'for update') = 0
     OR pg_catalog.strpos(pg_catalog.lower(v_review_def), 'withdrawal_not_pending') = 0
     OR pg_catalog.strpos(pg_catalog.lower(v_review_def), 'withdrawal_approved') = 0
     OR pg_catalog.strpos(pg_catalog.lower(v_review_def), 'withdrawal_rejected') = 0
     OR pg_catalog.strpos(pg_catalog.lower(v_review_def), 'aal2_required') = 0
  THEN
    RAISE EXCEPTION 'Preflight failed: review RPC body differs from the inspected baseline.';
  END IF;

  IF NOT pg_catalog.has_schema_privilege('authenticated', 'albukhr_security', 'USAGE')
     OR NOT pg_catalog.has_function_privilege('authenticated', v_review_oid, 'EXECUTE')
     OR pg_catalog.has_function_privilege('anon', v_review_oid, 'EXECUTE')
     OR pg_catalog.has_function_privilege('service_role', v_review_oid, 'EXECUTE')
     OR EXISTS (
       SELECT 1
       FROM pg_catalog.aclexplode(
         COALESCE(
           (SELECT p.proacl FROM pg_catalog.pg_proc p WHERE p.oid = v_review_oid),
           pg_catalog.acldefault('f', (SELECT p.proowner FROM pg_catalog.pg_proc p WHERE p.oid = v_review_oid))
         )
       ) AS acl
       WHERE acl.grantee = 0
         AND acl.privilege_type = 'EXECUTE'
     )
  THEN
    RAISE EXCEPTION 'Preflight failed: review RPC execute grants differ from the reviewed baseline.';
  END IF;

  IF pg_catalog.to_regclass('public.withdrawal_requests') IS NULL
     OR pg_catalog.to_regclass('public.withdrawal_payout_attempts') IS NULL
  THEN
    RAISE EXCEPTION 'Preflight failed: required Mainnet withdrawal tables are missing.';
  END IF;

  -- Both known claim paths must lock the parent withdrawal row before an
  -- attempt insert. If either path has drifted, stop instead of assuming
  -- the row-lock serialization remains valid.
  FOREACH v_claim_name IN ARRAY ARRAY[
    'public.claim_a2u_withdrawal_payout_v2(uuid)',
    'public.claim_a2u_withdrawal_payout(uuid)'
  ]
  LOOP
    v_claim_oid := pg_catalog.to_regprocedure(v_claim_name);
    IF v_claim_oid IS NULL THEN
      RAISE EXCEPTION 'Preflight failed: expected A2U claim RPC % is missing.', v_claim_name;
    END IF;

    SELECT pg_catalog.pg_get_functiondef(v_claim_oid)
      INTO v_claim_def;

    IF pg_catalog.strpos(pg_catalog.lower(v_claim_def), 'for update') = 0
       OR pg_catalog.strpos(pg_catalog.lower(v_claim_def), 'insert into public.withdrawal_payout_attempts') = 0
       OR pg_catalog.strpos(pg_catalog.lower(v_claim_def), 'for update')
          > pg_catalog.strpos(pg_catalog.lower(v_claim_def), 'insert into public.withdrawal_payout_attempts')
    THEN
      RAISE EXCEPTION 'Preflight failed: A2U claim RPC % no longer locks the withdrawal row before attempt insertion.', v_claim_name;
    END IF;
  END LOOP;
END;
$preflight$;

CREATE OR REPLACE FUNCTION albukhr_security.review_withdrawal_request(
  p_withdrawal_id uuid,
  p_decision text,
  p_reason text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_wr public.withdrawal_requests%ROWTYPE;
  v_status text;
  v_reason text;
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
      AND ar.role::text IN ('super_admin', 'finance_admin', 'approval_admin')
  ) THEN
    RAISE EXCEPTION 'finance_authorization_required';
  END IF;

  IF p_decision NOT IN ('approve', 'reject') THEN
    RAISE EXCEPTION 'invalid_decision';
  END IF;

  -- Serialize review with A2U claim/reclaim. The A2U claim RPCs lock this
  -- same parent row before creating or reclaiming an attempt.
  SELECT *
  INTO v_wr
  FROM public.withdrawal_requests
  WHERE id = p_withdrawal_id
    AND network = 'mainnet'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'withdrawal_not_found';
  END IF;

  IF v_wr.status <> 'pending' THEN
    RAISE EXCEPTION 'withdrawal_not_pending';
  END IF;

  -- Match the UI fail-closed rule: any payout attempt blocks review until
  -- an evidence-based reconciliation path has resolved the request.
  IF EXISTS (
    SELECT 1
    FROM public.withdrawal_payout_attempts wpa
    WHERE wpa.withdrawal_request_id = v_wr.id
  ) THEN
    RAISE EXCEPTION 'automated_payout_requires_reconciliation';
  END IF;

  v_status := CASE
    WHEN p_decision = 'approve' THEN 'approved'
    ELSE 'rejected'
  END;

  v_reason := NULLIF(pg_catalog.btrim(COALESCE(p_reason, '')), '');

  IF p_decision = 'reject' AND v_reason IS NULL THEN
    RAISE EXCEPTION 'rejection_reason_required';
  END IF;

  UPDATE public.withdrawal_requests
  SET status = v_status,
      reviewed_by = v_uid,
      reviewed_at = pg_catalog.now(),
      rejection_reason = CASE WHEN p_decision = 'reject' THEN v_reason ELSE NULL END,
      updated_at = pg_catalog.now()
  WHERE id = v_wr.id;

  INSERT INTO albukhr_security.admin_audit_log (
    actor_user_id,
    action,
    target_user_id,
    target_table,
    target_id,
    success,
    details
  )
  VALUES (
    v_uid,
    CASE WHEN p_decision = 'approve' THEN 'withdrawal_approved' ELSE 'withdrawal_rejected' END,
    v_wr.user_id,
    'public.withdrawal_requests',
    v_wr.id::text,
    true,
    pg_catalog.jsonb_build_object(
      'project_code', v_wr.project_code,
      'withdrawal_type', v_wr.withdrawal_type,
      'requested_amount', v_wr.requested_amount,
      'fee_amount', v_wr.fee_amount,
      'net_amount', v_wr.net_amount,
      'reason', v_reason
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'success', true,
    'withdrawal_id', v_wr.id,
    'status', v_status,
    'reviewed_by', v_uid,
    'reviewed_at', pg_catalog.now(),
    'reason', v_reason
  );
END;
$function$;

DO $postcheck$
DECLARE
  v_oid oid := pg_catalog.to_regprocedure(
    'albukhr_security.review_withdrawal_request(uuid,text,text)'
  );
  v_owner name;
  v_security_definer boolean;
  v_config text[];
  v_definition text;
BEGIN
  SELECT pg_catalog.pg_get_userbyid(p.proowner),
         p.prosecdef,
         p.proconfig,
         pg_catalog.pg_get_functiondef(p.oid)
    INTO v_owner, v_security_definer, v_config, v_definition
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
    RAISE EXCEPTION 'Postcheck failed: review RPC owner, security mode, fixed search_path or execute grants changed.';
  END IF;

  IF pg_catalog.strpos(pg_catalog.lower(v_definition), 'automated_payout_requires_reconciliation') = 0
     OR pg_catalog.strpos(pg_catalog.lower(v_definition), 'withdrawal_payout_attempts') = 0
     OR pg_catalog.strpos(pg_catalog.lower(v_definition), 'for update') = 0
     OR pg_catalog.strpos(pg_catalog.lower(v_definition), 'aal2_required') = 0
     OR pg_catalog.strpos(pg_catalog.lower(v_definition), 'network = ''mainnet''') = 0
  THEN
    RAISE EXCEPTION 'Postcheck failed: review RPC safety guard or existing security checks are missing.';
  END IF;
END;
$postcheck$;
