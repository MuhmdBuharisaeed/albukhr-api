"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {
  snapshotDappServicePiPayment,
  verifyDappServicePiPayment
} = require("../src/dapp-service-pi-payment-verifier");

const request = { id: "request-uuid" };
const quote = { id: "quote-uuid", total_amount: "17.25", version_number: 4 };
const pioneer = { uid: "authenticated-pi-uid" };
const goodPayment = () => ({
  identifier: "pi-payment-id",
  user_uid: "authenticated-pi-uid",
  amount: 17.25,
  memo: "ALBUKHR dApp service",
  metadata: {
    service: "albukhr_dapp_service_v1",
    network: "mainnet",
    request_id: request.id,
    quote_id: quote.id,
    quote_version: 4,
    applicant_pi_uid: pioneer.uid
  },
  from_address: "G" + "A".repeat(55),
  to_address: "",
  direction: "user_to_app",
  created_at: "2026-12-04T10:00:00.000Z",
  network: "Pi Network",
  status: {
    developer_approved: false,
    transaction_verified: false,
    developer_completed: false,
    cancelled: false,
    user_cancelled: false
  },
  transaction: null
});

function verify(payment = goodPayment()) {
  return verifyDappServicePiPayment(payment, "pi-payment-id", pioneer, request, quote);
}

test("accepts a valid pending Mainnet U2A PaymentDTO before server approval", () => {
  const snapshot = verify();
  assert.equal(snapshot.identifier, "pi-payment-id");
  assert.equal(snapshot.user_uid, pioneer.uid);
  assert.equal(snapshot.network, "Pi Network");
  assert.equal(snapshot.direction, "user_to_app");
  assert.equal(snapshot.status.developer_approved, false);
  assert.equal(snapshot.transaction, null);
});

test("requires the official user_uid field and never accepts a from_uid substitute", () => {
  const payment = goodPayment();
  delete payment.user_uid;
  payment.from_uid = pioneer.uid;
  assert.throws(() => verify(payment), error => error.status === 403);
});

test("rejects a payment belonging to a different Pi user", () => {
  const payment = goodPayment();
  payment.user_uid = "another-pi-uid";
  assert.throws(() => verify(payment), error => error.status === 403);
});

test("requires exact Mainnet PaymentDTO network and refuses missing or Testnet network", () => {
  for (const network of [undefined, null, "mainnet", "Pi Testnet", "testnet"]) {
    const payment = goodPayment();
    payment.network = network;
    assert.throws(() => verify(payment), error => error.status === 403);
  }
});

test("requires User-to-App direction and refuses App-to-User payments", () => {
  for (const direction of [undefined, null, "app_to_user", "U2A"]) {
    const payment = goodPayment();
    payment.direction = direction;
    assert.throws(() => verify(payment), error => error.status === 403);
  }
});

test("rejects missing, malformed, cancelled and user-cancelled status DTOs", () => {
  const missingStatus = goodPayment();
  delete missingStatus.status;
  assert.throws(() => verify(missingStatus), error => error.status === 502);

  for (const key of ["developer_approved", "transaction_verified", "developer_completed", "cancelled", "user_cancelled"]) {
    const malformed = goodPayment();
    delete malformed.status[key];
    assert.throws(() => verify(malformed), error => error.status === 502);
  }

  for (const key of ["cancelled", "user_cancelled"]) {
    const cancelled = goodPayment();
    cancelled.status[key] = true;
    assert.throws(() => verify(cancelled), error => error.status === 409);
  }
});

test("rejects incorrect payment identifier, amount, request, quote, version and applicant metadata", () => {
  const cases = [
    p => { p.identifier = "different-payment"; },
    p => { p.amount = 17.24; },
    p => { p.amount = "17.25"; },
    p => { p.metadata.request_id = "different-request"; },
    p => { p.metadata.quote_id = "different-quote"; },
    p => { p.metadata.quote_version = 3; },
    p => { p.metadata.applicant_pi_uid = "different-user"; },
    p => { p.metadata.network = "testnet"; },
    p => { p.metadata.service = "another-service"; }
  ];

  for (const mutate of cases) {
    const payment = goodPayment();
    mutate(payment);
    assert.throws(() => verify(payment));
  }
});

test("rejects a malformed PaymentDTO and non-positive or non-finite quote values", () => {
  assert.throws(() => verify(null), error => error.status === 502);
  assert.throws(() => verifyDappServicePiPayment(goodPayment(), "wrong-id", pioneer, request, quote), error => error.status === 403);
  assert.throws(() => verifyDappServicePiPayment(goodPayment(), "pi-payment-id", { uid: " " }, request, quote), error => error.status === 403);
  assert.throws(() => verifyDappServicePiPayment(goodPayment(), "pi-payment-id", pioneer, request, { ...quote, total_amount: 0 }));
  assert.throws(() => verifyDappServicePiPayment(goodPayment(), "pi-payment-id", pioneer, request, { ...quote, version_number: NaN }));
});

test("requires verified transaction evidence and a recipient when Pi marks payment completed", () => {
  const completedWithoutTransaction = goodPayment();
  completedWithoutTransaction.status = {
    developer_approved: true,
    transaction_verified: true,
    developer_completed: true,
    cancelled: false,
    user_cancelled: false
  };
  assert.throws(() => verify(completedWithoutTransaction), error => error.status === 409);

  const completed = goodPayment();
  completed.status = {
    developer_approved: true,
    transaction_verified: true,
    developer_completed: true,
    cancelled: false,
    user_cancelled: false
  };
  completed.to_address = "G" + "B".repeat(55);
  completed.transaction = {
    txid: "a".repeat(64),
    verified: true,
    _link: "https://blockexplorer.minepi.com/tx/" + "a".repeat(64)
  };
  const snapshot = verify(completed);
  assert.equal(snapshot.status.developer_completed, true);
  assert.equal(snapshot.transaction.txid, "a".repeat(64));
  assert.equal(snapshot.to_address, completed.to_address);
});

test("snapshot keeps official identity, direction, network, addresses and RPC contract fields", () => {
  const payment = goodPayment();
  payment.transaction = { txid: "b".repeat(64), verified: false, _link: "https://example.invalid/tx" };
  const snapshot = snapshotDappServicePiPayment(payment);

  assert.equal(snapshot.user_uid, pioneer.uid);
  assert.equal(snapshot.direction, "user_to_app");
  assert.equal(snapshot.from_address, payment.from_address);
  assert.equal(snapshot.to_address, null);
  assert.equal(snapshot.network, "Pi Network");
  assert.equal(snapshot.transaction.txid, "b".repeat(64));
  assert.equal(snapshot.transaction.verified, false);
  assert.equal(snapshot.transaction.link, "https://example.invalid/tx");
  assert.equal(snapshot.status.developer_completed, false);
});
