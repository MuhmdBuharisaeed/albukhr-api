-- ALBUKHR Mainnet: server-verified Core Investor Disclosure / Consent registration.
-- Additive migration. It does not alter existing document rows or publish terms.
-- Apply only after the API gateway and acceptance tests have been reviewed.

BEGIN;

ALTER TABLE albukhr_security.core_project_disclosure_versions
  ADD COLUMN IF NOT EXISTS preparation_section_version_id uuid,
  ADD COLUMN IF NOT EXISTS display_name text,
  ADD COLUMN IF NOT EXISTS mime_type text,
  ADD COLUMN IF NOT EXISTS file_size_bytes bigint,
  ADD COLUMN IF NOT EXISTS verification_method text,
  ADD COLUMN IF NOT EXISTS verified_at timestamptz,
  ADD COLUMN IF NOT EXISTS request_id uuid;

DO $migration$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='albukhr_security.core_project_disclosure_versions'::regclass
      AND conname='core_disclosure_preparation_version_fk'
  ) THEN
    ALTER TABLE albukhr_security.core_project_disclosure_versions
      ADD CONSTRAINT core_disclosure_preparation_version_fk
      FOREIGN KEY (preparation_section_version_id, project_id)
      REFERENCES albukhr_security.core_project_preparation_section_versions(id, project_id)
      ON DELETE RESTRICT;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='albukhr_security.core_project_disclosure_versions'::regclass
      AND conname='core_disclosure_server_verified_fields_ck'
  ) THEN
    ALTER TABLE albukhr_security.core_project_disclosure_versions
      ADD CONSTRAINT core_disclosure_server_verified_fields_ck
      CHECK (
        preparation_section_version_id IS NULL
        OR (
          storage_bucket='core-project-preparation-evidence'
          AND display_name IS NOT NULL AND pg_catalog.length(pg_catalog.btrim(display_name)) BETWEEN 2 AND 240
          AND mime_type IS NOT NULL AND mime_type='application/pdf'
          AND file_size_bytes IS NOT NULL AND file_size_bytes BETWEEN 16 AND 10485760
          AND verification_method IS NOT NULL AND verification_method='server_sha256'
          AND verified_at IS NOT NULL
          AND request_id IS NOT NULL
        )
      );
  END IF;
END
$migration$;

CREATE UNIQUE INDEX IF NOT EXISTS core_disclosure_registration_request_uq
  ON albukhr_security.core_project_disclosure_versions(request_id)
  WHERE request_id IS NOT NULL;

