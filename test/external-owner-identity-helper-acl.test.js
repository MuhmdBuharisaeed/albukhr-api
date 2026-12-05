"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const ROOT = path.resolve(__dirname, "..");
const MIGRATION_PATH = path.join(
  ROOT,
  "migrations",
  "20261205_mainnet_external_owner_identity_helper_acl_lock_v1.sql"
);

const migration = fs.readFileSync(MIGRATION_PATH, "utf8");

test("owner identity resolver ACL migration revokes only authenticated direct EXECUTE", () => {
  assert.match(
    migration,
    /REVOKE\s+EXECUTE\s+ON\s+FUNCTION\s+public\.albukhr_external_project_owner_id\s*\(\s*text\s*,\s*text\s*\)\s+FROM\s+authenticated/i
  );
  assert.equal((migration.match(/^\s*REVOKE\s+EXECUTE\b/gim) || []).length, 1);
  assert.doesNotMatch(migration, /^\s*GRANT\s+/im);
});

test("migration fails closed unless existing callers remain owner-controlled SECURITY DEFINER functions", () => {
  assert.match(migration, /v_owner_name\s*<>\s*'postgres'/i);
  assert.match(migration, /v_security_definer\s+IS\s+DISTINCT\s+FROM\s+true/i);
  assert.match(migration, /v_caller_count\s*<>\s*18\s+OR\s+v_unsafe_caller_count\s*>\s*0/i);
  assert.match(migration, /p\.prosecdef\s+IS\s+DISTINCT\s+FROM\s+true/i);
  assert.match(migration, /p\.proowner\s*<>\s*v_owner/i);
  assert.match(migration, /has_function_privilege\s*\(\s*'authenticated'/i);
});

test("migration verifies owner access remains and public-facing roles remain denied", () => {
  assert.match(migration, /has_function_privilege\s*\(\s*'anon'.*'EXECUTE'/is);
  assert.match(migration, /has_function_privilege\s*\(\s*'service_role'.*'EXECUTE'/is);
  assert.match(migration, /has_function_privilege\s*\(\s*v_owner_name.*'EXECUTE'/is);
  assert.match(migration, /PUBLIC EXECUTE grant/i);
});

test("migration contains no table-data or RLS mutations", () => {
  assert.doesNotMatch(migration, /\b(INSERT\s+INTO|UPDATE\s+[a-z_]|DELETE\s+FROM|TRUNCATE|DROP\s+TABLE|ALTER\s+TABLE)\b/i);
  assert.doesNotMatch(migration, /CREATE\s+OR\s+REPLACE\s+FUNCTION/i);
});
