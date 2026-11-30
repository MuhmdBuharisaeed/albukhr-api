-- Adjust the monotonic version check for the AFTER INSERT lifecycle trigger.
-- The row being inserted must be excluded from MAX(version_number).
DO $patch$
DECLARE
  v_definition text;
  v_old text := $old$
       OR NEW.version_number <> (
         SELECT coalesce(max(r.version_number), 0) + 1
         FROM albukhr_security.global_receiving_wallet_registry r
         WHERE r.network = NEW.network
           AND r.asset_code = NEW.asset_code
           AND r.purpose_code = NEW.purpose_code
       )
$old$;
  v_new text := $new$
       OR NEW.version_number <> (
         SELECT coalesce(max(r.version_number), 0) + 1
         FROM albukhr_security.global_receiving_wallet_registry r
         WHERE r.network = NEW.network
           AND r.asset_code = NEW.asset_code
           AND r.purpose_code = NEW.purpose_code
           AND r.id <> NEW.id
       )
$new$;
BEGIN
  v_definition := pg_catalog.pg_get_functiondef(
    'albukhr_security.guard_global_receiving_wallet_registry()'::regprocedure
  );
  IF pg_catalog.strpos(v_definition, v_old) = 0 THEN
    RAISE EXCEPTION 'Expected Mainnet registry version-check block was not found; aborting patch.';
  END IF;
  v_definition := pg_catalog.replace(v_definition, v_old, v_new);
  EXECUTE v_definition;
END;
$patch$;
