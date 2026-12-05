DO $migration$
DECLARE
  v_function regprocedure;
  v_definition text;
  v_old text := $old$
           OR pg_catalog.btrim(v_treasury.treasury_wallet) <> pg_catalog.btrim(v_binding.wallet_address)
$old$;
BEGIN
  v_function := pg_catalog.to_regprocedure(
    'public.settle_project_liquidity_payment(uuid,text,text,numeric,text,text,text,uuid,jsonb)'
  );
  IF v_function IS NULL THEN
    RAISE EXCEPTION 'Expected Core liquidity settlement function signature was not found.';
  END IF;

  v_definition := pg_catalog.pg_get_functiondef(v_function);
  IF pg_catalog.strpos(v_definition, v_old) = 0 THEN
    RAISE EXCEPTION 'Expected treasury-wallet comparison was not found. No change was applied.';
  END IF;

  v_definition := pg_catalog.replace(v_definition, v_old, '');
  EXECUTE v_definition;
END;
$migration$;
