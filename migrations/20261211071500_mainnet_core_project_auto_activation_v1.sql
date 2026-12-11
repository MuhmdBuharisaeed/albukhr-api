-- ALBUKHR Mainnet Core Project Auto Activation v1
-- Additive activation engine. Preserves existing manual activation roles:
-- super_admin, finance_admin, approval_admin.
-- Does not alter Core pre-liquidity snapshot state/constraints or settlement logic.
-- Pi approval is evidenced through the existing Global Receiving Wallet Registry:
-- one active, independently verified and activated Mainnet PI receiving wallet,
-- with verification reference + SHA-256 evidence, is required.
-- This migration does not create payments, liquidity, stakes, reserves or custody balances.

BEGIN;

DO $preflight$
BEGIN
  IF pg_catalog.to_regclass('public.projects') IS NULL
     OR pg_catalog.to_regclass('public.project_treasury') IS NULL
     OR pg_catalog.to_regclass('public.project_staking_term_versions') IS NULL
     OR pg_catalog.to_regclass('albukhr_security.core_project_readiness_snapshots') IS NULL
     OR pg_catalog.to_regclass('albukhr_security.global_receiving_wallet_registry') IS NULL
     OR pg_catalog.to_regclass('albukhr_security.admin_audit_log') IS NULL
  THEN
    RAISE EXCEPTION 'Core auto-activation preflight failed: required Mainnet Core tables are missing.';
  END IF;

  IF pg_catalog.to_regprocedure(
    'albukhr_security.assert_core_project_liquidity_readiness_snapshot_v1(uuid,uuid,text,timestamp with time zone,boolean)'
  ) IS NULL THEN
    RAISE EXCEPTION 'Core auto-activation preflight failed: authoritative pre-liquidity snapshot assertion is missing.';
  END IF;

  IF pg_catalog.to_regprocedure(
    'albukhr_security.assert_financial_control_super_admin()'
  ) IS NULL THEN
    RAISE EXCEPTION 'Core auto-activation preflight failed: Super Admin AAL2 assertion is missing.';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_extension WHERE extname='pg_cron')
     OR pg_catalog.to_regclass('cron.job') IS NULL
     OR pg_catalog.to_regprocedure('cron.schedule(text,text,text)') IS NULL
  THEN
    RAISE EXCEPTION 'Core auto-activation preflight failed: pg_cron is not ready.';
  END IF;

  IF pg_catalog.to_regclass('albukhr_security.core_project_activation_snapshots') IS NOT NULL
     OR pg_catalog.to_regclass('albukhr_security.core_project_activation_control_events') IS NOT NULL
  THEN
    RAISE EXCEPTION 'Core auto-activation objects already exist; inspect current deployment before applying this migration.';
  END IF;

  IF pg_catalog.to_regprocedure('albukhr_security.core_project_activation_reject_mutation_v1()') IS NOT NULL
     OR pg_catalog.to_regprocedure('albukhr_security.core_project_activation_validate_snapshot_hash_v1()') IS NOT NULL
     OR pg_catalog.to_regprocedure('albukhr_security.core_project_activation_readiness_details_v1(uuid)') IS NOT NULL
     OR pg_catalog.to_regprocedure('albukhr_security.core_project_activation_evaluate_snapshot_v1(uuid,uuid,text,uuid)') IS NOT NULL
     OR pg_catalog.to_regprocedure('albukhr_security.core_project_activation_finalize_v1(uuid,uuid,text,text,uuid,uuid,text)') IS NOT NULL
     OR pg_catalog.to_regprocedure('albukhr_security.run_core_project_auto_activation_cycle_v1()') IS NOT NULL
     OR pg_catalog.to_regprocedure('albukhr_security.get_core_project_activation_readiness_status_v1(uuid)') IS NOT NULL
     OR pg_catalog.to_regprocedure('albukhr_security.record_core_project_activation_hold_v1(uuid,boolean,text,uuid)') IS NOT NULL
  THEN
    RAISE EXCEPTION 'Core auto-activation helper or RPC already exists; manual review is required.';
  END IF;
END;
$preflight$;

CREATE TABLE albukhr_security.core_project_activation_snapshots (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  project_id uuid NOT NULL REFERENCES public.projects(id) ON DELETE RESTRICT,
  snapshot_no integer NOT NULL CHECK (snapshot_no > 0),
  evaluation_state text NOT NULL CHECK (evaluation_state IN ('blocked','ready_for_activation')),
  authorizes_activation boolean NOT NULL,
  snapshot_payload jsonb NOT NULL CHECK (jsonb_typeof(snapshot_payload)='object'),
  content_sha256 text NOT NULL CHECK (content_sha256 ~ '^[0-9a-f]{64}$'),
  pre_liquidity_snapshot_id uuid NULL
    REFERENCES albukhr_security.core_project_readiness_snapshots(id) ON DELETE RESTRICT,
  evaluated_by_admin_user_id uuid NULL
    REFERENCES albukhr_security.admin_users(user_id) ON DELETE RESTRICT,
  evaluator_mode text NOT NULL CHECK (evaluator_mode IN ('manual_admin','automatic_system')),
  request_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT core_project_activation_snapshot_state_ck CHECK (
    (evaluation_state='blocked' AND authorizes_activation=false)
    OR
    (evaluation_state='ready_for_activation' AND authorizes_activation=true)
  ),
  CONSTRAINT core_project_activation_snapshot_project_no_uq UNIQUE(project_id,snapshot_no),
  CONSTRAINT core_project_activation_snapshot_project_hash_uq UNIQUE(project_id,content_sha256),
  CONSTRAINT core_project_activation_snapshot_project_request_uq UNIQUE(project_id,request_id),
  CONSTRAINT core_project_activation_snapshot_id_project_uq UNIQUE(id,project_id)
);

CREATE INDEX core_project_activation_snapshots_latest_idx
  ON albukhr_security.core_project_activation_snapshots(project_id,snapshot_no DESC);

CREATE TABLE albukhr_security.core_project_activation_control_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  scope_code text NOT NULL CHECK (scope_code IN ('global','project')),
  project_id uuid NULL REFERENCES public.projects(id) ON DELETE RESTRICT,
  control_state text NOT NULL CHECK (control_state IN ('held','released')),
  reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 10 AND 2000),
  actor_admin_user_id uuid NOT NULL
    REFERENCES albukhr_security.admin_users(user_id) ON DELETE RESTRICT,
  request_id uuid NOT NULL UNIQUE,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT core_project_activation_control_scope_ck CHECK (
    (scope_code='global' AND project_id IS NULL)
    OR
    (scope_code='project' AND project_id IS NOT NULL)
  )
);

CREATE INDEX core_project_activation_control_global_latest_idx
  ON albukhr_security.core_project_activation_control_events(created_at DESC,id DESC)
  WHERE scope_code='global';

CREATE INDEX core_project_activation_control_project_latest_idx
  ON albukhr_security.core_project_activation_control_events(project_id,created_at DESC,id DESC)
  WHERE scope_code='project';

