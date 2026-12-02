"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const ROOT = path.resolve(__dirname, "..");
const gateway = fs.readFileSync(path.join(ROOT, "src/core-liquidity-gateway.js"), "utf8");
const readiness = fs.readFileSync(path.join(ROOT, "src/core-liquidity-readiness.js"), "utf8");

test("Core liquidity workspace exposes current readiness and fails the contribution-ready projection when blocked", () => {
  assert.match(gateway, /getReadinessPreflightFn\(db, project\.id\)/);
  assert.match(gateway, /status: readiness\.allowed \? "ready_for_liquidity" : "blocked"/);
  assert.match(gateway, /liquidity_contribution_ready: readiness\.allowed && receivingWallet\.available && receivingWallet\.wallet_aligned && gap > 0/);
});

test("new Core liquidity binding is created only from a trusted authorized snapshot", () => {
  assert.match(gateway, /const readiness = await getReadinessPreflightFn\(db, project\.id\)/);
  assert.match(gateway, /const authorizedReadiness = requireAuthorizedReadinessFn\(readiness\)/);
  assert.match(gateway, /metadata: bindingMetadata\(project, authorizedReadiness\)/);
  assert.match(gateway, /core_readiness_snapshot:[\s\S]*snapshot_id: readiness\.snapshotId[\s\S]*content_sha256: readiness\.contentSha256/);
  assert.match(readiness, /get_core_project_liquidity_preflight_v1/);
  assert.match(readiness, /allowed !== true/);
});

test("existing immutable bindings are revalidated without requiring a newer preflight", () => {
  assert.match(gateway, /validateBindingReadinessFn\(db,[\s\S]*projectId: project\.id,[\s\S]*paymentId,[\s\S]*payerPiUid: identity\.pi_uid,[\s\S]*amount/);
  assert.match(gateway, /if \(binding\) \{\s*await assertBoundPaymentReadiness\(project, paymentId, identity, amount\)/);
  assert.match(readiness, /validate_core_project_liquidity_binding_v1/);
});

test("Core completion checks readiness before completing Pi payment and uses the existing settlement writer", () => {
  const validationIndex = gateway.indexOf("await assertBoundPaymentReadiness(project, paymentId, identity, amount);", gateway.indexOf('router.post("/api/core-liquidity-complete"'));
  const completeIndex = gateway.indexOf("await completePaymentFn(paymentId, txid);", gateway.indexOf('router.post("/api/core-liquidity-complete"'));
  const settleIndex = gateway.indexOf('db.rpc("settle_project_liquidity_payment"', gateway.indexOf('router.post("/api/core-liquidity-complete"'));
  assert.ok(validationIndex >= 0 && completeIndex > validationIndex && settleIndex > completeIndex);
  assert.equal((gateway.match(/db\.rpc\("settle_project_liquidity_payment"/g) || []).length, 1);
  assert.doesNotMatch(gateway, /create_stake_from_completed_payment|INSERT INTO public\.stakes|activate_core_project/);
});

