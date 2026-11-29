
BEGIN;

ALTER TABLE albukhr_security.external_project_custody_profiles
  ADD COLUMN source_funding_plan_id uuid,
  ADD COLUMN source_due_diligence_case_id uuid,
  ADD COLUMN source_risk_profile_id uuid,
  ADD CONSTRAINT external_custody_profiles_source_funding_fk
    FOREIGN KEY (source_funding_plan_id)
    REFERENCES public.external_project_funding_plans(id) ON DELETE RESTRICT,
  ADD CONSTRAINT external_custody_profiles_source_dd_fk
    FOREIGN KEY (source_due_diligence_case_id)
    REFERENCES albukhr_security.external_project_due_diligence_cases(id) ON DELETE RESTRICT,
  ADD CONSTRAINT external_custody_profiles_source_risk_fk
    FOREIGN KEY (source_risk_profile_id)
    REFERENCES albukhr_security.external_project_risk_profiles(id) ON DELETE RESTRICT,
  ADD CONSTRAINT external_custody_profiles_source_versions_ck
    CHECK (
      (source_funding_plan_id IS NULL AND source_due_diligence_case_id IS NULL AND source_risk_profile_id IS NULL)
      OR
      (source_funding_plan_id IS NOT NULL AND source_due_diligence_case_id IS NOT NULL AND source_risk_profile_id IS NOT NULL)
    );

CREATE INDEX IF NOT EXISTS external_custody_profiles_source_funding_fk_idx
  ON albukhr_security.external_project_custody_profiles(source_funding_plan_id);
CREATE INDEX IF NOT EXISTS external_custody_profiles_source_dd_fk_idx
  ON albukhr_security.external_project_custody_profiles(source_due_diligence_case_id);
CREATE INDEX IF NOT EXISTS external_custody_profiles_source_risk_fk_idx
  ON albukhr_security.external_project_custody_profiles(source_risk_profile_id);

CREATE OR REPLACE FUNCTION albukhr_security.external_project_custody_sources_current(p_profile_id uuid)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile albukhr_security.external_project_custody_profiles%rowtype;
  v_funding_id uuid;
  v_dd_id uuid;
  v_dd_status text;
  v_dd_state text;
  v_risk_id uuid;
  v_risk_status text;
  v_risk_state text;
BEGIN
  SELECT p.* INTO v_profile
  FROM albukhr_security.external_project_custody_profiles p
  WHERE p.id = p_profile_id
    AND p.network = 'mainnet';

  IF NOT FOUND
     OR NOT albukhr_security.external_project_custody_profile_project_binding(v_profile.id)
  THEN
    RETURN false;
  END IF;

  SELECT f.id INTO v_funding_id
  FROM public.external_project_funding_plans f
  WHERE f.application_id = v_profile.application_id
    AND f.network = 'mainnet'
    AND f.status = 'approved'
    AND coalesce(f.approved_capital_requirement,0) > 0
  ORDER BY f.version_number DESC
  LIMIT 1;

  SELECT d.id,d.status,d.overall_state
    INTO v_dd_id,v_dd_status,v_dd_state
  FROM albukhr_security.external_project_due_diligence_cases d
  WHERE d.application_id = v_profile.application_id
    AND d.network = 'mainnet'
  ORDER BY d.version_number DESC
  LIMIT 1;

  SELECT r.id,r.status,r.assessment_state
    INTO v_risk_id,v_risk_status,v_risk_state
  FROM albukhr_security.external_project_risk_profiles r
  WHERE r.application_id = v_profile.application_id
    AND r.network = 'mainnet'
  ORDER BY r.version_number DESC
  LIMIT 1;

  RETURN
    v_funding_id IS NOT NULL
    AND v_dd_id IS NOT NULL
    AND v_dd_status = 'ready'
    AND v_dd_state = 'verified'
    AND v_risk_id IS NOT NULL
    AND v_risk_status = 'ready'
    AND v_risk_state = 'verified'
    AND v_profile.source_funding_plan_id IS NOT DISTINCT FROM v_funding_id
    AND v_profile.source_due_diligence_case_id IS NOT DISTINCT FROM v_dd_id
    AND v_profile.source_risk_profile_id IS NOT DISTINCT FROM v_risk_id;
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.external_project_custody_sources_current(uuid)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION albukhr_security.get_external_project_custody_profile_directory()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_row record;
  v_items jsonb := '[]'::jsonb;
  v_blockers jsonb;
  v_prerequisites_ready boolean;
  v_sources_current boolean;
  v_can_start boolean;
  v_control_count integer;
