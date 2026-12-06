-- ALBUKHR Mainnet: narrowly grant the API service role the exact columns
-- needed to verify active Admin status and Finance/Super Admin role assignment.
--
-- Root cause: the Mainnet API uses its server-side service_role Supabase client
-- to read admin_users(user_id,status,mfa_required) and
-- admin_role_assignments(user_id,role,active,revoked_at). The schema USAGE
-- grant existed, but service_role lacked SELECT on mfa_required and on the
-- role-assignment lookup columns. The route collapsed PostgREST permission
-- errors into ACTIVE_ADMIN_REQUIRED.
--
-- Scope: column-level SELECT only. No table-level SELECT, no DML, no RLS
-- changes, no auth changes, no admin assignments/data changes, no payments.

DO $preflight$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'service_role') THEN
    RAISE EXCEPTION 'Preflight failed: Supabase service_role is missing.';
  END IF;

  IF NOT pg_catalog.has_schema_privilege('service_role', 'albukhr_security', 'USAGE') THEN
    RAISE EXCEPTION 'Preflight failed: service_role lacks existing schema USAGE.';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_roles
    WHERE rolname = 'service_role'
      AND rolbypassrls = true
  ) THEN
    RAISE EXCEPTION 'Preflight failed: service_role RLS bypass property differs from the reviewed Supabase role.';
  END IF;

  IF pg_catalog.to_regclass('albukhr_security.admin_users') IS NULL
     OR pg_catalog.to_regclass('albukhr_security.admin_role_assignments') IS NULL
  THEN
    RAISE EXCEPTION 'Preflight failed: expected Admin authorization tables are missing.';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'albukhr_security'
      AND table_name = 'admin_users'
      AND column_name = 'mfa_required'
  ) OR NOT EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'albukhr_security'
      AND table_name = 'admin_role_assignments'
      AND column_name IN ('user_id', 'role', 'active', 'revoked_at')
    GROUP BY table_schema, table_name
    HAVING count(DISTINCT column_name) = 4
  ) THEN
    RAISE EXCEPTION 'Preflight failed: required Admin authorization lookup columns are incomplete.';
  END IF;

  -- Ensure this patch cannot accidentally conceal or widen existing DML
  -- grants on either protected authorization table.
  IF pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_users', 'INSERT')
     OR pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_users', 'UPDATE')
     OR pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_users', 'DELETE')
     OR pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_users', 'TRUNCATE')
     OR pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_role_assignments', 'INSERT')
     OR pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_role_assignments', 'UPDATE')
     OR pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_role_assignments', 'DELETE')
     OR pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_role_assignments', 'TRUNCATE')
  THEN
    RAISE EXCEPTION 'Preflight failed: unexpected service_role DML privileges exist on Admin authorization tables.';
  END IF;

  -- Do not add a browser-role read path as part of this server-side fix.
  IF pg_catalog.has_column_privilege('anon', 'albukhr_security.admin_users', 'mfa_required', 'SELECT')
     OR pg_catalog.has_column_privilege('authenticated', 'albukhr_security.admin_users', 'mfa_required', 'SELECT')
     OR pg_catalog.has_column_privilege('anon', 'albukhr_security.admin_role_assignments', 'user_id', 'SELECT')
     OR pg_catalog.has_column_privilege('authenticated', 'albukhr_security.admin_role_assignments', 'user_id', 'SELECT')
     OR pg_catalog.has_column_privilege('anon', 'albukhr_security.admin_role_assignments', 'role', 'SELECT')
     OR pg_catalog.has_column_privilege('authenticated', 'albukhr_security.admin_role_assignments', 'role', 'SELECT')
     OR pg_catalog.has_column_privilege('anon', 'albukhr_security.admin_role_assignments', 'active', 'SELECT')
     OR pg_catalog.has_column_privilege('authenticated', 'albukhr_security.admin_role_assignments', 'active', 'SELECT')
     OR pg_catalog.has_column_privilege('anon', 'albukhr_security.admin_role_assignments', 'revoked_at', 'SELECT')
     OR pg_catalog.has_column_privilege('authenticated', 'albukhr_security.admin_role_assignments', 'revoked_at', 'SELECT')
  THEN
    RAISE EXCEPTION 'Preflight failed: browser roles already have unexpected access to protected Admin lookup columns.';
  END IF;
