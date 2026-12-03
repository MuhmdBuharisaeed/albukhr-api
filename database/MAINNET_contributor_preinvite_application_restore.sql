-- ALBUKHR Contributor Form One: public pre-invitation application + email-bound onboarding.
-- MAINNET ONLY. Service-role writes remain behind the trusted API.
-- Admin migration verification requires active Mainnet Super Admin + AAL2.

BEGIN;

-- 1) Form One is submitted before an ALBUKHR/Pi account is bound.
ALTER TABLE albukhr_security.contributor_applications
  ALTER COLUMN applicant_albukhr_user_id DROP NOT NULL,
  ALTER COLUMN applicant_pi_uid DROP NOT NULL;

ALTER TABLE albukhr_security.contributor_applications
  ADD COLUMN IF NOT EXISTS pi_wallet_address text,
  ADD COLUMN IF NOT EXISTS wallet_migration_status text NOT NULL DEFAULT 'pending',
  ADD COLUMN IF NOT EXISTS wallet_migration_verified_by uuid,
  ADD COLUMN IF NOT EXISTS wallet_migration_verified_at timestamptz,
  ADD COLUMN IF NOT EXISTS wallet_migration_evidence_reference text,
  ADD COLUMN IF NOT EXISTS wallet_migration_notes text;

DO $constraints$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='albukhr_security.contributor_applications'::regclass
      AND conname='contributor_applications_wallet_migration_status_check'
  ) THEN
    ALTER TABLE albukhr_security.contributor_applications
      ADD CONSTRAINT contributor_applications_wallet_migration_status_check
      CHECK (wallet_migration_status IN ('pending','verified','rejected'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='albukhr_security.contributor_applications'::regclass
      AND conname='contributor_applications_pi_wallet_address_check'
  ) THEN
    ALTER TABLE albukhr_security.contributor_applications
      ADD CONSTRAINT contributor_applications_pi_wallet_address_check
      CHECK (pi_wallet_address IS NULL OR pi_wallet_address ~ '^G[A-Z2-7]{55}$');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='albukhr_security.contributor_applications'::regclass
      AND conname='contributor_applications_wallet_verified_by_fkey'
  ) THEN
    ALTER TABLE albukhr_security.contributor_applications
      ADD CONSTRAINT contributor_applications_wallet_verified_by_fkey
      FOREIGN KEY (wallet_migration_verified_by) REFERENCES auth.users(id);
  END IF;
END;
$constraints$;

CREATE UNIQUE INDEX IF NOT EXISTS contributor_applications_one_active_per_wallet_idx
ON albukhr_security.contributor_applications (network, upper(pi_wallet_address))
WHERE pi_wallet_address IS NOT NULL
  AND status IN ('submitted','under_review','needs_information','approved','invite_issued','onboarded');

