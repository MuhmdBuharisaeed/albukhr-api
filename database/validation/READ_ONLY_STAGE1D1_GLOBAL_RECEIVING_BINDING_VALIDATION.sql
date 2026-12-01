-- READ-ONLY validation queries for Stage 1D1 review draft.
-- Run only after the corresponding reviewed migration has been applied.

SELECT
  to_regclass('albukhr_security.global_receiving_wallet_registry') AS registry_table,
  to_regclass('albukhr_security.global_receiving_wallet_payment_bindings') AS payment_binding_table,
  to_regprocedure('albukhr_security.resolve_global_receiving_wallet_service_v1()') AS resolver_rpc,
  to_regprocedure('albukhr_security.bind_global_receiving_wallet_payment_v1(text,text,uuid,text,numeric,text,uuid,integer,text,jsonb)') AS bind_rpc,
  to_regprocedure('albukhr_security.get_global_receiving_wallet_payment_binding_v1(text,text,uuid,text,numeric,text)') AS binding_lookup_rpc;

SELECT
  has_function_privilege('service_role','albukhr_security.resolve_global_receiving_wallet_service_v1()','EXECUTE') AS service_can_resolve,
  has_function_privilege('authenticated','albukhr_security.resolve_global_receiving_wallet_service_v1()','EXECUTE') AS authenticated_cannot_resolve,
  has_function_privilege('anon','albukhr_security.resolve_global_receiving_wallet_service_v1()','EXECUTE') AS anon_cannot_resolve,
  has_function_privilege('service_role','albukhr_security.bind_global_receiving_wallet_payment_v1(text,text,uuid,text,numeric,text,uuid,integer,text,jsonb)','EXECUTE') AS service_can_bind,
  has_function_privilege('authenticated','albukhr_security.bind_global_receiving_wallet_payment_v1(text,text,uuid,text,numeric,text,uuid,integer,text,jsonb)','EXECUTE') AS authenticated_cannot_bind,
  has_function_privilege('anon','albukhr_security.bind_global_receiving_wallet_payment_v1(text,text,uuid,text,numeric,text,uuid,integer,text,jsonb)','EXECUTE') AS anon_cannot_bind;

SELECT
  (SELECT count(*) FROM albukhr_security.global_receiving_wallet_payment_bindings) AS binding_rows,
  (SELECT count(*) FROM albukhr_security.global_receiving_wallet_payment_bindings WHERE state='bound') AS bound_rows,
  (SELECT count(*) FROM albukhr_security.global_receiving_wallet_payment_bindings WHERE state='settled') AS settled_rows,
  (SELECT count(*) FROM albukhr_security.global_receiving_wallet_payment_bindings WHERE state='cancelled') AS cancelled_rows;
