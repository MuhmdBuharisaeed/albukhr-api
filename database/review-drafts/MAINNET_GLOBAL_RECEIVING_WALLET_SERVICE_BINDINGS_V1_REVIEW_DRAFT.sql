/*
 * ALBUKHR Mainnet — Global Pi U2A Receiving Wallet service resolver + payment binding
 * Status: REVIEW DRAFT — NOT APPLIED TO PRODUCTION
 * Scope: Mainnet PI U2A only. Additive objects in albukhr_security.
 *
 * Invariants:
 * - The active wallet comes only from the independently activated registry.
 * - The API binds a Pi payment ID to the registry row/version BEFORE Pi approval.
 * - Completion reads the existing binding; it must not silently bind to a newer wallet.
 * - A retired registry record remains readable through its already-created payment binding.
 * - No project ledger, project treasury, custody account, A2U payout or Testnet object is modified.
 * - Core/Internal/External project accounting stays independent; project_type + project_id
 *   are part of the immutable binding identity.
 *
 * This is a draft file. Generate the official migration with the Supabase CLI after review.
 */

CREATE TABLE IF NOT EXISTS albukhr_security.global_receiving_wallet_payment_bindings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  network text NOT NULL DEFAULT 'mainnet',
  payment_id text NOT NULL,
  project_type text NOT NULL,
  project_id uuid NOT NULL,
  payer_pi_uid text NOT NULL,
  amount numeric(30,9) NOT NULL,
  action text NOT NULL,
  registry_id uuid NOT NULL,
  registry_version integer NOT NULL,
  wallet_address text NOT NULL,
  state text NOT NULL DEFAULT 'bound',
  transaction_id text,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  settled_at timestamptz,
  CONSTRAINT global_receiving_wallet_payment_bindings_network_ck CHECK (network = 'mainnet'),
  CONSTRAINT global_receiving_wallet_payment_bindings_payment_id_ck CHECK (
    pg_catalog.length(pg_catalog.btrim(payment_id)) BETWEEN 1 AND 200
  ),
  CONSTRAINT global_receiving_wallet_payment_bindings_project_type_ck CHECK (
    project_type IN ('core', 'internal', 'external')
  ),
  CONSTRAINT global_receiving_wallet_payment_bindings_payer_ck CHECK (
    pg_catalog.length(pg_catalog.btrim(payer_pi_uid)) BETWEEN 1 AND 200
  ),
  CONSTRAINT global_receiving_wallet_payment_bindings_amount_ck CHECK (amount > 0),
  CONSTRAINT global_receiving_wallet_payment_bindings_action_ck CHECK (
    pg_catalog.length(pg_catalog.btrim(action)) BETWEEN 1 AND 100
  ),
  CONSTRAINT global_receiving_wallet_payment_bindings_registry_version_ck CHECK (registry_version > 0),
  CONSTRAINT global_receiving_wallet_payment_bindings_wallet_ck CHECK (
    wallet_address = pg_catalog.btrim(wallet_address)
    AND pg_catalog.length(wallet_address) BETWEEN 8 AND 300
    AND pg_catalog.strpos(wallet_address, pg_catalog.chr(10)) = 0
    AND pg_catalog.strpos(wallet_address, pg_catalog.chr(13)) = 0
  ),
  CONSTRAINT global_receiving_wallet_payment_bindings_state_ck CHECK (
    state IN ('bound', 'settled', 'cancelled')
  ),
  CONSTRAINT global_receiving_wallet_payment_bindings_metadata_ck CHECK (
    pg_catalog.jsonb_typeof(metadata) = 'object'
  ),
  CONSTRAINT global_receiving_wallet_payment_bindings_txid_ck CHECK (
    state <> 'settled' OR (transaction_id IS NOT NULL AND settled_at IS NOT NULL)
  ),
  CONSTRAINT global_receiving_wallet_payment_bindings_registry_fk
    FOREIGN KEY (registry_id)
    REFERENCES albukhr_security.global_receiving_wallet_registry(id)
    ON DELETE RESTRICT,
  CONSTRAINT global_receiving_wallet_payment_bindings_payment_uq UNIQUE (network, payment_id)
);