BEGIN
  IF v_actor IS NULL
     OR coalesce(auth.jwt()->>'aal','') <> 'aal2'
     OR NOT EXISTS (
       SELECT 1
       FROM albukhr_security.admin_users au
       WHERE au.user_id = v_actor
         AND au.status::text = 'active'
         AND au.mfa_required = true
     )
     OR NOT albukhr_security.can_review_external_applications(v_actor)
  THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',false,'authorized',false,'network','mainnet',
      'message','Active AAL2 Mainnet global External reviewer authority is required.'
    );
  END IF;

  SELECT count(*) INTO v_control_count
  FROM albukhr_security.external_custody_control_catalog c
  WHERE c.status = 'active'
    AND c.methodology_code = 'EXTERNAL_CUSTODY_V1'
    AND c.methodology_version = '1.0';

  FOR v_row IN
    SELECT
      a.id AS application_id,
      a.application_code,
      a.status AS application_status,
      a.converted_project_id AS project_id,
      p.name AS project_name,
      p.project_code,
      p.status AS project_status,
      f.id AS funding_plan_id,
      f.version_number AS funding_plan_version,
      f.status AS funding_status,
      f.approved_capital_requirement,
      d.id AS due_diligence_id,
      d.version_number AS due_diligence_version,
      d.status AS due_diligence_status,
      d.overall_state AS due_diligence_state,
      r.id AS risk_profile_id,
      r.version_number AS risk_profile_version,
      r.status AS risk_status,
      r.assessment_state AS risk_state,
      cp.id AS custody_profile_id,
      cp.version_number AS custody_profile_version,
      cp.status AS custody_profile_status,
      cp.readiness_status AS custody_readiness_status,
      cp.custody_requirement,
      cp.custody_model,
      cp.source_funding_plan_id,
      cp.source_due_diligence_case_id,
      cp.source_risk_profile_id
    FROM public.external_project_applications a
    JOIN public.projects p
      ON p.id = a.converted_project_id
     AND p.project_type = 'external'
     AND lower(pg_catalog.btrim(p.network)) = 'mainnet'
     AND lower(pg_catalog.btrim(p.status)) IN ('approved','active')
    LEFT JOIN LATERAL (
      SELECT x.*
      FROM public.external_project_funding_plans x
      WHERE x.application_id = a.id
        AND x.network = 'mainnet'
        AND x.status = 'approved'
      ORDER BY x.version_number DESC
      LIMIT 1
    ) f ON true
    LEFT JOIN LATERAL (
      SELECT x.*
      FROM albukhr_security.external_project_due_diligence_cases x
      WHERE x.application_id = a.id
        AND x.network = 'mainnet'
      ORDER BY x.version_number DESC
      LIMIT 1
    ) d ON true
    LEFT JOIN LATERAL (
      SELECT x.*
      FROM albukhr_security.external_project_risk_profiles x
      WHERE x.application_id = a.id
        AND x.network = 'mainnet'
      ORDER BY x.version_number DESC
      LIMIT 1
    ) r ON true
    LEFT JOIN LATERAL (
      SELECT x.*
      FROM albukhr_security.external_project_custody_profiles x
      WHERE x.application_id = a.id
        AND x.network = 'mainnet'
      ORDER BY x.version_number DESC
      LIMIT 1
    ) cp ON true
    WHERE a.network = 'mainnet'
      AND a.status = 'converted'
      AND a.converted_project_id IS NOT NULL
    ORDER BY p.name,a.application_code
  LOOP
    v_blockers := '[]'::jsonb;

    IF v_row.funding_plan_id IS NULL
       OR coalesce(v_row.approved_capital_requirement,0) <= 0
    THEN
      v_blockers := v_blockers || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'code','approved_funding_plan_required',
          'message','The latest approved External funding plan with a positive approved capital requirement is required.'
        )
      );
    END IF;

    IF v_row.due_diligence_id IS NULL
       OR v_row.due_diligence_status <> 'ready'
       OR v_row.due_diligence_state <> 'verified'
    THEN
      v_blockers := v_blockers || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'code','due_diligence_not_ready',
          'message','The latest External due-diligence case must be READY and verified.'
        )
      );
    END IF;

    IF v_row.risk_profile_id IS NULL
       OR v_row.risk_status <> 'ready'
       OR v_row.risk_state <> 'verified'
    THEN
      v_blockers := v_blockers || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'code','risk_assessment_not_ready',
          'message','The latest External risk assessment must be READY and verified.'
        )
      );
    END IF;

    IF v_control_count = 0 THEN
      v_blockers := v_blockers || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'code','custody_control_catalogue_empty',
          'message','The active EXTERNAL_CUSTODY_V1 control catalogue is unavailable.'
        )
      );
    END IF;

    v_prerequisites_ready := pg_catalog.jsonb_array_length(v_blockers) = 0;

    v_sources_current := false;
    IF v_row.custody_profile_id IS NOT NULL THEN
      v_sources_current := albukhr_security.external_project_custody_sources_current(v_row.custody_profile_id);
    END IF;

    v_can_start := v_prerequisites_ready
      AND (
        v_row.custody_profile_id IS NULL
        OR v_row.custody_profile_status = 'superseded'
        OR NOT v_sources_current
      );

    IF v_prerequisites_ready
       AND v_row.custody_profile_id IS NOT NULL
       AND v_sources_current
       AND v_row.custody_profile_status IN ('ready','rejected')
    THEN
      v_blockers := v_blockers || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'code','custody_profile_terminal_for_current_sources',
          'message','A READY or rejected custody profile already exists for these source versions. A new custody version can start only after funding, due diligence or risk receives a new approved/verified version.'
        )
      );
    END IF;

    v_items := v_items || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'application_id',v_row.application_id,
        'application_code',v_row.application_code,
        'application_status',v_row.application_status,
        'project_id',v_row.project_id,
        'project_name',v_row.project_name,
        'project_code',v_row.project_code,
        'project_status',v_row.project_status,
        'funding',pg_catalog.jsonb_build_object(
          'plan_id',v_row.funding_plan_id,
          'version_number',v_row.funding_plan_version,
          'status',v_row.funding_status,
          'approved_capital_requirement',v_row.approved_capital_requirement,
          'ready',(v_row.funding_plan_id IS NOT NULL AND coalesce(v_row.approved_capital_requirement,0) > 0)
        ),
        'due_diligence',pg_catalog.jsonb_build_object(
          'case_id',v_row.due_diligence_id,
          'version_number',v_row.due_diligence_version,
          'status',v_row.due_diligence_status,
          'overall_state',v_row.due_diligence_state,
          'ready',(v_row.due_diligence_id IS NOT NULL AND v_row.due_diligence_status='ready' AND v_row.due_diligence_state='verified')
        ),
        'risk',pg_catalog.jsonb_build_object(
          'profile_id',v_row.risk_profile_id,
          'version_number',v_row.risk_profile_version,
          'status',v_row.risk_status,
          'assessment_state',v_row.risk_state,
          'ready',(v_row.risk_profile_id IS NOT NULL AND v_row.risk_status='ready' AND v_row.risk_state='verified')
        ),
        'custody',CASE WHEN v_row.custody_profile_id IS NULL THEN NULL ELSE
          pg_catalog.jsonb_build_object(
            'profile_id',v_row.custody_profile_id,
            'version_number',v_row.custody_profile_version,
            'status',v_row.custody_profile_status,
            'readiness_status',v_row.custody_readiness_status,
            'custody_requirement',v_row.custody_requirement,
            'custody_model',v_row.custody_model,
            'source_versions_current',v_sources_current
          )
        END,
        'active_control_count',v_control_count,
        'prerequisites_ready',v_prerequisites_ready,
        'can_start_profile',v_can_start,
        'start_blockers',v_blockers
      )
    );
  END LOOP;

  RETURN pg_catalog.jsonb_build_object(
    'success',true,
    'authorized',true,
    'network','mainnet',
    'viewer_user_id',v_actor,
    'methodology_code','EXTERNAL_CUSTODY_V1',
    'methodology_version','1.0',
    'projects',v_items
  );
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.start_external_project_custody_review(p_application_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_app public.external_project_applications%rowtype;
  v_project public.projects%rowtype;
  v_funding public.external_project_funding_plans%rowtype;
  v_dd albukhr_security.external_project_due_diligence_cases%rowtype;
  v_risk albukhr_security.external_project_risk_profiles%rowtype;
  v_existing albukhr_security.external_project_custody_profiles%rowtype;
  v_version integer;
  v_profile_id uuid;
  v_control_count integer := 0;
BEGIN
  IF v_user_id IS NULL
     OR coalesce(auth.jwt()->>'aal','') <> 'aal2'
     OR NOT EXISTS (
       SELECT 1
       FROM albukhr_security.admin_users au
       WHERE au.user_id = v_user_id
         AND au.status::text = 'active'
         AND au.mfa_required = true
     )
     OR NOT albukhr_security.can_review_external_applications(v_user_id)
  THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',false,'authorized',false,
      'message','Authorized active AAL2 Mainnet External reviewer required.'
    );
  END IF;

  SELECT * INTO v_app
  FROM public.external_project_applications a
  WHERE a.id = p_application_id
    AND a.network = 'mainnet'
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','Mainnet External application not found.');
  END IF;

  IF v_app.status <> 'converted' OR v_app.converted_project_id IS NULL THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',false,
      'message','The External application must be converted to its official project registry record before custody review.'
    );
  END IF;

  SELECT * INTO v_project
  FROM public.projects p
  WHERE p.id = v_app.converted_project_id
    AND p.project_type = 'external'
    AND lower(pg_catalog.btrim(p.network)) = 'mainnet'
    AND lower(pg_catalog.btrim(p.status)) IN ('approved','active')
  FOR SHARE;

  IF NOT FOUND THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',false,
      'message','The exact converted project must be an approved or active External Mainnet project.'
    );
  END IF;

  SELECT * INTO v_funding
  FROM public.external_project_funding_plans f
  WHERE f.application_id = p_application_id
    AND f.network = 'mainnet'
    AND f.status = 'approved'
  ORDER BY f.version_number DESC
  LIMIT 1;

  IF NOT FOUND OR coalesce(v_funding.approved_capital_requirement,0) <= 0 THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',false,
      'message','A latest approved External funding plan with a positive approved capital requirement is required before custody review.'
    );
  END IF;

  SELECT * INTO v_dd
  FROM albukhr_security.external_project_due_diligence_cases d
  WHERE d.application_id = p_application_id
    AND d.network = 'mainnet'
  ORDER BY d.version_number DESC
  LIMIT 1;

  IF NOT FOUND OR v_dd.status <> 'ready' OR v_dd.overall_state <> 'verified' THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',false,
      'message','The latest External due-diligence case must be READY and verified before custody review.'
    );
  END IF;

  SELECT * INTO v_risk
  FROM albukhr_security.external_project_risk_profiles r
  WHERE r.application_id = p_application_id
    AND r.network = 'mainnet'
  ORDER BY r.version_number DESC
  LIMIT 1;

  IF NOT FOUND OR v_risk.status <> 'ready' OR v_risk.assessment_state <> 'verified' THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',false,
      'message','The latest External risk assessment must be READY and verified before custody review.'
    );
  END IF;

  SELECT count(*) INTO v_control_count
  FROM albukhr_security.external_custody_control_catalog c
  WHERE c.status = 'active'
    AND c.methodology_code = 'EXTERNAL_CUSTODY_V1'
    AND c.methodology_version = '1.0';

  IF v_control_count = 0 THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',false,
      'message','The active EXTERNAL_CUSTODY_V1 control catalogue is unavailable.'
    );
  END IF;

  SELECT * INTO v_existing
  FROM albukhr_security.external_project_custody_profiles p
  WHERE p.application_id = p_application_id
    AND p.network = 'mainnet'
  ORDER BY p.version_number DESC
  LIMIT 1
  FOR UPDATE;

  IF FOUND
     AND v_existing.status <> 'superseded'
     AND v_existing.source_funding_plan_id IS NOT DISTINCT FROM v_funding.id
     AND v_existing.source_due_diligence_case_id IS NOT DISTINCT FROM v_dd.id
     AND v_existing.source_risk_profile_id IS NOT DISTINCT FROM v_risk.id
  THEN
    IF v_existing.status IN ('draft','in_progress','blocked') THEN
      RETURN pg_catalog.jsonb_build_object(
        'success',true,'created',false,
        'profile_id',v_existing.id,
        'application_id',v_existing.application_id,
        'project_id',v_existing.project_id,
        'network','mainnet',
        'version_number',v_existing.version_number,
        'status',v_existing.status,
        'custody_requirement',v_existing.custody_requirement,
        'custody_model',v_existing.custody_model,
        'readiness_status',v_existing.readiness_status,
        'source_versions_current',true
      );
    END IF;

    RETURN pg_catalog.jsonb_build_object(
      'success',false,'created',false,
      'message','A READY or rejected custody profile already exists for the current funding, due-diligence and risk versions. A new custody version requires a new approved or verified upstream version.',
      'profile_id',v_existing.id,
      'status',v_existing.status,
      'source_versions_current',true
    );
  END IF;

  SELECT coalesce(max(p.version_number),0) + 1
    INTO v_version
  FROM albukhr_security.external_project_custody_profiles p
  WHERE p.application_id = p_application_id
    AND p.network = 'mainnet';

  UPDATE albukhr_security.external_project_custody_profiles p
  SET status = 'superseded',
      updated_at = pg_catalog.now()
  WHERE p.application_id = p_application_id
    AND p.network = 'mainnet'
    AND p.status <> 'superseded';

  INSERT INTO albukhr_security.external_project_custody_profiles (
    application_id,project_id,network,version_number,
    methodology_code,methodology_version,status,
    custody_requirement,custody_model,asset_code,
    readiness_status,assigned_to,started_at,created_by,
    source_funding_plan_id,source_due_diligence_case_id,source_risk_profile_id
  ) VALUES (
    p_application_id,v_app.converted_project_id,'mainnet',v_version,
    'EXTERNAL_CUSTODY_V1','1.0','in_progress',
    'pending','pending','PI',
    'needs_review',v_user_id,pg_catalog.now(),v_user_id,
    v_funding.id,v_dd.id,v_risk.id
  )
  RETURNING id INTO v_profile_id;

  INSERT INTO albukhr_security.external_project_custody_controls (
    profile_id,application_id,project_id,network,
    control_code,title,description,required,state
  )
  SELECT
    v_profile_id,p_application_id,v_app.converted_project_id,'mainnet',
    c.control_code,c.title,c.description,c.default_required,'not_assessed'
  FROM albukhr_security.external_custody_control_catalog c
  WHERE c.status = 'active'
    AND c.methodology_code = 'EXTERNAL_CUSTODY_V1'
    AND c.methodology_version = '1.0';

  GET DIAGNOSTICS v_control_count = ROW_COUNT;

  IF v_control_count = 0 THEN
    RAISE EXCEPTION 'Custody review cannot start without active EXTERNAL_CUSTODY_V1 controls.'
      USING ERRCODE = '55000';
  END IF;

  PERFORM albukhr_security.external_application_log(
    p_application_id,v_user_id,'custody_review_started',
    v_app.status,v_app.status,
    pg_catalog.jsonb_build_object(
      'profile_id',v_profile_id,
      'version_number',v_version,
      'project_id',v_app.converted_project_id,
      'funding_plan_id',v_funding.id,
      'funding_plan_version',v_funding.version_number,
      'due_diligence_case_id',v_dd.id,
      'due_diligence_version',v_dd.version_number,
      'risk_profile_id',v_risk.id,
      'risk_profile_version',v_risk.version_number,
      'methodology_code','EXTERNAL_CUSTODY_V1',
      'methodology_version','1.0',
      'network','mainnet'
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'success',true,'created',true,
    'profile_id',v_profile_id,
    'application_id',p_application_id,
    'project_id',v_app.converted_project_id,
    'network','mainnet',
    'version_number',v_version,
    'status','in_progress',
    'custody_requirement','pending',
    'custody_model','pending',
    'asset_code','PI',
    'readiness_status','needs_review',
    'control_count',v_control_count,
    'source_versions_current',true
  );
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.configure_external_project_custody(
  p_profile_id uuid,
  p_custody_requirement text,
  p_custody_model text,
  p_asset_code text,
  p_custody_provider text,
  p_custody_reference text,
  p_custody_account_address text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_profile albukhr_security.external_project_custody_profiles%rowtype;
  v_latest_version integer;
BEGIN
  IF v_user_id IS NULL
     OR coalesce(auth.jwt()->>'aal','') <> 'aal2'
     OR NOT albukhr_security.can_review_external_applications(v_user_id)
  THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',false,'authorized',false,
      'message','Authorized AAL2 External reviewer required.'
    );
  END IF;

  IF p_custody_requirement NOT IN ('required','not_required') THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','Custody requirement must be required or not_required.');
  END IF;

  IF upper(pg_catalog.btrim(coalesce(p_asset_code,''))) <> 'PI' THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','ALBUKHR Mainnet External custody is PI-only. The custody asset code must be PI.');
  END IF;

  IF p_custody_requirement = 'not_required'
     AND coalesce(pg_catalog.btrim(p_custody_model),'') <> 'not_applicable'
  THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','Custody model must be not_applicable when custody is not required.');
  END IF;

  IF p_custody_requirement = 'required'
     AND p_custody_model NOT IN ('escrow','segregated_custody','controlled_release','third_party_custodian')
  THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','A valid External custody model is required.');
  END IF;

  IF coalesce(pg_catalog.length(pg_catalog.btrim(coalesce(p_custody_provider,''))),0) > 200
     OR coalesce(pg_catalog.length(pg_catalog.btrim(coalesce(p_custody_reference,''))),0) > 300
     OR coalesce(pg_catalog.length(pg_catalog.btrim(coalesce(p_custody_account_address,''))),0) > 300
  THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','Custody provider, reference or address exceeds the registered field limits.');
  END IF;

  SELECT * INTO v_profile
  FROM albukhr_security.external_project_custody_profiles p
  WHERE p.id = p_profile_id
    AND p.network = 'mainnet'
  FOR UPDATE;

  IF NOT FOUND OR v_profile.project_id IS NULL
     OR NOT albukhr_security.external_project_custody_profile_project_binding(v_profile.id)
  THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','An exactly bound converted External Mainnet custody profile is required.');
  END IF;

  SELECT max(p.version_number) INTO v_latest_version
  FROM albukhr_security.external_project_custody_profiles p
  WHERE p.application_id = v_profile.application_id
    AND p.network = 'mainnet';

  IF v_profile.version_number <> v_latest_version
     OR v_profile.status = 'superseded'
  THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','Only the latest custody profile can be configured.');
  END IF;

  IF v_profile.status NOT IN ('in_progress','blocked') THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','Custody profile is not configurable in its current state.');
  END IF;

  IF NOT albukhr_security.external_project_custody_sources_current(v_profile.id) THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','Funding, due-diligence or risk source versions changed. Start a new custody profile version before configuration.');
  END IF;

  UPDATE albukhr_security.external_project_custody_profiles
  SET custody_requirement = p_custody_requirement,
      custody_model = p_custody_model,
      asset_code = 'PI',
      custody_provider = nullif(pg_catalog.btrim(p_custody_provider),''),
      custody_reference = nullif(pg_catalog.btrim(p_custody_reference),''),
      custody_account_address = nullif(pg_catalog.btrim(p_custody_account_address),''),
      readiness_status = 'needs_review',
      blocking_reasons = '[]'::jsonb,
      completed_at = NULL,
      reviewed_by = NULL,
      reviewed_at = NULL,
      updated_at = pg_catalog.now()
  WHERE id = v_profile.id;

  UPDATE albukhr_security.external_project_custody_controls
  SET required = (p_custody_requirement = 'required'),
      state = CASE WHEN p_custody_requirement = 'required' THEN 'not_assessed' ELSE 'not_applicable' END,
      evidence_level = NULL,
      evidence_reference = '{}'::jsonb,
      notes = NULL,
      reviewed_by = NULL,
      reviewed_at = NULL,
      updated_at = pg_catalog.now()
  WHERE profile_id = v_profile.id;

  PERFORM albukhr_security.external_application_log(
    v_profile.application_id,v_user_id,'custody_configuration_updated',
    NULL,NULL,
    pg_catalog.jsonb_build_object(
      'profile_id',v_profile.id,
      'custody_requirement',p_custody_requirement,
      'custody_model',p_custody_model,
      'asset_code','PI',
      'custody_provider',p_custody_provider,
      'custody_reference',p_custody_reference,
      'source_funding_plan_id',v_profile.source_funding_plan_id,
      'source_due_diligence_case_id',v_profile.source_due_diligence_case_id,
      'source_risk_profile_id',v_profile.source_risk_profile_id,
      'network','mainnet'
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'success',true,'profile_id',v_profile.id,
    'custody_requirement',p_custody_requirement,
    'custody_model',p_custody_model,
    'asset_code','PI',
    'readiness_status','needs_review'
  );
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.review_external_project_custody_control(
  p_profile_id uuid,
  p_control_code text,
  p_state text,
  p_evidence_level text,
  p_evidence_reference jsonb,
  p_notes text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_profile albukhr_security.external_project_custody_profiles%rowtype;
  v_control albukhr_security.external_project_custody_controls%rowtype;
  v_latest_version integer;
BEGIN
  IF v_user_id IS NULL
     OR coalesce(auth.jwt()->>'aal','') <> 'aal2'
     OR NOT albukhr_security.can_review_external_applications(v_user_id)
  THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'authorized',false,'message','Authorized AAL2 External reviewer required.');
  END IF;

  IF p_state NOT IN ('not_assessed','satisfied','failed','blocked','not_applicable') THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','Invalid custody control state.');
  END IF;

  IF p_evidence_level IS NOT NULL
     AND p_evidence_level NOT IN ('verified_system','documentary','project_declaration','forecast_assumption')
  THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','Invalid evidence level.');
  END IF;

  IF p_evidence_reference IS NOT NULL
     AND pg_catalog.jsonb_typeof(p_evidence_reference) <> 'object'
  THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','Custody evidence reference must be a JSON object.');
  END IF;

  IF coalesce(pg_catalog.length(pg_catalog.btrim(coalesce(p_notes,''))),0) > 2000 THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','Custody control notes cannot exceed 2,000 characters.');
  END IF;

  SELECT * INTO v_profile
  FROM albukhr_security.external_project_custody_profiles p
  WHERE p.id = p_profile_id
    AND p.network = 'mainnet'
  FOR UPDATE;

  IF NOT FOUND OR v_profile.project_id IS NULL
     OR NOT albukhr_security.external_project_custody_profile_project_binding(v_profile.id)
  THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','An exactly bound converted External Mainnet custody profile is required.');
  END IF;

  SELECT max(p.version_number) INTO v_latest_version
  FROM albukhr_security.external_project_custody_profiles p
  WHERE p.application_id = v_profile.application_id
    AND p.network = 'mainnet';

  IF v_profile.version_number <> v_latest_version
     OR v_profile.status NOT IN ('in_progress','blocked')
  THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','Only the latest in-progress or blocked custody profile can be reviewed.');
  END IF;

  IF NOT albukhr_security.external_project_custody_sources_current(v_profile.id) THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','Funding, due-diligence or risk source versions changed. Start a new custody profile version before reviewing controls.');
  END IF;

  SELECT * INTO v_control
  FROM albukhr_security.external_project_custody_controls c
  WHERE c.profile_id = p_profile_id
    AND c.control_code = p_control_code
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','Custody control not found.');
  END IF;

  IF NOT v_control.required
     AND p_state NOT IN ('not_applicable','not_assessed')
  THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','A non-required custody control must remain not_applicable or not_assessed.');
  END IF;

  IF v_control.required AND p_state = 'not_applicable' THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','A required custody control cannot be marked not_applicable.');
  END IF;

  IF p_state = 'satisfied'
     AND (
       p_evidence_level IS NULL
       OR coalesce(p_evidence_reference,'{}'::jsonb) = '{}'::jsonb
     )
  THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'message','Evidence level and a non-empty evidence reference are required for a satisfied control.');
  END IF;

  UPDATE albukhr_security.external_project_custody_controls
  SET state = p_state,
      evidence_level = CASE WHEN p_state IN ('not_applicable','not_assessed') THEN NULL ELSE p_evidence_level END,
      evidence_reference = CASE WHEN p_state IN ('not_applicable','not_assessed') THEN '{}'::jsonb ELSE coalesce(p_evidence_reference,'{}'::jsonb) END,
      notes = nullif(pg_catalog.btrim(coalesce(p_notes,'')),''),
      reviewed_by = v_user_id,
      reviewed_at = pg_catalog.now(),
      updated_at = pg_catalog.now()
  WHERE id = v_control.id;

  UPDATE albukhr_security.external_project_custody_profiles
  SET readiness_status = 'needs_review',
      blocking_reasons = '[]'::jsonb,
      completed_at = NULL,
      reviewed_by = NULL,
      reviewed_at = NULL,
      updated_at = pg_catalog.now()
  WHERE id = v_profile.id;

  PERFORM albukhr_security.external_application_log(
    v_profile.application_id,v_user_id,'custody_control_reviewed',
    NULL,NULL,
    pg_catalog.jsonb_build_object(
      'profile_id',v_profile.id,
      'control_code',p_control_code,
      'state',p_state,
      'evidence_level',p_evidence_level,
      'network','mainnet'
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'success',true,'profile_id',v_profile.id,
    'control_code',p_control_code,'state',p_state
  );
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.external_project_global_custody_readiness(p_profile_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile albukhr_security.external_project_custody_profiles%rowtype;
  v_links jsonb := '[]'::jsonb;
  v_blockers jsonb := '[]'::jsonb;
  v_has_principal boolean := false;
  v_has_escrow boolean := false;
  v_required_unverified integer := 0;
BEGIN
  SELECT p.* INTO v_profile
  FROM albukhr_security.external_project_custody_profiles p
  WHERE p.id = p_profile_id
    AND p.network = 'mainnet';

  IF NOT FOUND THEN
    RETURN pg_catalog.jsonb_build_object(
      'ready',false,'required',true,
      'blockers',pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code','external_custody_profile_not_found')
      ),
      'accounts','[]'::jsonb
    );
  END IF;

  IF NOT albukhr_security.external_project_custody_profile_project_binding(v_profile.id) THEN
    RETURN pg_catalog.jsonb_build_object(
      'ready',false,'required',true,
      'blockers',pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code','external_custody_project_binding_mismatch')
      ),
      'accounts','[]'::jsonb
    );
  END IF;

  IF NOT albukhr_security.external_project_custody_sources_current(v_profile.id) THEN
    RETURN pg_catalog.jsonb_build_object(
      'ready',false,'required',(v_profile.custody_requirement <> 'not_required'),
      'blockers',pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'code','custody_profile_source_versions_stale',
          'message','Custody approval is bound to funding, due-diligence and risk versions that are no longer current.'
        )
      ),
      'accounts','[]'::jsonb
    );
  END IF;

  IF v_profile.custody_requirement = 'not_required' THEN
    RETURN pg_catalog.jsonb_build_object(
      'ready',true,'required',false,'reason','custody_not_required',
      'blockers','[]'::jsonb,'accounts','[]'::jsonb
    );
  END IF;

  IF v_profile.custody_requirement <> 'required' THEN
    RETURN pg_catalog.jsonb_build_object(
      'ready',false,'required',true,
      'blockers',pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code','custody_requirement_not_configured')
      ),
      'accounts','[]'::jsonb
    );
  END IF;

  SELECT
    coalesce(pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'link_id',l.id,'purpose_code',l.purpose_code,'is_required',l.is_required,
        'account_id',a.id,'fund_class',a.fund_class,'account_type',a.account_type,
        'custody_model',a.custody_model,'custody_provider',a.custody_provider,
        'account_reference',a.account_reference,'public_account_address',a.public_account_address,
        'version_number',a.version_number,
        'verified',albukhr_security.financial_custody_account_is_verified(a.id,a.project_id)
      ) ORDER BY l.purpose_code,a.account_reference
    ),'[]'::jsonb),
    coalesce(pg_catalog.bool_or(l.purpose_code='principal_custody' AND l.is_required),false),
    coalesce(pg_catalog.bool_or(l.purpose_code='investor_escrow' AND l.is_required),false),
    pg_catalog.count(*) FILTER (
      WHERE l.is_required
        AND NOT albukhr_security.financial_custody_account_is_verified(a.id,a.project_id)
    )
  INTO v_links,v_has_principal,v_has_escrow,v_required_unverified
  FROM albukhr_security.external_project_custody_account_links l
  JOIN albukhr_security.financial_custody_accounts a
    ON a.id=l.account_id
   AND a.project_id=l.project_id
   AND a.network=l.network
   AND a.asset_code=l.asset_code
   AND a.fund_class=l.fund_class
   AND a.account_reference=l.account_reference
  WHERE l.profile_id=v_profile.id
    AND l.project_id=v_profile.project_id
    AND l.network='mainnet';

  IF NOT v_has_principal THEN
    v_blockers := v_blockers || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('code','principal_custody_account_missing')
    );
  END IF;

  IF v_profile.custody_model IN ('escrow','controlled_release') AND NOT v_has_escrow THEN
    v_blockers := v_blockers || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('code','investor_escrow_account_missing')
    );
  END IF;

  IF v_required_unverified > 0 THEN
    v_blockers := v_blockers || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('code','linked_global_custody_account_not_verified','count',v_required_unverified)
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'ready',(pg_catalog.jsonb_array_length(v_blockers)=0),
    'required',true,'profile_id',v_profile.id,'project_id',v_profile.project_id,
    'network','mainnet','custody_model',v_profile.custody_model,
    'accounts',v_links,'blockers',v_blockers,
    'source_versions',pg_catalog.jsonb_build_object(
      'funding_plan_id',v_profile.source_funding_plan_id,
      'due_diligence_case_id',v_profile.source_due_diligence_case_id,
      'risk_profile_id',v_profile.source_risk_profile_id
    )
  );
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.get_external_project_custody_admin_workspace(p_application_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_profile albukhr_security.external_project_custody_profiles%rowtype;
  v_app public.external_project_applications%rowtype;
  v_funding public.external_project_funding_plans%rowtype;
  v_controls jsonb := '[]'::jsonb;
BEGIN
  IF v_user_id IS NULL
     OR coalesce(auth.jwt()->>'aal','') <> 'aal2'
     OR NOT albukhr_security.can_review_external_applications(v_user_id)
  THEN
    RAISE EXCEPTION 'Authorized AAL2 external reviewer required.';
  END IF;

  SELECT * INTO v_app
  FROM public.external_project_applications a
  WHERE a.id=p_application_id AND a.network='mainnet';

  IF NOT FOUND OR v_app.status <> 'converted' OR v_app.converted_project_id IS NULL THEN
    RAISE EXCEPTION 'Converted External Mainnet application not found.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.projects p
    WHERE p.id=v_app.converted_project_id
      AND p.project_type='external'
      AND p.network='mainnet'
      AND lower(pg_catalog.btrim(p.status)) IN ('approved','active')
  ) THEN
    RAISE EXCEPTION 'The application does not bind to an approved or active External Mainnet project.';
  END IF;

  SELECT * INTO v_profile
  FROM albukhr_security.external_project_custody_profiles p
  WHERE p.application_id=p_application_id AND p.network='mainnet'
  ORDER BY p.version_number DESC LIMIT 1;

  SELECT * INTO v_funding
  FROM public.external_project_funding_plans f
  WHERE f.application_id=p_application_id AND f.network='mainnet' AND f.status='approved'
  ORDER BY f.version_number DESC LIMIT 1;

  IF v_profile.id IS NOT NULL THEN
    SELECT coalesce(pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id',c.id,'control_code',c.control_code,'title',c.title,
        'description',c.description,'required',c.required,'state',c.state,
        'evidence_level',c.evidence_level,'evidence_reference',c.evidence_reference,
        'notes',c.notes,'reviewed_by',c.reviewed_by,'reviewed_at',c.reviewed_at
      ) ORDER BY c.control_code
    ),'[]'::jsonb)
    INTO v_controls
    FROM albukhr_security.external_project_custody_controls c
    WHERE c.profile_id=v_profile.id;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'success',true,'authorized',true,'network','mainnet',
    'application',pg_catalog.jsonb_build_object(
      'id',v_app.id,'application_code',v_app.application_code,
      'project_code',v_app.project_code,'project_name',v_app.project_name,
      'business_name',v_app.business_name,'status',v_app.status,
      'network',v_app.network,'converted_project_id',v_app.converted_project_id
    ),
    'funding',CASE WHEN v_funding.id IS NULL THEN '{}'::jsonb ELSE
      pg_catalog.jsonb_build_object(
        'id',v_funding.id,'version_number',v_funding.version_number,
        'status',v_funding.status,'approved_capital_requirement',v_funding.approved_capital_requirement,
        'validated_capital_requirement',v_funding.validated_capital_requirement,
        'funding_model',v_funding.funding_model
      ) END,
    'custody',CASE WHEN v_profile.id IS NULL THEN '{}'::jsonb ELSE
      pg_catalog.jsonb_build_object(
        'id',v_profile.id,'application_id',v_profile.application_id,
        'project_id',v_profile.project_id,'network',v_profile.network,
        'version_number',v_profile.version_number,
        'methodology_code',v_profile.methodology_code,
        'methodology_version',v_profile.methodology_version,
        'status',v_profile.status,
        'custody_requirement',v_profile.custody_requirement,
        'custody_model',v_profile.custody_model,
        'asset_code',v_profile.asset_code,
        'custody_provider',v_profile.custody_provider,
        'custody_reference',v_profile.custody_reference,
        'custody_account_address',v_profile.custody_account_address,
        'readiness_status',v_profile.readiness_status,
        'blocking_reasons',v_profile.blocking_reasons,
        'controls_snapshot',v_profile.controls_snapshot,
        'reviewer_notes',v_profile.reviewer_notes,
        'source_funding_plan_id',v_profile.source_funding_plan_id,
        'source_due_diligence_case_id',v_profile.source_due_diligence_case_id,
        'source_risk_profile_id',v_profile.source_risk_profile_id,
        'source_versions_current',albukhr_security.external_project_custody_sources_current(v_profile.id),
        'started_at',v_profile.started_at,'completed_at',v_profile.completed_at,
        'reviewed_by',v_profile.reviewed_by,'reviewed_at',v_profile.reviewed_at
      ) END,
    'controls',v_controls,
    'global_custody',CASE WHEN v_profile.id IS NULL THEN
      pg_catalog.jsonb_build_object('ready',false,'required',true,'accounts','[]'::jsonb)
      ELSE albukhr_security.external_project_global_custody_readiness(v_profile.id)
    END
  );
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.get_external_project_custody_profile_directory() FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION albukhr_security.get_external_project_custody_profile_directory() TO authenticated;

COMMIT;