-- 2) Public Form One submission. Only the trusted API's service role can call this RPC.
CREATE OR REPLACE FUNCTION albukhr_security.gateway_submit_contributor_preapplication(
  p_full_name text,
  p_contact_email text,
  p_pi_wallet_address text,
  p_country text,
  p_occupation text,
  p_primary_expertise text,
  p_experience_summary text,
  p_contribution_areas jsonb,
  p_contribution_statement text,
  p_privacy_version text,
  p_privacy_consent boolean
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog','albukhr_security','public','extensions'
AS $function$
DECLARE
  v_full_name text := trim(coalesce(p_full_name,''));
  v_email text := lower(trim(coalesce(p_contact_email,'')));
  v_wallet text := upper(trim(coalesce(p_pi_wallet_address,'')));
  v_country text := trim(coalesce(p_country,''));
  v_occupation text := trim(coalesce(p_occupation,''));
  v_expertise text := trim(coalesce(p_primary_expertise,''));
  v_experience text := trim(coalesce(p_experience_summary,''));
  v_statement text := trim(coalesce(p_contribution_statement,''));
  v_app albukhr_security.contributor_applications%rowtype;
  v_area_count integer;
BEGIN
  IF coalesce(auth.role(),'') <> 'service_role' THEN
    RETURN jsonb_build_object('success',false,'message','Server authorization required.');
  END IF;

  IF length(v_full_name) NOT BETWEEN 2 AND 120
     OR length(v_email) NOT BETWEEN 5 AND 254
     OR v_email !~ '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+[.][A-Za-z]{2,}$'
     OR v_wallet !~ '^G[A-Z2-7]{55}$'
     OR length(v_country) NOT BETWEEN 2 AND 100
     OR length(v_occupation) NOT BETWEEN 2 AND 120
     OR length(v_expertise) NOT BETWEEN 2 AND 120
     OR length(v_experience) NOT BETWEEN 50 AND 2000
     OR length(v_statement) NOT BETWEEN 50 AND 2000 THEN
    RETURN jsonb_build_object('success',false,'message','One or more application fields are invalid.');
  END IF;

  IF coalesce(p_privacy_consent,false) IS NOT TRUE
     OR nullif(trim(coalesce(p_privacy_version,'')),'') IS NULL
     OR length(trim(p_privacy_version))>64 THEN
    RETURN jsonb_build_object('success',false,'message','Current application privacy consent is required.');
  END IF;

  IF jsonb_typeof(p_contribution_areas) IS DISTINCT FROM 'array' THEN
    RETURN jsonb_build_object('success',false,'message','Contribution areas must be an array.');
  END IF;
  v_area_count := jsonb_array_length(p_contribution_areas);
  IF v_area_count < 1 OR v_area_count > 5 THEN
    RETURN jsonb_build_object('success',false,'message','Select between 1 and 5 contribution areas.');
  END IF;
  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_contribution_areas) AS area
    WHERE jsonb_typeof(area) IS DISTINCT FROM 'string'
       OR area #>> '{}' NOT IN ('technology','security','business','research','design','finance','operations','community','agriculture','legal')
  ) THEN
    RETURN jsonb_build_object('success',false,'message','One or more contribution areas are invalid.');
  END IF;

  IF EXISTS (
    SELECT 1 FROM albukhr_security.contributor_applications a
    WHERE a.network='mainnet'
      AND upper(a.pi_wallet_address)=v_wallet
      AND a.status IN ('submitted','under_review','needs_information','approved','invite_issued','onboarded')
  ) THEN
    RETURN jsonb_build_object('success',false,'code','duplicate_application','message','An active Contributor application already exists for this Pi wallet address.');
  END IF;

  INSERT INTO albukhr_security.contributor_applications (
    network,
    applicant_albukhr_user_id,
    applicant_pi_uid,
    applicant_pi_username_snapshot,
    pi_wallet_address,
    wallet_migration_status,
    full_name,
    contact_email,
    country,
    occupation,
    primary_expertise,
    experience_summary,
    contribution_areas,
    contribution_statement,
    privacy_version,
    privacy_consent,
    privacy_consent_at,
    status,
    applicant_status_message,
    created_at,
    updated_at
  ) VALUES (
    'mainnet',
    NULL,
    NULL,
    NULL,
    v_wallet,
    'pending',
    v_full_name,
    v_email,
    v_country,
    v_occupation,
    v_expertise,
    v_experience,
    p_contribution_areas,
    v_statement,
    trim(p_privacy_version),
    true,
    now(),
    'submitted',
    'Your application has been received. ALBUKHR will review your information and Pi Mainnet wallet migration status before deciding whether to issue an invitation.',
    now(),
    now()
  ) RETURNING * INTO v_app;

  INSERT INTO albukhr_security.contributor_application_events (
    application_id,network,actor_type,actor_user_id,actor_pi_uid,event_type,
    previous_status,new_status,details
  ) VALUES (
    v_app.id,'mainnet','applicant',NULL,NULL,'preapplication_submitted',
    NULL,'submitted',
    jsonb_build_object('privacy_version',v_app.privacy_version,'pi_wallet_address_submitted',true,'wallet_migration_status','pending','pi_authentication_at_submission',false)
  );

  RETURN jsonb_build_object(
    'success',true,
    'network','mainnet',
    'application',jsonb_build_object(
      'application_id',v_app.id,
      'application_ref',v_app.application_ref,
      'status',v_app.status,
      'wallet_migration_status',v_app.wallet_migration_status,
      'applicant_status_message',v_app.applicant_status_message,
      'submitted_at',v_app.created_at
    )
  );
