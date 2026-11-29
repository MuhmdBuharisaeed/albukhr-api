create or replace function albukhr_security.test_internal_v2()
returns jsonb language sql security definer
set search_path=albukhr_security,public,pg_catalog
as $f$ select jsonb_build_object('network','mainnet','ok',true); $f$;