END;
$preflight$;

-- Only the missing columns required by the current API queries.
GRANT SELECT (mfa_required)
  ON TABLE albukhr_security.admin_users
  TO service_role;

GRANT SELECT (user_id, role, active, revoked_at)
  ON TABLE albukhr_security.admin_role_assignments
  TO service_role;

DO $postcheck$
BEGIN
  IF NOT pg_catalog.has_column_privilege('service_role', 'albukhr_security.admin_users', 'user_id', 'SELECT')
     OR NOT pg_catalog.has_column_privilege('service_role', 'albukhr_security.admin_users', 'status', 'SELECT')
     OR NOT pg_catalog.has_column_privilege('service_role', 'albukhr_security.admin_users', 'mfa_required', 'SELECT')
  THEN
    RAISE EXCEPTION 'Postcheck failed: service_role still cannot read the exact active Admin lookup fields.';
  END IF;

  IF NOT pg_catalog.has_column_privilege('service_role', 'albukhr_security.admin_role_assignments', 'user_id', 'SELECT')
     OR NOT pg_catalog.has_column_privilege('service_role', 'albukhr_security.admin_role_assignments', 'role', 'SELECT')
     OR NOT pg_catalog.has_column_privilege('service_role', 'albukhr_security.admin_role_assignments', 'active', 'SELECT')
     OR NOT pg_catalog.has_column_privilege('service_role', 'albukhr_security.admin_role_assignments', 'revoked_at', 'SELECT')
  THEN
    RAISE EXCEPTION 'Postcheck failed: service_role still cannot read the exact Admin role lookup fields.';
  END IF;

  IF pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_users', 'SELECT')
     OR pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_role_assignments', 'SELECT')
  THEN
    RAISE EXCEPTION 'Postcheck failed: table-level SELECT was granted unexpectedly.';
  END IF;

  IF pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_users', 'INSERT')
     OR pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_users', 'UPDATE')
     OR pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_users', 'DELETE')
     OR pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_users', 'TRUNCATE')
     OR pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_role_assignments', 'INSERT')
     OR pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_role_assignments', 'UPDATE')
     OR pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_role_assignments', 'DELETE')
     OR pg_catalog.has_table_privilege('service_role', 'albukhr_security.admin_role_assignments', 'TRUNCATE')
  THEN
    RAISE EXCEPTION 'Postcheck failed: service_role has DML privileges on Admin authorization tables.';
  END IF;

  IF pg_catalog.has_column_privilege('anon', 'albukhr_security.admin_users', 'mfa_required', 'SELECT')
     OR pg_catalog.has_column_privilege('authenticated', 'albukhr_security.admin_users', 'mfa_required', 'SELECT')
     OR pg_catalog.has_column_privilege('anon', 'albukhr_security.admin_role_assignments', 'user_id', 'SELECT')
     OR pg_catalog.has_column_privilege('authenticated', 'albukhr_security.admin_role_assignments', 'user_id', 'SELECT')
     OR pg_catalog.has_column_privilege('anon', 'albukhr_security.admin_role_assignments', 'role', 'SELECT')
     OR pg_catalog.has_column_privilege('authenticated', 'albukhr_security.admin_role_assignments', 'role', 'SELECT')
     OR pg_catalog.has_column_privilege('anon', 'albukhr_security.admin_role_assignments', 'active', 'SELECT')
     OR pg_catalog.has_column_privilege('authenticated', 'albukhr_security.admin_role_assignments', 'active', 'SELECT')
     OR pg_catalog.has_column_privilege('anon', 'albukhr_security.admin_role_assignments', 'revoked_at', 'SELECT')
     OR pg_catalog.has_column_privilege('authenticated', 'albukhr_security.admin_role_assignments', 'revoked_at', 'SELECT')
  THEN
    RAISE EXCEPTION 'Postcheck failed: browser roles can read protected Admin lookup columns.';
  END IF;
END;
$postcheck$;
