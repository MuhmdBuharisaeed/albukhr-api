"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const ROOT = path.resolve(__dirname, "..");
const gateway = fs.readFileSync(path.join(ROOT, "src/core-liquidity-cancel-gateway.js"), "utf8");
const financial = fs.readFileSync(path.join(ROOT, "src/financial-gateway.js"), "utf8");
const migration = fs.readFileSync(path.join(ROOT, "migrations/20261210090000_mainnet_core_liquidity_binding_cancellation_v1.sql"), "utf8");
const runner = fs.readFileSync(path.join(ROOT, "scripts/run-offline-tests.js"), "utf8");

test("cancellation gateway independently fetches Pi DTO and restricts to Mainnet Core slots 1-7", () => {
  assert.match(gateway, /getPaymentFn\(paymentId\)/);
  assert.match(gateway, /getPioneerFn\(requireBearer\(req\)\)/);
  assert.match(gateway, /\.eq\("network", MAINNET\)/);
  assert.match(gateway, /core_slot/);
  assert.match(gateway, /slot < 1 \|\| slot > 7/);
  assert.match(gateway, /project_type/);
  assert.match(gateway, /LIQUIDITY_ACTION = "add_liquidity"/);
});

test("cancellation uses its own lookup so idempotent retries can validate an already-cancelled binding", () => {
  assert.match(gateway, /get_core_project_liquidity_payment_binding_for_cancellation_v1/);
  assert.match(gateway, /\["bound", "settled", "cancelled"\]/);
  assert.match(gateway, /binding\?\.state === "settled"/);
  assert.doesNotMatch(gateway, /getMainnetReceivingWalletPaymentBinding/);
  // The API gateway deliberately avoids changing the shared helper used by
  // Core investment and the Internal/External wallet-binding workflows.
});

test("cancellation migration is Mainnet/Core/add_liquidity scoped and service-role only", () => {
  assert.match(migration, /SECURITY DEFINER/);
  assert.match(migration, /SET search_path = ''/);
  assert.match(migration, /coalesce\(auth\.jwt\(\)->>'role', ''\) <> 'service_role'/);
  assert.match(migration, /b\.network = 'mainnet'/);
  assert.match(migration, /b\.project_type = 'core'/);
  assert.match(migration, /b\.action = 'add_liquidity'/);
  assert.match(migration, /b\.state IN \('bound', 'settled', 'cancelled'\)/);
  assert.match(migration, /SET state = 'cancelled'/);
  assert.match(migration, /IF v_binding\.state = 'cancelled'/);
  assert.match(migration, /IF v_binding\.state <> 'bound'/);
  assert.match(migration, /FROM PUBLIC, anon, authenticated/);
  assert.match(migration, /TO service_role/);
  assert.doesNotMatch(migration, /DELETE\s+FROM\s+albukhr_security\.global_receiving_wallet_payment_bindings/i);
  assert.doesNotMatch(migration, /INSERT\s+INTO\s+(public\.)?stakes/i);
  assert.doesNotMatch(migration, /UPDATE\s+(public\.)?projects/i);
});

test("full financial gateway retains existing investment, admission, withdrawal, A2U and liquidity routes", () => {
  for (const route of [
    '/api/pi-payment-approve',
    '/api/pi-payment-complete',
    '/api/my-stakes',
    '/api/my-withdrawals',
    '/api/withdrawal-request',
    '/api/pay-withdrawal'
  ]) assert.ok(financial.includes(route), `missing retained route: ${route}`);
  assert.match(financial, /createCoreStakeAdmissionGatewayRouter/);
  assert.match(financial, /createCoreStakeAdmissionReconciliationRouter/);
  assert.match(financial, /coreLiquidityGatewayRouter/);
  assert.match(financial, /executeSharedA2UPayout/);
});

test("both liquidity and cancellation routes remain behind the existing disabled-by-default feature gate", () => {
  assert.match(financial, /const coreLiquidityU2aEnabled =\s*String\(process\.env\.CORE_LIQUIDITY_U2A_ENABLED \|\| ""\)\.trim\(\)\.toLowerCase\(\) === "true"/);
  const gate = financial.match(/if \(coreLiquidityU2aEnabled\) \{([\s\S]*?)\n\} else \{/);
  assert.ok(gate, "existing Core Liquidity gate should be present");
  assert.match(gate[1], /router\.use\(coreLiquidityGatewayRouter\)/);
  assert.match(gate[1], /router\.use\(coreLiquidityCancellationGatewayRouter\)/);
  assert.doesNotMatch(financial, /CORE_LIQUIDITY_U2A_ENABLED\s*=\s*true/i);
});

test("both new API regression tests are included in the existing offline runner", () => {
  assert.match(runner, /test\/core-liquidity-cancel-contract\.test\.js/);
  assert.match(runner, /test\/core-liquidity-cancel-gateway\.test\.js/);
});