ALTER TABLE albukhr_security.core_project_activation_snapshots ENABLE ROW LEVEL SECURITY;
ALTER TABLE albukhr_security.core_project_activation_control_events ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE albukhr_security.core_project_activation_snapshots FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE albukhr_security.core_project_activation_control_events FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION albukhr_security.core_project_activation_reject_mutation_v1()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  RAISE EXCEPTION 'Core Project activation evidence is immutable.'
    USING ERRCODE='55000';
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.core_project_activation_validate_snapshot_hash_v1()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_hash text;
BEGIN
  v_hash := pg_catalog.encode(
    extensions.digest(
      pg_catalog.convert_to(NEW.snapshot_payload::text,'UTF8'),
      'sha256'
    ),
    'hex'
  );

  IF NEW.content_sha256 IS DISTINCT FROM v_hash THEN
    RAISE EXCEPTION 'Core Project activation snapshot hash does not match its canonical payload.'
      USING ERRCODE='23514';
  END IF;

  RETURN NEW;
END;
$function$;

CREATE TRIGGER core_project_activation_snapshot_hash_guard
BEFORE INSERT ON albukhr_security.core_project_activation_snapshots
FOR EACH ROW EXECUTE FUNCTION albukhr_security.core_project_activation_validate_snapshot_hash_v1();

CREATE TRIGGER core_project_activation_snapshots_immutable
BEFORE UPDATE OR DELETE ON albukhr_security.core_project_activation_snapshots
FOR EACH ROW EXECUTE FUNCTION albukhr_security.core_project_activation_reject_mutation_v1();

CREATE TRIGGER core_project_activation_controls_immutable
BEFORE UPDATE OR DELETE ON albukhr_security.core_project_activation_control_events
FOR EACH ROW EXECUTE FUNCTION albukhr_security.core_project_activation_reject_mutation_v1();

COMMENT ON TABLE albukhr_security.core_project_activation_snapshots IS
'Separate immutable final Core activation readiness snapshots. Does not reuse or alter the pre-liquidity snapshot state contract.';

COMMENT ON TABLE albukhr_security.core_project_activation_control_events IS
'Append-only Super Admin AAL2 activation holds. A global hold or project-specific hold blocks both automatic and manual Core activation.';