CREATE OR REPLACE FUNCTION albukhr_security.register_core_project_disclosure_verified_v1(
  p_project_id uuid,
  p_preparation_section_version_id uuid,
  p_disclosure_type text,
  p_display_name text,
  p_storage_path text,
  p_content_sha256 text,
  p_mime_type text,
  p_file_size_bytes bigint,
  p_prepared_by uuid,
  p_assurance_level text,
  p_request_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_project public.projects%ROWTYPE;
  v_section albukhr_security.core_project_preparation_sections%ROWTYPE;
  v_profile albukhr_security.core_project_preparation_profiles%ROWTYPE;
  v_section_version albukhr_security.core_project_preparation_section_versions%ROWTYPE;
  v_existing albukhr_security.core_project_disclosure_versions%ROWTYPE;
  v_path jsonb;
  v_storage_object storage.objects%ROWTYPE;
  v_expected_hash text;
  v_document_linkage jsonb;
  v_version_no integer;
  v_disclosure_id uuid;
  v_now timestamptz := pg_catalog.now();
BEGIN
  -- This entry point is for the trusted Mainnet API only. The API verifies
  -- the end-user bearer token and AAL2 before calling with the service key.
  IF coalesce(auth.role(),'') <> 'service_role' THEN
    RAISE EXCEPTION 'Trusted Mainnet API service role is required.' USING ERRCODE='42501';
  END IF;

  IF p_project_id IS NULL OR p_preparation_section_version_id IS NULL
     OR p_prepared_by IS NULL OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'Project, preparation version, authenticated Admin and request ID are required.' USING ERRCODE='22023';
  END IF;
  IF lower(coalesce(p_assurance_level,'')) <> 'aal2' THEN
    RAISE EXCEPTION 'AAL2 administrator assurance is required.' USING ERRCODE='42501';
  END IF;
  IF p_disclosure_type IS NULL OR p_disclosure_type NOT IN ('investor_disclosure','consent_terms') THEN
    RAISE EXCEPTION 'Only investor_disclosure and consent_terms can be registered through this gateway.' USING ERRCODE='22023';
  END IF;
  IF p_display_name IS NULL OR pg_catalog.length(pg_catalog.btrim(p_display_name)) NOT BETWEEN 2 AND 240 THEN
    RAISE EXCEPTION 'Document display name must contain 2 to 240 characters.' USING ERRCODE='22023';
  END IF;
  IF p_storage_path IS NULL OR p_content_sha256 IS NULL
     OR p_content_sha256 !~ '^[0-9a-f]{64}$'
     OR p_mime_type IS DISTINCT FROM 'application/pdf'
     OR p_file_size_bytes IS NULL OR p_file_size_bytes NOT BETWEEN 16 AND 10485760 THEN
    RAISE EXCEPTION 'Verified PDF path, SHA-256, MIME type and file size are required.' USING ERRCODE='22023';
  END IF;

  -- Re-check the actor independently of the browser and before any write.
  IF NOT EXISTS (
    SELECT 1 FROM albukhr_security.admin_users au
    WHERE au.user_id=p_prepared_by AND au.status::text='active' AND au.mfa_required=true
  ) OR NOT EXISTS (
    SELECT 1 FROM albukhr_security.admin_role_assignments ara
    WHERE ara.user_id=p_prepared_by AND ara.role::text='core_admin'
      AND ara.active=true AND ara.revoked_at IS NULL
  ) THEN
    RAISE EXCEPTION 'An active AAL2 Core Admin account is required.' USING ERRCODE='42501';
  END IF;

  SELECT p.* INTO v_project
  FROM public.projects p
  WHERE p.id=p_project_id
    AND lower(pg_catalog.btrim(p.project_type))='core'
    AND lower(pg_catalog.btrim(p.network))='mainnet'
    AND p.core_slot BETWEEN 1 AND 7
    AND lower(pg_catalog.btrim(p.status))='approved'
  FOR KEY SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The selected project is not an approved Mainnet Core Project.' USING ERRCODE='42501';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM albukhr_security.core_admin_bindings b
    WHERE b.user_id=p_prepared_by AND b.core_project_id=p_project_id
      AND b.core_slot=v_project.core_slot AND b.active=true AND b.revoked_at IS NULL
  ) THEN
    RAISE EXCEPTION 'This Core Admin is not assigned to the selected Core Project.' USING ERRCODE='42501';
  END IF;

  -- Serialize requests per idempotency key. A retry returns the original
  -- immutable registry entry; the API then removes the duplicate upload.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_request_id::text,0));
  SELECT d.* INTO v_existing
  FROM albukhr_security.core_project_disclosure_versions d
  WHERE d.request_id=p_request_id
  FOR SHARE;
  IF FOUND THEN
    IF v_existing.project_id<>p_project_id
       OR v_existing.disclosure_type<>p_disclosure_type
       OR v_existing.preparation_section_version_id<>p_preparation_section_version_id
       OR v_existing.content_sha256<>p_content_sha256
       OR v_existing.prepared_by<>p_prepared_by
       OR v_existing.display_name<>p_display_name
       OR v_existing.file_size_bytes<>p_file_size_bytes
       OR v_existing.mime_type<>p_mime_type THEN
      RAISE EXCEPTION 'Idempotency key was already used for a different document registration.' USING ERRCODE='23505';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'success',true,'replayed',true,'disclosure_version_id',v_existing.id,
      'project_id',v_existing.project_id,'disclosure_type',v_existing.disclosure_type,
      'version_no',v_existing.version_no,'storage_path',v_existing.storage_path,
      'content_sha256',v_existing.content_sha256,
      'message','The original verified document registration was returned.'
    );
  END IF;

  SELECT s.* INTO v_section
  FROM albukhr_security.core_project_preparation_sections s
  WHERE s.project_id=p_project_id AND s.section_code='staking_terms'
  FOR UPDATE;
  IF NOT FOUND OR v_section.section_state<>'draft'
     OR v_section.current_version_id<>p_preparation_section_version_id THEN
    RAISE EXCEPTION 'The document must be attached to the current saved Staking Terms draft.' USING ERRCODE='55000';
  END IF;

  SELECT pr.* INTO v_profile
  FROM albukhr_security.core_project_preparation_profiles pr
  WHERE pr.id=v_section.profile_id AND pr.project_id=p_project_id
  FOR UPDATE;
  IF NOT FOUND OR v_profile.liquidity_authorized_snapshot_id IS NOT NULL
     OR v_profile.profile_state='ready_for_liquidity' THEN
    RAISE EXCEPTION 'The Core preparation profile is unavailable or locked after liquidity authorization.' USING ERRCODE='55000';
  END IF;

  SELECT v.* INTO v_section_version
  FROM albukhr_security.core_project_preparation_section_versions v
  WHERE v.id=p_preparation_section_version_id
    AND v.project_id=p_project_id
    AND v.section_id=v_section.id
    AND v.version_state='draft'
    AND v.created_by=p_prepared_by
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The preparation version is not a draft owned by this assigned Core Admin.' USING ERRCODE='42501';
  END IF;

  -- The saved Section 11 draft must already pin the expected document digest.
  -- This lets the existing submit RPC copy the registered evidence to the
  -- immutable submitted version without changing that workflow.
  BEGIN
    v_document_linkage := (v_section_version.payload->>'disclosure_consent_linkage')::jsonb;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Section 11 disclosure_consent_linkage must contain valid JSON text.' USING ERRCODE='22023';
  END;
  IF pg_catalog.jsonb_typeof(v_document_linkage)<>'object' THEN
    RAISE EXCEPTION 'Section 11 disclosure_consent_linkage must be a JSON object encoded as text.' USING ERRCODE='22023';
  END IF;
  v_expected_hash := lower(coalesce(
    v_document_linkage->p_disclosure_type->>'sha256',''
  ));
  IF v_expected_hash IS DISTINCT FROM p_content_sha256 THEN
    RAISE EXCEPTION 'The server-verified PDF hash does not match the document hash declared in the saved Section 11 draft.' USING ERRCODE='22023';
  END IF;

  v_path := albukhr_security.parse_core_preparation_evidence_path(p_storage_path);
  IF v_path IS NULL
     OR (v_path->>'project_id')::uuid<>p_project_id
     OR v_path->>'section_code'<>'staking_terms'
     OR (v_path->>'version_id')::uuid<>p_preparation_section_version_id
     OR v_path->>'extension'<>'pdf' THEN
    RAISE EXCEPTION 'Storage path is not bound to the exact Mainnet project and Staking Terms draft.' USING ERRCODE='42501';
  END IF;

  SELECT o.* INTO v_storage_object
  FROM storage.objects o
  WHERE o.bucket_id='core-project-preparation-evidence'
    AND o.name=p_storage_path
  FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The verified PDF object is missing from private Core evidence storage.' USING ERRCODE='P0002';
  END IF;
  IF coalesce(v_storage_object.metadata->>'size','') !~ '^[0-9]+$'
     OR (v_storage_object.metadata->>'size')::bigint<>p_file_size_bytes
     OR lower(coalesce(v_storage_object.metadata->>'mimetype',''))<>'application/pdf' THEN
    RAISE EXCEPTION 'Private Storage MIME type or file size does not match the verified upload.' USING ERRCODE='22023';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_project_id::text||':'||p_disclosure_type,1)
  );
  SELECT coalesce(max(d.version_no),0)+1 INTO v_version_no
  FROM albukhr_security.core_project_disclosure_versions d
  WHERE d.project_id=p_project_id AND d.disclosure_type=p_disclosure_type;

  INSERT INTO albukhr_security.core_project_disclosure_versions(
    project_id,network,disclosure_type,version_no,storage_bucket,storage_path,
    content_sha256,prepared_by,preparation_section_version_id,display_name,mime_type,
    file_size_bytes,verification_method,verified_at,request_id
  ) VALUES (
    p_project_id,'mainnet',p_disclosure_type,v_version_no,
    'core-project-preparation-evidence',p_storage_path,p_content_sha256,
    p_prepared_by,p_preparation_section_version_id,p_display_name,p_mime_type,
    p_file_size_bytes,'server_sha256',v_now,p_request_id
  ) RETURNING id INTO v_disclosure_id;

  INSERT INTO albukhr_security.core_project_preparation_evidence(
    project_id,section_version_id,evidence_type,display_name,storage_bucket,
    storage_path,mime_type,size_bytes,content_sha256,uploaded_by
  ) VALUES (
    p_project_id,p_preparation_section_version_id,p_disclosure_type,p_display_name,
    'core-project-preparation-evidence',p_storage_path,p_mime_type,
    p_file_size_bytes,p_content_sha256,p_prepared_by
  );

  INSERT INTO albukhr_security.core_project_preparation_events(
    project_id,object_type,object_id,event_type,actor_admin_user_id,
    actor_authority,request_id,event_payload
  ) VALUES (
    p_project_id,'disclosure_version',v_disclosure_id,'verified_document_registered',
    p_prepared_by,'core_admin',p_request_id,
    pg_catalog.jsonb_build_object(
      'disclosure_type',p_disclosure_type,'version_no',v_version_no,
      'preparation_section_version_id',p_preparation_section_version_id,
      'storage_bucket','core-project-preparation-evidence','storage_path',p_storage_path,
      'mime_type',p_mime_type,'file_size_bytes',p_file_size_bytes,
      'content_sha256',p_content_sha256,'verification_method','server_sha256',
      'verified_at',v_now
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'success',true,'replayed',false,'disclosure_version_id',v_disclosure_id,
    'project_id',p_project_id,'disclosure_type',p_disclosure_type,
    'version_no',v_version_no,'storage_path',p_storage_path,
    'content_sha256',p_content_sha256,'verified_at',v_now,
    'message','PDF bytes were verified by the trusted Mainnet API and registered immutably.'
  );
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.register_core_project_disclosure_verified_v1(
  uuid,uuid,text,text,text,text,text,bigint,uuid,text,uuid
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION albukhr_security.register_core_project_disclosure_verified_v1(
  uuid,uuid,text,text,text,text,text,bigint,uuid,text,uuid
) TO service_role;

COMMIT;
