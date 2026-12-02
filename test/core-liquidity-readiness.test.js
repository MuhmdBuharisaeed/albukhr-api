"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {
  getCoreProjectLiquidityPreflight,
  requireAuthorizedCoreProjectReadiness,
  validateCoreProjectLiquidityBinding
} = require("../src/core-liquidity-readiness");

const PROJECT_ID = "4d8de7d9-3f2b-4f41-82d0-22b4a0af0f01";
const SNAPSHOT_ID = "f95dfbd3-93bb-4709-bc1f-7aa7fd1e48bd";
const PAYMENT_ID = "pi-mainnet-core-liquidity-001";
const PI_UID = "mainnet-pioneer-001";
const HASH = "a".repeat(64);

function dbStub(handler) {
  const calls = [];
  return {
    calls,
    schema(schemaName) {
      calls.push({ schema: schemaName });
      return {
        async rpc(name, args) {
          calls.push({ rpc: name, args });
          return handler(name, args);
        }
      };
    }
  };
}

function readyPayload(overrides = {}) {
  return {
    success: true,
    network: "mainnet",
    project_id: PROJECT_ID,
    allowed: true,
    snapshot_id: SNAPSHOT_ID,
    snapshot_no: 1,
    content_sha256: HASH,
    evaluated_at: "2026-12-02T16:00:00Z",
    blockers: [],
    ...overrides
  };
}

function bindingPayload(overrides = {}) {
  return {
    success: true,
    network: "mainnet",
    project_id: PROJECT_ID,
    allowed: true,
    snapshot_id: SNAPSHOT_ID,
    snapshot_no: 1,
    content_sha256: HASH,
    payment_id: PAYMENT_ID,
    binding_state: "bound",
    binding_created_at: "2026-12-02T16:10:00Z",
    blockers: [],
    ...overrides
  };
}

test("preflight calls only the trusted albukhr_security Mainnet RPC", async () => {
  const db = dbStub(async (name, args) => {
    assert.equal(name, "get_core_project_liquidity_preflight_v1");
    assert.deepEqual(args, { p_project_id: PROJECT_ID });
    return { data: readyPayload(), error: null };
  });
  const result = await getCoreProjectLiquidityPreflight(db, PROJECT_ID);
  assert.deepEqual(db.calls, [
    { schema: "albukhr_security" },
    { rpc: "get_core_project_liquidity_preflight_v1", args: { p_project_id: PROJECT_ID } }
  ]);
  assert.equal(result.allowed, true);
  assert.equal(result.snapshotId, SNAPSHOT_ID);
  assert.equal(result.contentSha256, HASH);
  assert.deepEqual(requireAuthorizedCoreProjectReadiness(result), {
    snapshotId: SNAPSHOT_ID,
    snapshotNo: 1,
    contentSha256: HASH
  });
});

test("preflight returns a blocked state without inventing an authorization", async () => {
  const db = dbStub(async () => ({
    data: readyPayload({ allowed: false, snapshot_id: null, snapshot_no: null, content_sha256: null,
      blockers: [{ code: "READINESS_SNAPSHOT_MISSING", message: "No authorized snapshot." }] }),
    error: null
  }));
  const result = await getCoreProjectLiquidityPreflight(db, PROJECT_ID);
  assert.equal(result.allowed, false);
  assert.equal(result.snapshotId, null);
  assert.equal(result.blockers.length, 1);
  assert.throws(() => requireAuthorizedCoreProjectReadiness(result), error => error.status === 409);
});

test("preflight fails closed on malformed, cross-network, or mismatched project responses", async () => {
  for (const payload of [
    null,
    readyPayload({ network: "testnet" }),
    readyPayload({ project_id: "different-project" }),
    readyPayload({ snapshot_id: "not-a-uuid" }),
    readyPayload({ content_sha256: "short-hash" }),
    readyPayload({ blockers: [{ code: "unexpected" }] })
  ]) {
    const db = dbStub(async () => ({ data: payload, error: null }));
    await assert.rejects(getCoreProjectLiquidityPreflight(db, PROJECT_ID), error => error.status === 502);
  }
});

test("preflight RPC errors fail closed", async () => {
  const db = dbStub(async () => ({ data: null, error: { code: "42501" } }));
  await assert.rejects(getCoreProjectLiquidityPreflight(db, PROJECT_ID), error => error.status === 502 && error.code === "42501");
});

test("bound payment validation uses the immutable binding RPC and exact payment identity", async () => {
  const db = dbStub(async (name, args) => {
    assert.equal(name, "validate_core_project_liquidity_binding_v1");
    assert.deepEqual(args, {
      p_project_id: PROJECT_ID,
      p_payment_id: PAYMENT_ID,
      p_payer_pi_uid: PI_UID,
      p_amount: 25
    });
    return { data: bindingPayload(), error: null };
  });
  const result = await validateCoreProjectLiquidityBinding(db, {
    projectId: PROJECT_ID, paymentId: PAYMENT_ID, payerPiUid: PI_UID, amount: 25
  });
  assert.equal(result.allowed, true);
  assert.equal(result.bindingState, "bound");
  assert.equal(result.snapshotId, SNAPSHOT_ID);
});

test("bound payment validation rejects settled or tampered/mismatched readiness context", async () => {
  const invalid = [
    bindingPayload({ allowed: false }),
    bindingPayload({ network: "testnet" }),
    bindingPayload({ project_id: "different-project" }),
    bindingPayload({ payment_id: "different-payment" }),
    bindingPayload({ binding_state: "pending" }),
    bindingPayload({ snapshot_id: "bad-id" }),
    bindingPayload({ content_sha256: "bad-hash" })
  ];
  for (const payload of invalid) {
    const db = dbStub(async () => ({ data: payload, error: null }));
    await assert.rejects(validateCoreProjectLiquidityBinding(db, {
      projectId: PROJECT_ID, paymentId: PAYMENT_ID, payerPiUid: PI_UID, amount: 25
    }), error => error.status === 409);
  }
});

test("bound payment validation fails closed when the trusted RPC is unavailable", async () => {
  const db = dbStub(async () => ({ data: null, error: { code: "42501" } }));
  await assert.rejects(validateCoreProjectLiquidityBinding(db, {
    projectId: PROJECT_ID, paymentId: PAYMENT_ID, payerPiUid: PI_UID, amount: 25
  }), error => error.status === 502);
});
