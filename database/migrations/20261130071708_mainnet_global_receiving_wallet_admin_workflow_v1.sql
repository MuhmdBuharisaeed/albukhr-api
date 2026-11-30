-- ALBUKHR Mainnet Global Receiving Wallet Registry Admin Workflow v1
-- Scope: Mainnet only. Registry and immutable audit events only.
-- No Pi payment, ledger posting, custody movement, project activation,
-- wallet-provider secret, Testnet table, or payment gateway is modified.

CREATE OR REPLACE FUNCTION albukhr_security.require_global_receiving_wallet_actor_v1(p_role_group text)
RETURNS uuid
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_super_admin boolean := false;
  v_finance boolean := false;
  v_governance boolean := false;
  v_custody_signer boolean := false;
  v_risk boolean := false;
BEGIN
  IF v_actor IS NULL
     OR coalesce(auth.jwt()->>'aal', 'aal1') <> 'aal2'
     OR NOT EXISTS (
       SELECT 1 FROM albukhr_security.admin_users au
       WHERE au.user_id = v_actor AND au.status::text = 'active' AND au.mfa_required = true
     ) THEN
    RAISE EXCEPTION 'An active Mainnet Admin with AAL2 is required.' USING ERRCODE = '42501';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM albukhr_security.admin_role_assignments ara
    WHERE ara.user_id = v_actor AND ara.role = 'super_admin'::albukhr_security.admin_role
      AND ara.active = true AND ara.revoked_at IS NULL
  ) INTO v_super_admin;

  v_finance := albukhr_security.has_financial_control_role('finance_treasury', v_actor, NULL);
  v_governance := albukhr_security.has_financial_control_role('governance', v_actor, NULL);
  v_custody_signer := albukhr_security.has_financial_control_role('custody_signer', v_actor, NULL);
  v_risk := albukhr_security.has_financial_control_role('risk_compliance', v_actor, NULL);

  IF p_role_group = 'read' THEN
    IF NOT v_super_admin AND NOT v_finance AND NOT v_governance AND NOT v_custody_signer AND NOT v_risk THEN
      RAISE EXCEPTION 'Global financial-control scope or Super Admin authority is required.' USING ERRCODE = '42501';
    END IF;
  ELSIF p_role_group = 'submit' THEN
    IF NOT v_super_admin AND NOT v_finance THEN
      RAISE EXCEPTION 'Global Finance/Treasury or Super Admin authority is required to submit a wallet candidate.' USING ERRCODE = '42501';
    END IF;
  ELSIF p_role_group = 'verify' THEN
    IF NOT v_super_admin AND NOT v_custody_signer AND NOT v_governance THEN
      RAISE EXCEPTION 'Global Custody Signer, Governance or Super Admin authority is required to verify a wallet candidate.' USING ERRCODE = '42501';
    END IF;
  ELSIF p_role_group IN ('activate', 'retire', 'reject') THEN
    IF NOT v_super_admin AND NOT v_governance THEN
      RAISE EXCEPTION 'Global Governance or Super Admin authority is required for this lifecycle action.' USING ERRCODE = '42501';
    END IF;
  ELSE
    RAISE EXCEPTION 'Unsupported Global Receiving Wallet role group.' USING ERRCODE = '22023';
  END IF;
  RETURN v_actor;
