-- ALBUKHR Mainnet: enforce server-verified Section 11 disclosure/consent documents.
-- Replaces only the existing submit RPC body; does not alter other sections,
-- preparation rows, project lifecycle, Treasury, staking, reserves or payment flows.

CREATE OR REPLACE FUNCTION albukhr_security.submit_core_project_preparation_section(
  p_section_id uuid,
  p_request_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid;
  v_section albukhr_security.core_project_preparation_sections%ROWTYPE;
  v_profile albukhr_security.core_project_preparation_profiles%ROWTYPE;
  v_draft albukhr_security.core_project_preparation_section_versions%ROWTYPE;
  v_new_version_id uuid;
  v_new_version_no integer;
  v_hash text;
  v_evidence_count integer := 0;
  v_validation jsonb;
  v_disclosure_linkage jsonb;
  v_investor_disclosure_hash text;
  v_consent_terms_hash text;
BEGIN
  IF p_section_id IS NULL THEN
    RAISE EXCEPTION 'A preparation section ID is required.' USING ERRCODE='22023';
  END IF;

  SELECT s.* INTO v_section
  FROM albukhr_security.core_project_preparation_sections s
  WHERE s.id=p_section_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'The Core preparation section was not found.' USING ERRCODE='P0002';
  END IF;

  v_actor := albukhr_security.core_preparation_require_core_admin(v_section.project_id);

  SELECT pr.* INTO v_profile
  FROM albukhr_security.core_project_preparation_profiles pr
  WHERE pr.id=v_section.profile_id AND pr.project_id=v_section.project_id
  FOR UPDATE;

  IF NOT FOUND OR v_profile.liquidity_authorized_snapshot_id IS NOT NULL
     OR v_profile.profile_state='ready_for_liquidity' THEN
    RAISE EXCEPTION 'The Core preparation profile is unavailable or locked after liquidity authorization.'
      USING ERRCODE='55000';
  END IF;

  IF v_section.section_state NOT IN ('draft','changes_required') OR v_section.current_version_id IS NULL THEN
    RAISE EXCEPTION 'Only a saved draft or changes-required section can be submitted.'
      USING ERRCODE='55000';
  END IF;

  SELECT v.* INTO v_draft
  FROM albukhr_security.core_project_preparation_section_versions v
  WHERE v.id=v_section.current_version_id
    AND v.section_id=v_section.id
    AND v.project_id=v_section.project_id
    AND v.version_state='draft'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'The current version is not a mutable draft eligible for submission.' USING ERRCODE='55000';
  END IF;

  v_validation := albukhr_security.core_preparation_validate_section_payload(v_section.id,v_draft.payload);
  IF coalesce((v_validation->>'valid')::boolean,false) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'The preparation section is incomplete or contains invalid fields. Resolve validation issues before submission: %',
      v_validation->'issues' USING ERRCODE='22023';
  END IF;

  -- Section 11 must have both final PDFs server-verified against this exact draft.
  -- This server-side rule remains effective even when the Admin UI component is
  -- unavailable or a caller attempts to bypass the browser-side guard.
  IF v_section.section_code='staking_terms' THEN
    IF pg_catalog.jsonb_typeof(v_draft.payload->'disclosure_consent_linkage') IS DISTINCT FROM 'string' THEN
      RAISE EXCEPTION 'Section 11 requires JSON-text SHA-256 linkage for both Investor Disclosure and Consent Terms.'
        USING ERRCODE='22023';
    END IF;

    BEGIN
      v_disclosure_linkage := (v_draft.payload->>'disclosure_consent_linkage')::jsonb;
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'Section 11 disclosure_consent_linkage must contain valid JSON text.'
        USING ERRCODE='22023';
    END;

    IF pg_catalog.jsonb_typeof(v_disclosure_linkage) IS DISTINCT FROM 'object' THEN
      RAISE EXCEPTION 'Section 11 disclosure_consent_linkage must be a JSON object encoded as text.'
        USING ERRCODE='22023';
    END IF;

    v_investor_disclosure_hash := pg_catalog.lower(pg_catalog.btrim(
      coalesce(v_disclosure_linkage #>> '{investor_disclosure,sha256}','')
    ));
    v_consent_terms_hash := pg_catalog.lower(pg_catalog.btrim(
      coalesce(v_disclosure_linkage #>> '{consent_terms,sha256}','')
    ));

    IF v_investor_disclosure_hash !~ '^[0-9a-f]{64}$'
       OR v_consent_terms_hash !~ '^[0-9a-f]{64}$' THEN
      RAISE EXCEPTION 'Section 11 requires valid 64-character SHA-256 values for both disclosure documents.'
        USING ERRCODE='22023';
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM albukhr_security.core_project_disclosure_versions d
      JOIN albukhr_security.core_project_preparation_evidence e
        ON e.project_id=d.project_id
       AND e.section_version_id=d.preparation_section_version_id
       AND e.evidence_type=d.disclosure_type
       AND e.content_sha256=d.content_sha256
       AND e.storage_bucket=d.storage_bucket
       AND e.storage_path=d.storage_path
       AND e.mime_type=d.mime_type
       AND e.uploaded_by=d.prepared_by
      WHERE d.project_id=v_section.project_id
        AND d.preparation_section_version_id=v_draft.id
        AND d.network='mainnet'
        AND d.disclosure_type='investor_disclosure'
        AND d.content_sha256=v_investor_disclosure_hash
        AND d.storage_bucket='core-project-preparation-evidence'
        AND d.mime_type='application/pdf'
        AND d.verification_method='server_sha256'
        AND d.verified_at IS NOT NULL
        AND d.request_id IS NOT NULL
        AND d.prepared_by=v_draft.created_by
    ) THEN
      RAISE EXCEPTION 'Investor Disclosure is not server-verified and registered against this exact Section 11 draft.'
        USING ERRCODE='55000';
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM albukhr_security.core_project_disclosure_versions d
      JOIN albukhr_security.core_project_preparation_evidence e
        ON e.project_id=d.project_id
       AND e.section_version_id=d.preparation_section_version_id
       AND e.evidence_type=d.disclosure_type
       AND e.content_sha256=d.content_sha256
       AND e.storage_bucket=d.storage_bucket
       AND e.storage_path=d.storage_path
       AND e.mime_type=d.mime_type
       AND e.uploaded_by=d.prepared_by
      WHERE d.project_id=v_section.project_id
        AND d.preparation_section_version_id=v_draft.id
        AND d.network='mainnet'
        AND d.disclosure_type='consent_terms'
        AND d.content_sha256=v_consent_terms_hash
        AND d.storage_bucket='core-project-preparation-evidence'
        AND d.mime_type='application/pdf'
        AND d.verification_method='server_sha256'
        AND d.verified_at IS NOT NULL
        AND d.request_id IS NOT NULL
        AND d.prepared_by=v_draft.created_by
    ) THEN
      RAISE EXCEPTION 'Investor Consent Terms is not server-verified and registered against this exact Section 11 draft.'
        USING ERRCODE='55000';
    END IF;
  END IF;

  SELECT coalesce(max(v.version_no),0)+1 INTO v_new_version_no
  FROM albukhr_security.core_project_preparation_section_versions v
  WHERE v.section_id=v_section.id;

  v_hash := pg_catalog.encode(
    extensions.digest(pg_catalog.convert_to(v_draft.payload::text,'UTF8'),'sha256'),'hex'
  );

  INSERT INTO albukhr_security.core_project_preparation_section_versions(
    section_id,project_id,version_no,payload,content_sha256,version_state,created_by,submitted_at
  ) VALUES (
    v_section.id,v_section.project_id,v_new_version_no,v_draft.payload,v_hash,
    'submitted_for_review',v_actor,pg_catalog.now()
  ) RETURNING id INTO v_new_version_id;

  INSERT INTO albukhr_security.core_project_preparation_evidence(
    project_id,section_version_id,evidence_type,display_name,storage_bucket,storage_path,
    mime_type,size_bytes,content_sha256,uploaded_by
  )
  SELECT e.project_id,v_new_version_id,e.evidence_type,e.display_name,e.storage_bucket,e.storage_path,
         e.mime_type,e.size_bytes,e.content_sha256,e.uploaded_by
  FROM albukhr_security.core_project_preparation_evidence e
  WHERE e.section_version_id=v_draft.id AND e.project_id=v_section.project_id;
  GET DIAGNOSTICS v_evidence_count = ROW_COUNT;

  UPDATE albukhr_security.core_project_preparation_sections
  SET section_state='submitted_for_review',
      current_version_id=v_new_version_id,
      approved_version_id=NULL,
      updated_by=v_actor,
      updated_at=pg_catalog.now()
  WHERE id=v_section.id;

  UPDATE albukhr_security.core_project_preparation_profiles
  SET profile_state='under_review',updated_at=pg_catalog.now()
  WHERE id=v_profile.id;

  INSERT INTO albukhr_security.core_project_preparation_events(
    project_id,object_type,object_id,event_type,actor_admin_user_id,actor_authority,request_id,event_payload
  ) VALUES (
    v_section.project_id,'section_version',v_new_version_id,'submitted_for_review',v_actor,'core_admin',p_request_id,
    pg_catalog.jsonb_build_object(
      'section_id',v_section.id,'section_code',v_section.section_code,
      'version_no',v_new_version_no,'content_sha256',v_hash,'copied_evidence_count',v_evidence_count
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'success',true,'project_id',v_section.project_id,'section_id',v_section.id,
    'section_code',v_section.section_code,'version_id',v_new_version_id,
    'version_no',v_new_version_no,'section_state','submitted_for_review',
    'copied_evidence_count',v_evidence_count,'message','Validated section version submitted for independent review.'
  );
END;
$function$;

COMMENT ON FUNCTION albukhr_security.submit_core_project_preparation_section(uuid,uuid)
IS 'Submits an immutable Core preparation version for independent review. Section 11 additionally requires both Investor Disclosure and Consent Terms to be server-SHA256-verified and registered against the exact draft version.';
