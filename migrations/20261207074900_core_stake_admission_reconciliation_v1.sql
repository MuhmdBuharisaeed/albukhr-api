-- ALBUKHR Mainnet Core Stake Admission Reconciliation v1
-- Additive, read-only candidate discovery RPC.
-- No client table grants, no state mutation, no payment execution, no cron.

CREATE OR REPLACE FUNCTION albukhr_security.list_core_stake_admission_reconciliation_candidates_v1(
  p_limit integer DEFAULT 20
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_limit integer;
  v_candidates jsonb;
BEGIN
  IF coalesce(auth.jwt()->>'role','') <> 'service_role' THEN
    RAISE EXCEPTION 'Trusted service gateway required.' USING ERRCODE = '42501';
  END IF;

  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 25 THEN
    RAISE EXCEPTION 'Candidate batch size must be between 1 and 25.' USING ERRCODE = '22023';
  END IF;
  v_limit := p_limit;

  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'admission_id', c.id,
        'project_id', c.project_id,
        'project_code', c.project_code,
        'project_type', c.project_type,
        'payer_pi_uid', c.payer_pi_uid,
        'network', c.network,
        'asset_code', c.asset_code,
        'amount', c.amount::text,
        'duration_days', c.duration_days,
        'term_version_id', c.term_version_id,
        'acceptance_id', c.acceptance_id,
        'term_hash', c.term_hash,
        'policy_revision', c.policy_revision,
        'policy_hash', c.policy_hash,
        'session_fingerprint', c.session_fingerprint,
        'payment_id', c.payment_id,
        'state', c.state,
        'expires_at', c.expires_at,
        'payment_bound_at', c.payment_bound_at,
        'created_at', c.created_at,
        'updated_at', c.updated_at
      )
      ORDER BY c.updated_at ASC, c.created_at ASC, c.id ASC
    ),
    '[]'::jsonb
  )
  INTO v_candidates
  FROM (
    SELECT
      id, project_id, project_code, project_type, payer_pi_uid, network,
      asset_code, amount, duration_days, term_version_id, acceptance_id,
      term_hash, policy_revision, policy_hash, session_fingerprint,
      payment_id, state, expires_at, payment_bound_at, created_at, updated_at
    FROM albukhr_security.core_stake_admissions
    WHERE network = 'mainnet'
      AND asset_code = 'PI'
      AND project_type = 'core'
      AND payment_id IS NOT NULL
      AND state IN ('payment_bound', 'uncertain')
    ORDER BY updated_at ASC, created_at ASC, id ASC
    LIMIT v_limit
  ) AS c;

  RETURN jsonb_build_object(
    'success', true,
    'network', 'mainnet',
    'candidate_count', jsonb_array_length(v_candidates),
    'candidates', v_candidates
  );
END;
$function$;

ALTER FUNCTION albukhr_security.list_core_stake_admission_reconciliation_candidates_v1(integer)
  OWNER TO postgres;

REVOKE ALL ON FUNCTION albukhr_security.list_core_stake_admission_reconciliation_candidates_v1(integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION albukhr_security.list_core_stake_admission_reconciliation_candidates_v1(integer)
  TO service_role, postgres;
