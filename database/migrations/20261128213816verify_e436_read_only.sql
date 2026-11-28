-- E4.3.6 read-only Mainnet verification. This script does not mutate data.

SELECT name, version
FROM supabase_migrations.schema_migrations
WHERE name = 'mainnet_external_custody_profile_provenance_and_start_gate_v1';

SELECT column_name, data_type, is_nullable
FROM information_schema.columns
WHERE table_schema = 'albukhr_security'
  AND table_name = 'external_project_custody_profiles'
  AND column_name IN (
    'source_funding_plan_id',
    'source_due_diligence_case_id',
    'source_risk_profile_id'
  )
ORDER BY column_name;

SELECT
  (SELECT count(*) FROM albukhr_security.external_project_custody_profiles WHERE network = 'mainnet') AS custody_profiles,
  (SELECT count(*) FROM albukhr_security.external_project_custody_controls WHERE network = 'mainnet') AS custody_controls,
  (SELECT count(*) FROM albukhr_security.financial_custody_accounts WHERE network = 'mainnet') AS global_custody_accounts,
  (SELECT count(*) FROM albukhr_security.financial_custody_evidence WHERE network = 'mainnet') AS custody_evidence,
  (SELECT count(*) FROM albukhr_security.financial_custody_balance_snapshots WHERE network = 'mainnet') AS balance_snapshots,
  (SELECT count(*) FROM albukhr_security.financial_custody_review_events WHERE network = 'mainnet') AS custody_review_events,
  (SELECT count(*) FROM albukhr_security.external_project_custody_account_links WHERE network = 'mainnet') AS custody_account_links;

SELECT
  p.proname,
  p.prosecdef AS security_definer,
  p.proconfig AS function_settings,
  has_function_privilege('anon', p.oid, 'EXECUTE') AS anon_execute,
  has_function_privilege('authenticated', p.oid, 'EXECUTE') AS authenticated_execute,
  has_function_privilege('service_role', p.oid, 'EXECUTE') AS service_role_execute
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'albukhr_security'
  AND p.proname IN (
    'get_external_project_custody_profile_directory',
    'start_external_project_custody_review',
    'configure_external_project_custody',
    'review_external_project_custody_control',
    'complete_external_project_custody_review',
    'get_external_project_custody_admin_workspace',
    'external_project_custody_sources_current'
  )
ORDER BY p.proname;