CREATE INDEX IF NOT EXISTS global_receiving_wallet_payment_bindings_project_idx
  ON albukhr_security.global_receiving_wallet_payment_bindings
    (network, project_type, project_id, created_at DESC);

CREATE INDEX IF NOT EXISTS global_receiving_wallet_payment_bindings_registry_idx
  ON albukhr_security.global_receiving_wallet_payment_bindings
    (registry_id, registry_version);

ALTER TABLE albukhr_security.global_receiving_wallet_payment_bindings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE albukhr_security.global_receiving_wallet_payment_bindings FROM PUBLIC, anon, authenticated, service_role;
GRANT USAGE ON SCHEMA albukhr_security TO service_role;

CREATE OR REPLACE FUNCTION albukhr_security.guard_global_receiving_wallet_payment_binding_v1()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  IF coalesce(auth.jwt()->>'role', '') <> 'service_role' THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Trusted service gateway required for payment-binding lifecycle changes.';
  END IF;

  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'Global receiving-wallet payment bindings cannot be deleted.';
  END IF;

  IF ROW(
    NEW.id, NEW.network, NEW.payment_id, NEW.project_type, NEW.project_id,
    NEW.payer_pi_uid, NEW.amount, NEW.action, NEW.registry_id,
    NEW.registry_version, NEW.wallet_address, NEW.metadata, NEW.created_at
  ) IS DISTINCT FROM ROW(
    OLD.id, OLD.network, OLD.payment_id, OLD.project_type, OLD.project_id,
    OLD.payer_pi_uid, OLD.amount, OLD.action, OLD.registry_id,
    OLD.registry_version, OLD.wallet_address, OLD.metadata, OLD.created_at
  ) THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'Payment binding identity is immutable.';
  END IF;

  IF OLD.state <> 'bound'
     OR NEW.state NOT IN ('settled', 'cancelled')
     OR NEW.updated_at < OLD.updated_at
  THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'Invalid global receiving-wallet payment-binding state transition.';
  END IF;

  IF NEW.state = 'settled'
     AND (nullif(pg_catalog.btrim(coalesce(NEW.transaction_id, '')), '') IS NULL OR NEW.settled_at IS NULL)
  THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'A settled payment binding requires a transaction ID and settlement timestamp.';
  END IF;

  IF NEW.state = 'cancelled'
     AND (NEW.transaction_id IS NOT NULL OR NEW.settled_at IS NOT NULL)
  THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'A cancelled payment binding cannot contain settlement evidence.';
  END IF;

  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.guard_global_receiving_wallet_payment_binding_v1() FROM PUBLIC, anon, authenticated;

CREATE TRIGGER global_receiving_wallet_payment_bindings_immutable
BEFORE UPDATE OR DELETE ON albukhr_security.global_receiving_wallet_payment_bindings
FOR EACH ROW
EXECUTE FUNCTION albukhr_security.guard_global_receiving_wallet_payment_binding_v1();

