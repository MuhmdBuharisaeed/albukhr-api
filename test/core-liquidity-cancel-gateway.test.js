"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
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
      project_code: expected.projectCode,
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
  assert.equal(result.piUid, expected.piUid);
  assert.equal(result.cancelled, true);
  assert.equal(result.recipient, wallet);
});

test("accepts the other valid Pi cancellation flag", () => {
  const dto = payment({ status: { ...payment().status, cancelled: false, user_cancelled: true } });
  assert.equal(verifyCancelledCoreLiquidityPaymentDTO(dto, expected).cancelled, true);
});

test("rejects a DTO unless Pi itself confirms cancellation", () => {
  const dto = payment({ status: { ...payment().status, cancelled: false } });
  assert.throws(
    () => verifyCancelledCoreLiquidityPaymentDTO(dto, expected),
    error => error.status === 409 && error.code === "PI_PAYMENT_NOT_CANCELLED"
  );
});

test("rejects any mismatch in payment, project, amount, payer, network, direction, metadata or bound wallet", () => {
  const wrong = [
    payment({ identifier: "pi-other-payment" }),
    payment({ amount: 13 }),
    payment({ user_uid: "pi-other-pioneer" }),
    payment({ metadata: { ...payment().metadata, project_code: "OTHER-1" } }),
    payment({ to_address: "GOTHERRECEIVER123456789" }),
    payment({ direction: "app_to_user" }),
    payment({ network: "Pi Testnet" }),
    payment({ metadata: { ...payment().metadata, network: "testnet" } }),
    payment({ metadata: { ...payment().metadata, action: "core_investment" } }),
    payment({ metadata: { ...payment().metadata, project_type: "internal" } }),
    payment({ metadata: { ...payment().metadata, engine: "INTERNAL_LIQUIDITY_V1" } })
  ];
  for (const dto of wrong) assert.throws(() => verifyCancelledCoreLiquidityPaymentDTO(dto, expected));
});

test("rejects completed or transaction-backed payments even if a cancellation flag is present", () => {
  const wrong = [
    payment({ status: { ...payment().status, developer_completed: true } }),
    payment({ status: { ...payment().status, transaction_verified: true } }),
    payment({ transaction: { verified: true, txid: "pi-tx-1" } }),
    payment({ transaction: { verified: false, txid: "pi-tx-1" } })
  ];
  for (const dto of wrong) {
    assert.throws(() => verifyCancelledCoreLiquidityPaymentDTO(dto, expected), error => error.status === 409);
  }
});