EXCEPTION WHEN unique_violation THEN
  RETURN jsonb_build_object('success',false,'code','duplicate_application','message','An active Contributor application already exists for this Pi wallet address.');
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.gateway_submit_contributor_preapplication(text,text,text,text,text,text,text,jsonb,text,text,boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION albukhr_security.gateway_submit_contributor_preapplication(text,text,text,text,text,text,text,jsonb,text,text,boolean) TO service_role;

-- 3) Super Admin + AAL2 migration verification. Evidence reference is mandatory.
CREATE OR REPLACE FUNCTION albukhr_security.review_contributor_wallet_migration(
  p_application_id uuid,
  p_migration_status text,
  p_evidence_reference text,
  p_admin_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog','albukhr_security','public','auth'
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_status text := lower(trim(coalesce(p_migration_status,'')));
  v_evidence text := nullif(left(trim(coalesce(p_evidence_reference,'')),1000),'');
  v_note text := nullif(left(trim(coalesce(p_admin_note,'')),2000),'');
  v_app albukhr_security.contributor_applications%rowtype;
  v_event text;
BEGIN
  IF v_actor IS NULL OR coalesce(auth.jwt()->>'aal','')<>'aal2'
     OR NOT albukhr_security.is_super_admin(v_actor) THEN
    RAISE EXCEPTION 'Active Mainnet Super Admin with AAL2 is required.';
  END IF;
  IF v_status NOT IN ('verified','rejected') THEN
    RAISE EXCEPTION 'Migration review status must be verified or rejected.';
  END IF;
  IF p_application_id IS NULL THEN RAISE EXCEPTION 'Application ID is required.'; END IF;
  IF v_status='verified' AND (v_evidence IS NULL OR length(v_evidence)<5) THEN
    RAISE EXCEPTION 'A migration evidence reference is required before verification.';
  END IF;
  IF v_status='rejected' AND v_note IS NULL THEN
    RAISE EXCEPTION 'Provide a reason when migration verification is rejected.';
  END IF;

  SELECT * INTO v_app
  FROM albukhr_security.contributor_applications
  WHERE id=p_application_id AND network='mainnet'
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Contributor application not found.'; END IF;
  IF v_app.pi_wallet_address IS NULL THEN RAISE EXCEPTION 'The application has no Pi wallet address to review.'; END IF;
  IF v_app.status IN ('rejected','withdrawn','onboarded') THEN
    RAISE EXCEPTION 'Wallet migration cannot be changed for this application status.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM albukhr_security.contributor_invitations i
    WHERE i.application_id=v_app.id AND i.used_at IS NULL AND i.revoked_at IS NULL AND i.expires_at>now()
  ) THEN
    RAISE EXCEPTION 'Revoke the active invitation before changing wallet migration verification.';
  END IF;

  UPDATE albukhr_security.contributor_applications
  SET wallet_migration_status=v_status,
      wallet_migration_verified_by=CASE WHEN v_status='verified' THEN v_actor ELSE NULL END,
      wallet_migration_verified_at=CASE WHEN v_status='verified' THEN now() ELSE NULL END,
      wallet_migration_evidence_reference=CASE WHEN v_status='verified' THEN v_evidence ELSE NULL END,
      wallet_migration_notes=v_note,
      updated_at=now()
  WHERE id=v_app.id;

  v_event := CASE WHEN v_status='verified' THEN 'wallet_migration_verified' ELSE 'wallet_migration_rejected' END;
  INSERT INTO albukhr_security.contributor_application_events (
    application_id,network,actor_type,actor_user_id,actor_pi_uid,event_type,
    previous_status,new_status,details
  ) VALUES (
    v_app.id,'mainnet','admin',v_actor,NULL,v_event,
    v_app.status,v_app.status,
    jsonb_build_object('wallet_migration_status',v_status,'evidence_reference_present',v_evidence IS NOT NULL,'note_present',v_note IS NOT NULL)
  );
  INSERT INTO albukhr_security.admin_audit_log (
    actor_user_id,action,target_user_id,target_table,target_id,success,details,created_at
  ) VALUES (
    v_actor,v_event,NULL,'albukhr_security.contributor_applications',v_app.id::text,true,
    jsonb_build_object('application_ref',v_app.application_ref,'wallet_migration_status',v_status,'network','mainnet'),now()
  );

  RETURN jsonb_build_object('success',true,'authorized',true,'network','mainnet','application_ref',v_app.application_ref,'wallet_migration_status',v_status,'message','Pi wallet migration review recorded.');
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.review_contributor_wallet_migration(uuid,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION albukhr_security.review_contributor_wallet_migration(uuid,text,text,text) TO authenticated;

-- 4) Application review cannot approve until the migration review is verified.
CREATE OR REPLACE FUNCTION albukhr_security.review_contributor_application(
 p_application_id uuid,
 p_status text,
 p_applicant_message text DEFAULT NULL,
 p_admin_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog','albukhr_security','public','auth'
AS $function$
DECLARE
 v_actor uuid := auth.uid();
 v_app albukhr_security.contributor_applications%rowtype;
 v_previous_status text;
 v_new_status text := lower(trim(coalesce(p_status,'')));
 v_applicant_message text := nullif(left(trim(coalesce(p_applicant_message,'')),1000),'');
 v_admin_note text := nullif(left(trim(coalesce(p_admin_note,'')),2000),'');
BEGIN
 IF v_actor IS NULL OR coalesce(auth.jwt()->>'aal','')<>'aal2' OR NOT albukhr_security.is_super_admin(v_actor) THEN
  RAISE EXCEPTION 'Active Mainnet Super Admin with AAL2 is required.';
 END IF;
 IF v_new_status NOT IN ('under_review','needs_information','approved','rejected') THEN RAISE EXCEPTION 'Unsupported application review status.'; END IF;
 IF p_application_id IS NULL THEN RAISE EXCEPTION 'Application ID is required.'; END IF;
 IF v_new_status='rejected' AND length(coalesce(v_applicant_message,''))<10 THEN
  RAISE EXCEPTION 'A clear applicant-facing reason is required when rejecting an application.';
 END IF;
 SELECT * INTO v_app FROM albukhr_security.contributor_applications
 WHERE id=p_application_id AND network='mainnet' FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Contributor application not found.'; END IF;
 v_previous_status:=v_app.status;
 IF v_app.status NOT IN ('submitted','under_review','needs_information','approved') THEN
  RAISE EXCEPTION 'This application is no longer reviewable.';
 END IF;
 IF v_app.status='approved' AND v_new_status='under_review' THEN
  RAISE EXCEPTION 'An approved application cannot be moved back to under review.';
 END IF;
 IF v_new_status='approved' AND v_app.wallet_migration_status IS DISTINCT FROM 'verified' THEN
  RAISE EXCEPTION 'Pi Mainnet wallet migration must be verified before approving this Contributor application.';
 END IF;
 UPDATE albukhr_security.contributor_applications SET
  status=v_new_status,
  applicant_status_message=coalesce(v_applicant_message,CASE v_new_status
    WHEN 'under_review' THEN 'Your application is under review.'
    WHEN 'needs_information' THEN 'ALBUKHR needs additional information before completing this review.'
    WHEN 'approved' THEN 'Your application has been approved. A secure onboarding invitation will follow.'
    WHEN 'rejected' THEN 'Your Contributor application was not approved.' END),
  admin_notes=v_admin_note,
  reviewed_by=v_actor,
  reviewed_at=now(),
  updated_at=now()
 WHERE id=v_app.id RETURNING * INTO v_app;

 INSERT INTO albukhr_security.contributor_application_events (
  application_id,network,actor_type,actor_user_id,event_type,previous_status,new_status,details
 ) VALUES (
  v_app.id,'mainnet','admin',v_actor,'application_reviewed',v_previous_status,v_new_status,
  jsonb_build_object('applicant_message',v_applicant_message,'admin_note_present',v_admin_note IS NOT NULL,'wallet_migration_status',v_app.wallet_migration_status,'network','mainnet')
 );
 INSERT INTO albukhr_security.admin_audit_log (
  actor_user_id,action,target_user_id,target_table,target_id,success,details,created_at
 ) VALUES (
  v_actor,'contributor_application_reviewed',NULL,'albukhr_security.contributor_applications',v_app.id::text,true,
  jsonb_build_object('application_ref',v_app.application_ref,'new_status',v_new_status,'wallet_migration_status',v_app.wallet_migration_status,'network','mainnet'),now()
 );
 RETURN jsonb_build_object('success',true,'authorized',true,'application_ref',v_app.application_ref,'status',v_app.status,'message','Application review decision recorded.');
END;
$function$;

-- 5) Invitation is still the original one-time email link. Pi UID is bound only
--    after the recipient opens it in Pi Browser and the API verifies /v2/me.
CREATE OR REPLACE FUNCTION albukhr_security.create_contributor_invitation_for_application(
 p_application_id uuid,
 p_expires_in_hours integer DEFAULT 168
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog','albukhr_security','public','auth','extensions'
AS $function$
DECLARE
 v_actor uuid := auth.uid();
 v_app albukhr_security.contributor_applications%rowtype;
 v_raw_token text;
 v_token_hash text;
 v_invitation_id uuid;
 v_expires timestamptz;
BEGIN
 IF v_actor IS NULL OR coalesce(auth.jwt()->>'aal','')<>'aal2' OR NOT albukhr_security.is_super_admin(v_actor) THEN
  RAISE EXCEPTION 'Active Mainnet Super Admin with AAL2 is required.';
 END IF;
 IF p_application_id IS NULL THEN RAISE EXCEPTION 'Application ID is required.'; END IF;
 IF coalesce(p_expires_in_hours,0) NOT IN (24,72,168,720) THEN RAISE EXCEPTION 'Invitation expiry must be 24, 72, 168 or 720 hours.'; END IF;
 SELECT * INTO v_app FROM albukhr_security.contributor_applications
 WHERE id=p_application_id AND network='mainnet' FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Contributor application not found.'; END IF;
 IF v_app.status NOT IN ('approved','invite_issued') THEN RAISE EXCEPTION 'Only an approved application can receive an invitation.'; END IF;
 IF v_app.wallet_migration_status IS DISTINCT FROM 'verified' THEN
  RAISE EXCEPTION 'Pi Mainnet wallet migration must be verified before issuing a Contributor invitation.';
 END IF;
 IF nullif(trim(coalesce(v_app.pi_wallet_address,'')),'') IS NULL THEN RAISE EXCEPTION 'Applicant Pi wallet address is missing.'; END IF;
 IF EXISTS (
  SELECT 1 FROM albukhr_security.contributor_invitations i
  WHERE i.application_id=v_app.id AND i.used_at IS NULL AND i.revoked_at IS NULL AND i.expires_at>now()
 ) THEN RAISE EXCEPTION 'An active invitation already exists for this application.'; END IF;

 v_expires:=now()+make_interval(hours=>p_expires_in_hours);
 v_raw_token:='albukhr_contributor_'||encode(gen_random_bytes(32),'hex');
 v_token_hash:=encode(digest(v_raw_token,'sha256'),'hex');
 INSERT INTO albukhr_security.contributor_invitations(
  token_hash,invited_email,created_by,expires_at,created_at,updated_at,application_id,invited_pi_uid
 ) VALUES (
  v_token_hash,lower(trim(v_app.contact_email)),v_actor,v_expires,now(),now(),v_app.id,NULL
 ) RETURNING id INTO v_invitation_id;

 UPDATE albukhr_security.contributor_applications SET
  status='invite_issued',
  applicant_status_message='Your application has been approved. ALBUKHR has prepared a secure onboarding invitation. Open the invitation in Pi Browser and use the Pi Mainnet account that owns the wallet reviewed in your application.',
  reviewed_by=v_actor,
  reviewed_at=coalesce(reviewed_at,now()),
  updated_at=now()
 WHERE id=v_app.id;

 INSERT INTO albukhr_security.contributor_application_events(
  application_id,network,actor_type,actor_user_id,event_type,previous_status,new_status,details
 ) VALUES (
  v_app.id,'mainnet','admin',v_actor,'invitation_issued',v_app.status,'invite_issued',
  jsonb_build_object('invitation_id',v_invitation_id,'expires_at',v_expires,'network','mainnet','email_bound',true,'pi_uid_bound_after_pi_auth',true)
 );
 INSERT INTO albukhr_security.admin_audit_log(
  actor_user_id,action,target_user_id,target_table,target_id,success,details,created_at
 ) VALUES (
  v_actor,'contributor_application_invitation_created',NULL,'albukhr_security.contributor_invitations',v_invitation_id::text,true,
  jsonb_build_object('application_ref',v_app.application_ref,'expires_at',v_expires,'email_bound',true,'pi_uid_bound_after_pi_auth',true,'wallet_migration_status','verified','network','mainnet'),now()
 );
 RETURN jsonb_build_object(
  'success',true,'authorized',true,'network','mainnet','application_ref',v_app.application_ref,
  'invitation_id',v_invitation_id,'invitation_token',v_raw_token,'expires_at',v_expires,
  'message','One-time email-bound Contributor invitation created. Copy and deliver it now; the raw token is not stored.'
 );
END;
$function$;

-- 6) Application queue returns only Mainnet records and exposes migration review state.
CREATE OR REPLACE FUNCTION albukhr_security.list_contributor_applications()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'pg_catalog','albukhr_security','public','auth'
AS $function$
DECLARE v_actor uuid := auth.uid(); v_records jsonb;
BEGIN
 IF v_actor IS NULL OR coalesce(auth.jwt()->>'aal','')<>'aal2' OR NOT albukhr_security.is_super_admin(v_actor) THEN
  RAISE EXCEPTION 'Active Mainnet Super Admin with AAL2 is required.';
 END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object(
  'id',a.id,
  'application_ref',a.application_ref,
  'network',a.network,
  'applicant_pi_uid',a.applicant_pi_uid,
  'pi_username',a.applicant_pi_username_snapshot,
  'full_name',a.full_name,
  'contact_email',a.contact_email,
  'email_verified',a.email_verified_at IS NOT NULL,
  'pi_wallet_address',a.pi_wallet_address,
  'wallet_migration_status',a.wallet_migration_status,
  'wallet_migration_verified_at',a.wallet_migration_verified_at,
  'wallet_migration_evidence_reference',a.wallet_migration_evidence_reference,
  'wallet_migration_notes',a.wallet_migration_notes,
  'country',a.country,
  'occupation',a.occupation,
  'primary_expertise',a.primary_expertise,
  'experience_summary',a.experience_summary,
  'contribution_areas',a.contribution_areas,
  'contribution_statement',a.contribution_statement,
  'privacy_version',a.privacy_version,
  'status',a.status,
  'applicant_status_message',a.applicant_status_message,
  'admin_notes',a.admin_notes,
  'reviewed_by',a.reviewed_by,
  'reviewed_at',a.reviewed_at,
  'created_at',a.created_at,
  'updated_at',a.updated_at,
  'has_active_invitation',EXISTS(
    SELECT 1 FROM albukhr_security.contributor_invitations i
    WHERE i.application_id=a.id AND i.used_at IS NULL AND i.revoked_at IS NULL AND i.expires_at>now()
  ),
  'active_invitation_id',(
    SELECT i.id FROM albukhr_security.contributor_invitations i
    WHERE i.application_id=a.id AND i.used_at IS NULL AND i.revoked_at IS NULL AND i.expires_at>now()
    ORDER BY i.created_at DESC LIMIT 1
  )
 ) ORDER BY a.created_at DESC),'[]'::jsonb) INTO v_records
 FROM albukhr_security.contributor_applications a
 WHERE a.network='mainnet';
 RETURN jsonb_build_object('success',true,'authorized',true,'network','mainnet','records',v_records);
