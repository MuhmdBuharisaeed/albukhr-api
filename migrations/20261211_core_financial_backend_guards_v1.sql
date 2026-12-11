-- ALBUKHR Core Financial Backend Guards v1.0
-- IMPLEMENTATION CANDIDATE ONLY — NOT APPROVED FOR LIVE EXECUTION.
-- Target: Mainnet Supabase ribpntyqdleytsyktdfb.
-- Scope: Core Slots 1–7 only. No Testnet, Internal, External or project-owner data changes.
-- This migration is additive except for source-matched hardening of existing Core liquidity RPCs.
-- All financial route gates must remain closed after applying this migration.

BEGIN;

DO $preflight$
DECLARE
  v_settlement regprocedure := pg_catalog.to_regprocedure(
    'public.settle_project_liquidity_payment(uuid,text,text,numeric,text,text,text,uuid,jsonb)'
  );
  v_cancel regprocedure := pg_catalog.to_regprocedure(
    'albukhr_security.cancel_core_project_liquidity_payment_binding_v1(text,uuid,text,numeric)'
  );
  v_bind regprocedure := pg_catalog.to_regprocedure(
    'albukhr_security.bind_global_receiving_wallet_payment_v1(text,text,uuid,text,numeric,text,uuid,integer,text,jsonb)'
  );
BEGIN
  IF v_settlement IS NULL OR v_cancel IS NULL OR v_bind IS NULL THEN
    RAISE EXCEPTION 'Core Financial WP2 preflight failed: one or more source RPC signatures differ. No migration should proceed.';
  END IF;
  IF pg_catalog.to_regclass('albukhr_security.core_liquidity_capacity_reservations') IS NOT NULL THEN
    RAISE EXCEPTION 'Core liquidity capacity reservation table already exists. Re-audit before applying this candidate.';
  END IF;
  IF pg_catalog.to_regprocedure('albukhr_security.reserve_core_liquidity_capacity_v1(text,uuid,text,numeric,uuid,integer,text,jsonb)') IS NOT NULL
     OR pg_catalog.to_regprocedure('albukhr_security.get_core_withdrawal_review_queue_v1(uuid)') IS NOT NULL
     OR pg_catalog.to_regprocedure('albukhr_security.review_core_withdrawal_request_v1(uuid,text,text)') IS NOT NULL THEN
    RAISE EXCEPTION 'One or more proposed WP2 RPC signatures already exist. Re-audit before applying this candidate.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p WHERE p.oid=v_settlement AND p.prosecdef
  ) OR NOT EXISTS (
    SELECT 1 FROM pg_proc p WHERE p.oid=v_cancel AND p.prosecdef
  ) OR NOT EXISTS (
    SELECT 1 FROM pg_proc p WHERE p.oid=v_bind AND p.prosecdef
  ) THEN
    RAISE EXCEPTION 'Expected SECURITY DEFINER source contract does not match. No migration should proceed.';
  END IF;
END;
$preflight$;

-- 1. Capacity reservations are not a second liquidity ledger. Only the existing
-- project_liquidity_payments + project_treasury settlement records credit Pi.
CREATE TABLE albukhr_security.core_liquidity_capacity_reservations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  project_id uuid NOT NULL REFERENCES public.projects(id) ON DELETE RESTRICT,
  network text NOT NULL DEFAULT 'mainnet',
  payment_id text NOT NULL,
  payer_pi_uid text NOT NULL,
  amount numeric(30,9) NOT NULL,
  action text NOT NULL DEFAULT 'add_liquidity',
  binding_id uuid NOT NULL REFERENCES albukhr_security.global_receiving_wallet_payment_bindings(id) ON DELETE RESTRICT,
  state text NOT NULL DEFAULT 'reserved',
  transaction_id text,
  reserved_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  settled_at timestamptz,
  released_at timestamptz,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  CONSTRAINT core_liquidity_capacity_network_ck CHECK (network='mainnet'),
  CONSTRAINT core_liquidity_capacity_action_ck CHECK (action='add_liquidity'),
  CONSTRAINT core_liquidity_capacity_amount_ck CHECK (amount > 0 AND amount < 'Infinity'::numeric),
  CONSTRAINT core_liquidity_capacity_payer_ck CHECK (length(pg_catalog.btrim(payer_pi_uid)) BETWEEN 1 AND 200),
  CONSTRAINT core_liquidity_capacity_payment_ck CHECK (length(pg_catalog.btrim(payment_id)) BETWEEN 1 AND 200),
  CONSTRAINT core_liquidity_capacity_state_ck CHECK (state IN ('reserved','settled','cancelled')),
  CONSTRAINT core_liquidity_capacity_metadata_ck CHECK (pg_catalog.jsonb_typeof(metadata)='object'),
  CONSTRAINT core_liquidity_capacity_payment_uq UNIQUE (network,payment_id),
  CONSTRAINT core_liquidity_capacity_binding_uq UNIQUE (binding_id),
  CONSTRAINT core_liquidity_capacity_settled_ck CHECK (
    (state <> 'settled') OR (transaction_id IS NOT NULL AND settled_at IS NOT NULL)
  ),
  CONSTRAINT core_liquidity_capacity_released_ck CHECK (
    (state <> 'cancelled') OR released_at IS NOT NULL
  )
);