CREATE OR REPLACE FUNCTION albukhr_security.core_project_activation_readiness_details_v1(
  p_project_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_project public.projects%ROWTYPE;
  v_profile albukhr_security.core_project_preparation_profiles%ROWTYPE;
  v_readiness albukhr_security.core_project_readiness_snapshots%ROWTYPE;
  v_treasury public.project_treasury%ROWTYPE;
  v_wallet albukhr_security.global_receiving_wallet_registry%ROWTYPE;
  v_preflight jsonb := '{}'::jsonb;
  v_blockers jsonb := '[]'::jsonb;
  v_treasury_count integer := 0;
  v_wallet_count integer := 0;
  v_active_term_count integer := 0;
  v_invalid_term_count integer := 0;
  v_global_hold boolean := false;
  v_project_hold boolean := false;
  v_global_hold_event_id uuid;
  v_project_hold_event_id uuid;
  v_term_ids jsonb := '[]'::jsonb;
  v_payload jsonb;
  v_ready boolean := false;
BEGIN
  IF p_project_id IS NULL THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',true,'allowed',false,'network','mainnet',
      'blockers',pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code','PROJECT_ID_REQUIRED','message','A Mainnet Core Project ID is required.')
      )
    );
  END IF;

  SELECT p.* INTO v_project
  FROM public.projects p
  WHERE p.id=p_project_id
    AND pg_catalog.lower(pg_catalog.btrim(p.network))='mainnet'
    AND pg_catalog.lower(pg_catalog.btrim(p.project_type))='core'
    AND p.core_slot BETWEEN 1 AND 7;

  IF NOT FOUND THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',true,'allowed',false,'network','mainnet','project_id',p_project_id,
      'blockers',pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code','INVALID_MAINNET_CORE_PROJECT','message','Only one of the seven Mainnet Core Projects is eligible.')
      )
    );
  END IF;

  IF v_project.status <> 'approved' THEN
    v_blockers := v_blockers || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'code','CORE_PROJECT_NOT_APPROVED',
        'message','Automatic or manual first activation is only available while the Mainnet Core Project remains APPROVED.',
        'current_status',v_project.status
      )
    );
  END IF;

  IF (v_project.logo_url IS NULL AND v_project.logo_path IS NULL)
     OR coalesce(v_project.logo_width,0)<400
     OR coalesce(v_project.logo_height,0)<400
     OR lower(btrim(coalesce(v_project.logo_format,''))) NOT IN ('png','jpg','jpeg','image/png','image/jpeg')
     OR coalesce(v_project.logo_size_bytes,0)<=0
     OR v_project.logo_size_bytes>1048576
  THEN
    v_blockers := v_blockers || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'code','CORE_PROJECT_LOGO_NOT_VALID',
        'message','A Core Project logo of at least 400 x 400 px, PNG/JPG/JPEG and at most 1 MiB is required.'
      )
    );
  END IF;

  SELECT pr.* INTO v_profile
  FROM albukhr_security.core_project_preparation_profiles pr
  WHERE pr.project_id=v_project.id AND pr.network='mainnet';

  IF NOT FOUND THEN
    v_blockers := v_blockers || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('code','CORE_PREPARATION_PROFILE_MISSING','message','The Mainnet Core preparation profile is missing.')
    );
  END IF;

  SELECT s.* INTO v_readiness
  FROM albukhr_security.core_project_readiness_snapshots s
  WHERE s.project_id=v_project.id
  ORDER BY s.snapshot_no DESC
  LIMIT 1;

  IF FOUND THEN
    v_preflight := albukhr_security.assert_core_project_liquidity_readiness_snapshot_v1(
      v_project.id,
      v_readiness.id,
      v_readiness.content_sha256,
      pg_catalog.statement_timestamp(),
      true
    );
  ELSE
    v_preflight := albukhr_security.assert_core_project_liquidity_readiness_snapshot_v1(
      v_project.id,
      NULL,
      NULL,
      pg_catalog.statement_timestamp(),
      true
    );
  END IF;

  IF coalesce((v_preflight->>'allowed')::boolean,false) IS DISTINCT FROM true THEN
    IF pg_catalog.jsonb_typeof(v_preflight->'blockers')='array' THEN
      v_blockers := v_blockers || (v_preflight->'blockers');
    ELSE
      v_blockers := v_blockers || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code','PRE_LIQUIDITY_READINESS_NOT_AUTHORIZED','message','The current immutable pre-liquidity readiness snapshot is not authorized.')
      );
    END IF;
  END IF;

  SELECT count(*) INTO v_wallet_count
  FROM albukhr_security.global_receiving_wallet_registry w
  WHERE w.network='mainnet'
    AND w.asset_code='PI'
    AND w.purpose_code='pi_u2a_receiving'
    AND w.status='active';

  IF v_wallet_count <> 1 THEN
    v_blockers := v_blockers || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'code','PI_MULTISIG_RECEIVING_WALLET_NOT_ACTIVE',
        'message','Pi Multisig approval must be completed and exactly one verified, Governance-activated Mainnet PI receiving wallet must be active.',
        'active_wallet_count',v_wallet_count
      )
    );
  ELSE
    SELECT w.* INTO v_wallet
    FROM albukhr_security.global_receiving_wallet_registry w
    WHERE w.network='mainnet'
      AND w.asset_code='PI'
      AND w.purpose_code='pi_u2a_receiving'
      AND w.status='active'
    ORDER BY w.version_number DESC,w.activated_at DESC
    LIMIT 1;

    IF v_wallet.verified_by IS NULL
       OR v_wallet.verified_at IS NULL
       OR v_wallet.activated_by IS NULL
       OR v_wallet.activated_at IS NULL
       OR v_wallet.verified_by=v_wallet.activated_by
       OR v_wallet.submitted_by=v_wallet.verified_by
       OR v_wallet.submitted_by=v_wallet.activated_by
       OR nullif(pg_catalog.btrim(coalesce(v_wallet.evidence_reference,'')),'') IS NULL
       OR coalesce(v_wallet.evidence_sha256,'') !~ '^[0-9a-f]{64}$'
       OR nullif(pg_catalog.btrim(coalesce(v_wallet.verification_evidence_reference,'')),'') IS NULL
       OR pg_catalog.lower(coalesce(v_wallet.verification_evidence_reference,'')) LIKE '%pending%'
       OR pg_catalog.lower(coalesce(v_wallet.verification_evidence_reference,'')) LIKE '%awaiting%'
       OR pg_catalog.lower(coalesce(v_wallet.verification_evidence_reference,'')) LIKE '%under review%'
    THEN
      v_blockers := v_blockers || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'code','PI_MULTISIG_APPROVAL_EVIDENCE_INCOMPLETE',
          'message','The active Global Receiving Wallet must have independent submission, verification and activation records plus the official Pi Multisig approval evidence reference and SHA-256.'
        )
      );
    END IF;
  END IF;

  SELECT count(*) INTO v_treasury_count
  FROM public.project_treasury t
  WHERE t.project_id=v_project.id AND t.network='mainnet';

  IF v_treasury_count <> 1 THEN
    v_blockers := v_blockers || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'code','CORE_PROJECT_TREASURY_MISSING_OR_DUPLICATE',
        'message','Exactly one Mainnet Project Treasury record is required.',
        'observed_records',v_treasury_count
      )
    );
  ELSE
    SELECT t.* INTO v_treasury
    FROM public.project_treasury t
    WHERE t.project_id=v_project.id AND t.network='mainnet';

    IF v_treasury.status NOT IN ('active','locked')
       OR nullif(pg_catalog.btrim(v_treasury.treasury_wallet),'') IS NULL
       OR v_treasury.required_liquidity IS NULL
       OR v_treasury.required_liquidity<=0
    THEN
      v_blockers := v_blockers || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code','CORE_PROJECT_TREASURY_CONFIGURATION_INVALID','message','Core Treasury must be Mainnet, configured, active or locked, and have a positive PI liquidity target.')
      );
    END IF;

    IF v_treasury_count=1 AND coalesce(v_treasury.verified_liquidity,0) < coalesce(v_treasury.required_liquidity,0) THEN
      v_blockers := v_blockers || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'code','CORE_PROJECT_LIQUIDITY_NOT_FULLY_FUNDED',
          'message','Verified Mainnet Core Project liquidity must meet or exceed the approved Treasury target before ACTIVE status.',
          'verified_liquidity_pi',v_treasury.verified_liquidity,
          'required_liquidity_pi',v_treasury.required_liquidity
        )
      );
    END IF;

    IF v_wallet_count=1
       AND pg_catalog.btrim(v_treasury.treasury_wallet) IS DISTINCT FROM pg_catalog.btrim(v_wallet.wallet_address)
    THEN
      v_blockers := v_blockers || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code','CORE_TREASURY_RECEIVER_NOT_ALIGNED','message','The Core Treasury receiving wallet does not match the active Global Receiving Wallet.')
      );
    END IF;
  END IF;

  SELECT count(*) INTO v_active_term_count
  FROM public.project_staking_term_versions tv
  WHERE tv.project_id=v_project.id
    AND tv.project_code=v_project.project_code
    AND tv.network='mainnet'
    AND tv.term_status='published'
    AND tv.effective_from<=pg_catalog.statement_timestamp()
    AND (tv.effective_until IS NULL OR tv.effective_until>pg_catalog.statement_timestamp())
    AND tv.duration_days IN (30,90,180,365,730,1095);

  SELECT count(*) INTO v_invalid_term_count
  FROM public.project_staking_term_versions tv
  WHERE tv.project_id=v_project.id
    AND tv.project_code=v_project.project_code
    AND tv.network='mainnet'
    AND tv.term_status='published'
    AND tv.effective_from<=pg_catalog.statement_timestamp()
    AND (tv.effective_until IS NULL OR tv.effective_until>pg_catalog.statement_timestamp())
    AND (
      tv.duration_days NOT IN (30,90,180,365,730,1095)
      OR nullif(pg_catalog.btrim(coalesce(tv.disclosure_version,'')),'') IS NULL
      OR nullif(pg_catalog.btrim(coalesce(tv.consent_version,'')),'') IS NULL
    );

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'term_version_id',tv.id,
        'duration_days',tv.duration_days,
        'term_status',tv.term_status,
        'effective_from',tv.effective_from,
        'effective_until',tv.effective_until,
        'disclosure_version',tv.disclosure_version,
        'consent_version',tv.consent_version
      ) ORDER BY tv.duration_days,tv.version_number
    ),'[]'::jsonb
  ) INTO v_term_ids
  FROM public.project_staking_term_versions tv
  WHERE tv.project_id=v_project.id
    AND tv.project_code=v_project.project_code
    AND tv.network='mainnet'
    AND tv.term_status='published'
    AND tv.effective_from<=pg_catalog.statement_timestamp()
    AND (tv.effective_until IS NULL OR tv.effective_until>pg_catalog.statement_timestamp());

  IF v_active_term_count=0 THEN
    v_blockers := v_blockers || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('code','NO_EFFECTIVE_PUBLISHED_CORE_TERMS','message','At least one currently effective published V2 staking term using an approved duration is required.')
    );
  END IF;

  IF v_invalid_term_count>0 THEN
    v_blockers := v_blockers || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('code','INVALID_EFFECTIVE_PUBLISHED_CORE_TERMS','message','One or more effective published term versions use an unapproved duration or lack disclosure/consent linkage.','invalid_count',v_invalid_term_count)
    );
  END IF;

  -- Governance holds in this new activation engine are deliberately scoped
  -- to auto-managed Core Slots 1-6. HAUWAL Slot 7 retains its existing path.
  IF v_project.core_slot BETWEEN 1 AND 6 AND v_project.project_code <> 'HAUWAL-6552' THEN
    SELECT c.id INTO v_global_hold_event_id
    FROM albukhr_security.core_project_activation_control_events c
    WHERE c.scope_code='global'
    ORDER BY c.created_at DESC,c.id DESC
    LIMIT 1;

    IF v_global_hold_event_id IS NOT NULL THEN
      SELECT c.control_state='held' INTO v_global_hold
      FROM albukhr_security.core_project_activation_control_events c
      WHERE c.id=v_global_hold_event_id;
    END IF;

    SELECT c.id INTO v_project_hold_event_id
    FROM albukhr_security.core_project_activation_control_events c
    WHERE c.scope_code='project' AND c.project_id=v_project.id
    ORDER BY c.created_at DESC,c.id DESC
    LIMIT 1;

    IF v_project_hold_event_id IS NOT NULL THEN
      SELECT c.control_state='held' INTO v_project_hold
      FROM albukhr_security.core_project_activation_control_events c
      WHERE c.id=v_project_hold_event_id;
    END IF;

    IF coalesce(v_global_hold,false) THEN
      v_blockers := v_blockers || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code','GLOBAL_CORE_ACTIVATION_HOLD','message','A Super Admin global activation hold is active for the managed Core activation scope (Slots 1-6).')
      );
    END IF;

    IF coalesce(v_project_hold,false) THEN
      v_blockers := v_blockers || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code','PROJECT_CORE_ACTIVATION_HOLD','message','A Super Admin project-specific activation hold is active.')
      );
    END IF;
  END IF;

  v_ready := pg_catalog.jsonb_array_length(v_blockers)=0;

  v_payload := pg_catalog.jsonb_build_object(
    'evaluator','ALBUKHR_CORE_PROJECT_AUTO_ACTIVATION_V1',
    'network','mainnet',
    'project',pg_catalog.jsonb_build_object(
      'id',v_project.id,
      'project_code',v_project.project_code,
      'name',v_project.name,
      'project_type',v_project.project_type,
      'core_slot',v_project.core_slot,
      'status_at_evaluation',v_project.status,
      'logo_url_present',v_project.logo_url IS NOT NULL,
      'logo_path_present',v_project.logo_path IS NOT NULL,
      'logo_width',v_project.logo_width,
      'logo_height',v_project.logo_height,
      'logo_format',v_project.logo_format,
      'logo_size_bytes',v_project.logo_size_bytes
    ),
    'pre_liquidity_readiness',pg_catalog.jsonb_build_object(
      'allowed',coalesce((v_preflight->>'allowed')::boolean,false),
      'snapshot_id',v_preflight->>'snapshot_id',
      'snapshot_no',v_preflight->>'snapshot_no',
      'content_sha256',v_preflight->>'content_sha256',
      'blockers',coalesce(v_preflight->'blockers','[]'::jsonb)
    ),
    'global_receiving_wallet',pg_catalog.jsonb_build_object(
      'active_wallet_count',v_wallet_count,
      'registry_id',CASE WHEN v_wallet_count=1 THEN v_wallet.id ELSE NULL END,
      'version_number',CASE WHEN v_wallet_count=1 THEN v_wallet.version_number ELSE NULL END,
      'evidence_sha256',CASE WHEN v_wallet_count=1 THEN v_wallet.evidence_sha256 ELSE NULL END,
      'verification_evidence_reference_present',CASE WHEN v_wallet_count=1 THEN nullif(pg_catalog.btrim(coalesce(v_wallet.verification_evidence_reference,'')),'') IS NOT NULL ELSE false END
    ),
    'treasury',pg_catalog.jsonb_build_object(
      'record_count',v_treasury_count,
      'status',CASE WHEN v_treasury_count=1 THEN v_treasury.status ELSE NULL END,
      'verified_liquidity_pi',CASE WHEN v_treasury_count=1 THEN v_treasury.verified_liquidity ELSE NULL END,
      'required_liquidity_pi',CASE WHEN v_treasury_count=1 THEN v_treasury.required_liquidity ELSE NULL END
    ),
    'staking',pg_catalog.jsonb_build_object(
      'effective_published_term_count',v_active_term_count,
      'invalid_effective_term_count',v_invalid_term_count,
      'permitted_durations_days',pg_catalog.jsonb_build_array(30,90,180,365,730,1095),
      'effective_terms',v_term_ids
    ),
    'controls',pg_catalog.jsonb_build_object(
      'global_hold',coalesce(v_global_hold,false),
      'global_hold_event_id',v_global_hold_event_id,
      'project_hold',coalesce(v_project_hold,false),
      'project_hold_event_id',v_project_hold_event_id
    ),
    'blockers',v_blockers,
    'evaluation_state',CASE WHEN v_ready THEN 'ready_for_activation' ELSE 'blocked' END,
    'authorizes_activation',v_ready
  );

  RETURN pg_catalog.jsonb_build_object(
    'success',true,
    'allowed',v_ready,
    'network','mainnet',
    'project_id',v_project.id,
    'project_code',v_project.project_code,
    'pre_liquidity_snapshot_id',v_preflight->>'snapshot_id',
    'pre_liquidity_snapshot_sha256',v_preflight->>'content_sha256',
    'blocker_count',pg_catalog.jsonb_array_length(v_blockers),
    'blockers',v_blockers,
    'payload',v_payload
  );
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.core_project_activation_evaluate_snapshot_v1(
  p_project_id uuid,
  p_actor_user_id uuid,
  p_evaluator_mode text,
  p_request_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_project public.projects%ROWTYPE;
  v_details jsonb;
  v_payload jsonb;
  v_hash text;
  v_snapshot_id uuid;
  v_snapshot albukhr_security.core_project_activation_snapshots%ROWTYPE;
  v_snapshot_no integer;
  v_state text;
  v_allowed boolean;
BEGIN
  IF p_project_id IS NULL OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'Project ID and request ID are required.' USING ERRCODE='22023';
  END IF;

  IF p_evaluator_mode NOT IN ('manual_admin','automatic_system') THEN
    RAISE EXCEPTION 'Invalid Core activation evaluator mode.' USING ERRCODE='22023';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('albukhr:core-activation:'||p_project_id::text,0)
  );

  SELECT p.* INTO v_project
  FROM public.projects p
  WHERE p.id=p_project_id
    AND p.network='mainnet'
    AND p.project_type='core'
    AND p.core_slot BETWEEN 1 AND 7
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'A valid Mainnet Core Project is required.' USING ERRCODE='42501';
  END IF;

  IF v_project.core_slot=7 OR v_project.project_code='HAUWAL-6552' THEN
    RAISE EXCEPTION 'HAUWAL-6552 / Core Slot 7 is excluded from the new auto-activation snapshot engine and retains its existing manual lifecycle.' USING ERRCODE='42501';
  END IF;

  SELECT s.* INTO v_snapshot
  FROM albukhr_security.core_project_activation_snapshots s
  WHERE s.project_id=v_project.id AND s.request_id=p_request_id;

  IF FOUND THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',true,'replayed',true,
      'project_id',v_project.id,'project_code',v_project.project_code,
      'snapshot_id',v_snapshot.id,'snapshot_no',v_snapshot.snapshot_no,
      'evaluation_state',v_snapshot.evaluation_state,
      'authorizes_activation',v_snapshot.authorizes_activation,
      'content_sha256',v_snapshot.content_sha256,
      'blockers',coalesce(v_snapshot.snapshot_payload->'blockers','[]'::jsonb)
    );
  END IF;

  v_details := albukhr_security.core_project_activation_readiness_details_v1(v_project.id);
  v_payload := coalesce(v_details->'payload','{}'::jsonb);
  v_hash := pg_catalog.encode(
    extensions.digest(
      pg_catalog.convert_to(v_payload::text,'UTF8'),
      'sha256'
    ),
    'hex'
  );
  v_allowed := coalesce((v_details->>'allowed')::boolean,false);
  v_state := CASE WHEN v_allowed THEN 'ready_for_activation' ELSE 'blocked' END;

  SELECT s.* INTO v_snapshot
  FROM albukhr_security.core_project_activation_snapshots s
  WHERE s.project_id=v_project.id AND s.content_sha256=v_hash
  ORDER BY s.snapshot_no DESC
  LIMIT 1;

  IF FOUND THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',true,'replayed',true,'unchanged',true,
      'project_id',v_project.id,'project_code',v_project.project_code,
      'snapshot_id',v_snapshot.id,'snapshot_no',v_snapshot.snapshot_no,
      'evaluation_state',v_snapshot.evaluation_state,
      'authorizes_activation',v_snapshot.authorizes_activation,
      'content_sha256',v_snapshot.content_sha256,
      'blockers',coalesce(v_snapshot.snapshot_payload->'blockers','[]'::jsonb)
    );
  END IF;

  SELECT coalesce(max(s.snapshot_no),0)+1 INTO v_snapshot_no
  FROM albukhr_security.core_project_activation_snapshots s
  WHERE s.project_id=v_project.id;

  INSERT INTO albukhr_security.core_project_activation_snapshots(
    project_id,snapshot_no,evaluation_state,authorizes_activation,
    snapshot_payload,content_sha256,pre_liquidity_snapshot_id,
    evaluated_by_admin_user_id,evaluator_mode,request_id
  )
  VALUES(
    v_project.id,
    v_snapshot_no,
    v_state,
    v_allowed,
    v_payload,
    v_hash,
    nullif(v_details->>'pre_liquidity_snapshot_id','')::uuid,
    p_actor_user_id,
    p_evaluator_mode,
    p_request_id
  )
  RETURNING id INTO v_snapshot_id;

  INSERT INTO albukhr_security.admin_audit_log(
    actor_user_id,action,target_table,target_id,request_id,success,details
  )
  VALUES(
    p_actor_user_id,
    'core_project_activation_readiness_evaluated',
    'albukhr_security.core_project_activation_snapshots',
    v_snapshot_id::text,
    p_request_id,
    true,
    pg_catalog.jsonb_build_object(
      'project_id',v_project.id,
      'project_code',v_project.project_code,
      'network','mainnet',
      'core_slot',v_project.core_slot,
      'evaluator_mode',p_evaluator_mode,
      'evaluation_state',v_state,
      'authorizes_activation',v_allowed,
      'blocker_count',pg_catalog.jsonb_array_length(coalesce(v_payload->'blockers','[]'::jsonb)),
      'content_sha256',v_hash
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'success',true,
    'replayed',false,
    'project_id',v_project.id,
    'project_code',v_project.project_code,
    'snapshot_id',v_snapshot_id,
    'snapshot_no',v_snapshot_no,
    'evaluation_state',v_state,
    'authorizes_activation',v_allowed,
    'content_sha256',v_hash,
    'blockers',coalesce(v_payload->'blockers','[]'::jsonb)
  );
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.core_project_activation_finalize_v1(
  p_project_id uuid,
  p_snapshot_id uuid,
  p_snapshot_sha256 text,
  p_reason text,
  p_request_id uuid,
  p_actor_user_id uuid,
  p_actor_authority text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_project public.projects%ROWTYPE;
  v_snapshot albukhr_security.core_project_activation_snapshots%ROWTYPE;
  v_current jsonb;
  v_current_hash text;
  v_reason text := nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_reason,'')),1000),'');