END;
$function$;

-- 7) New pre-invitation invitations bind the verified Pi identity only on the
--    first authenticated onboarding request, by matching Pi /v2/me wallet data.
CREATE OR REPLACE FUNCTION albukhr_security.gateway_assert_contributor_invitation_identity(
 p_pi_uid text,
 p_invitation_token text,
 p_wallet_address text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog','albukhr_security','public','auth','extensions'
AS $function$
DECLARE
 v_pi_uid text := nullif(trim(coalesce(p_pi_uid,'')),'');
 v_token text := nullif(trim(coalesce(p_invitation_token,'')),'');
 v_wallet text := upper(nullif(trim(coalesce(p_wallet_address,'')),''));
 v_invitation albukhr_security.contributor_invitations%rowtype;
 v_app albukhr_security.contributor_applications%rowtype;
 v_user public.users%rowtype;
 v_initial_binding boolean := false;
BEGIN
 IF coalesce(auth.role(),'')<>'service_role' THEN
  RETURN jsonb_build_object('success',false,'authorized',false,'message','Server authorization required.');
 END IF;
 IF v_pi_uid IS NULL OR v_token IS NULL OR v_token !~ '^albukhr_contributor_[0-9a-f]{64}$' THEN
  RETURN jsonb_build_object('success',false,'authorized',true,'message','Verified Pi identity and valid invitation token are required.');
 END IF;

 SELECT * INTO v_invitation
 FROM albukhr_security.contributor_invitations
 WHERE token_hash=encode(digest(v_token,'sha256'),'hex')
 LIMIT 1
 FOR UPDATE;
 IF NOT FOUND OR v_invitation.revoked_at IS NOT NULL OR v_invitation.used_at IS NOT NULL OR v_invitation.expires_at<=now() THEN
  RETURN jsonb_build_object('success',false,'authorized',true,'message','Contributor invitation is invalid or unavailable.');
 END IF;

 -- Maitagogo-compatible legacy invitation: email-bound, created before Form One.
 -- Preserve this route for existing/legacy invitations; its Pi UID is first
 -- established by the authenticated onboarding operation itself.
 IF v_invitation.application_id IS NULL THEN
  IF nullif(trim(coalesce(v_invitation.invited_email,'')),'') IS NULL THEN
   RETURN jsonb_build_object('success',false,'authorized',true,'message','This legacy invitation is not bound to an email address.');
  END IF;
  IF v_invitation.invited_pi_uid IS NOT NULL AND v_invitation.invited_pi_uid<>v_pi_uid THEN
   RETURN jsonb_build_object('success',false,'authorized',true,'message','This invitation is bound to a different verified Pi identity.');
  END IF;
  RETURN jsonb_build_object('success',true,'authorized',true,'network','mainnet','invitation_binding','legacy_email');
 END IF;

 -- New Form One applications must be reviewed as migrated before any invite is issued.
 SELECT * INTO v_app
 FROM albukhr_security.contributor_applications
 WHERE id=v_invitation.application_id AND network='mainnet'
 FOR UPDATE;
 IF NOT FOUND THEN
  RETURN jsonb_build_object('success',false,'authorized',true,'message','The Contributor application linked to this invitation was not found.');
 END IF;
 IF v_app.status NOT IN ('invite_issued','onboarded') OR v_app.wallet_migration_status IS DISTINCT FROM 'verified' THEN
  RETURN jsonb_build_object('success',false,'authorized',true,'message','The application is not approved and migration-verified for onboarding.');
 END IF;
 IF lower(trim(coalesce(v_invitation.invited_email,'')))<>lower(trim(v_app.contact_email)) THEN
  RETURN jsonb_build_object('success',false,'authorized',true,'message','The invitation email does not match the approved application.');
 END IF;
 IF v_wallet IS NULL THEN
  -- A later consent/accept request may use the compatibility two-argument
  -- gateway only after the initial Pi Browser bootstrap has bound the identity.
  IF v_invitation.invited_pi_uid IS NULL
     OR v_invitation.invited_pi_uid<>v_pi_uid
     OR v_app.applicant_pi_uid IS DISTINCT FROM v_pi_uid
     OR v_app.applicant_albukhr_user_id IS NULL THEN
   RETURN jsonb_build_object('success',false,'authorized',true,'message','The invitation must first be bound through Pi-authenticated onboarding.');
  END IF;
 ELSE
  IF v_wallet !~ '^G[A-Z2-7]{55}$' OR v_wallet<>upper(coalesce(v_app.pi_wallet_address,'')) THEN
   RETURN jsonb_build_object('success',false,'authorized',true,'message','The authenticated Pi Mainnet wallet does not match the wallet verified on your application.');
  END IF;
 END IF;

 SELECT * INTO v_user FROM public.users u
 WHERE u.pi_uid=v_pi_uid AND lower(trim(u.network))='mainnet'
 LIMIT 1;
 IF NOT FOUND THEN
  RETURN jsonb_build_object('success',false,'authorized',true,'message','Sign in to an ALBUKHR Mainnet account before accepting this invitation.');
 END IF;

 IF v_invitation.invited_pi_uid IS NOT NULL AND v_invitation.invited_pi_uid<>v_pi_uid THEN
  RETURN jsonb_build_object('success',false,'authorized',true,'message','This invitation is already bound to a different verified Pi identity.');
 END IF;
 IF v_app.applicant_pi_uid IS NOT NULL AND v_app.applicant_pi_uid<>v_pi_uid THEN
  RETURN jsonb_build_object('success',false,'authorized',true,'message','This application has already been linked to a different Pi identity.');
 END IF;
 IF v_app.applicant_albukhr_user_id IS NOT NULL AND v_app.applicant_albukhr_user_id<>v_user.id THEN
  RETURN jsonb_build_object('success',false,'authorized',true,'message','This application has already been linked to a different ALBUKHR account.');
 END IF;

 v_initial_binding := v_invitation.invited_pi_uid IS NULL OR v_app.applicant_pi_uid IS NULL OR v_app.applicant_albukhr_user_id IS NULL;
 IF v_initial_binding THEN
  IF v_wallet IS NULL THEN
   RETURN jsonb_build_object('success',false,'authorized',true,'message','The first Pi-authenticated onboarding request must include the verified public wallet address.');
  END IF;
  UPDATE albukhr_security.contributor_invitations
  SET invited_pi_uid=v_pi_uid,updated_at=now()
  WHERE id=v_invitation.id AND invited_pi_uid IS NULL;
  UPDATE albukhr_security.contributor_applications
  SET applicant_albukhr_user_id=v_user.id,
      applicant_pi_uid=v_pi_uid,
      applicant_pi_username_snapshot=v_user.username,
      updated_at=now()
  WHERE id=v_app.id;
  INSERT INTO albukhr_security.contributor_application_events(
    application_id,network,actor_type,actor_user_id,actor_pi_uid,event_type,previous_status,new_status,details
  ) VALUES(
    v_app.id,'mainnet','system',NULL,v_pi_uid,'applicant_pi_identity_bound',v_app.status,v_app.status,
    jsonb_build_object('wallet_match_verified',true,'invitation_id',v_invitation.id,'albukhr_user_id',v_user.id,'network','mainnet')
  );
 END IF;

 RETURN jsonb_build_object('success',true,'authorized',true,'network','mainnet','invitation_binding','application_email_and_verified_wallet');
END;
$function$;

-- New callers pass the verified wallet. Keep the existing 2-argument service
-- wrapper for a deployed older API during a safe, forward-compatible rollout.
CREATE OR REPLACE FUNCTION albukhr_security.gateway_assert_contributor_invitation_identity(
 p_pi_uid text,
 p_invitation_token text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog','albukhr_security','public','extensions'
AS $function$
BEGIN
  RETURN albukhr_security.gateway_assert_contributor_invitation_identity(p_pi_uid,p_invitation_token,NULL);
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.gateway_assert_contributor_invitation_identity(text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION albukhr_security.gateway_assert_contributor_invitation_identity(text,text,text) TO service_role;
REVOKE ALL ON FUNCTION albukhr_security.gateway_assert_contributor_invitation_identity(text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION albukhr_security.gateway_assert_contributor_invitation_identity(text,text) TO service_role;

-- Explicitly keep the public submit RPC service-role only and preserve the
-- application review/invitation permissions already established for Super Admin.
DO $verification$
DECLARE
 v_submit text;
 v_list text;
 v_guard text;
 v_review text;
 v_invite text;
BEGIN
 IF NOT has_function_privilege('service_role','albukhr_security.gateway_submit_contributor_preapplication(text,text,text,text,text,text,text,jsonb,text,text,boolean)','EXECUTE') THEN
  RAISE EXCEPTION 'Service role cannot submit a Contributor pre-application.';
 END IF;
 IF has_function_privilege('anon','albukhr_security.gateway_submit_contributor_preapplication(text,text,text,text,text,text,text,jsonb,text,text,boolean)','EXECUTE')
    OR has_function_privilege('authenticated','albukhr_security.gateway_submit_contributor_preapplication(text,text,text,text,text,text,text,jsonb,text,text,boolean)','EXECUTE') THEN
  RAISE EXCEPTION 'Public browser roles must not execute the database submission RPC directly.';
 END IF;
 IF NOT has_function_privilege('authenticated','albukhr_security.review_contributor_wallet_migration(uuid,text,text,text)','EXECUTE')
    OR NOT has_function_privilege('authenticated','albukhr_security.review_contributor_application(uuid,text,text,text)','EXECUTE')
    OR NOT has_function_privilege('authenticated','albukhr_security.create_contributor_invitation_for_application(uuid,integer)','EXECUTE')
    OR NOT has_function_privilege('authenticated','albukhr_security.list_contributor_applications()','EXECUTE') THEN
  RAISE EXCEPTION 'One or more Super Admin Contributor review/invitation RPC permissions are missing.';
 END IF;
 IF has_function_privilege('anon','albukhr_security.review_contributor_wallet_migration(uuid,text,text,text)','EXECUTE') THEN
  RAISE EXCEPTION 'Anonymous role must not execute wallet migration verification.';
 END IF;
 SELECT pg_get_functiondef('albukhr_security.gateway_submit_contributor_preapplication(text,text,text,text,text,text,text,jsonb,text,text,boolean)'::regprocedure) INTO v_submit;
 SELECT pg_get_functiondef('albukhr_security.list_contributor_applications()'::regprocedure) INTO v_list;
 SELECT pg_get_functiondef('albukhr_security.gateway_assert_contributor_invitation_identity(text,text,text)'::regprocedure) INTO v_guard;
 SELECT pg_get_functiondef('albukhr_security.review_contributor_application(uuid,text,text,text)'::regprocedure) INTO v_review;
 SELECT pg_get_functiondef('albukhr_security.create_contributor_invitation_for_application(uuid,integer)'::regprocedure) INTO v_invite;
 IF position('p_pi_wallet_address' in v_submit)=0 OR position('wallet_migration_status' in v_submit)=0 THEN RAISE EXCEPTION 'Pre-application function is incomplete.'; END IF;
 IF position('pi_wallet_address' in v_list)=0 OR position('wallet_migration_status' in v_list)=0 THEN RAISE EXCEPTION 'Admin queue does not expose wallet review information.'; END IF;
 IF position('p_wallet_address' in v_guard)=0 OR position('wallet_migration_status' in v_guard)=0 OR position('invited_pi_uid=v_pi_uid' in v_guard)=0 THEN RAISE EXCEPTION 'Authenticated wallet-to-application binding guard is incomplete.'; END IF;
 IF position('wallet_migration_status IS DISTINCT FROM ''verified''' in v_review)=0 THEN RAISE EXCEPTION 'Application approval does not enforce migration verification.'; END IF;
 IF position('invited_pi_uid' in v_invite)=0 OR position('wallet_migration_status' in v_invite)=0 THEN RAISE EXCEPTION 'Application invitation does not enforce wallet verification.'; END IF;
 IF 'example@example.com' !~ '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+[.][A-Za-z]{2,}$' THEN RAISE EXCEPTION 'Valid email sample failed.'; END IF;
 IF 'example@exampleXcom' ~ '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+[.][A-Za-z]{2,}$' THEN RAISE EXCEPTION 'Malformed email sample passed.'; END IF;
 IF ('G'||repeat('A',55)) !~ '^G[A-Z2-7]{55}$' THEN RAISE EXCEPTION 'Valid Pi public wallet address sample failed.'; END IF;
 IF ('G'||repeat('A',54)||'0') ~ '^G[A-Z2-7]{55}$' THEN RAISE EXCEPTION 'Invalid wallet alphabet sample passed.'; END IF;
END;
$verification$;

COMMIT;
SELECT 'SUCCESS — Mainnet Contributor Form One now submits before Pi login; Admin migration verification gates approval/invitation; Pi identity and wallet are matched when invitation is opened.' AS result;
