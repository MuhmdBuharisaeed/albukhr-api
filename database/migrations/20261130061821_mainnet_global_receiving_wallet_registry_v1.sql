-- ALBUKHR Mainnet Global Receiving Wallet Registry v1
-- Applied migration: 20261130061821
-- Additive, Mainnet-only foundation. No wallet is seeded or activated.
-- Does not change payment gateways, settlement RPCs, project ledgers,
-- custody accounts, project state, or Testnet.

CREATE TABLE albukhr_security.global_receiving_wallet_registry (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  network text NOT NULL DEFAULT 'mainnet',
  asset_code text NOT NULL DEFAULT 'PI',
  purpose_code text NOT NULL DEFAULT 'pi_u2a_receiving',
  wallet_address text NOT NULL,
  version_number integer NOT NULL,
  status text NOT NULL DEFAULT 'candidate',
  verification_method text NOT NULL,
  evidence_reference text NOT NULL,
  evidence_sha256 text,
  reason text NOT NULL,
  submitted_by uuid NOT NULL REFERENCES albukhr_security.admin_users(user_id) ON DELETE RESTRICT,
  submitted_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  verified_by uuid REFERENCES albukhr_security.admin_users(user_id) ON DELETE RESTRICT,
  verified_at timestamptz,
  verification_reason text,
  verification_evidence_reference text,
  activated_by uuid REFERENCES albukhr_security.admin_users(user_id) ON DELETE RESTRICT,
  activated_at timestamptz,
  activation_reason text,
  retired_by uuid REFERENCES albukhr_security.admin_users(user_id) ON DELETE RESTRICT,
  retired_at timestamptz,
  retirement_reason text,
  rejected_by uuid REFERENCES albukhr_security.admin_users(user_id) ON DELETE RESTRICT,
  rejected_at timestamptz,
  rejection_reason text,
  supersedes_registry_id uuid,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  CONSTRAINT global_receiving_wallet_registry_network_ck CHECK (network = 'mainnet'),
  CONSTRAINT global_receiving_wallet_registry_asset_ck CHECK (asset_code = 'PI'),
  CONSTRAINT global_receiving_wallet_registry_purpose_ck CHECK (purpose_code = 'pi_u2a_receiving'),
  CONSTRAINT global_receiving_wallet_registry_address_ck CHECK (
    wallet_address = pg_catalog.btrim(wallet_address)
    AND pg_catalog.length(wallet_address) BETWEEN 8 AND 300
    AND pg_catalog.strpos(wallet_address, pg_catalog.chr(10)) = 0
    AND pg_catalog.strpos(wallet_address, pg_catalog.chr(13)) = 0
  ),
  CONSTRAINT global_receiving_wallet_registry_version_ck CHECK (version_number > 0),
  CONSTRAINT global_receiving_wallet_registry_status_ck CHECK (
    status IN ('candidate', 'verified', 'active', 'retired', 'rejected')
  ),
  CONSTRAINT global_receiving_wallet_registry_method_ck CHECK (
    pg_catalog.length(pg_catalog.btrim(verification_method)) BETWEEN 3 AND 100
  ),
  CONSTRAINT global_receiving_wallet_registry_evidence_ck CHECK (
    pg_catalog.length(pg_catalog.btrim(evidence_reference)) BETWEEN 8 AND 1500
  ),
  CONSTRAINT global_receiving_wallet_registry_evidence_hash_ck CHECK (
    evidence_sha256 IS NULL OR evidence_sha256 ~ '^[0-9a-f]{64}$'
  ),
  CONSTRAINT global_receiving_wallet_registry_reason_ck CHECK (
    pg_catalog.length(pg_catalog.btrim(reason)) BETWEEN 8 AND 1500
  ),
  CONSTRAINT global_receiving_wallet_registry_metadata_ck CHECK (
    pg_catalog.jsonb_typeof(metadata) = 'object'
  ),
  CONSTRAINT global_receiving_wallet_registry_verified_ck CHECK (
    status NOT IN ('verified', 'active', 'retired')
    OR (
      verified_by IS NOT NULL
      AND verified_at IS NOT NULL
      AND verified_by <> submitted_by
      AND verification_reason IS NOT NULL
      AND pg_catalog.length(pg_catalog.btrim(verification_reason)) BETWEEN 8 AND 1500
      AND verification_evidence_reference IS NOT NULL
      AND pg_catalog.length(pg_catalog.btrim(verification_evidence_reference)) BETWEEN 8 AND 1500
    )
  ),
  CONSTRAINT global_receiving_wallet_registry_activated_ck CHECK (
    status NOT IN ('active', 'retired')
    OR (
      activated_by IS NOT NULL
      AND activated_at IS NOT NULL
      AND activated_by <> submitted_by
      AND activated_by <> verified_by
      AND activation_reason IS NOT NULL
      AND pg_catalog.length(pg_catalog.btrim(activation_reason)) BETWEEN 8 AND 1500
    )
  ),
  CONSTRAINT global_receiving_wallet_registry_retired_ck CHECK (
    status <> 'retired'
    OR (
      retired_by IS NOT NULL
      AND retired_at IS NOT NULL
      AND retirement_reason IS NOT NULL
      AND pg_catalog.length(pg_catalog.btrim(retirement_reason)) BETWEEN 8 AND 1500
    )
  ),
  CONSTRAINT global_receiving_wallet_registry_rejected_ck CHECK (
    status <> 'rejected'
    OR (
      rejected_by IS NOT NULL
      AND rejected_at IS NOT NULL
      AND rejection_reason IS NOT NULL
      AND pg_catalog.length(pg_catalog.btrim(rejection_reason)) BETWEEN 8 AND 1500
    )
  ),
  CONSTRAINT global_receiving_wallet_registry_version_uq UNIQUE (
    network, asset_code, purpose_code, version_number
  ),
  CONSTRAINT global_receiving_wallet_registry_identity_uq UNIQUE (
    id, network, asset_code, purpose_code
  ),
  CONSTRAINT global_receiving_wallet_registry_supersedes_fk
    FOREIGN KEY (supersedes_registry_id, network, asset_code, purpose_code)
    REFERENCES albukhr_security.global_receiving_wallet_registry (
      id, network, asset_code, purpose_code
    ) ON DELETE RESTRICT,
  CONSTRAINT global_receiving_wallet_registry_not_self_supersede_ck
    CHECK (supersedes_registry_id IS NULL OR supersedes_registry_id <> id)
);

