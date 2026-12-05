"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { API_ROOT, configuredFile } = require("./helpers/workspace");

const client = fs.readFileSync(path.join(API_ROOT, "src/pi-a2u-client.js"), "utf8");
const service = fs.readFileSync(path.join(API_ROOT, "src/a2u-payout-service.js"), "utf8");
const cron = fs.readFileSync(path.join(API_ROOT, "scripts/a2u-payout-cron.js"), "utf8");
const sqlPath = configuredFile(
  "ALBUKHR_SQL_DIR",
  "sql",
  "NOT_READY_DO_NOT_APPLY_ALBUKHR_A2U_SQL_CANDIDATE_v6.sql"
);

test("Mainnet A2U remains hard-disabled in source regardless of environment flags", () => {
  assert.match(client, /const MAINNET_A2U_OFFICIALLY_SUPPORTED = false;/);
  assert.match(client, /envBoolean\("PI_A2U_ENABLED", false\)/);
  assert.match(client, /envBoolean\("PI_A2U_MAINNET_APPROVED", false\)/);
  assert.match(client, /function requireA2UEnabled\(\)/);
  assert.match(client, /A2U_MAINNET_DISABLED/);
});

test("A2U SDK and payout code remain behind the source-level Mainnet gate", () => {
  assert.match(client, /import\("pi-backend"\)/);
  assert.match(client, /requireMainnetPiSdkEnvironment\(\)/);
  assert.match(client, /process\.env\.PI_ENV = "production"/);
  assert.match(client, /Cache only the SDK constructor, never the stateful SDK client/);
  assert.doesNotMatch(client, /let piClientPromise = null/);
  assert.match(service, /claim_a2u_withdrawal_payout_v2/);
  assert.match(service, /record_a2u_withdrawal_payout_progress_v2/);
  assert.match(service, /payment_creation_started_at/);
  assert.match(service, /submission_started_at/);
  assert.match(service, /A2U_PAYMENT_CREATION_OUTCOME_UNCERTAIN/);
  assert.match(service, /A2U_SUBMISSION_OUTCOME_UNCERTAIN/);
  assert.match(service, /finalize_a2u_withdrawal_payout_v2/);
  assert.match(service, /transaction_verified === true && payment\.transaction\?\.verified === true/);
  assert.match(service, /payment\.to_address/);
});

test("A2U worker checks its disabled gate before payout queue processing", () => {
  const gateIndex = cron.indexOf("if (!a2uEnabled())");
  const workerCallIndex = cron.indexOf("await processApprovedWithdrawals(");
  assert.ok(gateIndex >= 0, "the disabled source-level gate must exist");
  assert.ok(workerCallIndex > gateIndex, "the payout queue processor must only be called after the disabled gate");
  assert.match(cron, /no queue read or payout attempted/i);
});

test("A2U SQL candidate contract is checked only when the external SQL directory is configured", {
  skip: sqlPath ? false : "Companion SQL repository not configured; set ALBUKHR_SQL_DIR to its exact directory."
}, () => {
  const sql = fs.readFileSync(sqlPath, "utf8");
  assert.match(sql, /revoke all on function public\.finalize_a2u_withdrawal_payout_v2/);
  assert.match(sql, /already_processing.*null::uuid, null::uuid, null::text, null::text/s);
  assert.match(sql, /pg_catalog\.lower\(coalesce\(v_request\.status, ''\)\) <> 'approved'/);
  assert.match(sql, /grant execute on function public\.finalize_a2u_withdrawal_payout_v2.*to service_role/s);
  assert.match(sql, /create or replace function public\.get_a2u_remaining_stake_balance_v1/);
  assert.match(sql, /wr\.status in \('pending', 'approved', 'paid'\)/);
  assert.match(sql, /create or replace function public\.create_my_withdrawal_request\(\s*p_pi_uid text,\s*p_network text/s);
  assert.match(sql, /create or replace function public\.create_my_withdrawal_request\(\s*p_pi_uid text,\s*p_stake_id uuid/s);
  assert.match(sql, /p_payment_creation_started boolean default false/);
  assert.match(sql, /p_submission_started boolean default false/);
});
