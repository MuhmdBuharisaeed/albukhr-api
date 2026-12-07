-- ALBUKHR Mainnet Core Stake Admission Orphan Review v1
-- Read-only discovery for uncertain admissions with no Pi payment ID.
-- No admission/payment/stake state changes, no Pi API calls, no settlement, no auto-release.

CREATE INDEX IF NOT EXISTS core_stake_admissions_orphan_review_idx
  ON albukhr_security.core_stake_admissions (updated_at ASC, created_at ASC, id ASC)
  WHERE network = 'mainnet'
    AND asset_code = 'PI'
    AND project_type = 'core'
    AND state = 'uncertain'
    AND payment_id IS NULL;

CREATE OR REPLACE FUNCTION albukhr_security.list_core_stake_admission_orphan_review_candidates_v1(
  p_limit integer DEFAULT 20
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
    RAISE EXCEPTION 'Orphan review candidate limit must be between 1 and 25.'
      USING ERRCODE = '22023';
  END IF;

  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'admission_id', candidate.id,
        'project_id', candidate.project_id,
        'project_code', candidate.project_code,
        'payer_pi_uid', candidate.payer_pi_uid,
        'network', candidate.network,
        'asset_code', candidate.asset_code,
        'project_type', candidate.project_type,
        'amount', candidate.amount::text,
        'duration_days', candidate.duration_days,
        'term_version_id', candidate.term_version_id,
        'acceptance_id', candidate.acceptance_id,
        'state', candidate.state,
        'payment_id', candidate.payment_id,
        'expires_at', candidate.expires_at,
        'created_at', candidate.created_at,
        'updated_at', candidate.updated_at,
        'latest_event_type', candidate.latest_event_type,
        'latest_event_at', candidate.latest_event_at
      )
      ORDER BY candidate.updated_at ASC, candidate.created_at ASC, candidate.id ASC
    ),
    '[]'::jsonb
  )
  INTO v_candidates
  FROM (
    SELECT
      a.id,
      a.project_id,
      a.project_code,
      a.payer_pi_uid,
      a.network,
      a.asset_code,
      a.project_type,
      a.amount,
      a.duration_days,
      a.term_version_id,
      a.acceptance_id,
      a.state,
      a.payment_id,
      a.expires_at,
      a.created_at,
      a.updated_at,
      latest_event.event_type AS latest_event_type,
      latest_event.created_at AS latest_event_at
    FROM albukhr_security.core_stake_admissions AS a
    LEFT JOIN LATERAL (
      SELECT e.event_type, e.created_at
      FROM albukhr_security.core_stake_admission_events AS e
      WHERE e.admission_id = a.id
      ORDER BY e.created_at DESC, e.id DESC
      LIMIT 1
    ) AS latest_event ON true
    WHERE a.network = 'mainnet'
      AND a.asset_code = 'PI'
      AND a.project_type = 'core'
      AND a.state = 'uncertain'
      AND a.payment_id IS NULL
    ORDER BY a.updated_at ASC, a.created_at ASC, a.id ASC
    LIMIT p_limit
  ) AS candidate;

  RETURN jsonb_build_object(
    'success', true,
    'network', 'mainnet',
    'candidate_count', jsonb_array_length(v_candidates),
    'candidates', v_candidates
  );
END;
$function$;

ALTER FUNCTION albukhr_security.list_core_stake_admission_orphan_review_candidates_v1(integer)
  OWNER TO postgres;

REVOKE ALL ON FUNCTION albukhr_security.list_core_stake_admission_orphan_review_candidates_v1(integer)
  FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION albukhr_security.list_core_stake_admission_orphan_review_candidates_v1(integer)
  TO service_role, postgres;
