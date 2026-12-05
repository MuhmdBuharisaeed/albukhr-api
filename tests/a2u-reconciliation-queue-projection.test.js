"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const migrationPath = path.join(
  __dirname,
  "../migrations/20261205_mainnet_a2u_reconciliation_timestamps_v1.sql"
);
const sql = fs.readFileSync(migrationPath, "utf8");

test("reconciliation queue returns the persisted payment creation/submission timestamps", () => {
  assert.match(sql, /a\.payment_creation_started_at\s*,\s*a\.submission_started_at/i);
  const functionBody = sql.split("CREATE OR REPLACE FUNCTION")[1].split("$function$;")[0];
  assert.doesNotMatch(functionBody, /NULL\s*::\s*timestamptz\s+AS\s+payment_creation_started_at/i);
  assert.doesNotMatch(functionBody, /NULL\s*::\s*timestamptz\s+AS\s+submission_started_at/i);
});

test("reconciliation RPC retains Mainnet, AAL2, active-admin and Finance/Super Admin checks", () => {
  assert.match(sql, /auth\.jwt\(\)->>'aal'.*'aal2'/s);
  assert.match(sql, /au\.status::text\s*=\s*'active'/);
  assert.match(sql, /ar\.role::text\s+IN\s*\('super_admin',\s*'finance_admin'\)/);
  assert.match(sql, /wr\.network\s*=\s*'mainnet'/);
  assert.match(sql, /a\.network\s*=\s*'mainnet'/);
});

test("reconciliation RPC remains a read-only SECURITY DEFINER function with an empty search_path", () => {
  assert.match(sql, /RETURNS jsonb[\s\S]*?SECURITY DEFINER[\s\S]*?SET search_path TO ''/i);
  const functionBody = sql.split("CREATE OR REPLACE FUNCTION")[1].split("$function$;")[0];
  assert.doesNotMatch(functionBody, /\b(?:INSERT\s+INTO|UPDATE\s+\w|DELETE\s+FROM)\b/i);
  assert.match(functionBody, /pg_catalog\.jsonb_agg/);
});

test("migration preflight and postcheck preserve the established RPC grants", () => {
  assert.match(sql, /has_function_privilege\('authenticated',\s*v_oid,\s*'EXECUTE'\)/);
  assert.match(sql, /has_function_privilege\('anon',\s*v_oid,\s*'EXECUTE'\)/);
  assert.match(sql, /has_function_privilege\('service_role',\s*v_oid,\s*'EXECUTE'\)/);
  assert.match(sql, /acl\.grantee\s*=\s*0[\s\S]*?acl\.privilege_type\s*=\s*'EXECUTE'/);
  assert.match(sql, /timestamp-placeholder baseline/);
  assert.match(sql, /Postcheck failed/);
  assert.doesNotMatch(sql, /\b(?:GRANT|REVOKE)\s+EXECUTE\b/i);
});

console.log("PASS: A2U reconciliation queue timestamp projection contract.");
