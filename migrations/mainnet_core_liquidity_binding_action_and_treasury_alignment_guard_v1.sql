DO $migration$
DECLARE
  v_function regprocedure;
  v_definition text;
  v_old_action text := $old$
    v_expected_action := CASE
        WHEN v_metadata->>'engine' = 'CORE_INVESTMENT_V1' THEN 'core_investment'
        ELSE 'add_liquidity'
    END;
$old$;
  v_new_action text := $new$
    v_expected_action := 'add_liquidity';

    IF coalesce((v_metadata->>'require_global_receiving_wallet_binding')::boolean, false)
       AND (
         v_metadata->>'engine' IS DISTINCT FROM 'CORE_LIQUIDITY_V1'
         OR v_metadata->>'action' IS DISTINCT FROM 'add_liquidity'
         OR v_metadata->>'project_type' IS DISTINCT FROM 'core'
         OR v_metadata->>'network' IS DISTINCT FROM 'mainnet'
       )
    THEN
        RAISE EXCEPTION USING
            ERRCODE = '22023',
            MESSAGE = 'New Mainnet Core liquidity settlement requires the CORE_LIQUIDITY_V1 add_liquidity contract.';
    END IF;
$new$;
  v_old_binding text := $old$
        IF v_binding.project_type <> 'core'
           OR v_binding.project_id <> p_project_id
$old$;
  v_new_binding text := $new$
        IF v_binding.project_type <> 'core'
           OR v_binding.action <> 'add_liquidity'
           OR pg_catalog.btrim(v_treasury.treasury_wallet) <> pg_catalog.btrim(v_binding.wallet_address)
           OR v_binding.project_id <> p_project_id
$new$;
BEGIN
  v_function := pg_catalog.to_regprocedure(
    'public.settle_project_liquidity_payment(uuid,text,text,numeric,text,text,text,uuid,jsonb)'
  );
  IF v_function IS NULL THEN
    RAISE EXCEPTION 'Expected Core liquidity settlement function signature was not found.';
  END IF;

  v_definition := pg_catalog.pg_get_functiondef(v_function);

  IF pg_catalog.strpos(v_definition, v_old_action) = 0
     OR pg_catalog.strpos(v_definition, v_old_binding) = 0
  THEN
    RAISE EXCEPTION 'Settlement function source did not match the expected pre-hardening definition. No changes were applied.';
  END IF;

  v_definition := pg_catalog.replace(v_definition, v_old_action, v_new_action);
  v_definition := pg_catalog.replace(v_definition, v_old_binding, v_new_binding);

  EXECUTE v_definition;
END;
$migration$;