BEGIN
  IF p_project_id IS NULL OR p_snapshot_id IS NULL OR coalesce(p_snapshot_sha256,'') !~ '^[0-9a-f]{64}$' OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'Activation project, snapshot, SHA-256 and request ID are required.' USING ERRCODE='22023';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('albukhr:core-activation:'||p_project_id::text,0)
  );

  SELECT p.* INTO v_project
  FROM public.projects p
  WHERE p.id=p_project_id
    AND p.network='mainnet'
    AND p.project_type='core'
    AND p.core_slot BETWEEN 1 AND 7
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'A valid Mainnet Core Project is required.' USING ERRCODE='42501';
  END IF;

  IF v_project.core_slot=7 OR v_project.project_code='HAUWAL-6552' THEN
    RAISE EXCEPTION 'HAUWAL-6552 / Core Slot 7 is excluded from the new auto-activation finalizer.' USING ERRCODE='42501';
  END IF;

  IF v_project.status='active' THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',true,'idempotent',true,'project_id',v_project.id,
      'project_code',v_project.project_code,'status','active'
    );
  END IF;

  IF v_project.status <> 'approved' THEN
    RAISE EXCEPTION 'Only APPROVED Mainnet Core Projects can be activated.' USING ERRCODE='55000';
  END IF;

  -- Short-lived SHARE locks prevent the authoritative sources from changing
  -- between the final readiness re-check and the approved -> active update.
  -- The scheduler finalizes at most one project per cycle so these locks are
  -- held only for one activation transaction.
  LOCK TABLE
    albukhr_security.admin_users,
    albukhr_security.admin_role_assignments,
    albukhr_security.core_project_activation_control_events,
    albukhr_security.core_project_disclosure_versions,
    albukhr_security.core_project_preparation_authority_change_events,
    albukhr_security.core_project_preparation_authority_events,
    albukhr_security.core_project_preparation_authority_grants,
    albukhr_security.core_project_preparation_evidence,
    albukhr_security.core_project_preparation_events,
    albukhr_security.core_project_preparation_profiles,
    albukhr_security.core_project_preparation_reviews,
    albukhr_security.core_project_preparation_section_versions,
    albukhr_security.core_project_preparation_sections,
    albukhr_security.core_project_readiness_snapshots,
    albukhr_security.financial_control_role_grants,
    albukhr_security.financial_control_role_revocations,
    albukhr_security.financial_custody_accounts,
    albukhr_security.financial_custody_balance_snapshots,
    albukhr_security.financial_custody_evidence,
    albukhr_security.financial_custody_review_events,
    albukhr_security.global_receiving_wallet_registry,
    albukhr_security.global_receiving_wallet_registry_events,
    albukhr_security.staking_policy_revisions,
    public.core_investment_payments,
    public.project_staking_term_versions,
    public.project_treasury,
    public.stakes,
    public.withdrawal_requests,
    storage.objects
  IN SHARE MODE;

  SELECT s.* INTO v_snapshot
  FROM albukhr_security.core_project_activation_snapshots s
  WHERE s.id=p_snapshot_id AND s.project_id=v_project.id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'The Core activation readiness snapshot was not found.' USING ERRCODE='P0002';
  END IF;

  IF v_snapshot.content_sha256 IS DISTINCT FROM p_snapshot_sha256
     OR v_snapshot.snapshot_payload IS NULL
     OR v_snapshot.content_sha256 IS DISTINCT FROM pg_catalog.encode(
       extensions.digest(pg_catalog.convert_to(v_snapshot.snapshot_payload::text,'UTF8'),'sha256'),'hex'
     )
  THEN
    RAISE EXCEPTION 'The Core activation readiness snapshot hash is invalid.' USING ERRCODE='23514';
  END IF;

  IF v_snapshot.evaluation_state <> 'ready_for_activation'
     OR v_snapshot.authorizes_activation IS DISTINCT FROM true
     OR pg_catalog.jsonb_array_length(coalesce(v_snapshot.snapshot_payload->'blockers','[]'::jsonb)) <> 0
  THEN
    RAISE EXCEPTION 'Core Project activation is blocked by one or more unresolved readiness requirements.' USING ERRCODE='55000';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM albukhr_security.core_project_activation_snapshots newer
    WHERE newer.project_id=v_project.id
      AND newer.snapshot_no>v_snapshot.snapshot_no
  ) THEN
    RAISE EXCEPTION 'A newer Core activation readiness snapshot exists. Re-evaluate before activation.' USING ERRCODE='55000';
  END IF;

  v_current := albukhr_security.core_project_activation_readiness_details_v1(v_project.id);
  v_current_hash := pg_catalog.encode(
    extensions.digest(pg_catalog.convert_to(coalesce(v_current->'payload','{}'::jsonb)::text,'UTF8'),'sha256'),
    'hex'
  );

  IF coalesce((v_current->>'allowed')::boolean,false) IS DISTINCT FROM true
     OR v_current_hash IS DISTINCT FROM v_snapshot.content_sha256
  THEN
    RAISE EXCEPTION 'Core activation readiness changed after evaluation. Re-evaluate; automatic activation remains blocked.' USING ERRCODE='40001';
  END IF;

  UPDATE public.projects
  SET status='active',updated_at=pg_catalog.statement_timestamp()
  WHERE id=v_project.id
    AND network='mainnet'
    AND project_type='core'
    AND core_slot BETWEEN 1 AND 7
    AND status='approved';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Core Project status changed during activation.' USING ERRCODE='40001';
  END IF;

  INSERT INTO albukhr_security.admin_audit_log(
    actor_user_id,action,target_table,target_id,request_id,success,details
  )
  VALUES(
    p_actor_user_id,
    CASE WHEN p_actor_authority='system' THEN 'auto_activate_core_project' ELSE 'activate_core_project' END,
    'public.projects',
    v_project.id::text,
    p_request_id,
    true,
    pg_catalog.jsonb_build_object(
      'project_id',v_project.id,
      'project_code',v_project.project_code,
      'core_slot',v_project.core_slot,
      'network','mainnet',
      'previous_status','approved',
      'new_status','active',
      'activation_snapshot_id',v_snapshot.id,
      'activation_snapshot_sha256',v_snapshot.content_sha256,
      'actor_authority',p_actor_authority,
      'reason',v_reason,
      'no_financial_side_effects',true
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'success',true,
    'idempotent',false,
    'project_id',v_project.id,
    'project_code',v_project.project_code,
    'previous_status','approved',
    'status','active',
    'activation_snapshot_id',v_snapshot.id,
    'activation_snapshot_sha256',v_snapshot.content_sha256,
    'actor_authority',p_actor_authority,
    'request_id',p_request_id
  );
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.get_core_project_activation_readiness_status_v1(
  p_project_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_details jsonb;
  v_latest albukhr_security.core_project_activation_snapshots%ROWTYPE;
  v_global_hold boolean := false;
  v_project_hold boolean := false;
BEGIN
  IF v_user_id IS NULL OR coalesce(auth.jwt()->>'aal','') <> 'aal2' THEN
    RAISE EXCEPTION 'Authenticated AAL2 Admin session required.' USING ERRCODE='42501';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM albukhr_security.admin_users au
    JOIN albukhr_security.admin_role_assignments ara ON ara.user_id=au.user_id
    WHERE au.user_id=v_user_id
      AND au.status='active'
      AND ara.active=true
      AND ara.role IN ('super_admin','finance_admin','approval_admin')
  ) THEN
    RAISE EXCEPTION 'Core activation readiness access denied.' USING ERRCODE='42501';
  END IF;

  v_details := albukhr_security.core_project_activation_readiness_details_v1(p_project_id);

  SELECT s.* INTO v_latest
  FROM albukhr_security.core_project_activation_snapshots s
  WHERE s.project_id=p_project_id
  ORDER BY s.snapshot_no DESC
  LIMIT 1;

  RETURN pg_catalog.jsonb_build_object(
    'success',true,
    'authorized',true,
    'network','mainnet',
    'project_id',p_project_id,
    'allowed',coalesce((v_details->>'allowed')::boolean,false),
    'blockers',coalesce(v_details->'blockers','[]'::jsonb),
    'latest_snapshot',CASE WHEN v_latest.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
      'id',v_latest.id,
      'snapshot_no',v_latest.snapshot_no,
      'evaluation_state',v_latest.evaluation_state,
      'authorizes_activation',v_latest.authorizes_activation,
      'content_sha256',v_latest.content_sha256,
      'created_at',v_latest.created_at
    ) END,
    'pre_liquidity_snapshot_id',v_details->>'pre_liquidity_snapshot_id'
  );
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.record_core_project_activation_hold_v1(
  p_project_id uuid,
  p_hold boolean,
  p_reason text,
  p_request_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid;
  v_request_id uuid := coalesce(p_request_id,extensions.gen_random_uuid());
  v_project public.projects%ROWTYPE;
  v_scope text;
  v_state text;
BEGIN
  v_actor := albukhr_security.assert_financial_control_super_admin();

  IF p_hold IS NULL OR length(btrim(coalesce(p_reason,''))) < 10 OR length(btrim(p_reason)) > 2000 THEN
    RAISE EXCEPTION 'A hold/release decision and a reason between 10 and 2,000 characters are required.' USING ERRCODE='22023';
  END IF;

  IF p_project_id IS NULL THEN
    v_scope := 'global';
  ELSE
    SELECT p.* INTO v_project
    FROM public.projects p
    WHERE p.id=p_project_id
      AND p.network='mainnet'
      AND p.project_type='core'
      AND p.core_slot BETWEEN 1 AND 7
    FOR KEY SHARE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'A valid Mainnet Core Project is required for a project-specific hold.' USING ERRCODE='42501';
    END IF;
    IF v_project.core_slot=7 OR v_project.project_code='HAUWAL-6552' THEN
      RAISE EXCEPTION 'HAUWAL-6552 / Core Slot 7 remains outside the new activation-control scope.' USING ERRCODE='42501';
    END IF;
    v_scope := 'project';
  END IF;

  v_state := CASE WHEN p_hold THEN 'held' ELSE 'released' END;

  INSERT INTO albukhr_security.core_project_activation_control_events(
    scope_code,project_id,control_state,reason,actor_admin_user_id,request_id
  )
  VALUES(
    v_scope,p_project_id,v_state,btrim(p_reason),v_actor,v_request_id
  );

  INSERT INTO albukhr_security.admin_audit_log(
    actor_user_id,action,target_table,target_id,request_id,success,details
  )
  VALUES(
    v_actor,
    CASE WHEN p_hold THEN 'core_project_activation_hold_placed' ELSE 'core_project_activation_hold_released' END,
    'albukhr_security.core_project_activation_control_events',
    v_request_id::text,
    v_request_id,
    true,
    pg_catalog.jsonb_build_object(
      'scope_code',v_scope,
      'project_id',p_project_id,
      'control_state',v_state,
      'reason',btrim(p_reason)
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'success',true,'scope_code',v_scope,'project_id',p_project_id,
    'control_state',v_state,'request_id',v_request_id
  );
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.run_core_project_auto_activation_cycle_v1()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_project record;
  v_request_id uuid;
  v_details jsonb;
  v_evaluation jsonb;
  v_activation jsonb;
  v_scanned integer := 0;
  v_ready integer := 0;
  v_activated integer := 0;
  v_blocked integer := 0;
  v_failed integer := 0;
  v_results jsonb := '[]'::jsonb;
BEGIN
  IF session_user <> 'postgres' THEN
    RAISE EXCEPTION 'The Mainnet Core auto-activation scheduler must run as postgres.' USING ERRCODE='42501';
  END IF;

  -- No activation is attempted until the Pi Multisig wallet has completed
  -- the existing independent Global Receiving Wallet verification/activation flow.
  IF (
    SELECT count(*)
    FROM albukhr_security.global_receiving_wallet_registry w
    WHERE w.network='mainnet'
      AND w.asset_code='PI'
      AND w.purpose_code='pi_u2a_receiving'
      AND w.status='active'
      AND w.verified_by IS NOT NULL
      AND w.verified_at IS NOT NULL
      AND w.activated_by IS NOT NULL
      AND w.activated_at IS NOT NULL
      AND w.verified_by<>w.activated_by
      AND coalesce(w.evidence_sha256,'') ~ '^[0-9a-f]{64}$'
      AND nullif(pg_catalog.btrim(coalesce(w.evidence_reference,'')),'') IS NOT NULL
      AND nullif(pg_catalog.btrim(coalesce(w.verification_evidence_reference,'')),'') IS NOT NULL
      AND pg_catalog.lower(coalesce(w.verification_evidence_reference,'')) NOT LIKE '%pending%'
      AND pg_catalog.lower(coalesce(w.verification_evidence_reference,'')) NOT LIKE '%awaiting%'
      AND pg_catalog.lower(coalesce(w.verification_evidence_reference,'')) NOT LIKE '%under review%'
  ) <> 1 THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',true,'network','mainnet','scanned',0,'ready',0,'activated',0,'blocked',0,'failed',0,
      'cycle_state','waiting_for_pi_multisig_receiving_wallet_approval',
      'message','Automatic Core activation remains dormant until exactly one independently verified and activated Mainnet PI Global Receiving Wallet carries its approval evidence.'
    );
  END IF;

  FOR v_project IN
    SELECT p.id,p.project_code,p.name,p.core_slot
    FROM public.projects p
    WHERE p.network='mainnet'
      AND p.project_type='core'
      AND p.core_slot BETWEEN 1 AND 6
      AND p.project_code <> 'HAUWAL-6552'
      AND p.status='approved'
    ORDER BY p.core_slot
  LOOP
    v_scanned := v_scanned+1;
    v_request_id := extensions.gen_random_uuid();

    BEGIN
      -- Read-only first pass: blocked projects do not create a new snapshot
      -- or hold row locks during every scheduler cycle.
      v_details := albukhr_security.core_project_activation_readiness_details_v1(v_project.id);

      IF coalesce((v_details->>'allowed')::boolean,false) IS DISTINCT FROM true THEN
        v_blocked := v_blocked+1;
        v_results := v_results || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object(
            'project_code',v_project.project_code,
            'core_slot',v_project.core_slot,
            'status','blocked',
            'blockers',coalesce(v_details->'blockers','[]'::jsonb)
          )
        );
        CONTINUE;
      END IF;

      v_ready := v_ready+1;

      -- The evaluator takes the project lock and records a separate immutable
      -- activation snapshot. It does not reuse the pre-liquidity snapshot.
      v_evaluation := albukhr_security.core_project_activation_evaluate_snapshot_v1(
        v_project.id,
        NULL,
        'automatic_system',
        v_request_id
      );

      IF coalesce(v_evaluation->>'evaluation_state','')='ready_for_activation'
         AND coalesce((v_evaluation->>'authorizes_activation')::boolean,false) IS TRUE
      THEN
        v_activation := albukhr_security.core_project_activation_finalize_v1(
          v_project.id,
          (v_evaluation->>'snapshot_id')::uuid,
          v_evaluation->>'content_sha256',
          'Automatic Mainnet Core activation after all approved readiness requirements passed.',
          v_request_id,
          NULL,
          'system'
        );

        IF coalesce((v_activation->>'success')::boolean,false) THEN
          v_activated := v_activated+1;
        ELSE
          v_failed := v_failed+1;
        END IF;
        v_results := v_results || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object(
            'project_code',v_project.project_code,
            'core_slot',v_project.core_slot,
            'status',coalesce(v_activation->>'status','not_activated'),
            'snapshot_id',v_evaluation->>'snapshot_id'
          )
        );

        -- One activation per scheduler transaction keeps authoritative
        -- SHARE locks short. Other ready projects are handled next minute.
        IF v_activated > 0 THEN
          EXIT;
        END IF;
      ELSE
        v_blocked := v_blocked+1;
        v_results := v_results || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object(
            'project_code',v_project.project_code,
            'core_slot',v_project.core_slot,
            'status','blocked',
            'snapshot_id',v_evaluation->>'snapshot_id',
            'blockers',coalesce(v_evaluation->'blockers','[]'::jsonb)
          )
        );
      END IF;
    EXCEPTION WHEN OTHERS THEN
      v_failed := v_failed+1;
      v_results := v_results || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'project_code',v_project.project_code,
          'core_slot',v_project.core_slot,
          'status','error',
          'sqlstate',SQLSTATE,
          'message','Automatic Core activation evaluation failed closed.'
        )
      );
    END;
  END LOOP;

  RETURN pg_catalog.jsonb_build_object(
    'success',true,
    'network','mainnet',
    'scanned',v_scanned,
    'ready',v_ready,
    'activated',v_activated,
    'blocked',v_blocked,
    'failed',v_failed,
    'results',v_results
  );