COMMENT ON TABLE albukhr_security.global_receiving_wallet_registry IS
  'Mainnet-only versioned registry for ALBUKHR primary Pi U2A receiving address. Registry entries are governance evidence, not a project balance or custody reserve. No entry is active until independently verified and approved.';

CREATE UNIQUE INDEX global_receiving_wallet_registry_one_active_uq
  ON albukhr_security.global_receiving_wallet_registry (network, asset_code, purpose_code)
  WHERE status = 'active';

CREATE INDEX global_receiving_wallet_registry_latest_idx
  ON albukhr_security.global_receiving_wallet_registry (
    network, asset_code, purpose_code, version_number DESC
  );

CREATE TABLE albukhr_security.global_receiving_wallet_registry_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  registry_id uuid NOT NULL REFERENCES albukhr_security.global_receiving_wallet_registry(id) ON DELETE RESTRICT,
  network text NOT NULL DEFAULT 'mainnet',
  asset_code text NOT NULL DEFAULT 'PI',
  event_type text NOT NULL,
  from_status text,
  to_status text NOT NULL,
  actor_user_id uuid NOT NULL REFERENCES albukhr_security.admin_users(user_id) ON DELETE RESTRICT,
  reason text NOT NULL,
  evidence_reference text,
  event_metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT global_receiving_wallet_registry_events_network_ck CHECK (network = 'mainnet'),
  CONSTRAINT global_receiving_wallet_registry_events_asset_ck CHECK (asset_code = 'PI'),
  CONSTRAINT global_receiving_wallet_registry_events_type_ck CHECK (
    event_type IN ('submitted', 'verified', 'activated', 'retired', 'rejected')
  ),
  CONSTRAINT global_receiving_wallet_registry_events_status_ck CHECK (
    to_status IN ('candidate', 'verified', 'active', 'retired', 'rejected')
    AND (from_status IS NULL OR from_status IN ('candidate', 'verified', 'active', 'retired', 'rejected'))
  ),
  CONSTRAINT global_receiving_wallet_registry_events_reason_ck CHECK (
    pg_catalog.length(pg_catalog.btrim(reason)) BETWEEN 3 AND 1500
  ),
  CONSTRAINT global_receiving_wallet_registry_events_metadata_ck CHECK (
    pg_catalog.jsonb_typeof(event_metadata) = 'object'
  )
);

