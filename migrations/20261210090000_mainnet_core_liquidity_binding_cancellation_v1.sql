-- ALBUKHR Mainnet Core Liquidity: trusted cancellation of an immutable U2A binding.
-- Additive only: no payment, Treasury, project, stake, custody or reserve rows are created.
-- The trusted API must independently fetch and verify Pi's cancelled PaymentDTO first.

BEGIN;

DO $preflight$
BEGIN
  IF pg_catalog.to_regclass('albukhr_security.global_receiving_wallet_payment_bindings') IS NULL THEN
    RAISE EXCEPTION 'Core liquidity cancellation preflight failed: Mainnet global payment bindings table is missing.';
  END IF;

  IF pg_catalog.to_regprocedure(
    'albukhr_security.cancel_core_project_liquidity_payment_binding_v1(text,uuid,text,numeric)'
  ) IS NOT NULL THEN
    RAISE EXCEPTION 'Core liquidity cancellation RPC already exists; manual review is required.';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_trigger t
    WHERE t.tgrelid = 'albukhr_security.global_receiving_wallet_payment_bindings'::regclass
      AND t.tgname = 'global_receiving_wallet_payment_bindings_immutable'
      AND t.tgenabled = 'O'
  ) THEN
    RAISE EXCEPTION 'Core liquidity cancellation preflight failed: immutable binding lifecycle guard is not enabled.';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint c
    WHERE c.conrelid = 'albukhr_security.global_receiving_wallet_payment_bindings'::regclass
      AND c.conname = 'global_receiving_wallet_payment_bindings_state_ck'
      AND c.convalidated
      AND pg_catalog.pg_get_constraintdef(c.oid) ILIKE '%cancelled%'
  ) THEN
    RAISE EXCEPTION 'Core liquidity cancellation preflight failed: cancelled binding state is not allowed by a validated constraint.';
  END IF;

  IF NOT has_schema_privilege('service_role', 'albukhr_security', 'USAGE') THEN
    RAISE EXCEPTION 'Core liquidity cancellation preflight failed: trusted API role cannot use albukhr_security.';
  END IF;
END;
$preflight$;

CREATE FUNCTION albukhr_security.cancel_core_project_liquidity_payment_binding_v1(
  p_payment_id text,
  p_project_id uuid,
  p_payer_pi_uid text,
  p_amount numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_binding albukhr_security.global_receiving_wallet_payment_bindings%ROWTYPE;
  v_now timestamptz := pg_catalog.statement_timestamp();
BEGIN
  -- This function is callable only by the trusted Mainnet API, after it has
  -- independently fetched and verified the Pi Platform cancellation DTO.
  IF coalesce(auth.jwt()->>'role', '') <> 'service_role' THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'Trusted Mainnet Core liquidity cancellation gateway required.';
  END IF;

  IF nullif(pg_catalog.btrim(coalesce(p_payment_id, '')), '') IS NULL
     OR pg_catalog.length(pg_catalog.btrim(p_payment_id)) > 200
     OR p_project_id IS NULL
     OR nullif(pg_catalog.btrim(coalesce(p_payer_pi_uid, '')), '') IS NULL
     OR pg_catalog.length(pg_catalog.btrim(p_payer_pi_uid)) > 200
     OR p_amount IS NULL
     OR p_amount <= 0
     OR p_amount::text IN ('NaN', 'Infinity', '-Infinity')
  THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'Invalid Mainnet Core liquidity cancellation identity.';
  END IF;

  SELECT b.*
    INTO v_binding
  FROM albukhr_security.global_receiving_wallet_payment_bindings b
  WHERE b.network = 'mainnet'
    AND b.project_type = 'core'
    AND b.project_id = p_project_id
    AND b.payment_id = pg_catalog.btrim(p_payment_id)
    AND b.payer_pi_uid = pg_catalog.btrim(p_payer_pi_uid)
    AND b.amount = p_amount
    AND b.action = 'add_liquidity'
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN pg_catalog.jsonb_build_object(
      'success', true,
      'network', 'mainnet',
      'project_id', p_project_id,
      'payment_id', pg_catalog.btrim(p_payment_id),
      'state', 'not_bound',
      'cancelled', false,
      'idempotent', true
    );
  END IF;

  IF v_binding.state = 'cancelled' THEN
    RETURN pg_catalog.jsonb_build_object(
      'success', true,
      'network', 'mainnet',
      'project_id', v_binding.project_id,
      'payment_id', v_binding.payment_id,
      'state', 'cancelled',
      'cancelled', true,
      'idempotent', true
    );
  END IF;

  IF v_binding.state <> 'bound' THEN
    RAISE EXCEPTION USING
      ERRCODE = '55000',
      MESSAGE = 'A settled Core liquidity payment binding cannot be cancelled.';
  END IF;

  UPDATE albukhr_security.global_receiving_wallet_payment_bindings
  SET state = 'cancelled',
      updated_at = v_now
  WHERE id = v_binding.id
    AND state = 'bound';

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '40001',
      MESSAGE = 'Core liquidity payment binding changed during cancellation reconciliation.';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'success', true,
    'network', 'mainnet',
    'project_id', v_binding.project_id,
    'payment_id', v_binding.payment_id,
    'state', 'cancelled',
    'cancelled', true,
    'idempotent', false,
    'cancelled_at', v_now
  );
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.cancel_core_project_liquidity_payment_binding_v1(
  text, uuid, text, numeric
) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION albukhr_security.cancel_core_project_liquidity_payment_binding_v1(
  text, uuid, text, numeric
) TO service_role;

COMMENT ON FUNCTION albukhr_security.cancel_core_project_liquidity_payment_binding_v1(
  text, uuid, text, numeric
) IS 'Mainnet-only service-role RPC. Cancels only an exact bound Core add_liquidity payment binding after the trusted API verifies Pi Platform cancellation. Never cancels settled payments.';

COMMIT;