END;
$function$;

-- Preserve the existing manual activation route and its exact role set:
-- active Super Admin, Finance Admin or Approval Admin with AAL2.
CREATE OR REPLACE FUNCTION albukhr_security.activate_core_project(
  p_project_id uuid,
  p_reason text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'albukhr_security','public','pg_catalog'
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_request_id uuid := gen_random_uuid();
  v_project public.projects%ROWTYPE;
  v_treasury public.project_treasury%ROWTYPE;
  v_term_count integer := 0;
  v_evaluation jsonb;
  v_reason text := nullif(left(trim(coalesce(p_reason,'')),1000),'');
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authenticated session required' USING ERRCODE='42501';
  END IF;

  IF coalesce(auth.jwt()->>'aal','') <> 'aal2' THEN
    RAISE EXCEPTION 'AAL2 verification required' USING ERRCODE='42501';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM albukhr_security.admin_users au
    JOIN albukhr_security.admin_role_assignments ara ON ara.user_id=au.user_id
    WHERE au.user_id=v_user_id
      AND au.status='active'
      AND ara.active=true
      AND ara.role IN ('super_admin','finance_admin','approval_admin')
  ) THEN
    RAISE EXCEPTION 'Core Project activation authorization denied' USING ERRCODE='42501';
  END IF;

  SELECT p.* INTO v_project
  FROM public.projects p
  WHERE p.id=p_project_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Core project not found';
  END IF;

  IF v_project.network <> 'mainnet'
     OR v_project.project_type <> 'core'
     OR v_project.core_slot NOT BETWEEN 1 AND 7
  THEN
    RAISE EXCEPTION 'Only a valid Mainnet Core Project may be activated';
  END IF;

  IF v_project.status <> 'approved' THEN
    RAISE EXCEPTION 'Only APPROVED Core Projects can be activated';
  END IF;

  -- HAUWAL is explicitly retained on its existing manual activation contract.
  -- It is not evaluated by the new readiness snapshot, hold or scheduler path.
  IF v_project.core_slot=7 OR v_project.project_code='HAUWAL-6552' THEN
    IF v_project.core_slot<>7 OR v_project.project_code<>'HAUWAL-6552' THEN
      RAISE EXCEPTION 'Protected Core Slot 7 registry identity mismatch.' USING ERRCODE='42501';
    END IF;

    SELECT * INTO v_treasury
    FROM public.project_treasury
    WHERE project_id=p_project_id
    FOR UPDATE;

    IF NOT FOUND
       OR v_treasury.network <> 'mainnet'
       OR v_treasury.status NOT IN ('active','locked')
    THEN
      RAISE EXCEPTION 'Project treasury is not configured and active';
    END IF;

    IF nullif(btrim(v_treasury.treasury_wallet),'') IS NULL
       OR v_treasury.required_liquidity IS NULL
    THEN
      RAISE EXCEPTION 'Treasury configuration is incomplete';
    END IF;

    IF coalesce(v_treasury.verified_liquidity,0) < v_treasury.required_liquidity THEN
      RAISE EXCEPTION 'Required liquidity has not been verified';
    END IF;

    SELECT count(*) INTO v_term_count
    FROM public.project_staking_term_versions tv
    WHERE tv.project_id=v_project.id
      AND tv.project_code=v_project.project_code
      AND tv.network='mainnet'
      AND tv.term_status='published'
      AND tv.effective_from<=now()
      AND (tv.effective_until IS NULL OR tv.effective_until>now());

    IF coalesce(v_term_count,0)=0 THEN
      RAISE EXCEPTION 'No published staking term exists for this exact Mainnet Core Project';
    END IF;

    UPDATE public.projects
    SET status='active',updated_at=now()
    WHERE id=v_project.id AND status='approved';

    INSERT INTO albukhr_security.admin_audit_log(
      actor_user_id,action,target_table,target_id,request_id,success,details
    )
    VALUES(
      v_user_id,'activate_core_project','public.projects',v_project.id::text,
      v_request_id,true,
      jsonb_build_object(
        'project_id',v_project.id,
        'project_code',v_project.project_code,
        'core_slot',v_project.core_slot,
        'network','mainnet',
        'previous_status','approved',
        'new_status','active',
        'verified_liquidity',v_treasury.verified_liquidity,
        'required_liquidity',v_treasury.required_liquidity,
        'staking_terms_ready',true,
        'staking_contract','v2',
        'published_term_count',v_term_count,
        'reason',v_reason,
        'activation_contract','legacy_hauwal_slot7_manual_v1'
      )
    );

    RETURN jsonb_build_object(
      'success',true,
      'project_id',v_project.id,
      'project_code',v_project.project_code,
      'previous_status','approved',
      'status','active',
      'verified_liquidity',v_treasury.verified_liquidity,
      'required_liquidity',v_treasury.required_liquidity,
      'published_term_count',v_term_count,
      'contract','legacy_hauwal_slot7_manual_v1',
      'request_id',v_request_id
    );
  END IF;

  -- Slots 1-6 retain the existing manual roles but now share the full
  -- auto-activation readiness snapshot and final transactional re-check.
  v_evaluation := albukhr_security.core_project_activation_evaluate_snapshot_v1(
    p_project_id,v_user_id,'manual_admin',v_request_id
  );

  IF coalesce(v_evaluation->>'evaluation_state','') <> 'ready_for_activation'
     OR coalesce((v_evaluation->>'authorizes_activation')::boolean,false) IS DISTINCT FROM true
  THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',false,
      'authorized',true,
      'network','mainnet',
      'project_id',p_project_id,
      'evaluation_state',v_evaluation->>'evaluation_state',
      'snapshot_id',v_evaluation->>'snapshot_id',
      'content_sha256',v_evaluation->>'content_sha256',
      'blockers',coalesce(v_evaluation->'blockers','[]'::jsonb),
      'message','Core Project activation remains blocked until every approved readiness requirement passes.'
    );
  END IF;

  RETURN albukhr_security.core_project_activation_finalize_v1(
    p_project_id,
    (v_evaluation->>'snapshot_id')::uuid,
    v_evaluation->>'content_sha256',
    v_reason,
    v_request_id,
    v_user_id,
    CASE
      WHEN EXISTS (
        SELECT 1 FROM albukhr_security.admin_role_assignments a
        WHERE a.user_id=v_user_id AND a.active=true AND a.role='super_admin'
      ) THEN 'super_admin'
      WHEN EXISTS (
        SELECT 1 FROM albukhr_security.admin_role_assignments a
        WHERE a.user_id=v_user_id AND a.active=true AND a.role='finance_admin'
      ) THEN 'finance_admin'
      ELSE 'approval_admin'
    END
  );
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.core_project_activation_reject_mutation_v1() FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION albukhr_security.core_project_activation_validate_snapshot_hash_v1() FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION albukhr_security.core_project_activation_readiness_details_v1(uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION albukhr_security.core_project_activation_evaluate_snapshot_v1(uuid,uuid,text,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION albukhr_security.core_project_activation_finalize_v1(uuid,uuid,text,text,uuid,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION albukhr_security.run_core_project_auto_activation_cycle_v1() FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION albukhr_security.get_core_project_activation_readiness_status_v1(uuid) FROM PUBLIC,anon,service_role;
REVOKE ALL ON FUNCTION albukhr_security.record_core_project_activation_hold_v1(uuid,boolean,text,uuid) FROM PUBLIC,anon,service_role;

GRANT EXECUTE ON FUNCTION albukhr_security.core_project_activation_readiness_details_v1(uuid) TO postgres;
GRANT EXECUTE ON FUNCTION albukhr_security.core_project_activation_evaluate_snapshot_v1(uuid,uuid,text,uuid) TO postgres;
GRANT EXECUTE ON FUNCTION albukhr_security.core_project_activation_finalize_v1(uuid,uuid,text,text,uuid,uuid,text) TO postgres;
GRANT EXECUTE ON FUNCTION albukhr_security.run_core_project_auto_activation_cycle_v1() TO postgres;

GRANT EXECUTE ON FUNCTION albukhr_security.get_core_project_activation_readiness_status_v1(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION albukhr_security.record_core_project_activation_hold_v1(uuid,boolean,text,uuid) TO authenticated;

-- CREATE OR REPLACE preserves the existing function owner and ACL. Confirm the
-- authenticated manual activation capability has not been removed.
DO $postcheck_roles$
BEGIN
  IF NOT pg_catalog.has_function_privilege(
    'authenticated',
    'albukhr_security.activate_core_project(uuid,text)',
    'EXECUTE'
  ) THEN
    RAISE EXCEPTION 'Postcheck failed: authenticated manual Core activation EXECUTE permission was lost.';
  END IF;

  IF pg_catalog.to_regprocedure('albukhr_security.get_core_project_activation_readiness_status_v1(uuid)') IS NULL
     OR pg_catalog.to_regprocedure('albukhr_security.record_core_project_activation_hold_v1(uuid,boolean,text,uuid)') IS NULL
  THEN
    RAISE EXCEPTION 'Postcheck failed: Core activation governance RPC is missing.';
  END IF;
END;
$postcheck_roles$;

DO $schedule$
DECLARE
  v_existing record;
BEGIN
  SELECT jobid,schedule,command,active,username
  INTO v_existing
  FROM cron.job
  WHERE jobname='albukhr-core-project-auto-activation-v1';

  IF FOUND THEN
    IF v_existing.schedule <> '* * * * *'
       OR pg_catalog.strpos(v_existing.command,'run_core_project_auto_activation_cycle_v1')=0
       OR v_existing.active IS DISTINCT FROM true
    THEN
      RAISE EXCEPTION 'An unexpected cron job already uses the ALBUKHR Core auto-activation job name.';
    END IF;
  ELSE
    PERFORM cron.schedule(
      'albukhr-core-project-auto-activation-v1',
      '* * * * *',
      'select albukhr_security.run_core_project_auto_activation_cycle_v1();'
    );
  END IF;

  SELECT jobid,schedule,command,active,username
  INTO v_existing
  FROM cron.job
  WHERE jobname='albukhr-core-project-auto-activation-v1';

  IF NOT FOUND
     OR v_existing.schedule <> '* * * * *'
     OR pg_catalog.strpos(v_existing.command,'run_core_project_auto_activation_cycle_v1')=0
     OR v_existing.active IS DISTINCT FROM true
     OR v_existing.username <> 'postgres'
  THEN
    RAISE EXCEPTION 'Postcheck failed: the Mainnet Core auto-activation cron job is not active under postgres.';
  END IF;
END;
$schedule$;

COMMIT;