CREATE INDEX global_receiving_wallet_registry_events_latest_idx
  ON albukhr_security.global_receiving_wallet_registry_events (registry_id, created_at DESC, id DESC);

COMMENT ON TABLE albukhr_security.global_receiving_wallet_registry_events IS
  'Append-only Mainnet audit trail for global receiving-wallet registry submissions, independent verification, activation, retirement and rejection.';

CREATE OR REPLACE FUNCTION albukhr_security.reject_global_receiving_wallet_event_mutation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  RAISE EXCEPTION 'Global receiving-wallet registry events are append-only.'
    USING ERRCODE = '55000';
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.reject_global_receiving_wallet_event_mutation() FROM PUBLIC, anon, authenticated;

CREATE TRIGGER global_receiving_wallet_registry_events_append_only
BEFORE UPDATE OR DELETE ON albukhr_security.global_receiving_wallet_registry_events
FOR EACH ROW
EXECUTE FUNCTION albukhr_security.reject_global_receiving_wallet_event_mutation();

CREATE OR REPLACE FUNCTION albukhr_security.guard_global_receiving_wallet_registry()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_is_super_admin boolean := false;
  v_has_global_finance boolean := false;
  v_has_global_governance boolean := false;
  v_has_global_custody_signer boolean := false;
BEGIN
  IF v_actor IS NULL
     OR coalesce(auth.jwt()->>'aal', 'aal1') <> 'aal2'
     OR NOT EXISTS (
       SELECT 1
       FROM albukhr_security.admin_users au
       WHERE au.user_id = v_actor
         AND au.status::text = 'active'
         AND au.mfa_required = true
     )
  THEN
    RAISE EXCEPTION 'Active Mainnet Admin with AAL2 is required for registry changes.'
      USING ERRCODE = '42501';
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM albukhr_security.admin_role_assignments ara
    WHERE ara.user_id = v_actor
      AND ara.role = 'super_admin'::albukhr_security.admin_role
      AND ara.active = true
      AND ara.revoked_at IS NULL
  ) INTO v_is_super_admin;

  v_has_global_finance := albukhr_security.has_financial_control_role('finance_treasury', v_actor, NULL);
  v_has_global_governance := albukhr_security.has_financial_control_role('governance', v_actor, NULL);
  v_has_global_custody_signer := albukhr_security.has_financial_control_role('custody_signer', v_actor, NULL);

  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'candidate'
       OR NEW.submitted_by <> v_actor
       OR NEW.version_number <> (
         SELECT coalesce(max(r.version_number), 0) + 1
         FROM albukhr_security.global_receiving_wallet_registry r
         WHERE r.network = NEW.network
           AND r.asset_code = NEW.asset_code
           AND r.purpose_code = NEW.purpose_code
       )
       OR (NOT v_is_super_admin AND NOT v_has_global_finance)
    THEN
      RAISE EXCEPTION 'Only a Super Admin or global Finance/Treasury role may submit the next Mainnet receiving-wallet candidate.'
        USING ERRCODE = '42501';
    END IF;

    INSERT INTO albukhr_security.global_receiving_wallet_registry_events (
      registry_id, network, asset_code, event_type, from_status, to_status,
      actor_user_id, reason, evidence_reference, event_metadata
    ) VALUES (
      NEW.id, NEW.network, NEW.asset_code, 'submitted', NULL, NEW.status,
      v_actor, NEW.reason, NEW.evidence_reference,
      pg_catalog.jsonb_build_object('version_number', NEW.version_number)
    );

    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'Global receiving-wallet registry entries cannot be deleted; retire or reject them.'
      USING ERRCODE = '55000';
  END IF;

  IF ROW(
    NEW.id, NEW.network, NEW.asset_code, NEW.purpose_code, NEW.wallet_address,
    NEW.version_number, NEW.verification_method, NEW.evidence_reference,
    NEW.evidence_sha256, NEW.reason, NEW.submitted_by, NEW.submitted_at,
    NEW.supersedes_registry_id, NEW.metadata
  ) IS DISTINCT FROM ROW(
    OLD.id, OLD.network, OLD.asset_code, OLD.purpose_code, OLD.wallet_address,
    OLD.version_number, OLD.verification_method, OLD.evidence_reference,
    OLD.evidence_sha256, OLD.reason, OLD.submitted_by, OLD.submitted_at,
    OLD.supersedes_registry_id, OLD.metadata
  ) THEN
    RAISE EXCEPTION 'Receiving-wallet candidate identity and evidence are immutable; submit a new version instead.'
      USING ERRCODE = '55000';
  END IF;

  IF NEW.status = OLD.status THEN
    RAISE EXCEPTION 'Only an approved registry lifecycle transition may update a receiving-wallet entry.'
      USING ERRCODE = '55000';
  END IF;

  IF OLD.status = 'candidate' AND NEW.status = 'verified' THEN
    IF NEW.verified_by <> v_actor
       OR NEW.verified_at IS NULL
       OR NEW.verified_by = NEW.submitted_by
       OR NEW.verification_reason IS NULL
       OR pg_catalog.length(pg_catalog.btrim(NEW.verification_reason)) < 8
       OR NEW.verification_evidence_reference IS NULL
       OR pg_catalog.length(pg_catalog.btrim(NEW.verification_evidence_reference)) < 8
       OR (NOT v_is_super_admin AND NOT v_has_global_custody_signer AND NOT v_has_global_governance)
    THEN
      RAISE EXCEPTION 'Independent global custody/governance verification is required.'
        USING ERRCODE = '42501';
    END IF;
    INSERT INTO albukhr_security.global_receiving_wallet_registry_events (
      registry_id, network, asset_code, event_type, from_status, to_status,
      actor_user_id, reason, evidence_reference, event_metadata
    ) VALUES (
      OLD.id, OLD.network, OLD.asset_code, 'verified', OLD.status, NEW.status,
      v_actor, NEW.verification_reason, NEW.verification_evidence_reference,
      pg_catalog.jsonb_build_object('evidence_sha256', OLD.evidence_sha256)
    );
    RETURN NEW;
  END IF;

  IF OLD.status = 'verified' AND NEW.status = 'active' THEN
    IF NEW.activated_by <> v_actor
       OR NEW.activated_at IS NULL
       OR NEW.activated_by = NEW.submitted_by
       OR NEW.activated_by = NEW.verified_by
       OR NEW.activation_reason IS NULL
       OR pg_catalog.length(pg_catalog.btrim(NEW.activation_reason)) < 8
       OR (NOT v_is_super_admin AND NOT v_has_global_governance)
    THEN
      RAISE EXCEPTION 'Independent global Governance approval is required to activate a receiving wallet.'
        USING ERRCODE = '42501';
    END IF;
    INSERT INTO albukhr_security.global_receiving_wallet_registry_events (
      registry_id, network, asset_code, event_type, from_status, to_status,
      actor_user_id, reason, evidence_reference, event_metadata
    ) VALUES (
      OLD.id, OLD.network, OLD.asset_code, 'activated', OLD.status, NEW.status,
      v_actor, NEW.activation_reason, NEW.verification_evidence_reference,
      pg_catalog.jsonb_build_object('version_number', NEW.version_number)
    );
    RETURN NEW;
  END IF;

  IF OLD.status = 'active' AND NEW.status = 'retired' THEN
    IF NEW.retired_by <> v_actor
       OR NEW.retired_at IS NULL
       OR NEW.retirement_reason IS NULL
       OR pg_catalog.length(pg_catalog.btrim(NEW.retirement_reason)) < 8
       OR (NOT v_is_super_admin AND NOT v_has_global_governance)
    THEN
      RAISE EXCEPTION 'Global Governance approval is required to retire an active receiving wallet.'
        USING ERRCODE = '42501';
    END IF;
    INSERT INTO albukhr_security.global_receiving_wallet_registry_events (
      registry_id, network, asset_code, event_type, from_status, to_status,
      actor_user_id, reason, evidence_reference, event_metadata
    ) VALUES (
      OLD.id, OLD.network, OLD.asset_code, 'retired', OLD.status, NEW.status,
      v_actor, NEW.retirement_reason, NEW.verification_evidence_reference,
      pg_catalog.jsonb_build_object('version_number', NEW.version_number)
    );
    RETURN NEW;
  END IF;

  IF OLD.status IN ('candidate', 'verified') AND NEW.status = 'rejected' THEN
    IF NEW.rejected_by <> v_actor
       OR NEW.rejected_at IS NULL
       OR NEW.rejection_reason IS NULL
       OR pg_catalog.length(pg_catalog.btrim(NEW.rejection_reason)) < 8
       OR (NOT v_is_super_admin AND NOT v_has_global_governance)
    THEN
      RAISE EXCEPTION 'Global Governance review is required to reject a receiving-wallet candidate.'
        USING ERRCODE = '42501';
    END IF;
    INSERT INTO albukhr_security.global_receiving_wallet_registry_events (
      registry_id, network, asset_code, event_type, from_status, to_status,
      actor_user_id, reason, evidence_reference, event_metadata
    ) VALUES (
      OLD.id, OLD.network, OLD.asset_code, 'rejected', OLD.status, NEW.status,
      v_actor, NEW.rejection_reason, OLD.evidence_reference,
      pg_catalog.jsonb_build_object('version_number', OLD.version_number)
    );
    RETURN NEW;
  END IF;

  RAISE EXCEPTION 'Invalid receiving-wallet registry status transition: % -> %.', OLD.status, NEW.status
    USING ERRCODE = '55000';
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.guard_global_receiving_wallet_registry() FROM PUBLIC, anon, authenticated;