END;
$function$;
REVOKE ALL ON FUNCTION albukhr_security.require_global_receiving_wallet_actor_v1(text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION albukhr_security.get_global_receiving_wallet_admin_workspace_v1()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid;
  v_super_admin boolean := false;
  v_finance boolean := false;
  v_governance boolean := false;
  v_custody_signer boolean := false;
  v_risk boolean := false;
  v_records jsonb;
  v_events jsonb;
BEGIN
  v_actor := albukhr_security.require_global_receiving_wallet_actor_v1('read');
  SELECT EXISTS (
    SELECT 1 FROM albukhr_security.admin_role_assignments ara
    WHERE ara.user_id = v_actor AND ara.role = 'super_admin'::albukhr_security.admin_role
      AND ara.active = true AND ara.revoked_at IS NULL
  ) INTO v_super_admin;
  v_finance := albukhr_security.has_financial_control_role('finance_treasury', v_actor, NULL);
  v_governance := albukhr_security.has_financial_control_role('governance', v_actor, NULL);
  v_custody_signer := albukhr_security.has_financial_control_role('custody_signer', v_actor, NULL);
  v_risk := albukhr_security.has_financial_control_role('risk_compliance', v_actor, NULL);

  SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',r.id,'network',r.network,'asset_code',r.asset_code,'purpose_code',r.purpose_code,
    'wallet_address',r.wallet_address,'version_number',r.version_number,'status',r.status,
    'verification_method',r.verification_method,'evidence_reference',r.evidence_reference,
    'evidence_sha256',r.evidence_sha256,'reason',r.reason,'submitted_by',r.submitted_by,
    'submitted_at',r.submitted_at,'verified_by',r.verified_by,'verified_at',r.verified_at,
    'verification_reason',r.verification_reason,'verification_evidence_reference',r.verification_evidence_reference,
    'activated_by',r.activated_by,'activated_at',r.activated_at,'activation_reason',r.activation_reason,
    'retired_by',r.retired_by,'retired_at',r.retired_at,'retirement_reason',r.retirement_reason,
    'rejected_by',r.rejected_by,'rejected_at',r.rejected_at,'rejection_reason',r.rejection_reason,
    'supersedes_registry_id',r.supersedes_registry_id,'metadata',r.metadata
  ) ORDER BY r.version_number DESC),'[]'::jsonb)
  INTO v_records
  FROM (
    SELECT * FROM albukhr_security.global_receiving_wallet_registry
    WHERE network='mainnet' AND asset_code='PI' AND purpose_code='pi_u2a_receiving'
    ORDER BY version_number DESC LIMIT 25
  ) r;

  SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',e.id,'registry_id',e.registry_id,'event_type',e.event_type,
    'from_status',e.from_status,'to_status',e.to_status,'actor_user_id',e.actor_user_id,
    'reason',e.reason,'evidence_reference',e.evidence_reference,
    'event_metadata',e.event_metadata,'created_at',e.created_at
  ) ORDER BY e.created_at DESC,e.id DESC),'[]'::jsonb)
  INTO v_events
  FROM (
    SELECT * FROM albukhr_security.global_receiving_wallet_registry_events
    WHERE network='mainnet' AND asset_code='PI'
    ORDER BY created_at DESC,id DESC LIMIT 100
  ) e;

  RETURN pg_catalog.jsonb_build_object(
    'success',true,'authorized',true,'read_only',true,'network','mainnet','actor_user_id',v_actor,
    'permissions',pg_catalog.jsonb_build_object(
      'can_submit',v_super_admin OR v_finance,
      'can_verify',v_super_admin OR v_custody_signer OR v_governance,
      'can_activate',v_super_admin OR v_governance,
      'can_retire',v_super_admin OR v_governance,
      'can_reject',v_super_admin OR v_governance,
      'is_super_admin',v_super_admin,'finance_treasury',v_finance,
      'governance',v_governance,'custody_signer',v_custody_signer,'risk_compliance',v_risk
    ),
    'registry_count',pg_catalog.jsonb_array_length(v_records),
    'records',v_records,'events',v_events,
    'message','Registry administration only. This workflow never changes payment gateways, project ledgers, custody balances or Pi funds.'
  );
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.submit_global_receiving_wallet_candidate_v1(
  p_wallet_address text,p_verification_method text,p_evidence_reference text,p_evidence_sha256 text,
  p_reason text,p_supersedes_registry_id uuid DEFAULT NULL,p_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid;
  v_version integer;
  v_id uuid;
  v_address text := pg_catalog.btrim(coalesce(p_wallet_address,''));
  v_method text := pg_catalog.btrim(coalesce(p_verification_method,''));
  v_evidence text := pg_catalog.btrim(coalesce(p_evidence_reference,''));
  v_reason text := pg_catalog.btrim(coalesce(p_reason,''));
  v_hash text := nullif(pg_catalog.btrim(coalesce(p_evidence_sha256,'')),'');
BEGIN
  v_actor := albukhr_security.require_global_receiving_wallet_actor_v1('submit');
  IF pg_catalog.length(v_address) NOT BETWEEN 8 AND 300
     OR pg_catalog.strpos(v_address,pg_catalog.chr(10))>0 OR pg_catalog.strpos(v_address,pg_catalog.chr(13))>0 THEN
    RAISE EXCEPTION 'A valid public Mainnet PI receiving address is required.' USING ERRCODE='22023';
  END IF;
  IF pg_catalog.length(v_method) NOT BETWEEN 3 AND 100
     OR pg_catalog.length(v_evidence) NOT BETWEEN 8 AND 1500
     OR pg_catalog.length(v_reason) NOT BETWEEN 8 AND 1500
     OR (v_hash IS NOT NULL AND v_hash !~ '^[0-9a-f]{64}$')
     OR pg_catalog.jsonb_typeof(coalesce(p_metadata,'{}'::jsonb))<>'object' THEN
    RAISE EXCEPTION 'Verification method, evidence reference, reason or metadata is invalid.' USING ERRCODE='22023';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('albukhr:mainnet:global_receiving_wallet:pi_u2a_receiving',0));
  IF p_supersedes_registry_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM albukhr_security.global_receiving_wallet_registry r
    WHERE r.id=p_supersedes_registry_id AND r.network='mainnet' AND r.asset_code='PI'
      AND r.purpose_code='pi_u2a_receiving' AND r.status IN ('retired','rejected')
  ) THEN RAISE EXCEPTION 'The superseded registry entry must be a retired or rejected Mainnet PI wallet version.' USING ERRCODE='22023'; END IF;
  SELECT coalesce(max(r.version_number),0)+1 INTO v_version
  FROM albukhr_security.global_receiving_wallet_registry r
  WHERE r.network='mainnet' AND r.asset_code='PI' AND r.purpose_code='pi_u2a_receiving';
  INSERT INTO albukhr_security.global_receiving_wallet_registry(
    network,asset_code,purpose_code,wallet_address,version_number,status,
    verification_method,evidence_reference,evidence_sha256,reason,submitted_by,supersedes_registry_id,metadata
  ) VALUES (
    'mainnet','PI','pi_u2a_receiving',v_address,v_version,'candidate',
    v_method,v_evidence,v_hash,v_reason,v_actor,p_supersedes_registry_id,coalesce(p_metadata,'{}'::jsonb)
  ) RETURNING id INTO v_id;
  RETURN pg_catalog.jsonb_build_object(
    'success',true,'network','mainnet','registry_id',v_id,'version_number',v_version,'status','candidate',
    'message','Mainnet receiving-wallet candidate submitted. It is not active and cannot authorize payment routing.'
  );
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.verify_global_receiving_wallet_candidate_v1(
  p_registry_id uuid,p_verification_reason text,p_verification_evidence_reference text
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE v_actor uuid; v_row albukhr_security.global_receiving_wallet_registry%rowtype;
BEGIN
  v_actor := albukhr_security.require_global_receiving_wallet_actor_v1('verify');
  IF p_registry_id IS NULL
     OR pg_catalog.length(pg_catalog.btrim(coalesce(p_verification_reason,''))) NOT BETWEEN 8 AND 1500
     OR pg_catalog.length(pg_catalog.btrim(coalesce(p_verification_evidence_reference,''))) NOT BETWEEN 8 AND 1500 THEN
    RAISE EXCEPTION 'Registry ID, independent verification reason and evidence reference are required.' USING ERRCODE='22023';
  END IF;
  SELECT * INTO v_row FROM albukhr_security.global_receiving_wallet_registry r
  WHERE r.id=p_registry_id AND r.network='mainnet' AND r.asset_code='PI' AND r.purpose_code='pi_u2a_receiving' FOR UPDATE;
  IF NOT FOUND OR v_row.status<>'candidate' THEN RAISE EXCEPTION 'Only an existing Mainnet wallet candidate may be verified.' USING ERRCODE='55000'; END IF;
  UPDATE albukhr_security.global_receiving_wallet_registry
  SET status='verified',verified_by=v_actor,verified_at=pg_catalog.statement_timestamp(),
      verification_reason=pg_catalog.btrim(p_verification_reason),
      verification_evidence_reference=pg_catalog.btrim(p_verification_evidence_reference)
  WHERE id=p_registry_id;
  RETURN pg_catalog.jsonb_build_object('success',true,'registry_id',p_registry_id,'status','verified',
    'message','Wallet candidate independently verified. Governance activation is still required.');
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.activate_global_receiving_wallet_candidate_v1(
  p_registry_id uuid,p_activation_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE v_actor uuid; v_row albukhr_security.global_receiving_wallet_registry%rowtype;
BEGIN
  v_actor := albukhr_security.require_global_receiving_wallet_actor_v1('activate');
  IF p_registry_id IS NULL OR pg_catalog.length(pg_catalog.btrim(coalesce(p_activation_reason,''))) NOT BETWEEN 8 AND 1500 THEN
    RAISE EXCEPTION 'Registry ID and Governance activation reason are required.' USING ERRCODE='22023';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('albukhr:mainnet:global_receiving_wallet:pi_u2a_receiving',0));
  SELECT * INTO v_row FROM albukhr_security.global_receiving_wallet_registry r
  WHERE r.id=p_registry_id AND r.network='mainnet' AND r.asset_code='PI' AND r.purpose_code='pi_u2a_receiving' FOR UPDATE;
  IF NOT FOUND OR v_row.status<>'verified' THEN RAISE EXCEPTION 'Only an independently verified Mainnet wallet candidate may be activated.' USING ERRCODE='55000'; END IF;
  IF EXISTS (SELECT 1 FROM albukhr_security.global_receiving_wallet_registry r
    WHERE r.network='mainnet' AND r.asset_code='PI' AND r.purpose_code='pi_u2a_receiving' AND r.status='active') THEN
    RAISE EXCEPTION 'An active Global Receiving Wallet already exists. Governance must retire it before activating a replacement.' USING ERRCODE='55000';
  END IF;
  UPDATE albukhr_security.global_receiving_wallet_registry
  SET status='active',activated_by=v_actor,activated_at=pg_catalog.statement_timestamp(),activation_reason=pg_catalog.btrim(p_activation_reason)
  WHERE id=p_registry_id;
  RETURN pg_catalog.jsonb_build_object('success',true,'registry_id',p_registry_id,'status','active',
    'message','Global Mainnet PI receiving wallet activated. This does not by itself enable payment gateways.');
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.retire_global_receiving_wallet_v1(p_registry_id uuid,p_retirement_reason text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE v_actor uuid;
BEGIN
  v_actor := albukhr_security.require_global_receiving_wallet_actor_v1('retire');
  IF p_registry_id IS NULL OR pg_catalog.length(pg_catalog.btrim(coalesce(p_retirement_reason,''))) NOT BETWEEN 8 AND 1500 THEN
    RAISE EXCEPTION 'Registry ID and Governance retirement reason are required.' USING ERRCODE='22023';
  END IF;
  UPDATE albukhr_security.global_receiving_wallet_registry
  SET status='retired',retired_by=v_actor,retired_at=pg_catalog.statement_timestamp(),retirement_reason=pg_catalog.btrim(p_retirement_reason)
  WHERE id=p_registry_id AND network='mainnet' AND asset_code='PI' AND purpose_code='pi_u2a_receiving' AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Only the currently active Mainnet receiving wallet may be retired.' USING ERRCODE='55000'; END IF;
  RETURN pg_catalog.jsonb_build_object('success',true,'registry_id',p_registry_id,'status','retired',
    'message','Global receiving-wallet version retired. Payment gateway settings have not been changed.');
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.reject_global_receiving_wallet_candidate_v1(p_registry_id uuid,p_rejection_reason text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE v_actor uuid;
BEGIN
  v_actor := albukhr_security.require_global_receiving_wallet_actor_v1('reject');
  IF p_registry_id IS NULL OR pg_catalog.length(pg_catalog.btrim(coalesce(p_rejection_reason,''))) NOT BETWEEN 8 AND 1500 THEN
    RAISE EXCEPTION 'Registry ID and Governance rejection reason are required.' USING ERRCODE='22023';
  END IF;
  UPDATE albukhr_security.global_receiving_wallet_registry
  SET status='rejected',rejected_by=v_actor,rejected_at=pg_catalog.statement_timestamp(),rejection_reason=pg_catalog.btrim(p_rejection_reason)
  WHERE id=p_registry_id AND network='mainnet' AND asset_code='PI' AND purpose_code='pi_u2a_receiving' AND status IN ('candidate','verified');
  IF NOT FOUND THEN RAISE EXCEPTION 'Only a candidate or verified Mainnet receiving-wallet version may be rejected.' USING ERRCODE='55000'; END IF;
  RETURN pg_catalog.jsonb_build_object('success',true,'registry_id',p_registry_id,'status','rejected',
    'message','Global receiving-wallet candidate rejected. No gateway configuration was changed.');
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.get_global_receiving_wallet_admin_workspace_v1() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION albukhr_security.get_global_receiving_wallet_admin_workspace_v1() TO authenticated;
REVOKE ALL ON FUNCTION albukhr_security.submit_global_receiving_wallet_candidate_v1(text,text,text,text,text,uuid,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION albukhr_security.submit_global_receiving_wallet_candidate_v1(text,text,text,text,text,uuid,jsonb) TO authenticated;
REVOKE ALL ON FUNCTION albukhr_security.verify_global_receiving_wallet_candidate_v1(uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION albukhr_security.verify_global_receiving_wallet_candidate_v1(uuid,text,text) TO authenticated;
REVOKE ALL ON FUNCTION albukhr_security.activate_global_receiving_wallet_candidate_v1(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION albukhr_security.activate_global_receiving_wallet_candidate_v1(uuid,text) TO authenticated;
REVOKE ALL ON FUNCTION albukhr_security.retire_global_receiving_wallet_v1(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION albukhr_security.retire_global_receiving_wallet_v1(uuid,text) TO authenticated;
REVOKE ALL ON FUNCTION albukhr_security.reject_global_receiving_wallet_candidate_v1(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION albukhr_security.reject_global_receiving_wallet_candidate_v1(uuid,text) TO authenticated;

COMMENT ON FUNCTION albukhr_security.get_global_receiving_wallet_admin_workspace_v1() IS
'AAL2 authenticated Mainnet wallet registry administration workspace with global finance/governance/custody role visibility. No direct table grants.';
COMMENT ON FUNCTION albukhr_security.submit_global_receiving_wallet_candidate_v1(text,text,text,text,text,uuid,jsonb) IS
'Submit a candidate Mainnet PI receiving-wallet address with evidence. Does not activate or configure any payment gateway.';
COMMENT ON FUNCTION albukhr_security.verify_global_receiving_wallet_candidate_v1(uuid,text,text) IS
'Independent global custody/governance verification of a candidate Mainnet PI receiving-wallet address. Submitter cannot verify own candidate.';
COMMENT ON FUNCTION albukhr_security.activate_global_receiving_wallet_candidate_v1(uuid,text) IS
'Global Governance activation of a verified Mainnet PI receiving-wallet version. A different user than submitter and verifier is required by the registry guard.';
COMMENT ON FUNCTION albukhr_security.retire_global_receiving_wallet_v1(uuid,text) IS
'Global Governance retirement of the currently active Mainnet PI receiving-wallet version. Does not change payment gateway settings.';
COMMENT ON FUNCTION albukhr_security.reject_global_receiving_wallet_candidate_v1(uuid,text) IS
'Global Governance rejection of a candidate or verified Mainnet PI receiving-wallet version.';
