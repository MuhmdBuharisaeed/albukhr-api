"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { verifyCancelledCoreLiquidityPaymentDTO } = require("../src/core-liquidity-cancel-contract");

const wallet = "GMAINNETCORELIQUIDITYRECEIVER123456789";
const expected = {
  paymentId: "pi-core-liquidity-cancel-001",
  projectCode: "AZMAN-4080",
  piUid: "pi-mainnet-pioneer-001",
  amount: 12.5,
  walletAddress: wallet
};

function payment(overrides = {}) {
  return {
    identifier: expected.paymentId,
    amount: expected.amount,
    network: "Pi Network",
    direction: "user_to_app",
    user_uid: expected.piUid,
    to_address: wallet,
    metadata: {
      network: "mainnet",
      action: "add_liquidity",
      project_type: "core",
      project_code: "AZMAN-4080",
      engine: "CORE_LIQUIDITY_V1"
    },
    status: {
      developer_approved: true,
      transaction_verified: false,
      developer_completed: false,
      cancelled: true,
      user_cancelled: false
    },
    ...overrides
  };
}

test("accepts an exact Pi-confirmed cancelled Mainnet Core liquidity payment", () => {
  const result = verifyCancelledCoreLiquidityPaymentDTO(payment(), expected);
  assert.equal(result.paymentId, expected.paymentId);
  assert.equal(result.projectCode, expected.projectCode);
  assert.equal(result.cancelled, true);
  assert.equal(result.recipient, wallet);
});

test("rejects a browser cancellation claim when Pi Platform has not marked the payment cancelled", () => {
  assert.throws(
    () => verifyCancelledCoreLiquidityPaymentDTO(payment({ status: { ...payment().status, cancelled: false } }), expected),
    error => error.status === 409 && error.code === "PI_PAYMENT_NOT_CANCELLED"
  );
});

test("rejects a different sender, project, payment ID, amount or recipient", () => {
  const wrongPayments = [
    payment({ identifier: "pi-different" }),
    payment({ amount: 13 }),
    payment({ user_uid: "other-pioneer" }),
    payment({ metadata: { network: "mainnet", action: "add_liquidity", project_code: "OTHER-1" } }),
    payment({ to_address: "GDIFFERENTRECEIVER123456789" }),
    payment({ direction: "app_to_user" }),
    payment({ network: "Pi Testnet" }),
    payment({ metadata: { network: "testnet", action: "add_liquidity", project_code: expected.projectCode } }),
    payment({ metadata: { network: "mainnet", action: "core_investment", project_type: "core", project_code: expected.projectCode, engine: "CORE_LIQUIDITY_V1" } }),
    payment({ metadata: { network: "mainnet", action: "add_liquidity", project_type: "internal", project_code: expected.projectCode, engine: "CORE_LIQUIDITY_V1" } }),
    payment({ metadata: { network: "mainnet", action: "add_liquidity", project_type: "core", project_code: expected.projectCode, engine: "INTERNAL_LIQUIDITY_V1" } })
  ];
  for (const dto of wrongPayments) {
    assert.throws(() => verifyCancelledCoreLiquidityPaymentDTO(dto, expected));
  }
});

test("never cancels a completed or transaction-verified payment", () => {
  for (const dto of [
    payment({ status: { ...payment().status, developer_completed: true } }),
    payment({ status: { ...payment().status, transaction_verified: true } }),
    payment({ transaction: { verified: true, txid: "pi-tx-1" } }),
    payment({ transaction: { verified: false, txid: "pi-tx-1" } })
  ]) {
    assert.throws(
      () => verifyCancelledCoreLiquidityPaymentDTO(dto, expected),
      error => error.status === 409
    );
  }
});

test("cancellation gateway re-fetches Pi status and calls only the trusted Core binding cancellation RPC", () => {
  const root = path.resolve(__dirname, "..");
  const gateway = fs.readFileSync(path.join(root, "src/core-liquidity-cancel-gateway.js"), "utf8");
  const migration = fs.readFileSync(path.join(root, "migrations/20261210090000_mainnet_core_liquidity_binding_cancellation_v1.sql"), "utf8");
  assert.match(gateway, /getPaymentFn\(paymentId\)/);
  assert.match(gateway, /verifyCancelledPaymentFn\(payment/);
  assert.match(gateway, /cancel_core_project_liquidity_payment_binding_v1/);
  assert.match(gateway, /project_type,core|projectType:\s*"core"/i);
  assert.match(gateway, /action:\s*"add_liquidity"/);
  assert.match(migration, /coalesce\(auth\.jwt\(\)->>'role', ''\) <> 'service_role'/);
  assert.match(migration, /OLD\.state|v_binding\.state/);
  assert.match(migration, /SET state = 'cancelled'/);
  assert.match(migration, /FROM PUBLIC, anon, authenticated/);
  assert.match(migration, /TO service_role/);
  assert.doesNotMatch(migration, /DELETE FROM albukhr_security\.global_receiving_wallet_payment_bindings/i);
});