CREATE TRIGGER global_receiving_wallet_registry_lifecycle_guard
BEFORE INSERT OR UPDATE OR DELETE ON albukhr_security.global_receiving_wallet_registry
FOR EACH ROW
EXECUTE FUNCTION albukhr_security.guard_global_receiving_wallet_registry();

ALTER TABLE albukhr_security.global_receiving_wallet_registry ENABLE ROW LEVEL SECURITY;
ALTER TABLE albukhr_security.global_receiving_wallet_registry FORCE ROW LEVEL SECURITY;
ALTER TABLE albukhr_security.global_receiving_wallet_registry_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE albukhr_security.global_receiving_wallet_registry_events FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE albukhr_security.global_receiving_wallet_registry FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE albukhr_security.global_receiving_wallet_registry_events FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION albukhr_security.get_global_receiving_wallet_registry_status_v1()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_is_super_admin boolean := false;
  v_active albukhr_security.global_receiving_wallet_registry%rowtype;
  v_latest albukhr_security.global_receiving_wallet_registry%rowtype;
  v_has_active boolean := false;
  v_has_latest boolean := false;
BEGIN
  IF v_actor IS NULL
     OR coalesce(auth.jwt()->>'aal', 'aal1') <> 'aal2'
     OR NOT EXISTS (
       SELECT 1
       FROM albukhr_security.admin_users au
       WHERE au.user_id = v_actor
         AND au.status::text = 'active'
         AND au.mfa_required = true
     )
  THEN
    RETURN pg_catalog.jsonb_build_object(
      'success', false, 'authorized', false, 'read_only', true,
      'network', 'mainnet',
      'message', 'Active Mainnet Admin with mandatory AAL2 assurance is required.'
    );
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM albukhr_security.admin_role_assignments ara
    WHERE ara.user_id = v_actor
      AND ara.role = 'super_admin'::albukhr_security.admin_role
      AND ara.active = true AND ara.revoked_at IS NULL
  ) INTO v_is_super_admin;

  IF NOT v_is_super_admin
     AND NOT albukhr_security.has_financial_control_role('finance_treasury', v_actor, NULL)
     AND NOT albukhr_security.has_financial_control_role('risk_compliance', v_actor, NULL)
     AND NOT albukhr_security.has_financial_control_role('governance', v_actor, NULL)
     AND NOT albukhr_security.has_financial_control_role('custody_signer', v_actor, NULL)
  THEN
    RETURN pg_catalog.jsonb_build_object(
      'success', false, 'authorized', false, 'read_only', true,
      'network', 'mainnet',
      'message', 'Global financial-control scope or Super Admin read authority is required for the receiving-wallet registry.'
    );
  END IF;

  SELECT * INTO v_active
  FROM albukhr_security.global_receiving_wallet_registry r
  WHERE r.network = 'mainnet' AND r.asset_code = 'PI'
    AND r.purpose_code = 'pi_u2a_receiving' AND r.status = 'active'
  ORDER BY r.version_number DESC LIMIT 1;
  v_has_active := FOUND;

  SELECT * INTO v_latest
  FROM albukhr_security.global_receiving_wallet_registry r
  WHERE r.network = 'mainnet' AND r.asset_code = 'PI'
    AND r.purpose_code = 'pi_u2a_receiving'
  ORDER BY r.version_number DESC LIMIT 1;
  v_has_latest := FOUND;

  IF v_has_active THEN
    RETURN pg_catalog.jsonb_build_object(
      'success', true, 'authorized', true, 'read_only', true,
      'network', 'mainnet', 'state', 'verified',
      'registry', 'global_receiving_wallet_registry_v1',
      'status', 'active', 'wallet_address', v_active.wallet_address,
      'version_number', v_active.version_number,
      'verified_at', v_active.verified_at, 'activated_at', v_active.activated_at,
      'message', 'The Mainnet global PI receiving wallet has an active, independently verified registry record.'
    );
  END IF;

  IF v_has_latest THEN
    RETURN pg_catalog.jsonb_build_object(
      'success', true, 'authorized', true, 'read_only', true,
      'network', 'mainnet', 'state', 'not_verified_in_stage_1a',
      'registry', 'global_receiving_wallet_registry_v1',
      'status', v_latest.status, 'wallet_address', NULL,
      'version_number', v_latest.version_number,
      'message', CASE v_latest.status
        WHEN 'candidate' THEN 'A Mainnet receiving-wallet candidate is registered but is not independently verified or active.'
        WHEN 'verified' THEN 'The receiving-wallet candidate has been verified but is not yet activated by an independent Governance approver.'
        WHEN 'rejected' THEN 'The latest receiving-wallet candidate was rejected. A new version is required.'
        WHEN 'retired' THEN 'The latest receiving-wallet record is retired. A new verified version is required.'
        ELSE 'No active Mainnet global receiving wallet is available.'
      END
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'success', true, 'authorized', true, 'read_only', true,
    'network', 'mainnet', 'state', 'not_verified_in_stage_1a',
    'registry', 'global_receiving_wallet_registry_v1',
    'status', 'not_registered', 'wallet_address', NULL,
    'version_number', NULL,
    'message', 'The global receiving-wallet registry is installed, but no Mainnet PI receiving-wallet candidate has been registered, independently verified and activated.'
  );
