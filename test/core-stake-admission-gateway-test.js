"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { resolveVerifiedReleaseState } = require("../src/core-stake-admission-gateway");

test("trusted Pi cancelled status is eligible for reconciliation release", () => {
  assert.equal(resolveVerifiedReleaseState({ status: { cancelled: true } }), "cancelled");
  assert.equal(resolveVerifiedReleaseState({ status: { user_cancelled: true } }), "cancelled");
});

test("only a strict failed boolean is accepted as failed proof", () => {
  assert.equal(resolveVerifiedReleaseState({ status: { failed: true } }), "failed");
  for (const failed of ["true", 1, {}, null, undefined, false]) {
    assert.throws(
      () => resolveVerifiedReleaseState({ status: { failed } }),
      (error) => error.code === "PI_PAYMENT_NOT_DEFINITIVELY_FAILED"
    );
  }
});

test("pending, approved, completed and unknown outcomes never release an admission", () => {
  const statuses = [
    { developer_approved: true },
    { developer_completed: true, transaction_verified: true },
    { pending: true },
    { timeout: true },
    {},
  ];
  for (const status of statuses) {
    assert.throws(
      () => resolveVerifiedReleaseState({ status }),
      (error) => error.code === "PI_PAYMENT_NOT_DEFINITIVELY_FAILED"
    );
  }
});

test("missing or non-object Pi status is an upstream verification failure", () => {
  for (const status of [null, undefined, "cancelled", []]) {
    assert.throws(
      () => resolveVerifiedReleaseState({ status }),
      (error) => error.code === "PI_PAYMENT_STATUS_UNAVAILABLE"
    );
  }
});