CREATE INDEX core_liquidity_capacity_project_reserved_idx
  ON albukhr_security.core_liquidity_capacity_reservations(project_id,reserved_at)
  WHERE state='reserved';

ALTER TABLE albukhr_security.core_liquidity_capacity_reservations ENABLE ROW LEVEL SECURITY;
ALTER TABLE albukhr_security.core_liquidity_capacity_reservations FORCE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE albukhr_security.core_liquidity_capacity_reservations FROM PUBLIC, anon, authenticated, service_role;

-- 2. Atomically create/return the immutable payment binding and reserve target capacity.
-- Lock order is project -> treasury -> binding -> capacity reservation.
CREATE OR REPLACE FUNCTION albukhr_security.reserve_core_liquidity_capacity_v1(
  p_payment_id text,
  p_project_id uuid,
  p_payer_pi_uid text,
  p_amount numeric,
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
  v_project public.projects%ROWTYPE;
  v_treasury public.project_treasury%ROWTYPE;
  v_binding albukhr_security.global_receiving_wallet_payment_bindings%ROWTYPE;
  v_reservation albukhr_security.core_liquidity_capacity_reservations%ROWTYPE;
  v_bind_result jsonb;
  v_reserved numeric(30,9);
  v_readiness jsonb;
  v_snapshot_id uuid;
  v_snapshot_hash text;
  v_meta jsonb := coalesce(p_metadata,'{}'::jsonb);
  v_now timestamptz := pg_catalog.statement_timestamp();
BEGIN
  IF coalesce(auth.jwt()->>'role','') <> 'service_role' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='Trusted Core liquidity gateway required.';
  END IF;
  IF p_project_id IS NULL
     OR nullif(pg_catalog.btrim(coalesce(p_payment_id,'')),'') IS NULL
     OR pg_catalog.length(pg_catalog.btrim(p_payment_id)) > 200
     OR nullif(pg_catalog.btrim(coalesce(p_payer_pi_uid,'')),'') IS NULL
     OR pg_catalog.length(pg_catalog.btrim(p_payer_pi_uid)) > 200
     OR p_amount IS NULL OR p_amount <= 0 OR p_amount > 1000000000
     OR p_amount <> pg_catalog.round(p_amount,9)
     OR p_amount::text IN ('NaN','Infinity','-Infinity')
     OR p_registry_id IS NULL OR p_registry_version IS NULL OR p_registry_version <= 0
     OR nullif(pg_catalog.btrim(coalesce(p_wallet_address,'')),'') IS NULL
     OR pg_catalog.jsonb_typeof(v_meta) IS DISTINCT FROM 'object'
     OR v_meta->>'engine' IS DISTINCT FROM 'CORE_LIQUIDITY_V1'
     OR v_meta->>'project_type' IS DISTINCT FROM 'core'
     OR v_meta->>'network' IS DISTINCT FROM 'mainnet'
     OR v_meta->>'action' IS DISTINCT FROM 'add_liquidity'
     OR nullif(v_meta#>>'{core_readiness_snapshot,snapshot_id}','') IS NULL
     OR nullif(v_meta#>>'{core_readiness_snapshot,content_sha256}','') IS NULL
  THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='Invalid Core Mainnet liquidity capacity reservation input.';
  END IF;

  SELECT * INTO v_project
  FROM public.projects p
  WHERE p.id=p_project_id
  FOR UPDATE;
  IF NOT FOUND OR v_project.network<>'mainnet' OR v_project.project_type<>'core'
     OR v_project.core_slot IS NULL OR v_project.core_slot NOT BETWEEN 1 AND 7
     OR v_project.status NOT IN ('approved','active') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='Only an eligible Mainnet Core project in Slots 1–7 can reserve liquidity capacity.';
  END IF;

  SELECT * INTO v_treasury
  FROM public.project_treasury t
  WHERE t.project_id=p_project_id AND t.network='mainnet'
  FOR UPDATE;
  IF NOT FOUND OR v_treasury.status NOT IN ('active','locked')
     OR v_treasury.required_liquidity IS NULL OR v_treasury.required_liquidity<=0
     OR v_treasury.verified_liquidity<0
     OR pg_catalog.btrim(v_treasury.treasury_wallet)<>pg_catalog.btrim(p_wallet_address) THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='Core Mainnet treasury is not ready for capacity reservation.';
  END IF;

  -- Revalidate the exact authorization snapshot inside this transaction; an API-side
  -- preflight alone is not authoritative for a capacity reservation.
  v_snapshot_id := nullif(v_meta#>>'{core_readiness_snapshot,snapshot_id}','')::uuid;
  v_snapshot_hash := nullif(v_meta#>>'{core_readiness_snapshot,content_sha256}','');
  v_readiness := albukhr_security.assert_core_project_liquidity_readiness_snapshot_v1(
    p_project_id,v_snapshot_id,v_snapshot_hash,v_now,true
  );
  IF coalesce((v_readiness->>'allowed')::boolean,false) IS DISTINCT FROM true THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='Current Mainnet Core liquidity readiness authorization is not valid.';
  END IF;

  -- Reuse the existing authoritative binding RPC in this same transaction.
  v_bind_result := albukhr_security.bind_global_receiving_wallet_payment_v1(
    p_payment_id,'core',p_project_id,p_payer_pi_uid,p_amount,'add_liquidity',
    p_registry_id,p_registry_version,p_wallet_address,v_meta
  );
  IF coalesce((v_bind_result->>'success')::boolean,false) IS DISTINCT FROM true THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='Global receiving-wallet binding was not confirmed.';
  END IF;

  SELECT * INTO v_binding
  FROM albukhr_security.global_receiving_wallet_payment_bindings b
  WHERE b.network='mainnet' AND b.payment_id=pg_catalog.btrim(p_payment_id)
  FOR UPDATE;
  IF NOT FOUND OR v_binding.project_type<>'core' OR v_binding.project_id<>p_project_id
     OR v_binding.payer_pi_uid<>pg_catalog.btrim(p_payer_pi_uid)
     OR v_binding.amount<>p_amount OR v_binding.action<>'add_liquidity'
     OR v_binding.registry_id<>p_registry_id OR v_binding.registry_version<>p_registry_version
     OR v_binding.wallet_address<>pg_catalog.btrim(p_wallet_address)
     OR v_binding.state NOT IN ('bound','settled') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='Immutable Core payment binding does not match the reservation request.';
  END IF;

  -- Validate the snapshot actually stored on the immutable binding, not merely
  -- the metadata supplied by a retrying caller.
  v_snapshot_id := nullif(v_binding.metadata#>>'{core_readiness_snapshot,snapshot_id}','')::uuid;
  v_snapshot_hash := nullif(v_binding.metadata#>>'{core_readiness_snapshot,content_sha256}','');
  v_readiness := albukhr_security.assert_core_project_liquidity_readiness_snapshot_v1(
    p_project_id,v_snapshot_id,v_snapshot_hash,v_now,true
  );
  IF coalesce((v_readiness->>'allowed')::boolean,false) IS DISTINCT FROM true THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='The bound Core readiness snapshot is not valid for a new capacity reservation.';
  END IF;

  SELECT * INTO v_reservation
  FROM albukhr_security.core_liquidity_capacity_reservations r
  WHERE r.network='mainnet' AND r.payment_id=pg_catalog.btrim(p_payment_id)
  FOR UPDATE;
  IF FOUND THEN
    IF v_reservation.project_id<>p_project_id OR v_reservation.binding_id<>v_binding.id
       OR v_reservation.payer_pi_uid<>pg_catalog.btrim(p_payer_pi_uid)
       OR v_reservation.amount<>p_amount OR v_reservation.action<>'add_liquidity'
       OR v_reservation.state NOT IN ('reserved','settled') THEN
      RAISE EXCEPTION USING ERRCODE='23505', MESSAGE='Payment already has a conflicting Core capacity reservation.';
    END IF;
    IF (v_binding.state='settled') IS DISTINCT FROM (v_reservation.state='settled') THEN
      RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='Core payment binding and capacity reservation lifecycle states diverge.';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'success',true,'network','mainnet','project_id',p_project_id,
      'payment_id',v_binding.payment_id,'binding_id',v_binding.id,
      'binding_state',v_binding.state,'capacity_reservation_id',v_reservation.id,
      'reservation_state',v_reservation.state,'idempotent',true,
      'registry_id',v_binding.registry_id,'registry_version',v_binding.registry_version,
      'wallet_address',v_binding.wallet_address
    );
  END IF;

  IF v_binding.state<>'bound' THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='A settled binding without its matching capacity reservation requires reconciliation.';
  END IF;

  SELECT coalesce(sum(r.amount),0)::numeric(30,9) INTO v_reserved
  FROM albukhr_security.core_liquidity_capacity_reservations r
  WHERE r.project_id=p_project_id AND r.network='mainnet' AND r.state='reserved';
  IF v_treasury.verified_liquidity + v_reserved + p_amount > v_treasury.required_liquidity THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Core liquidity payment exceeds the remaining unreserved liquidity target.';
  END IF;

  INSERT INTO albukhr_security.core_liquidity_capacity_reservations(
    project_id,network,payment_id,payer_pi_uid,amount,action,binding_id,state,metadata,reserved_at
  ) VALUES (
    p_project_id,'mainnet',pg_catalog.btrim(p_payment_id),pg_catalog.btrim(p_payer_pi_uid),
    p_amount,'add_liquidity',v_binding.id,'reserved',v_meta,v_now
  ) RETURNING * INTO v_reservation;

  INSERT INTO albukhr_security.admin_audit_log(
    actor_user_id,action,target_table,target_id,success,details,created_at
  ) VALUES (
    NULL,'core_liquidity_capacity_reserved',
    'albukhr_security.core_liquidity_capacity_reservations',v_reservation.id::text,true,
    pg_catalog.jsonb_build_object(
      'project_id',p_project_id,'project_code',v_project.project_code,'core_slot',v_project.core_slot,
      'network','mainnet','payment_id',v_binding.payment_id,'payer_pi_uid',v_binding.payer_pi_uid,
      'amount',v_binding.amount,'binding_id',v_binding.id,'required_liquidity',v_treasury.required_liquidity,
      'verified_liquidity',v_treasury.verified_liquidity,'reserved_before',v_reserved
    ),v_now
  );

  RETURN pg_catalog.jsonb_build_object(
    'success',true,'network','mainnet','project_id',p_project_id,
    'payment_id',v_binding.payment_id,'binding_id',v_binding.id,
    'binding_state',v_binding.state,'capacity_reservation_id',v_reservation.id,
    'reservation_state',v_reservation.state,'idempotent',false,
    'registry_id',v_binding.registry_id,'registry_version',v_binding.registry_version,
    'wallet_address',v_binding.wallet_address
  );
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.reserve_core_liquidity_capacity_v1(text,uuid,text,numeric,uuid,integer,text,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION albukhr_security.reserve_core_liquidity_capacity_v1(text,uuid,text,numeric,uuid,integer,text,jsonb) TO service_role;

-- 3. Existing readiness/binding validator now also requires a capacity reservation.
CREATE OR REPLACE FUNCTION albukhr_security.validate_core_project_liquidity_binding_v1(
  p_project_id uuid,
  p_payment_id text,
  p_payer_pi_uid text,
  p_amount numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_binding albukhr_security.global_receiving_wallet_payment_bindings%ROWTYPE;
  v_reservation albukhr_security.core_liquidity_capacity_reservations%ROWTYPE;
  v_snapshot_id uuid;
  v_snapshot_hash text;
  v_result jsonb;
BEGIN
  IF coalesce(auth.jwt()->>'role','') <> 'service_role' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='Trusted Mainnet Core liquidity gateway required.';
  END IF;

  SELECT b.* INTO v_binding
  FROM albukhr_security.global_receiving_wallet_payment_bindings b
  WHERE b.network='mainnet' AND b.project_type='core'
    AND b.project_id=p_project_id
    AND b.payment_id=pg_catalog.btrim(coalesce(p_payment_id,''))
    AND b.payer_pi_uid=pg_catalog.btrim(coalesce(p_payer_pi_uid,''))
    AND b.amount=p_amount AND b.action='add_liquidity'
    AND b.state IN ('bound','settled')
  FOR SHARE;
  IF NOT FOUND THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',true,'allowed',false,'network','mainnet','project_id',p_project_id,
      'blockers',pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code','CORE_LIQUIDITY_BINDING_MISSING','message','No matching immutable Mainnet Core liquidity payment binding exists.')
      )
    );
  END IF;

  SELECT r.* INTO v_reservation
  FROM albukhr_security.core_liquidity_capacity_reservations r
  WHERE r.binding_id=v_binding.id AND r.project_id=p_project_id
    AND r.network='mainnet' AND r.payment_id=v_binding.payment_id
    AND r.payer_pi_uid=v_binding.payer_pi_uid AND r.amount=v_binding.amount
    AND r.action='add_liquidity'
  FOR SHARE;
  IF NOT FOUND OR (v_binding.state='bound' AND v_reservation.state<>'reserved')
     OR (v_binding.state='settled' AND (v_reservation.state<>'settled' OR v_reservation.transaction_id IS DISTINCT FROM v_binding.transaction_id)) THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',true,'allowed',false,'network','mainnet','project_id',p_project_id,
      'payment_id',v_binding.payment_id,'binding_state',v_binding.state,
      'blockers',pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code','CORE_LIQUIDITY_CAPACITY_RESERVATION_MISSING_OR_INVALID','message','The immutable Core payment binding has no matching active or settled capacity reservation.')
      )
    );
  END IF;

  v_snapshot_id := nullif(v_binding.metadata#>>'{core_readiness_snapshot,snapshot_id}','')::uuid;
  v_snapshot_hash := nullif(v_binding.metadata#>>'{core_readiness_snapshot,content_sha256}','');
  v_result := albukhr_security.assert_core_project_liquidity_readiness_snapshot_v1(
    v_binding.project_id,v_snapshot_id,v_snapshot_hash,v_binding.created_at,false
  );
  RETURN v_result || pg_catalog.jsonb_build_object(
    'payment_id',v_binding.payment_id,'binding_state',v_binding.state,
    'binding_created_at',v_binding.created_at,
    'capacity_reservation_id',v_reservation.id,'capacity_reservation_state',v_reservation.state
  );
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.validate_core_project_liquidity_binding_v1(uuid,text,text,numeric) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION albukhr_security.validate_core_project_liquidity_binding_v1(uuid,text,text,numeric) TO service_role;

-- 4. Source-match patch to the live settlement function. The patch refuses to run
-- if any anchor differs. It only requires reservations for new binding-aware U2A rows;
-- the legacy no-binding compatibility path is retained unchanged.
DO $settlement_patch$
DECLARE
  v_fn regprocedure := pg_catalog.to_regprocedure(
    'public.settle_project_liquidity_payment(uuid,text,text,numeric,text,text,text,uuid,jsonb)'
  );
  v_src text;
  v_old text;
  v_new text;
BEGIN
  v_src := pg_catalog.pg_get_functiondef(v_fn);

  v_old := $old$    v_balance numeric(30,9);$old$;
  v_new := $new$    v_balance numeric(30,9);
    v_capacity_required boolean := false;
    v_capacity_reservation albukhr_security.core_liquidity_capacity_reservations%ROWTYPE;
    v_reserved_other numeric(30,9) := 0;
    v_capacity_readiness jsonb;$new$;
  IF (pg_catalog.length(v_src)-pg_catalog.length(pg_catalog.replace(v_src,v_old,'')))<>pg_catalog.length(v_old) THEN RAISE EXCEPTION 'Settlement declaration anchor mismatch. No changes applied.'; END IF;
  v_src := pg_catalog.replace(v_src,v_old,v_new);

  v_old := $old$    IF p_project_id IS NULL$old$;
  v_new := $new$    v_capacity_required := coalesce((v_metadata->>'require_global_receiving_wallet_binding')::boolean,false);

    IF p_project_id IS NULL$new$;
  IF (pg_catalog.length(v_src)-pg_catalog.length(pg_catalog.replace(v_src,v_old,'')))<>pg_catalog.length(v_old) THEN RAISE EXCEPTION 'Settlement capacity-mode anchor mismatch. No changes applied.'; END IF;
  v_src := pg_catalog.replace(v_src,v_old,v_new);

  v_old := $old$        RETURN pg_catalog.jsonb_build_object(
            'success', true,
            'idempotent', true,$old$;
  v_new := $new$        IF v_capacity_required THEN
            SELECT * INTO v_capacity_reservation
            FROM albukhr_security.core_liquidity_capacity_reservations r
            WHERE r.binding_id=v_binding.id AND r.payment_id=pg_catalog.btrim(p_payment_id)
              AND r.project_id=p_project_id AND r.network='mainnet'
            FOR UPDATE;
            IF NOT FOUND OR v_capacity_reservation.state<>'settled'
               OR v_capacity_reservation.transaction_id IS DISTINCT FROM v_transaction_id THEN
                RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='Idempotent Core liquidity settlement has no matching settled capacity reservation.';
            END IF;
        END IF;

        RETURN pg_catalog.jsonb_build_object(
            'success', true,
            'idempotent', true,$new$;
  IF (pg_catalog.length(v_src)-pg_catalog.length(pg_catalog.replace(v_src,v_old,'')))<>pg_catalog.length(v_old) THEN RAISE EXCEPTION 'Settlement idempotency anchor mismatch. No changes applied.'; END IF;
  v_src := pg_catalog.replace(v_src,v_old,v_new);

  v_old := $old$    v_balance := v_treasury.verified_liquidity + p_amount;$old$;
  v_new := $new$    IF v_capacity_required THEN
        IF NOT v_has_binding OR v_binding.state<>'bound' THEN
            RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='New Mainnet Core liquidity settlement requires a bound payment and reserved capacity.';
        END IF;
        v_capacity_readiness := albukhr_security.assert_core_project_liquidity_readiness_snapshot_v1(
            v_binding.project_id,
            nullif(v_binding.metadata#>>'{core_readiness_snapshot,snapshot_id}','')::uuid,
            nullif(v_binding.metadata#>>'{core_readiness_snapshot,content_sha256}',''),
            v_binding.created_at,false
        );
        IF coalesce((v_capacity_readiness->>'allowed')::boolean,false) IS DISTINCT FROM true THEN
            RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='Core liquidity readiness snapshot is no longer valid for settlement.';
        END IF;
        SELECT * INTO v_capacity_reservation
        FROM albukhr_security.core_liquidity_capacity_reservations r
        WHERE r.binding_id=v_binding.id AND r.payment_id=pg_catalog.btrim(p_payment_id)
          AND r.project_id=p_project_id AND r.network='mainnet'
        FOR UPDATE;
        IF NOT FOUND OR v_capacity_reservation.state<>'reserved'
           OR v_capacity_reservation.payer_pi_uid<>pg_catalog.btrim(p_payer_pi_uid)
           OR v_capacity_reservation.amount<>p_amount OR v_capacity_reservation.action<>'add_liquidity' THEN
            RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='Matching active Core liquidity capacity reservation is required before settlement.';
        END IF;
        SELECT coalesce(sum(r.amount),0)::numeric(30,9) INTO v_reserved_other
        FROM albukhr_security.core_liquidity_capacity_reservations r
        WHERE r.project_id=p_project_id AND r.network='mainnet'
          AND r.state='reserved' AND r.id<>v_capacity_reservation.id;
        v_balance := v_treasury.verified_liquidity + p_amount;
        IF v_balance + v_reserved_other > v_treasury.required_liquidity THEN
            RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Core liquidity settlement would exceed the target after accounting for other active reservations.';
        END IF;
    ELSE
        v_balance := v_treasury.verified_liquidity + p_amount;
    END IF;$new$;
  IF (pg_catalog.length(v_src)-pg_catalog.length(pg_catalog.replace(v_src,v_old,'')))<>pg_catalog.length(v_old) THEN RAISE EXCEPTION 'Settlement capacity guard anchor mismatch. No changes applied.'; END IF;
  v_src := pg_catalog.replace(v_src,v_old,v_new);

  v_old := $old$    WHERE id = v_treasury.id
      AND network = 'mainnet';$old$;
  v_new := $new$    WHERE id = v_treasury.id
      AND network = 'mainnet';

    IF v_capacity_required THEN
        UPDATE albukhr_security.core_liquidity_capacity_reservations
        SET state='settled', transaction_id=v_transaction_id, settled_at=v_now
        WHERE id=v_capacity_reservation.id AND state='reserved';
        IF NOT FOUND THEN
            RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='Core liquidity capacity reservation changed during settlement.';
        END IF;
    END IF;$new$;
  IF (pg_catalog.length(v_src)-pg_catalog.length(pg_catalog.replace(v_src,v_old,'')))<>pg_catalog.length(v_old) THEN RAISE EXCEPTION 'Settlement reservation-finalization anchor mismatch. No changes applied.'; END IF;
  v_src := pg_catalog.replace(v_src,v_old,v_new);

  EXECUTE v_src;
END;
$settlement_patch$;

-- 5. Cancellation releases capacity only after the caller has independently verified
-- Pi's cancelled state. Unknown/time-out outcomes never call this RPC from the gateway.
DO $cancel_patch$
DECLARE
  v_fn regprocedure := pg_catalog.to_regprocedure(
    'albukhr_security.cancel_core_project_liquidity_payment_binding_v1(text,uuid,text,numeric)'
  );
  v_src text;
  v_old text;
  v_new text;
BEGIN
  v_src := pg_catalog.pg_get_functiondef(v_fn);
  v_old := $old$DECLARE
  v_binding albukhr_security.global_receiving_wallet_payment_bindings%ROWTYPE;
  v_now timestamptz := pg_catalog.statement_timestamp();$old$;
  v_new := $new$DECLARE
  v_project public.projects%ROWTYPE;
  v_treasury public.project_treasury%ROWTYPE;
  v_binding albukhr_security.global_receiving_wallet_payment_bindings%ROWTYPE;
  v_reservation albukhr_security.core_liquidity_capacity_reservations%ROWTYPE;
  v_now timestamptz := pg_catalog.statement_timestamp();$new$;
  IF (pg_catalog.length(v_src)-pg_catalog.length(pg_catalog.replace(v_src,v_old,'')))<>pg_catalog.length(v_old) THEN RAISE EXCEPTION 'Cancellation declaration anchor mismatch. No changes applied.'; END IF;
  v_src := pg_catalog.replace(v_src,v_old,v_new);

  v_old := $old$  SELECT b.* INTO v_binding
  FROM albukhr_security.global_receiving_wallet_payment_bindings b$where$;
  v_new := $new$  SELECT p.* INTO v_project FROM public.projects p
  WHERE p.id=p_project_id FOR UPDATE;
  IF NOT FOUND OR v_project.network<>'mainnet' OR v_project.project_type<>'core'
     OR v_project.core_slot IS NULL OR v_project.core_slot NOT BETWEEN 1 AND 7 THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='Only a Mainnet Core Slot 1–7 payment may release Core liquidity capacity.';
  END IF;
  SELECT t.* INTO v_treasury FROM public.project_treasury t
  WHERE t.project_id=p_project_id AND t.network='mainnet' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='Core treasury row is required to serialize liquidity cancellation.'; END IF;

  SELECT b.* INTO v_binding
  FROM albukhr_security.global_receiving_wallet_payment_bindings b$where$;
  IF (pg_catalog.length(v_src)-pg_catalog.length(pg_catalog.replace(v_src,v_old,'')))<>pg_catalog.length(v_old) THEN RAISE EXCEPTION 'Cancellation lock-order anchor mismatch. No changes applied.'; END IF;
  v_src := pg_catalog.replace(v_src,v_old,v_new);

  v_old := $old$  IF v_binding.state = 'cancelled' THEN
    RETURN pg_catalog.jsonb_build_object($old$;
  v_new := $new$  IF v_binding.state = 'cancelled' THEN
    SELECT r.* INTO v_reservation
    FROM albukhr_security.core_liquidity_capacity_reservations r
    WHERE r.binding_id=v_binding.id AND r.project_id=p_project_id
      AND r.network='mainnet' AND r.payment_id=v_binding.payment_id
    FOR UPDATE;
    IF FOUND AND v_reservation.state<>'cancelled' THEN
      RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='Cancelled Core binding has an unreleased capacity reservation.';
    END IF;
    RETURN pg_catalog.jsonb_build_object($new$;
  IF (pg_catalog.length(v_src)-pg_catalog.length(pg_catalog.replace(v_src,v_old,'')))<>pg_catalog.length(v_old) THEN RAISE EXCEPTION 'Cancellation idempotency anchor mismatch. No changes applied.'; END IF;
  v_src := pg_catalog.replace(v_src,v_old,v_new);

  v_old := $old$  IF v_binding.state <> 'bound' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'A settled Core liquidity payment binding cannot be cancelled.';
  END IF;

  UPDATE albukhr_security.global_receiving_wallet_payment_bindings$old$;
  v_new := $new$  IF v_binding.state <> 'bound' THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'A settled Core liquidity payment binding cannot be cancelled.';
  END IF;

  SELECT r.* INTO v_reservation
  FROM albukhr_security.core_liquidity_capacity_reservations r
  WHERE r.binding_id=v_binding.id AND r.project_id=p_project_id
    AND r.network='mainnet' AND r.payment_id=v_binding.payment_id
  FOR UPDATE;
  IF NOT FOUND OR v_reservation.state<>'reserved' THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='Verified Core liquidity cancellation requires a matching active capacity reservation.';
  END IF;
  UPDATE albukhr_security.core_liquidity_capacity_reservations
  SET state='cancelled', released_at=v_now
  WHERE id=v_reservation.id AND state='reserved';
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='Core liquidity capacity reservation changed during cancellation.'; END IF;

  UPDATE albukhr_security.global_receiving_wallet_payment_bindings$new$;
  IF (pg_catalog.length(v_src)-pg_catalog.length(pg_catalog.replace(v_src,v_old,'')))<>pg_catalog.length(v_old) THEN RAISE EXCEPTION 'Cancellation reservation-release anchor mismatch. No changes applied.'; END IF;
  v_src := pg_catalog.replace(v_src,v_old,v_new);

  v_old := $old$  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '40001', MESSAGE = 'Core liquidity payment binding changed during cancellation reconciliation.';
  END IF;$old$;
  v_new := $new$  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '40001', MESSAGE = 'Core liquidity payment binding changed during cancellation reconciliation.';
  END IF;

  INSERT INTO albukhr_security.admin_audit_log(
    actor_user_id,action,target_table,target_id,success,details,created_at
  ) VALUES (
    NULL,'core_liquidity_capacity_cancelled',
    'albukhr_security.core_liquidity_capacity_reservations',v_reservation.id::text,true,
    pg_catalog.jsonb_build_object(
      'project_id',p_project_id,'project_code',v_project.project_code,'core_slot',v_project.core_slot,
      'network','mainnet','payment_id',v_binding.payment_id,'payer_pi_uid',v_binding.payer_pi_uid,
      'amount',v_binding.amount,'binding_id',v_binding.id,'reservation_id',v_reservation.id,
      'verified_pi_cancellation_required',true
    ),v_now
  );$new$;
  IF (pg_catalog.length(v_src)-pg_catalog.length(pg_catalog.replace(v_src,v_old,'')))<>pg_catalog.length(v_old) THEN RAISE EXCEPTION 'Cancellation audit anchor mismatch. No changes applied.'; END IF;
  v_src := pg_catalog.replace(v_src,v_old,v_new);

  EXECUTE v_src;
END;
$cancel_patch$;

-- 6. Additive Core-only withdrawal review queue and decision RPCs.
-- Generic all-project queue/review functions remain unchanged.
CREATE OR REPLACE FUNCTION albukhr_security.get_core_withdrawal_review_queue_v1(
  p_project_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_rows jsonb;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  IF coalesce(auth.jwt()->>'aal','')<>'aal2' THEN RAISE EXCEPTION 'aal2_required'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM albukhr_security.admin_users au
    WHERE au.user_id=v_uid AND au.status::text='active'
  ) THEN RAISE EXCEPTION 'admin_access_required'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM albukhr_security.admin_role_assignments ar
    WHERE ar.user_id=v_uid AND ar.active=true AND ar.revoked_at IS NULL
      AND ar.role::text IN ('super_admin','finance_admin','approval_admin')
  ) THEN RAISE EXCEPTION 'finance_authorization_required'; END IF;

  IF p_project_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.projects p
    WHERE p.id=p_project_id AND p.network='mainnet' AND p.project_type='core'
      AND p.core_slot BETWEEN 1 AND 7
  ) THEN RAISE EXCEPTION 'core_project_scope_invalid'; END IF;

  SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.created_at ASC),'[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT wr.id AS withdrawal_id,wr.stake_id,wr.user_id,wr.pi_uid,wr.project_id,
      wr.project_code,wr.network,wr.withdrawal_type,wr.requested_amount,
      wr.fee_policy_id,wr.fee_rate,wr.fee_amount,wr.net_amount,wr.wallet_address,
      wr.status,wr.txid,wr.reviewed_by,wr.reviewed_at,wr.rejection_reason,
      wr.created_at,wr.updated_at,p.name AS project_name,p.core_slot,
      s.amount AS stake_amount,s.reward_amount,s.duration_days,s.unlock_at,s.status AS stake_status,
      EXISTS (SELECT 1 FROM public.withdrawal_payout_attempts wpa WHERE wpa.withdrawal_request_id=wr.id) AS manual_payment_blocked,
      EXISTS (SELECT 1 FROM public.withdrawal_payout_attempts wpa WHERE wpa.withdrawal_request_id=wr.id
        AND (nullif(pg_catalog.btrim(coalesce(wpa.payment_id,'')),'') IS NOT NULL
          OR nullif(pg_catalog.btrim(coalesce(wpa.txid,'')),'') IS NOT NULL)) AS a2u_external_payment_present,
      EXISTS (SELECT 1 FROM public.withdrawal_payout_attempts wpa WHERE wpa.withdrawal_request_id=wr.id
        AND wpa.status IN ('processing','failed')) AS a2u_uncertain_outcome,
      (SELECT wpa.status FROM public.withdrawal_payout_attempts wpa
        WHERE wpa.withdrawal_request_id=wr.id ORDER BY wpa.started_at DESC LIMIT 1) AS a2u_attempt_status
    FROM public.withdrawal_requests wr
    JOIN public.projects p ON p.id=wr.project_id
    LEFT JOIN public.stakes s ON s.id=wr.stake_id
    WHERE wr.network='mainnet' AND wr.status IN ('pending','approved')
      AND p.network='mainnet' AND p.project_type='core' AND p.core_slot BETWEEN 1 AND 7
      AND (p_project_id IS NULL OR wr.project_id=p_project_id)
  ) x;
  RETURN v_rows;
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.review_core_withdrawal_request_v1(
  p_withdrawal_id uuid,
  p_decision text,
  p_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_wr public.withdrawal_requests%ROWTYPE;
  v_project public.projects%ROWTYPE;
  v_stake public.stakes%ROWTYPE;
  v_status text;
  v_reason text;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'authentication_required'; END IF;
  IF coalesce(auth.jwt()->>'aal','')<>'aal2' THEN RAISE EXCEPTION 'aal2_required'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM albukhr_security.admin_users au
    WHERE au.user_id=v_uid AND au.status::text='active'
  ) THEN RAISE EXCEPTION 'admin_access_required'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM albukhr_security.admin_role_assignments ar
    WHERE ar.user_id=v_uid AND ar.active=true AND ar.revoked_at IS NULL
      AND ar.role::text IN ('super_admin','finance_admin','approval_admin')
  ) THEN RAISE EXCEPTION 'finance_authorization_required'; END IF;
  IF p_withdrawal_id IS NULL OR p_decision IS NULL OR p_decision NOT IN ('approve','reject') THEN
    RAISE EXCEPTION 'invalid_review_input';
  END IF;

  -- Lock the request first, then independently validate its Core project and stake.
  -- A valid non-Core UUID is explicitly rejected here.
  SELECT * INTO v_wr FROM public.withdrawal_requests wr
  WHERE wr.id=p_withdrawal_id AND wr.network='mainnet'
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'withdrawal_not_found'; END IF;

  SELECT * INTO v_project FROM public.projects p
  WHERE p.id=v_wr.project_id AND p.network='mainnet'
    AND p.project_type='core' AND p.core_slot BETWEEN 1 AND 7
  FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'core_withdrawal_project_scope_invalid'; END IF;

  IF v_wr.stake_id IS NULL THEN RAISE EXCEPTION 'core_withdrawal_stake_required'; END IF;
  SELECT * INTO v_stake FROM public.stakes s WHERE s.id=v_wr.stake_id FOR SHARE;
  IF NOT FOUND OR v_stake.network<>'mainnet' OR v_stake.project_id<>v_wr.project_id
     OR v_stake.user_id<>v_wr.user_id OR v_stake.pi_uid<>v_wr.pi_uid THEN
    RAISE EXCEPTION 'core_withdrawal_stake_scope_mismatch';
  END IF;
  IF v_wr.status<>'pending' THEN RAISE EXCEPTION 'withdrawal_not_pending'; END IF;
  IF EXISTS (SELECT 1 FROM public.withdrawal_payout_attempts wpa WHERE wpa.withdrawal_request_id=v_wr.id) THEN
    RAISE EXCEPTION 'automated_payout_requires_reconciliation';
  END IF;

  v_reason := nullif(pg_catalog.btrim(coalesce(p_reason,'')),'');
  IF p_decision='reject' AND v_reason IS NULL THEN RAISE EXCEPTION 'rejection_reason_required'; END IF;
  v_status := CASE WHEN p_decision='approve' THEN 'approved' ELSE 'rejected' END;

  UPDATE public.withdrawal_requests
  SET status=v_status,reviewed_by=v_uid,reviewed_at=pg_catalog.now(),
      rejection_reason=CASE WHEN p_decision='reject' THEN v_reason ELSE NULL END,
      updated_at=pg_catalog.now()
  WHERE id=v_wr.id;

  INSERT INTO albukhr_security.admin_audit_log(
    actor_user_id,action,target_user_id,target_table,target_id,success,details
  ) VALUES (
    v_uid,CASE WHEN p_decision='approve' THEN 'core_withdrawal_approved' ELSE 'core_withdrawal_rejected' END,
    v_wr.user_id,'public.withdrawal_requests',v_wr.id::text,true,
    pg_catalog.jsonb_build_object(
      'project_id',v_wr.project_id,'project_code',v_wr.project_code,'core_slot',v_project.core_slot,
      'network','mainnet','withdrawal_type',v_wr.withdrawal_type,
      'requested_amount',v_wr.requested_amount,'fee_policy_id',v_wr.fee_policy_id,
      'fee_rate',v_wr.fee_rate,'fee_amount',v_wr.fee_amount,'net_amount',v_wr.net_amount,
      'decision',p_decision,'reason',v_reason,'payment_initiated',false
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'success',true,'withdrawal_id',v_wr.id,'project_id',v_wr.project_id,
    'core_slot',v_project.core_slot,'network','mainnet','status',v_status,
    'reviewed_by',v_uid,'reviewed_at',pg_catalog.now(),'payment_initiated',false,'reason',v_reason
  );
END;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.get_core_withdrawal_review_queue_v1(uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION albukhr_security.get_core_withdrawal_review_queue_v1(uuid) TO authenticated;
REVOKE ALL ON FUNCTION albukhr_security.review_core_withdrawal_request_v1(uuid,text,text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION albukhr_security.review_core_withdrawal_request_v1(uuid,text,text) TO authenticated;

COMMIT;

-- POST-APPLY VERIFICATION (run as a separate read-only query after reviewed application):
-- 1) confirm new functions, table, RLS/FORCE RLS and ACLs;
-- 2) confirm existing generic withdrawal RPCs are unchanged;
-- 3) confirm CORE_LIQUIDITY_U2A_ENABLED remains false and MAINNET_A2U source gate remains false;
-- 4) run focused offline + isolated integration tests before considering any release.