END;
$function$;

COMMENT ON FUNCTION albukhr_security.get_global_receiving_wallet_registry_status_v1() IS
  'Read-only Mainnet PI receiving-wallet registry status for active AAL2 admins with Super Admin or global financial-control authority. No wallet can be used unless its registry status is active.';

REVOKE ALL ON FUNCTION albukhr_security.get_global_receiving_wallet_registry_status_v1() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION albukhr_security.get_global_receiving_wallet_registry_status_v1() TO authenticated;

DO $patch$
DECLARE
  v_definition text;
  v_old_wallet_block text := $old$
    'global_receiving_wallet', pg_catalog.jsonb_build_object(
      'state', 'not_verified_in_stage_1a',
      'wallet_address', NULL,
      'registry', 'not_yet_implemented',
      'message', 'Stage 1A does not select, register, or activate a receiving wallet. Existing gateway configuration must be reconciled in a later controlled stage.'
    ),
$old$;
  v_new_wallet_block text := $new$
    'global_receiving_wallet', albukhr_security.get_global_receiving_wallet_registry_status_v1(),
$new$;
  v_old_warning text := 'A single Global Receiving Wallet is a target architecture only; it is not configured or verified by this read-only release.';
  v_new_warning text := 'The Global Receiving Wallet may be used by payment gateways only when its Mainnet registry record is active and independently verified.';
