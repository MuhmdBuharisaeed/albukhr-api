/*
  ALBUKHR Mainnet — Core Stake Admission Reconciliation Candidate Lookup v1
  Applied to App Albukhr Mainnet Supabase project.
  Supabase migration version: 20261207084142

  Additive only:
  - Adds one bounded, read-only SECURITY DEFINER RPC for the trusted API.
  - Adds one partial index to support oldest-first reconciliation scans.
  - Does not update admission/payment/stake rows or modify existing writers.
  - No Testnet scope and no execution/settlement gate changes.
*/

CREATE INDEX IF NOT EXISTS core_stake_admissions_reconciliation_candidates_idx
  ON albukhr_security.core_stake_admissions (created_at ASC, id ASC)
  WHERE network = 'mainnet'
    AND asset_code = 'PI'
    AND project_type = 'core'
    AND state IN ('payment_bound', 'uncertain')
    AND payment_id IS NOT NULL;

CREATE OR REPLACE FUNCTION albukhr_security.list_core_stake_admission_reconciliation_candidates_v1(
  p_limit integer
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_candidates jsonb;
BEGIN
  IF coalesce(auth.jwt()->>'role', '') IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Trusted service gateway required.'
      USING ERRCODE = '42501';
  END IF;

  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 25 THEN
    RAISE EXCEPTION 'Reconciliation candidate limit must be between 1 and 25.'
      USING ERRCODE = '22023';
  END IF;

  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'admission_id', candidate.id,
        'project_id', candidate.project_id,
        'project_code', candidate.project_code,
        'project_type', candidate.project_type,
        'payer_pi_uid', candidate.payer_pi_uid,
        'network', candidate.network,
        'asset_code', candidate.asset_code,
        'amount', candidate.amount::text,
        'duration_days', candidate.duration_days,
        'term_version_id', candidate.term_version_id,
        'acceptance_id', candidate.acceptance_id,
        'term_hash', candidate.term_hash,
        'policy_revision', candidate.policy_revision,
        'policy_hash', candidate.policy_hash,
        'session_fingerprint', candidate.session_fingerprint,
        'payment_id', candidate.payment_id,
        'state', candidate.state
      )
      ORDER BY candidate.created_at ASC, candidate.id ASC
    ),
    '[]'::jsonb
  )
  INTO v_candidates
  FROM (
    SELECT
      a.id,
      a.project_id,
      a.project_code,
      a.project_type,
      a.payer_pi_uid,
      a.network,
      a.asset_code,
      a.amount,
      a.duration_days,
      a.term_version_id,
      a.acceptance_id,
      a.term_hash,
      a.policy_revision,
      a.policy_hash,
      a.session_fingerprint,
      a.payment_id,
      a.state,
      a.created_at
    FROM albukhr_security.core_stake_admissions AS a
    WHERE a.network = 'mainnet'
      AND a.asset_code = 'PI'
      AND a.project_type = 'core'
      AND a.state IN ('payment_bound', 'uncertain')
      AND a.payment_id IS NOT NULL
    ORDER BY a.created_at ASC, a.id ASC
    LIMIT p_limit
  ) AS candidate;

  RETURN jsonb_build_object(
    'success', true,
    'network', 'mainnet',
    'candidates', v_candidates
  );
END;
$function$;

ALTER FUNCTION albukhr_security.list_core_stake_admission_reconciliation_candidates_v1(integer)
  OWNER TO postgres;

REVOKE ALL ON FUNCTION albukhr_security.list_core_stake_admission_reconciliation_candidates_v1(integer)
  FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION albukhr_security.list_core_stake_admission_reconciliation_candidates_v1(integer)
  TO service_role, postgres;
