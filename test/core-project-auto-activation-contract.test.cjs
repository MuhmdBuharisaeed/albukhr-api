const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const migrationPath = path.join(
  __dirname,
  "..",
  "migrations",
  "20261211071500_mainnet_core_project_auto_activation_v1.sql"
);
const sql = fs.readFileSync(migrationPath, "utf8");

function functionBody(name) {
  const marker = `CREATE OR REPLACE FUNCTION albukhr_security.${name}`;
  const start = sql.indexOf(marker);
  assert.notEqual(start, -1, `missing function: ${name}`);
  const asMarker = sql.indexOf("AS $function$", start);
  assert.notEqual(asMarker, -1, `missing function body: ${name}`);
  const end = sql.indexOf("$function$;", asMarker + "AS $function$".length);
  assert.notEqual(end, -1, `unterminated function: ${name}`);
  return sql.slice(asMarker, end);
}

test("manual activation keeps the existing three-role allow-list", () => {
  const body = functionBody("activate_core_project");
  assert.match(body, /ara\.role IN \('super_admin','finance_admin','approval_admin'\)/);
  assert.match(body, /auth\.jwt\(\)->>'aal'/);
  assert.match(sql, /has_function_privilege\(\s*'authenticated'/);
  assert.match(sql, /authenticated manual Core activation EXECUTE permission was lost/);
});

test("final activation uses a separate immutable activation snapshot", () => {
  assert.match(sql, /CREATE TABLE albukhr_security\.core_project_activation_snapshots/);
  assert.match(sql, /evaluation_state IN \('blocked','ready_for_activation'\)/);
  assert.match(sql, /core_project_activation_snapshot_hash_guard/);
  assert.match(sql, /core_project_activation_snapshots_immutable/);
  assert.match(sql, /pre_liquidity_snapshot_id uuid NULL/);
});


test("migration preflight refuses collisions with existing auto-activation tables and helper RPCs", () => {
  assert.match(sql, /to_regclass\('albukhr_security\.core_project_activation_snapshots'\) IS NOT NULL/);
  assert.match(sql, /to_regclass\('albukhr_security\.core_project_activation_control_events'\) IS NOT NULL/);
  assert.match(sql, /core_project_activation_readiness_details_v1\(uuid\)'\) IS NOT NULL/);
  assert.match(sql, /core_project_activation_finalize_v1\(uuid,uuid,text,text,uuid,uuid,text\)'\) IS NOT NULL/);
});

test("the existing pre-liquidity state contract is not altered", () => {
  assert.doesNotMatch(sql, /ALTER\s+TABLE\s+albukhr_security\.core_project_readiness_snapshots/i);
  assert.doesNotMatch(sql, /DROP\s+CONSTRAINT[^;]*core_readiness_snapshot_state_ck/i);
  assert.doesNotMatch(sql, /(?:CREATE|ALTER|DROP)\s+TABLE\s+(?:IF NOT EXISTS\s+)?albukhr_security\.core_project_readiness_snapshots/i);
  assert.doesNotMatch(sql, /core_readiness_snapshot_state_ck/);
});

test("Pi Multisig wallet evidence must be active, independently verified and not pending", () => {
  const body = functionBody("core_project_activation_readiness_details_v1");
  assert.match(body, /global_receiving_wallet_registry/);
  assert.match(body, /v_wallet\.verified_by IS NULL/);
  assert.match(body, /v_wallet\.activated_by IS NULL/);
  assert.match(body, /evidence_sha256/);
  assert.match(body, /verification_evidence_reference/);
  assert.match(body, /v_wallet\.verification_evidence_reference[\s\S]*LIKE '%pending%'/);
  assert.match(body, /v_wallet\.verification_evidence_reference[\s\S]*LIKE '%awaiting%'/);
  assert.doesNotMatch(body, /lower\(coalesce\(v_wallet\.evidence_reference,''\)\) LIKE '%pending%'/);
  const scheduler = functionBody("run_core_project_auto_activation_cycle_v1");
  assert.match(scheduler, /w\.verification_evidence_reference[\s\S]*NOT LIKE '%pending%'/);
});

test("global and project activation holds are Super Admin AAL2 controlled", () => {
  const body = functionBody("record_core_project_activation_hold_v1");
  assert.match(body, /assert_financial_control_super_admin\(\)/);
  assert.match(body, /scope_code/);
  assert.match(body, /'global'/);
  assert.match(body, /'project'/);
  assert.match(body, /core_project_activation_control_events/);
});

test("automatic activation is Mainnet Core only and excludes protected Hauwal Slot 7", () => {
  const body = functionBody("run_core_project_auto_activation_cycle_v1");
  assert.match(body, /session_user\s*<>\s*'postgres'/);
  assert.match(body, /p\.network='mainnet'/);
  assert.match(body, /p\.project_type='core'/);
  assert.match(body, /p\.core_slot BETWEEN 1 AND 6/);
  assert.match(body, /p\.project_code <> 'HAUWAL-6552'/);
  assert.match(body, /p\.status='approved'/);
  assert.match(body, /IF v_activated > 0 THEN\s+EXIT;/);
});

test("automatic cycle creates no payments, stakes, reserves or custody balances", () => {
  const body = functionBody("run_core_project_auto_activation_cycle_v1");
  assert.doesNotMatch(body, /\b(?:INSERT\s+INTO|UPDATE)\s+(?:public\.)?(?:stakes|project_liquidity_payments|project_treasury|project_treasury_transactions)\b/i);
  assert.doesNotMatch(body, /\b(?:INSERT\s+INTO|UPDATE)\s+albukhr_security\.(?:financial_custody_accounts|financial_custody_balance_snapshots)\b/i);
  assert.doesNotMatch(body, /settle_project_liquidity_payment|create_stake_from_completed_payment/i);
});

test("finalizer revalidates current gates and locks readiness sources through status transition", () => {
  const body = functionBody("core_project_activation_finalize_v1");
  assert.match(body, /pg_advisory_xact_lock/);
  assert.match(body, /LOCK TABLE[\s\S]*IN SHARE MODE/);
  assert.match(body, /core_project_activation_readiness_details_v1/);
  assert.match(body, /v_current_hash IS DISTINCT FROM v_snapshot\.content_sha256/);
  assert.match(body, /UPDATE public\.projects[\s\S]*SET status='active'/);
});

test("activation writes only lifecycle status plus audit evidence", () => {
  const body = functionBody("core_project_activation_finalize_v1");
  assert.match(body, /UPDATE public\.projects[\s\S]*SET status='active'/);
  assert.match(body, /INSERT INTO albukhr_security\.admin_audit_log/);
  assert.doesNotMatch(body, /INSERT\s+INTO\s+public\.(?:stakes|project_liquidity_payments|project_treasury_transactions)/i);
  assert.doesNotMatch(body, /UPDATE\s+public\.project_treasury\b/i);
});

test("scheduler is one-minute, idempotently named, and calls only the Core auto-cycle RPC", () => {
  assert.match(sql, /'albukhr-core-project-auto-activation-v1'/);
  assert.match(sql, /'\* \* \* \* \*'/);
  assert.match(sql, /select albukhr_security\.run_core_project_auto_activation_cycle_v1\(\);/);
  assert.match(sql, /WHERE jobname='albukhr-core-project-auto-activation-v1'/);
});

test("existing Mainnet-to-Testnet registry sync trigger is not dropped or replaced", () => {
  assert.doesNotMatch(sql, /DROP\s+TRIGGER[^;]*trg_notify_testnet_project_registry_sync/i);
  assert.doesNotMatch(sql, /DROP\s+FUNCTION[^;]*notify_testnet_project_registry_sync/i);
  assert.doesNotMatch(sql, /CREATE\s+OR\s+REPLACE\s+FUNCTION\s+public\.notify_testnet_project_registry_sync/i);
});


test("HAUWAL Slot 7 retains its existing manual activation contract and is excluded from the new evaluator/finalizer", () => {
  const manual = functionBody("activate_core_project");
  const evaluator = functionBody("core_project_activation_evaluate_snapshot_v1");
  const finalizer = functionBody("core_project_activation_finalize_v1");
  assert.match(manual, /v_project\.core_slot=7 OR v_project\.project_code='HAUWAL-6552'/);
  assert.match(manual, /legacy_hauwal_slot7_manual_v1/);
  assert.match(manual, /IF v_project\.core_slot=7 OR v_project\.project_code='HAUWAL-6552'/);
  assert.match(manual, /verified_liquidity/);
  assert.match(manual, /published_term_count/);
  assert.match(evaluator, /HAUWAL-6552 \/ Core Slot 7 is excluded/);
  assert.match(finalizer, /HAUWAL-6552 \/ Core Slot 7 is excluded/);
  const scheduler = functionBody("run_core_project_auto_activation_cycle_v1");
  assert.match(scheduler, /p\.core_slot BETWEEN 1 AND 6/);
});

test("activation holds are scoped to managed Core Slots 1-6, not protected Hauwal Slot 7", () => {
  const details = functionBody("core_project_activation_readiness_details_v1");
  const hold = functionBody("record_core_project_activation_hold_v1");
  assert.match(details, /v_project\.core_slot BETWEEN 1 AND 6/);
  assert.match(hold, /HAUWAL-6552 \/ Core Slot 7 remains outside the new activation-control scope/);
});


test("security-definer RPCs have explicit least-privilege execute grants", () => {
  assert.match(sql, /REVOKE ALL ON FUNCTION albukhr_security\.get_core_project_activation_readiness_status_v1\(uuid\) FROM PUBLIC,anon,service_role/);
  assert.match(sql, /REVOKE ALL ON FUNCTION albukhr_security\.record_core_project_activation_hold_v1\(uuid,boolean,text,uuid\) FROM PUBLIC,anon,service_role/);
  assert.match(sql, /GRANT EXECUTE ON FUNCTION albukhr_security\.get_core_project_activation_readiness_status_v1\(uuid\) TO authenticated/);
  assert.match(sql, /GRANT EXECUTE ON FUNCTION albukhr_security\.record_core_project_activation_hold_v1\(uuid,boolean,text,uuid\) TO authenticated/);
});

test("manual activation permission is not revoked from authenticated", () => {
  assert.doesNotMatch(
    sql,
    /REVOKE\s+ALL\s+ON\s+FUNCTION\s+albukhr_security\.activate_core_project\([^;]*FROM[^;]*authenticated/i
  );
});