BEGIN
  v_definition := pg_catalog.pg_get_functiondef(
    'albukhr_security.get_global_treasury_workspace_v1()'::regprocedure
  );
  IF pg_catalog.strpos(v_definition, v_old_wallet_block) = 0 THEN
    RAISE EXCEPTION 'Stage 1A Global Treasury RPC wallet block did not match the reviewed baseline; aborting Stage 1C patch.';
  END IF;
  v_definition := pg_catalog.replace(v_definition, v_old_wallet_block, v_new_wallet_block);
  IF pg_catalog.strpos(v_definition, v_old_warning) = 0 THEN
    RAISE EXCEPTION 'Stage 1A Global Treasury RPC warning did not match the reviewed baseline; aborting Stage 1C patch.';
  END IF;
  v_definition := pg_catalog.replace(v_definition, v_old_warning, v_new_warning);
  EXECUTE v_definition;
END;
$patch$;

REVOKE ALL ON FUNCTION albukhr_security.get_global_treasury_workspace_v1() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION albukhr_security.get_global_treasury_workspace_v1() TO authenticated;

COMMENT ON FUNCTION albukhr_security.get_global_treasury_workspace_v1() IS
  'Read-only Mainnet Global Treasury workspace. Project ledger isolation is preserved; global receiving-wallet state is sourced from the versioned Mainnet registry.';
