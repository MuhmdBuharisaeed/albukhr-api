-- ALBUKHR Mainnet Core Stake Admission — Admin Payment Reference Verification v1
-- Additive, read-only support for Super Admin review of orphan admissions.
-- No admission/payment/stake writes; no Pi approve/complete/cancel; no release/settlement.

CREATE OR REPLACE FUNCTION albukhr_security.is_core_stake_admission_orphan_review_super_admin_v1(
  p_admin_user_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  IF coalesce(auth.jwt()->>'role', '') IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Trusted service gateway required.'
      USING ERRCODE = '42501';
  END IF;

  IF p_admin_user_id IS NULL THEN
    RETURN false;
  END IF;

  RETURN EXISTS (
    SELECT 1
    FROM albukhr_security.admin_users AS au
    JOIN albukhr_security.admin_role_assignments AS ara
      ON ara.user_id = au.user_id
    WHERE au.user_id = p_admin_user_id
      AND au.status::text = 'active'
      AND ara.role::text = 'super_admin'
      AND ara.active = true
      AND ara.revoked_at IS NULL
  );
END;
$function$;

ALTER FUNCTION albukhr_security.is_core_stake_admission_orphan_review_super_admin_v1(uuid)
  OWNER TO postgres;

REVOKE ALL ON FUNCTION albukhr_security.is_core_stake_admission_orphan_review_super_admin_v1(uuid)
  FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION albukhr_security.is_core_stake_admission_orphan_review_super_admin_v1(uuid)
  TO service_role, postgres;

CREATE OR REPLACE FUNCTION albukhr_security.get_core_stake_admission_orphan_review_candidate_v1(
  p_admission_id uuid,
  p_payment_id text
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_candidate jsonb;
  v_payment_id text := nullif(btrim(coalesce(p_payment_id, '')), '');
BEGIN
  IF coalesce(auth.jwt()->>'role', '') IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Trusted service gateway required.'
      USING ERRCODE = '42501';
  END IF;

  IF p_admission_id IS NULL OR v_payment_id IS NULL OR length(v_payment_id) > 200 THEN
    RAISE EXCEPTION 'Invalid orphan admission/payment reference lookup.'
      USING ERRCODE = '22023';
  END IF;

  SELECT jsonb_build_object(
    'admission_id', a.id,
    'project_id', a.project_id,
    'project_code', a.project_code,
    'payer_pi_uid', a.payer_pi_uid,
    'network', a.network,
    'asset_code', a.asset_code,
    'project_type', a.project_type,
    'amount', a.amount::text,
    'duration_days', a.duration_days,
    'term_version_id', a.term_version_id,
    'acceptance_id', a.acceptance_id,
    'term_hash', a.term_hash,
    'policy_revision', a.policy_revision,
    'policy_hash', a.policy_hash,
    'state', a.state,
    'payment_id', a.payment_id,
    'expires_at', a.expires_at,
    'created_at', a.created_at,
    'updated_at', a.updated_at,
    'latest_event_type', latest_event.event_type,
    'latest_event_at', latest_event.created_at
  )
  INTO v_candidate
  FROM albukhr_security.core_stake_admissions AS a
  LEFT JOIN LATERAL (
    SELECT e.event_type, e.created_at
    FROM albukhr_security.core_stake_admission_events AS e
    WHERE e.admission_id = a.id
    ORDER BY e.created_at DESC, e.id DESC
    LIMIT 1
  ) AS latest_event ON true
  WHERE a.id = p_admission_id
    AND a.network = 'mainnet'
    AND a.asset_code = 'PI'
    AND a.project_type = 'core'
    AND a.state = 'uncertain'
    AND a.payment_id IS NULL;

  RETURN jsonb_build_object(
    'success', true,
    'network', 'mainnet',
    'candidate', v_candidate,
    'payment_id_already_bound', EXISTS (
      SELECT 1
      FROM albukhr_security.core_stake_admissions AS other_admission
      WHERE other_admission.network = 'mainnet'
        AND other_admission.payment_id = v_payment_id
        AND other_admission.id <> p_admission_id
    ),
    'core_payment_record_exists', EXISTS (
      SELECT 1
      FROM public.core_investment_payments AS cp
      WHERE cp.network = 'mainnet'
        AND cp.payment_id = v_payment_id
    )
  );
END;
$function$;

ALTER FUNCTION albukhr_security.get_core_stake_admission_orphan_review_candidate_v1(uuid, text)
  OWNER TO postgres;

REVOKE ALL ON FUNCTION albukhr_security.get_core_stake_admission_orphan_review_candidate_v1(uuid, text)
  FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION albukhr_security.get_core_stake_admission_orphan_review_candidate_v1(uuid, text)
  TO service_role, postgres;
