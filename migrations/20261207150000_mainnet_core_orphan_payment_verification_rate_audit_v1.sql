-- ALBUKHR Mainnet Core Orphan Payment Verification — Rate Limit + Audit v1
-- Additive private RPCs only. Reuses the existing admin_audit_log.
-- No Core admission, payment, stake, treasury, liquidity or ledger mutations.
-- Five authenticated Super Admin verification attempts per rolling 15 minutes.

CREATE OR REPLACE FUNCTION albukhr_security.begin_core_stake_admission_orphan_payment_verification_v1(
  p_admin_user_id uuid,
  p_admission_id uuid,
  p_payment_id_sha256 text,
  p_request_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_recent_count integer := 0;
  v_oldest_attempt timestamptz;
  v_retry_after integer := 900;
BEGIN
  IF coalesce(auth.jwt()->>'role', '') IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Trusted service gateway required.'
      USING ERRCODE = '42501';
  END IF;

  IF p_admin_user_id IS NULL OR p_request_id IS NULL OR
     (p_payment_id_sha256 IS NOT NULL AND p_payment_id_sha256 !~ '^[0-9a-f]{64}$') THEN
    RAISE EXCEPTION 'Invalid Mainnet orphan verification attempt context.'
      USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM albukhr_security.admin_users AS au
    JOIN albukhr_security.admin_role_assignments AS ara
      ON ara.user_id = au.user_id
    WHERE au.user_id = p_admin_user_id
      AND au.status::text = 'active'
      AND ara.role::text = 'super_admin'
      AND ara.active = true
      AND ara.revoked_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Active Mainnet Super Admin required.'
      USING ERRCODE = '42501';
  END IF;

  -- Serialize starts for this admin so concurrent API instances cannot
  -- exceed the per-admin limit within the same rolling time window.
  PERFORM pg_advisory_xact_lock(
    hashtextextended('core-orphan-payment-verification:' || p_admin_user_id::text, 0)
  );

  SELECT count(*)::integer, min(al.created_at)
    INTO v_recent_count, v_oldest_attempt
  FROM albukhr_security.admin_audit_log AS al
  WHERE al.actor_user_id = p_admin_user_id
    AND al.action = 'core_orphan_payment_verification_v1'
    AND al.details->>'network' = 'mainnet'
    AND al.details->>'phase' = 'started'
    AND al.created_at >= clock_timestamp() - interval '15 minutes';

  IF v_recent_count >= 5 THEN
    v_retry_after := GREATEST(
      1,
      LEAST(
        900,
        ceil(extract(epoch FROM (v_oldest_attempt + interval '15 minutes' - clock_timestamp()))::numeric)::integer
      )
    );

    RETURN jsonb_build_object(
      'success', true,
      'network', 'mainnet',
      'allowed', false,
      'attempt_limit', 5,
      'window_seconds', 900,
      'retry_after_seconds', v_retry_after
    );
  END IF;

  INSERT INTO albukhr_security.admin_audit_log (
    actor_user_id,
    action,
    target_table,
    target_id,
    role,
    request_id,
    success,
    details,
    created_at
  ) VALUES (
    p_admin_user_id,
    'core_orphan_payment_verification_v1',
    'albukhr_security.core_stake_admissions',
    p_admission_id::text,
    'super_admin',
    p_request_id,
    false,
    jsonb_build_object(
      'network', 'mainnet',
      'operation', 'read_only_payment_verification',
      'phase', 'started',
      'payment_id_sha256', p_payment_id_sha256,
      'reference_attached', false
    ),
    clock_timestamp()
  );

  RETURN jsonb_build_object(
    'success', true,
    'network', 'mainnet',
    'allowed', true,
    'attempt_limit', 5,
    'window_seconds', 900,
    'retry_after_seconds', 0
  );
END;
$function$;

ALTER FUNCTION albukhr_security.begin_core_stake_admission_orphan_payment_verification_v1(uuid, uuid, text, uuid)
  OWNER TO postgres;

REVOKE ALL ON FUNCTION albukhr_security.begin_core_stake_admission_orphan_payment_verification_v1(uuid, uuid, text, uuid)
  FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION albukhr_security.begin_core_stake_admission_orphan_payment_verification_v1(uuid, uuid, text, uuid)
  TO service_role, postgres;


CREATE OR REPLACE FUNCTION albukhr_security.record_core_stake_admission_orphan_payment_result_v1(
  p_admin_user_id uuid,
  p_admission_id uuid,
  p_payment_id_sha256 text,
  p_request_id uuid,
  p_outcome_code text,
  p_success boolean
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  IF coalesce(auth.jwt()->>'role', '') IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Trusted service gateway required.'
      USING ERRCODE = '42501';
  END IF;

  IF p_admin_user_id IS NULL OR p_request_id IS NULL OR
     p_success IS NULL OR
     coalesce(p_outcome_code, '') !~ '^[A-Z0-9_]{2,64}$' OR
     (p_payment_id_sha256 IS NOT NULL AND p_payment_id_sha256 !~ '^[0-9a-f]{64}$') THEN
    RAISE EXCEPTION 'Invalid Mainnet orphan verification audit result.'
      USING ERRCODE = '22023';
  END IF;

  IF p_success IS TRUE AND p_outcome_code IS DISTINCT FROM 'PAYMENT_VERIFIED_READ_ONLY' THEN
    RAISE EXCEPTION 'Successful verification audit outcome is invalid.'
      USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM albukhr_security.admin_users AS au
    JOIN albukhr_security.admin_role_assignments AS ara
      ON ara.user_id = au.user_id
    WHERE au.user_id = p_admin_user_id
      AND au.status::text = 'active'
      AND ara.role::text = 'super_admin'
      AND ara.active = true
      AND ara.revoked_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Active Mainnet Super Admin required.'
      USING ERRCODE = '42501';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM albukhr_security.admin_audit_log AS al
    WHERE al.actor_user_id = p_admin_user_id
      AND al.action = 'core_orphan_payment_verification_v1'
      AND al.request_id = p_request_id
      AND al.target_id IS NOT DISTINCT FROM p_admission_id::text
      AND al.details->>'phase' = 'started'
      AND al.details->>'payment_id_sha256' IS NOT DISTINCT FROM p_payment_id_sha256
  ) THEN
    RAISE EXCEPTION 'Matching verification start audit event was not found.'
      USING ERRCODE = '42501';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM albukhr_security.admin_audit_log AS al
    WHERE al.actor_user_id = p_admin_user_id
      AND al.action = 'core_orphan_payment_verification_v1'
      AND al.request_id = p_request_id
      AND al.details->>'phase' = 'result'
  ) THEN
    RAISE EXCEPTION 'Verification result audit event already exists.'
      USING ERRCODE = '23505';
  END IF;

  INSERT INTO albukhr_security.admin_audit_log (
    actor_user_id,
    action,
    target_table,
    target_id,
    role,
    request_id,
    success,
    details,
    created_at
  ) VALUES (
    p_admin_user_id,
    'core_orphan_payment_verification_v1',
    'albukhr_security.core_stake_admissions',
    p_admission_id::text,
    'super_admin',
    p_request_id,
    p_success,
    jsonb_build_object(
      'network', 'mainnet',
      'operation', 'read_only_payment_verification',
      'phase', 'result',
      'outcome_code', p_outcome_code,
      'payment_id_sha256', p_payment_id_sha256,
      'reference_attached', false
    ),
    clock_timestamp()
  );

  RETURN jsonb_build_object(
    'success', true,
    'network', 'mainnet',
    'recorded', true,
    'request_id', p_request_id
  );
END;
$function$;

ALTER FUNCTION albukhr_security.record_core_stake_admission_orphan_payment_result_v1(uuid, uuid, text, uuid, text, boolean)
  OWNER TO postgres;

REVOKE ALL ON FUNCTION albukhr_security.record_core_stake_admission_orphan_payment_result_v1(uuid, uuid, text, uuid, text, boolean)
  FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION albukhr_security.record_core_stake_admission_orphan_payment_result_v1(uuid, uuid, text, uuid, text, boolean)
  TO service_role, postgres;

-- Verification: these RPCs accept service_role only. They append audit rows;
-- they do not modify Core admission, payment, stake, treasury or ledger tables.