CREATE OR REPLACE FUNCTION albukhr_security.resolve_global_receiving_wallet_service_v1()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_registry albukhr_security.global_receiving_wallet_registry%ROWTYPE;
BEGIN
  IF coalesce(auth.jwt()->>'role', '') <> 'service_role' THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Trusted service gateway required.';
  END IF;

  SELECT * INTO v_registry
  FROM albukhr_security.global_receiving_wallet_registry r
  WHERE r.network = 'mainnet'
    AND r.asset_code = 'PI'
    AND r.purpose_code = 'pi_u2a_receiving'
    AND r.status = 'active'
  ORDER BY r.version_number DESC
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING errcode = 'P0002', message = 'No active Mainnet PI U2A receiving wallet is registered.';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'success', true,
    'network', 'mainnet',
    'asset_code', 'PI',
    'purpose_code', 'pi_u2a_receiving',
    'registry_id', v_registry.id,
    'wallet_address', v_registry.wallet_address,
    'version_number', v_registry.version_number,
    'status', 'active'
  );
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.bind_global_receiving_wallet_payment_v1(
  p_payment_id text,
  p_project_type text,
  p_project_id uuid,
  p_payer_pi_uid text,
  p_amount numeric,
  p_action text,
  p_registry_id uuid,
  p_registry_version integer,
  p_wallet_address text,
  p_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_existing albukhr_security.global_receiving_wallet_payment_bindings%ROWTYPE;
  v_registry albukhr_security.global_receiving_wallet_registry%ROWTYPE;
  v_inserted albukhr_security.global_receiving_wallet_payment_bindings%ROWTYPE;
  v_idempotent boolean := false;
  v_meta jsonb := coalesce(p_metadata, '{}'::jsonb);
BEGIN
  IF coalesce(auth.jwt()->>'role', '') <> 'service_role' THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Trusted service gateway required.';
  END IF;

  IF nullif(pg_catalog.btrim(coalesce(p_payment_id, '')), '') IS NULL
     OR pg_catalog.length(p_payment_id) > 200
     OR p_project_type IS NULL OR p_project_type NOT IN ('core', 'internal', 'external')
     OR p_project_id IS NULL
     OR nullif(pg_catalog.btrim(coalesce(p_payer_pi_uid, '')), '') IS NULL
     OR pg_catalog.length(p_payer_pi_uid) > 200
     OR p_amount IS NULL OR p_amount <= 0
     OR p_amount::text IN ('NaN', 'Infinity', '-Infinity')
     OR nullif(pg_catalog.btrim(coalesce(p_action, '')), '') IS NULL
     OR pg_catalog.length(p_action) > 100
     OR p_registry_id IS NULL OR p_registry_version IS NULL OR p_registry_version <= 0
     OR nullif(pg_catalog.btrim(coalesce(p_wallet_address, '')), '') IS NULL
     OR jsonb_typeof(v_meta) IS DISTINCT FROM 'object'
  THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'Invalid Mainnet global receiving-wallet payment binding input.';
  END IF;

  SELECT * INTO v_existing
  FROM albukhr_security.global_receiving_wallet_payment_bindings b
  WHERE b.network = 'mainnet' AND b.payment_id = pg_catalog.btrim(p_payment_id)
  FOR UPDATE;

  IF FOUND THEN
    IF v_existing.project_type <> p_project_type
       OR v_existing.project_id <> p_project_id
       OR v_existing.payer_pi_uid <> pg_catalog.btrim(p_payer_pi_uid)
       OR v_existing.amount <> p_amount
       OR v_existing.action <> pg_catalog.btrim(p_action)
       OR v_existing.registry_id <> p_registry_id
       OR v_existing.registry_version <> p_registry_version
       OR v_existing.wallet_address <> pg_catalog.btrim(p_wallet_address)
       OR v_existing.state = 'cancelled'
    THEN
      RAISE EXCEPTION USING errcode = '23505', message = 'Payment ID is already bound to different Mainnet payment data.';
    END IF;
    v_idempotent := true;
    RETURN pg_catalog.jsonb_build_object(
      'success', true, 'idempotent', true,
      'payment_id', v_existing.payment_id,
      'project_type', v_existing.project_type,
      'project_id', v_existing.project_id,
      'registry_id', v_existing.registry_id,
      'registry_version', v_existing.registry_version,
      'wallet_address', v_existing.wallet_address,
      'state', v_existing.state
    );
  END IF;

  SELECT * INTO v_registry
  FROM albukhr_security.global_receiving_wallet_registry r
  WHERE r.id = p_registry_id
    AND r.network = 'mainnet'
    AND r.asset_code = 'PI'
    AND r.purpose_code = 'pi_u2a_receiving'
    AND r.status = 'active'
    AND r.version_number = p_registry_version
    AND r.wallet_address = pg_catalog.btrim(p_wallet_address)
  FOR SHARE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'The supplied receiving-wallet registry version is not active or does not match the wallet address.';
  END IF;

  INSERT INTO albukhr_security.global_receiving_wallet_payment_bindings (
    network, payment_id, project_type, project_id, payer_pi_uid,
    amount, action, registry_id, registry_version, wallet_address, metadata
  ) VALUES (
    'mainnet', pg_catalog.btrim(p_payment_id), p_project_type, p_project_id,
    pg_catalog.btrim(p_payer_pi_uid), p_amount, pg_catalog.btrim(p_action),
    p_registry_id, p_registry_version, pg_catalog.btrim(p_wallet_address), v_meta
  )
  ON CONFLICT (network, payment_id) DO NOTHING
  RETURNING * INTO v_inserted;

  IF NOT FOUND THEN
    SELECT * INTO v_existing
    FROM albukhr_security.global_receiving_wallet_payment_bindings b
    WHERE b.network = 'mainnet' AND b.payment_id = pg_catalog.btrim(p_payment_id)
    FOR UPDATE;
    IF NOT FOUND
       OR v_existing.project_type <> p_project_type
       OR v_existing.project_id <> p_project_id
       OR v_existing.payer_pi_uid <> pg_catalog.btrim(p_payer_pi_uid)
       OR v_existing.amount <> p_amount
       OR v_existing.action <> pg_catalog.btrim(p_action)
       OR v_existing.registry_id <> p_registry_id
       OR v_existing.registry_version <> p_registry_version
       OR v_existing.wallet_address <> pg_catalog.btrim(p_wallet_address)
       OR v_existing.state = 'cancelled'
    THEN
      RAISE EXCEPTION USING errcode = '23505', message = 'Concurrent payment binding created with different data.';
    END IF;
    v_inserted := v_existing;
    v_idempotent := true;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'success', true,
    'idempotent', v_idempotent,
    'payment_id', v_inserted.payment_id,
    'project_type', v_inserted.project_type,
    'project_id', v_inserted.project_id,
    'registry_id', v_inserted.registry_id,
    'registry_version', v_inserted.registry_version,
    'wallet_address', v_inserted.wallet_address,
    'state', v_inserted.state
  );
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.get_global_receiving_wallet_payment_binding_v1(
  p_payment_id text,
  p_project_type text,
  p_project_id uuid,
  p_payer_pi_uid text,
  p_amount numeric,
  p_action text
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_binding albukhr_security.global_receiving_wallet_payment_bindings%ROWTYPE;
BEGIN
  IF coalesce(auth.jwt()->>'role', '') <> 'service_role' THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Trusted service gateway required.';
  END IF;

  SELECT * INTO v_binding
  FROM albukhr_security.global_receiving_wallet_payment_bindings b
  WHERE b.network = 'mainnet'
    AND b.payment_id = pg_catalog.btrim(coalesce(p_payment_id, ''))
    AND b.project_type = p_project_type
    AND b.project_id = p_project_id
    AND b.payer_pi_uid = pg_catalog.btrim(coalesce(p_payer_pi_uid, ''))
    AND b.amount = p_amount
    AND b.action = pg_catalog.btrim(coalesce(p_action, ''))
    AND b.state IN ('bound', 'settled')
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING errcode = 'P0002', message = 'A matching Mainnet payment-to-wallet binding was not found.';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'success', true,
    'network', v_binding.network,
    'payment_id', v_binding.payment_id,
    'project_type', v_binding.project_type,
    'project_id', v_binding.project_id,
    'payer_pi_uid', v_binding.payer_pi_uid,
    'amount', v_binding.amount,
    'action', v_binding.action,
    'registry_id', v_binding.registry_id,
    'registry_version', v_binding.registry_version,
    'wallet_address', v_binding.wallet_address,
    'state', v_binding.state,
    'transaction_id', v_binding.transaction_id
  );
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.resolve_global_receiving_wallet_service_v1() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION albukhr_security.bind_global_receiving_wallet_payment_v1(text,text,uuid,text,numeric,text,uuid,integer,text,jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION albukhr_security.get_global_receiving_wallet_payment_binding_v1(text,text,uuid,text,numeric,text) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION albukhr_security.resolve_global_receiving_wallet_service_v1() TO service_role;
GRANT EXECUTE ON FUNCTION albukhr_security.bind_global_receiving_wallet_payment_v1(text,text,uuid,text,numeric,text,uuid,integer,text,jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION albukhr_security.get_global_receiving_wallet_payment_binding_v1(text,text,uuid,text,numeric,text) TO service_role;
