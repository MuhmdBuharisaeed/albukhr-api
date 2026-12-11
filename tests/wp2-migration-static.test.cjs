"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const migration = fs.readFileSync(path.join(__dirname, "../migrations/20261211_core_financial_backend_guards_v1.sql"), "utf8");

test("WP2 migration is additive and does not remove existing financial data", () => {
  assert.match(migration, /CREATE TABLE albukhr_security\.core_liquidity_capacity_reservations/i);
  assert.match(migration, /proposed WP2 RPC signatures already exist/i);
  assert.doesNotMatch(migration, /\bDROP\s+(TABLE|FUNCTION|SCHEMA)\b/i);
  assert.doesNotMatch(migration, /\bDELETE\s+FROM\b/i);
});

test("liquidity reservation serializes on project and treasury and prevents overfunding", () => {
  assert.match(migration, /FROM public\.projects p[\s\S]*FOR UPDATE/i);
  assert.match(migration, /FROM public\.project_treasury t[\s\S]*FOR UPDATE/i);
  assert.match(migration, /verified_liquidity \+ v_reserved \+ p_amount > v_treasury\.required_liquidity/i);
  assert.match(migration, /p_amount <> pg_catalog\.round\(p_amount,9\)/i);
  assert.match(migration, /v_reserved_other > v_treasury\.required_liquidity/i);
  assert.match(migration, /pg_catalog\.btrim\(v_treasury\.treasury_wallet\)<>pg_catalog\.btrim\(p_wallet_address\)/i);
  assert.match(migration, /assert_core_project_liquidity_readiness_snapshot_v1\([\s\S]*p_project_id,v_snapshot_id,v_snapshot_hash,v_now,true/i);
  assert.match(migration, /state='settled'/i);
  assert.match(migration, /state='cancelled'/i);
});

test("the settlement and cancellation source patches are guarded by exact anchors", () => {
  assert.match(migration, /Settlement declaration anchor mismatch/i);
  assert.match(migration, /Settlement capacity guard anchor mismatch/i);
  assert.match(migration, /Cancellation lock-order anchor mismatch/i);
  assert.match(migration, /Cancellation reservation-release anchor mismatch/i);
  assert.match(migration, /pg_catalog\.length\(v_src\)-pg_catalog\.length\(pg_catalog\.replace\(v_src,v_old,''\)\)/i);
  assert.doesNotMatch(migration, /IF pg_catalog\.strpos\(v_src,v_old\)=0 THEN RAISE EXCEPTION/i);
});

test("Core withdrawal review RPCs enforce AAL2 and reject non-Core project IDs", () => {
  assert.match(migration, /get_core_withdrawal_review_queue_v1/i);
  assert.match(migration, /review_core_withdrawal_request_v1/i);
  assert.match(migration, /coalesce\(auth\.jwt\(\)->>'aal',''\)<>\s*'aal2'/i);
  assert.match(migration, /p\.project_type='core' AND p\.core_slot BETWEEN 1 AND 7/i);
  assert.match(migration, /core_withdrawal_project_scope_invalid/i);
  assert.match(migration, /p_decision IS NULL OR p_decision NOT IN \('approve','reject'\)/i);
});

test("new private capacity table remains non-readable through direct browser roles", () => {
  assert.match(migration, /ENABLE ROW LEVEL SECURITY/i);
  assert.match(migration, /FORCE ROW LEVEL SECURITY/i);
  assert.match(migration, /REVOKE ALL ON TABLE albukhr_security\.core_liquidity_capacity_reservations FROM PUBLIC, anon, authenticated, service_role/i);
});

test("U2A/A2U release gates are not enabled by this candidate", () => {
  assert.doesNotMatch(migration, /CORE_LIQUIDITY_U2A_ENABLED\s*=\s*true/i);
  assert.doesNotMatch(migration, /MAINNET_A2U_OFFICIALLY_SUPPORTED\s*=\s*true/i);
  assert.doesNotMatch(migration, /TREASURY_DISBURSEMENT_EXECUTION_ENABLED\s*=\s*true/i);
});
