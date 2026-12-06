"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const migrationPath = path.join(
  __dirname,
  "..",
  "migrations",
  "20261206050420_mainnet_withdrawal_review_attempt_guard_v1.sql"
);
const sql = fs.readFileSync(migrationPath, "utf8");

function reviewFunctionChunk() {
  const start = sql.indexOf("CREATE OR REPLACE FUNCTION albukhr_security.review_withdrawal_request");
  assert.notEqual(start, -1, "review RPC replacement must be present");
  const bodyStart = sql.indexOf("AS $function$", start);
  const bodyEnd = sql.indexOf("$function$;", bodyStart);
  assert.ok(bodyStart > start && bodyEnd > bodyStart, "review RPC body must be complete");
  return sql.slice(bodyStart, bodyEnd);
}

test("migration preflights the existing review RPC, grants and both A2U claim locks", () => {
  assert.match(sql, /to_regprocedure\(\s*'albukhr_security\.review_withdrawal_request\(uuid,text,text\)'/);
  assert.match(sql, /has_function_privilege\('authenticated', v_review_oid, 'EXECUTE'\)/);
  assert.match(sql, /has_function_privilege\('anon', v_review_oid, 'EXECUTE'\)/);
  assert.match(sql, /has_function_privilege\('service_role', v_review_oid, 'EXECUTE'\)/);
  assert.match(sql, /public\.claim_a2u_withdrawal_payout_v2\(uuid\)/);
  assert.match(sql, /public\.claim_a2u_withdrawal_payout\(uuid\)/);
  assert.match(sql, /locks the withdrawal row before attempt insertion/i);
});

test("review RPC retains active Admin, role, AAL2 and Mainnet checks", () => {
  const fn = reviewFunctionChunk();
  assert.match(fn, /auth\.uid\(\)/);
  assert.match(fn, /auth\.jwt\(\)->>'aal'[\s\S]*?aal2/);
  assert.match(fn, /albukhr_security\.admin_users/);
  assert.match(fn, /albukhr_security\.admin_role_assignments/);
  assert.match(fn, /'super_admin', 'finance_admin', 'approval_admin'/);
  assert.match(fn, /network = 'mainnet'/);
  assert.match(sql, /LANGUAGE plpgsql\s+SECURITY DEFINER\s+SET search_path TO ''/);
});

test("payout attempt guard executes after locking the withdrawal and before review update", () => {
  const fn = reviewFunctionChunk();
  const lockAt = fn.indexOf("FOR UPDATE");
  const attemptGuardAt = fn.indexOf("FROM public.withdrawal_payout_attempts");
  const updateAt = fn.indexOf("UPDATE public.withdrawal_requests");
  assert.ok(lockAt >= 0 && attemptGuardAt > lockAt && updateAt > attemptGuardAt);
  assert.match(fn, /automated_payout_requires_reconciliation/);
});

test("migration does not write payout attempts, change A2U gates or alter grants", () => {
  const fn = reviewFunctionChunk();
  assert.doesNotMatch(fn, /\b(?:INSERT\s+INTO|UPDATE|DELETE\s+FROM|TRUNCATE)\s+public\.withdrawal_payout_attempts\b/i);
  assert.doesNotMatch(sql, /PI_A2U_ENABLED|MAINNET_A2U_OFFICIALLY_SUPPORTED|createA2UPayment|submitA2UPayment/i);
  assert.doesNotMatch(sql, /\bGRANT\b|\bREVOKE\b/i);
});

test("existing review and rejection audit events remain in the function", () => {
  const fn = reviewFunctionChunk();
  assert.match(fn, /withdrawal_approved/);
  assert.match(fn, /withdrawal_rejected/);
  assert.match(fn, /albukhr_security\.admin_audit_log/);
  assert.match(fn, /rejection_reason_required/);
});

console.log("Static contract: Mainnet Withdrawal Review attempt guard.");
