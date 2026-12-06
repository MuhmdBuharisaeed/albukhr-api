"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const migrationPath = path.join(
  __dirname,
  "..",
  "migrations",
  "20261206064014_mainnet_a2u_inspector_admin_lookup_column_grants_v1.sql"
);
const sql = fs.readFileSync(migrationPath, "utf8");

test("migration grants only the missing Admin lookup columns to server-side service_role", () => {
  assert.match(sql, /GRANT SELECT\s*\(mfa_required\)\s*ON TABLE albukhr_security\.admin_users\s*TO service_role/i);
  assert.match(sql, /GRANT SELECT\s*\(user_id,\s*role,\s*active,\s*revoked_at\)\s*ON TABLE albukhr_security\.admin_role_assignments\s*TO service_role/i);
});

test("migration does not grant table-level SELECT or browser-role access", () => {
  assert.doesNotMatch(sql, /GRANT SELECT\s+ON TABLE albukhr_security\.admin_users/i);
  assert.doesNotMatch(sql, /GRANT SELECT\s+ON TABLE albukhr_security\.admin_role_assignments/i);
  assert.doesNotMatch(sql, /TO\s+(?:anon|authenticated)\b/i);
  assert.match(sql, /has_table_privilege\('service_role', 'albukhr_security\.admin_users', 'SELECT'\)/);
  assert.match(sql, /has_table_privilege\('service_role', 'albukhr_security\.admin_role_assignments', 'SELECT'\)/);
});

test("migration preflights required schema, relations, columns and service_role boundary", () => {
  assert.match(sql, /has_schema_privilege\('service_role', 'albukhr_security', 'USAGE'\)/);
  assert.match(sql, /rolbypassrls = true/);
  assert.match(sql, /albukhr_security\.admin_users/);
  assert.match(sql, /albukhr_security\.admin_role_assignments/);
  assert.match(sql, /mfa_required/);
  assert.match(sql, /revoked_at/);
});

test("migration verifies exact SELECT access and excludes DML after the grants", () => {
  assert.match(sql, /has_column_privilege\('service_role', 'albukhr_security\.admin_users', 'mfa_required', 'SELECT'\)/);
  assert.match(sql, /has_column_privilege\('service_role', 'albukhr_security\.admin_role_assignments', 'role', 'SELECT'\)/);
  for (const privilege of ["INSERT", "UPDATE", "DELETE", "TRUNCATE"]) {
    assert.ok(sql.includes(`'${privilege}'`), `migration checks ${privilege} remains absent`);
  }
  assert.match(sql, /has_column_privilege\('authenticated', 'albukhr_security\.admin_role_assignments', 'user_id', 'SELECT'\)/);
});

test("migration has no row writes, role changes or payment code", () => {
  assert.doesNotMatch(sql, /\b(?:INSERT\s+INTO|UPDATE|DELETE\s+FROM|TRUNCATE)\s+albukhr_security\.(?:admin_users|admin_role_assignments)\b/i);
  assert.doesNotMatch(sql, /\b(?:INSERT\s+INTO|UPDATE|DELETE\s+FROM)\s+public\.(?:withdrawal_requests|withdrawal_payout_attempts)\b/i);
  assert.doesNotMatch(sql, /PI_A2U_ENABLED|MAINNET_A2U_OFFICIALLY_SUPPORTED|mark_withdrawal_paid|createA2UPayment/i);
});

console.log("Static contract: Mainnet A2U inspector Admin lookup grants.");
