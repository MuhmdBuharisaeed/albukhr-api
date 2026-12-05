CREATE OR REPLACE FUNCTION public.settle_project_liquidity_payment(
    p_project_id uuid,
    p_payment_id text,
    p_payer_pi_uid text,
    p_amount numeric,
    p_recipient_wallet text,
    p_pi_status text,
    p_verification_reference text DEFAULT NULL::text,
    p_request_id uuid DEFAULT NULL::uuid,
    p_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
    v_project public.projects%rowtype;
    v_treasury public.project_treasury%rowtype;
    v_existing public.project_liquidity_payments%rowtype;
    v_payment public.project_liquidity_payments%rowtype;
    v_binding albukhr_security.global_receiving_wallet_payment_bindings%rowtype;
    v_has_binding boolean := false;
    v_balance numeric(30,9);
    v_now timestamptz := pg_catalog.now();
    v_metadata jsonb := coalesce(p_metadata, '{}'::jsonb);
    v_expected_action text;
    v_transaction_id text := nullif(pg_catalog.btrim(coalesce(p_verification_reference,'')), '');
BEGIN
    IF pg_catalog.jsonb_typeof(v_metadata) <> 'object' THEN
        RAISE EXCEPTION USING
            ERRCODE = '22023',
            MESSAGE = 'Core liquidity settlement metadata must be a JSON object.';
    END IF;

    IF p_project_id IS NULL
       OR nullif(pg_catalog.btrim(coalesce(p_payment_id,'')), '') IS NULL
       OR nullif(pg_catalog.btrim(coalesce(p_payer_pi_uid,'')), '') IS NULL
       OR p_amount IS NULL OR p_amount <= 0
       OR nullif(pg_catalog.btrim(coalesce(p_recipient_wallet,'')), '') IS NULL
       OR lower(pg_catalog.btrim(coalesce(p_pi_status,''))) <> 'completed'
       OR v_transaction_id IS NULL
    THEN
        RAISE EXCEPTION USING
            ERRCODE = '22023',
            MESSAGE = 'Invalid verified Mainnet Core liquidity payment input.';
    END IF;

    v_expected_action := CASE
        WHEN v_metadata->>'engine' = 'CORE_INVESTMENT_V1' THEN 'core_investment'
        ELSE 'add_liquidity'
    END;

    SELECT *
      INTO v_project
    FROM public.projects
    WHERE id = p_project_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION USING
            ERRCODE = 'P0002',
            MESSAGE = 'Core Project not found.';
    END IF;

    IF lower(v_project.network) <> 'mainnet'
       OR lower(v_project.project_type) <> 'core'
       OR v_project.core_slot IS NULL
       OR v_project.core_slot < 1
       OR v_project.core_slot > 7
    THEN
        RAISE EXCEPTION USING
            ERRCODE = '42501',
            MESSAGE = 'Project is not an eligible Mainnet Core Project.';
    END IF;

    IF lower(v_project.status) NOT IN ('approved','active') THEN
        RAISE EXCEPTION USING
            ERRCODE = '42501',
            MESSAGE = 'Core Project is not eligible for liquidity settlement.';
    END IF;

    SELECT *
      INTO v_treasury
    FROM public.project_treasury
    WHERE project_id = p_project_id
      AND network = 'mainnet'
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION USING
            ERRCODE = 'P0002',
            MESSAGE = 'Mainnet Core Project treasury is not configured.';
    END IF;

    IF v_treasury.network <> 'mainnet'
       OR v_treasury.status NOT IN ('active','locked')
       OR nullif(pg_catalog.btrim(v_treasury.treasury_wallet),'') IS NULL
       OR v_treasury.required_liquidity IS NULL
    THEN
        RAISE EXCEPTION USING
            ERRCODE = '42501',
            MESSAGE = 'Mainnet Core Project treasury is not configured or is inactive.';
    END IF;

    SELECT *
      INTO v_binding
    FROM albukhr_security.global_receiving_wallet_payment_bindings b
    WHERE b.network = 'mainnet'
      AND b.payment_id = pg_catalog.btrim(p_payment_id)
    FOR UPDATE;
    v_has_binding := FOUND;

    IF v_has_binding THEN
        IF v_binding.project_type <> 'core'
           OR v_binding.project_id <> p_project_id
           OR v_binding.payer_pi_uid <> pg_catalog.btrim(p_payer_pi_uid)
           OR v_binding.amount <> p_amount
           OR v_binding.action <> v_expected_action
           OR v_binding.state NOT IN ('bound','settled')
           OR pg_catalog.btrim(v_binding.wallet_address) <> pg_catalog.btrim(p_recipient_wallet)
        THEN
            RAISE EXCEPTION USING
                ERRCODE = '42501',
                MESSAGE = 'Payment does not match its immutable Mainnet global receiving-wallet binding.';
        END IF;

        IF v_binding.state = 'settled'
           AND v_binding.transaction_id IS DISTINCT FROM v_transaction_id
        THEN
            RAISE EXCEPTION USING
                ERRCODE = '23505',
                MESSAGE = 'Settled global receiving-wallet binding has a different transaction reference.';
        END IF;

        v_metadata := v_metadata || pg_catalog.jsonb_build_object(
            'global_receiving_wallet_binding',
            pg_catalog.jsonb_build_object(
                'registry_id', v_binding.registry_id,
                'registry_version', v_binding.registry_version,
                'wallet_address', v_binding.wallet_address,
                'purpose_code', 'pi_u2a_receiving'
            )
        );
    ELSE
        IF coalesce((v_metadata->>'require_global_receiving_wallet_binding')::boolean,false) THEN
            RAISE EXCEPTION USING
                ERRCODE = '42501',
                MESSAGE = 'New Mainnet Core liquidity payments require an immutable global receiving-wallet binding.';
        END IF;

        IF pg_catalog.btrim(v_treasury.treasury_wallet) <> pg_catalog.btrim(p_recipient_wallet) THEN
            RAISE EXCEPTION USING
                ERRCODE = '42501',
                MESSAGE = 'Legacy Core liquidity payment recipient does not match the project treasury wallet.';
        END IF;
    END IF;

    SELECT *
      INTO v_existing
    FROM public.project_liquidity_payments
    WHERE payment_id = pg_catalog.btrim(p_payment_id)
    FOR UPDATE;

    IF FOUND THEN
        IF v_existing.project_id <> p_project_id
           OR v_existing.payer_pi_uid <> pg_catalog.btrim(p_payer_pi_uid)
           OR v_existing.amount <> p_amount
           OR v_existing.recipient_wallet <> pg_catalog.btrim(p_recipient_wallet)
           OR v_existing.network <> 'mainnet'
           OR v_existing.action <> 'add_liquidity'
           OR v_existing.pi_status <> 'completed'
           OR v_existing.verification_status <> 'verified'
           OR v_existing.verification_reference IS DISTINCT FROM v_transaction_id
        THEN
            RAISE EXCEPTION USING
                ERRCODE = '23505',
                MESSAGE = 'Payment identifier is already bound to different Mainnet Core liquidity data.';
        END IF;

        IF v_has_binding AND v_binding.state = 'bound' THEN
            UPDATE albukhr_security.global_receiving_wallet_payment_bindings
            SET state = 'settled',
                transaction_id = v_transaction_id,
                settled_at = v_now,
                updated_at = v_now
            WHERE id = v_binding.id
              AND state = 'bound';

            IF NOT FOUND THEN
                RAISE EXCEPTION USING
                    ERRCODE = '40001',
                    MESSAGE = 'Global receiving-wallet payment binding changed during idempotent settlement.';
            END IF;
        END IF;

        RETURN pg_catalog.jsonb_build_object(
            'success', true,
            'idempotent', true,
            'contract', 'core_liquidity_v1',
            'network', 'mainnet',
            'payment_id', v_existing.payment_id,
            'project_id', v_existing.project_id,
            'project_code', v_project.project_code,
            'project_status', v_project.status,
            'amount', v_existing.amount,
            'verified_liquidity', v_treasury.verified_liquidity,
            'required_liquidity', v_treasury.required_liquidity,
            'receiving_wallet_binding', CASE WHEN v_has_binding THEN 'settled' ELSE 'legacy' END,
            'accounting_effect', 'core_liquidity_only'
        );
    END IF;

    IF v_has_binding AND v_binding.state <> 'bound' THEN
        RAISE EXCEPTION USING
            ERRCODE = '23505',
            MESSAGE = 'Global receiving-wallet binding is already settled but no matching liquidity payment ledger row exists.';
    END IF;

    v_balance := v_treasury.verified_liquidity + p_amount;

    INSERT INTO public.project_liquidity_payments (
        payment_id, project_id, payer_pi_uid, amount, recipient_wallet,
        network, action, pi_status, verification_status, verified_at,
        verification_reference, metadata, created_at, updated_at
    ) VALUES (
        pg_catalog.btrim(p_payment_id),
        p_project_id,
        pg_catalog.btrim(p_payer_pi_uid),
        p_amount,
        pg_catalog.btrim(p_recipient_wallet),
        'mainnet',
        'add_liquidity',
        'completed',
        'verified',
        v_now,
        v_transaction_id,
        v_metadata || pg_catalog.jsonb_build_object(
            'contract', 'core_liquidity_v1',
            'accounting_effect', 'core_liquidity_only',
            'stake_created', false
        ),
        v_now,
        v_now
    )
    RETURNING * INTO v_payment;

    UPDATE public.project_treasury
    SET verified_liquidity = v_balance,
        updated_at = v_now
    WHERE id = v_treasury.id
      AND network = 'mainnet';

    INSERT INTO public.project_treasury_transactions (
        project_id, payment_id, transaction_type, amount, balance_after,
        reference, metadata, created_at, network
    ) VALUES (
        p_project_id,
        v_payment.id,
        'credit',
        p_amount,
        v_balance,
        'PI_LIQUIDITY:' || pg_catalog.btrim(p_payment_id),
        v_metadata || pg_catalog.jsonb_build_object(
            'contract', 'core_liquidity_v1',
            'accounting_effect', 'core_liquidity_only',
            'stake_created', false
        ),
        v_now,
        'mainnet'
    );

    IF v_has_binding AND v_binding.state = 'bound' THEN
        UPDATE albukhr_security.global_receiving_wallet_payment_bindings
        SET state = 'settled',
            transaction_id = v_transaction_id,
            settled_at = v_now,
            updated_at = v_now
        WHERE id = v_binding.id
          AND state = 'bound';

        IF NOT FOUND THEN
            RAISE EXCEPTION USING
                ERRCODE = '40001',
                MESSAGE = 'Global receiving-wallet payment binding changed during settlement.';
        END IF;
    END IF;

    INSERT INTO albukhr_security.admin_audit_log (
        actor_user_id, action, target_table, target_id, request_id,
        success, details, created_at
    ) VALUES (
        NULL,
        'project_liquidity_settled',
        'public.project_liquidity_payments',
        v_payment.id::text,
        p_request_id,
        true,
        pg_catalog.jsonb_build_object(
            'project_id', p_project_id,
            'project_code', v_project.project_code,
            'project_type', 'core',
            'network', 'mainnet',
            'payment_id', pg_catalog.btrim(p_payment_id),
            'amount', p_amount,
            'verified_liquidity', v_balance,
            'required_liquidity', v_treasury.required_liquidity,
            'project_status_unchanged', v_project.status,
            'verification_reference', v_transaction_id,
            'accounting_effect', 'core_liquidity_only',
            'stake_created', false,
            'global_receiving_wallet_registry_id', CASE WHEN v_has_binding THEN v_binding.registry_id ELSE NULL END,
            'global_receiving_wallet_registry_version', CASE WHEN v_has_binding THEN v_binding.registry_version ELSE NULL END
        ),
        v_now
    );

    RETURN pg_catalog.jsonb_build_object(
        'success', true,
        'idempotent', false,
        'contract', 'core_liquidity_v1',
        'network', 'mainnet',
        'payment_id', pg_catalog.btrim(p_payment_id),
        'project_id', p_project_id,
        'project_code', v_project.project_code,
        'project_status', v_project.status,
        'previous_project_status', v_project.status,
        'amount', p_amount,
        'verified_liquidity', v_balance,
        'required_liquidity', v_treasury.required_liquidity,
        'receiving_wallet_binding', CASE WHEN v_has_binding THEN 'settled' ELSE 'legacy' END,
        'accounting_effect', 'core_liquidity_only',
        'stake_created', false
    );
END;
$function$;
