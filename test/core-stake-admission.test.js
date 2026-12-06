"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const {
  SECURITY_SCHEMA, RPC, createCoreStakeAdmissionService,
  buildCoreStakePaymentMetadata, assertCoreStakePaymentMetadata,
} = require("../src/core-stake-admission");

const NOW = Date.parse("2026-12-06T10:00:00.000Z");
const BASE = Object.freeze({
  projectId: "8a0b8a84-2b0c-48d8-8d02-86b42ce0fb5c",
  projectCode: "AZMAN", network: "mainnet", assetCode: "PI",
  payerPiUid: "pi-user-123", amount: "12.3456789", durationDays: 90,
  termVersionId: "b2a0b1e5-5b2d-4f03-884b-6cb2dcf54b2a",
  acceptanceId: "c2f88a26-e046-4c71-a604-b15e0b4e89c8",
  termHash: "a".repeat(64), policyRevision: "1.0", policyHash: "b".repeat(64),
  requestId: "d7ec33a5-66c5-4ef7-8f0f-3d18d89f8eb1",
});
const ADMISSION_ID = "f75a0e9a-d27a-42da-8055-3a6c2ca7755e";
const PAYMENT_ID = "pi-payment-test-001";
function payload(overrides = {}) {
  return {
    success: true, admission_id: ADMISSION_ID, state: "reserved",
    network: "mainnet", asset_code: "PI", project_id: BASE.projectId,
    project_code: BASE.projectCode, payer_pi_uid: BASE.payerPiUid,
    amount: BASE.amount, duration_days: BASE.durationDays,
    term_version_id: BASE.termVersionId, acceptance_id: BASE.acceptanceId,
    term_hash: BASE.termHash, policy_revision: BASE.policyRevision,
    policy_hash: BASE.policyHash, payment_id: null,
    expires_at: "2026-12-06T10:10:00.000Z", idempotent: false, ...overrides,
  };
}
function fakeService(handler) {
  const calls = [];
  const supabase = { schema(name) { calls.push({ schema: name }); return { async rpc(name, args) { calls.push({ name, args }); return handler(name, args); } }; } };
  return { calls, service: createCoreStakeAdmissionService({ supabase, now: () => NOW, requestIdFactory: () => BASE.requestId }) };
}

test("uses only the private albukhr_security schema", async () => {
  const f = fakeService(async () => ({ data: payload(), error: null }));
  await f.service.reserve(BASE);
  assert.deepEqual(f.calls[0], { schema: SECURITY_SCHEMA });
  assert.equal(f.calls[0].schema, "albukhr_security");
});
test("reserves Mainnet PI admission and preserves decimal text exactly", async () => {
  const f = fakeService(async (name, args) => {
    assert.equal(name, RPC.reserve); assert.equal(args.p_amount, "12.3456789");
    assert.equal(args.p_network, "mainnet"); assert.equal(args.p_asset_code, "PI");
    return { data: payload(), error: null };
  });
  const result = await f.service.reserve(BASE);
  assert.equal(result.state, "reserved"); assert.equal(result.amount, "12.3456789");
  assert.equal(result.admissionId, ADMISSION_ID);
});
test("refuses Testnet before calling any RPC", async () => {
  const f = fakeService(async () => ({ data: payload(), error: null }));
  await assert.rejects(f.service.reserve({ ...BASE, network: "testnet" }), { code: "NETWORK_NOT_ALLOWED" });
  assert.equal(f.calls.filter(call => call.name).length, 0);
});
test("refuses non-PI assets before calling any RPC", async () => {
  const f = fakeService(async () => ({ data: payload(), error: null }));
  await assert.rejects(f.service.reserve({ ...BASE, assetCode: "USD" }), { code: "ASSET_NOT_ALLOWED" });
  assert.equal(f.calls.filter(call => call.name).length, 0);
});
test("rejects zero, negative, exponent and malformed amount formats", async () => {
  const f = fakeService(async () => ({ data: payload(), error: null }));
  for (const amount of ["0", "0.000", "-1", "1e-7", "NaN", "1,25", "  "]) {
    await assert.rejects(f.service.reserve({ ...BASE, amount }), { code: "INVALID_INPUT" });
  }
  assert.equal(f.calls.filter(call => call.name).length, 0);
});
test("does not silently impose an unapproved Pi precision quantum", async () => {
  const exact = "0.000000000123456789";
  const f = fakeService(async (_name, args) => {
    assert.equal(args.p_amount, exact); return { data: payload({ amount: exact }), error: null };
  });
  assert.equal((await f.service.reserve({ ...BASE, amount: exact })).amount, exact);
});
test("accepts only current approved durations for new Core stake admission", async () => {
  const accepted = [30, 90, 180, 365, 730, 1095];
  for (const durationDays of accepted) {
    const f = fakeService(async (_name, args) => {
      assert.equal(args.p_duration_days, durationDays);
      return { data: payload({ duration_days: durationDays }), error: null };
    });
    assert.equal((await f.service.reserve({ ...BASE, durationDays })).durationDays, durationDays);
  }
});

test("rejects legacy 60/430-day durations and all unsupported durations before any RPC", async () => {
  const f = fakeService(async () => ({ data: payload(), error: null }));
  for (const durationDays of [45, 60, 430, 999]) {
    await assert.rejects(f.service.reserve({ ...BASE, durationDays }), { code: "INVALID_INPUT" });
  }
  assert.equal(f.calls.filter(call => call.name).length, 0);
});
test("rejects invalid project, acceptance and term hash", async () => {
  const f = fakeService(async () => ({ data: payload(), error: null }));
  await assert.rejects(f.service.reserve({ ...BASE, projectId: "bad" }), { code: "INVALID_INPUT" });
  await assert.rejects(f.service.reserve({ ...BASE, acceptanceId: "bad" }), { code: "INVALID_INPUT" });
  await assert.rejects(f.service.reserve({ ...BASE, termHash: "not-a-hash" }), { code: "INVALID_INPUT" });
  assert.equal(f.calls.filter(call => call.name).length, 0);
});
test("fails closed when trusted admission RPC returns an error", async () => {
  const f = fakeService(async () => ({ data: null, error: { code: "42501" } }));
  await assert.rejects(f.service.reserve(BASE), { code: "ADMISSION_RPC_FAILED" });
});
test("fails closed when the reserve RPC is missing or returns no success payload", async () => {
  const f = fakeService(async () => ({ data: null, error: null }));
  await assert.rejects(f.service.reserve(BASE), { code: "INVALID_RPC_RESPONSE" });
});
test("rejects response identity mismatch for another project", async () => {
  const f = fakeService(async () => ({ data: payload({ project_id: "9a0b8a84-2b0c-48d8-8d02-86b42ce0fb5c" }), error: null }));
  await assert.rejects(f.service.reserve(BASE), { code: "RPC_IDENTITY_MISMATCH" });
});
test("rejects Testnet or a different asset in trusted RPC response", async () => {
  const n = fakeService(async () => ({ data: payload({ network: "testnet" }), error: null }));
  await assert.rejects(n.service.reserve(BASE), { code: "RPC_IDENTITY_MISMATCH" });
  const a = fakeService(async () => ({ data: payload({ asset_code: "USD" }), error: null }));
  await assert.rejects(a.service.reserve(BASE), { code: "RPC_IDENTITY_MISMATCH" });
});
test("rejects expired reservation or non-reserved state", async () => {
  const e = fakeService(async () => ({ data: payload({ expires_at: "2026-12-06T09:59:59.000Z" }), error: null }));
  await assert.rejects(e.service.reserve(BASE), { code: "ADMISSION_EXPIRED" });
  const b = fakeService(async () => ({ data: payload({ state: "payment_bound" }), error: null }));
  await assert.rejects(b.service.reserve(BASE), { code: "INVALID_ADMISSION_STATE" });
});
test("binds exactly one Pi payment to the matching admission", async () => {
  const f = fakeService(async (name, args) => {
    assert.equal(name, RPC.bind); assert.equal(args.p_admission_id, ADMISSION_ID);
    assert.equal(args.p_payment_id, PAYMENT_ID);
    return { data: payload({ state: "payment_bound", payment_id: PAYMENT_ID }), error: null };
  });
  const result = await f.service.bindPayment({ ...BASE, admissionId: ADMISSION_ID, paymentId: PAYMENT_ID });
  assert.equal(result.state, "payment_bound"); assert.equal(result.paymentId, PAYMENT_ID);
});
test("rejects a binding response for a different Pi payment or admission", async () => {
  const p = fakeService(async () => ({ data: payload({ state: "payment_bound", payment_id: "other-payment" }), error: null }));
  await assert.rejects(p.service.bindPayment({ ...BASE, admissionId: ADMISSION_ID, paymentId: PAYMENT_ID }), { code: "PAYMENT_BINDING_MISMATCH" });
  const i = fakeService(async () => ({ data: payload({ state: "payment_bound", payment_id: PAYMENT_ID, admission_id: "e75a0e9a-d27a-42da-8055-3a6c2ca7755e" }), error: null }));
  await assert.rejects(i.service.bindPayment({ ...BASE, admissionId: ADMISSION_ID, paymentId: PAYMENT_ID }), { code: "PAYMENT_BINDING_MISMATCH" });
});
test("rejects arbitrary uncertain reason codes without invoking a state RPC", async () => {
  const f = fakeService(async () => ({ data: { success: true }, error: null }));
  await assert.rejects(f.service.markUncertain({ ...BASE, admissionId: ADMISSION_ID, reasonCode: "release_anyway" }), { code: "INVALID_REASON" });
  assert.equal(f.calls.filter(call => call.name).length, 0); // no RPC was invoked
});
test("marks ambiguous Pi/writer outcomes uncertain and retains the reservation", async () => {
  const f = fakeService(async (name, args) => {
    assert.equal(name, RPC.uncertain); assert.equal(args.p_reason_code, "pi_completion_outcome_unknown");
    return { data: { success: true, network: "mainnet", project_id: BASE.projectId, admission_id: ADMISSION_ID, payer_pi_uid: BASE.payerPiUid, payment_id: PAYMENT_ID, state: "uncertain" }, error: null };
  });
  const result = await f.service.markUncertain({ ...BASE, admissionId: ADMISSION_ID, paymentId: PAYMENT_ID, reasonCode: "pi_completion_outcome_unknown" });
  assert.equal(result.state, "uncertain");
  assert.equal(f.calls.filter(c => c.name === RPC.release).length, 0);
});
test("refuses release based only on browser callback or unknown Pi outcome", async () => {
  const f = fakeService(async () => ({ data: { success: true }, error: null }));
  await assert.rejects(f.service.releaseVerifiedCancelled({ ...BASE, admissionId: ADMISSION_ID, paymentId: PAYMENT_ID, verifiedPaymentState: "cancelled", verifiedByTrustedPiApi: false }), { code: "UNVERIFIED_RELEASE" });
  await assert.rejects(f.service.releaseVerifiedCancelled({ ...BASE, admissionId: ADMISSION_ID, paymentId: PAYMENT_ID, verifiedPaymentState: "unknown", verifiedByTrustedPiApi: true }), { code: "UNVERIFIED_RELEASE" });
  assert.equal(f.calls.filter(c => c.name === RPC.release).length, 0);
});
test("releases only after trusted Pi API confirms cancelled payment", async () => {
  const f = fakeService(async (name, args) => {
    assert.equal(name, RPC.release); assert.equal(args.p_payment_id, PAYMENT_ID);
    assert.equal(args.p_verified_payment_state, "cancelled");
    return { data: { success: true, network: "mainnet", project_id: BASE.projectId, admission_id: ADMISSION_ID, payment_id: PAYMENT_ID, state: "released" }, error: null };
  });
  const result = await f.service.releaseVerifiedCancelled({ ...BASE, admissionId: ADMISSION_ID, paymentId: PAYMENT_ID, verifiedPaymentState: "cancelled", verifiedByTrustedPiApi: true });
  assert.equal(result.state, "released");
});
test("attaches reserved admission ID to Mainnet Core Pi payment metadata", () => {
  const metadata = buildCoreStakePaymentMetadata({ project_code: BASE.projectCode, duration_days: BASE.durationDays }, { admissionId: ADMISSION_ID, state: "reserved", network: "mainnet", assetCode: "PI" });
  assert.equal(metadata.core_stake_admission_id, ADMISSION_ID);
  assert.equal(metadata.network, "mainnet"); assert.equal(metadata.action, "core_investment");
});
test("cannot create payment metadata without a valid reserved Mainnet intent", () => {
  assert.throws(() => buildCoreStakePaymentMetadata({}, null), { code: "INVALID_ADMISSION" });
  assert.throws(() => buildCoreStakePaymentMetadata({}, { admissionId: ADMISSION_ID, state: "uncertain", network: "mainnet", assetCode: "PI" }), { code: "INVALID_ADMISSION" });
  assert.throws(() => buildCoreStakePaymentMetadata({}, { admissionId: ADMISSION_ID, state: "reserved", network: "testnet", assetCode: "PI" }), { code: "NETWORK_NOT_ALLOWED" });
});
test("verifies admission, published term and policy fields in returned Pi metadata", () => {
  const expected = { admissionId: ADMISSION_ID, projectCode: BASE.projectCode, durationDays: BASE.durationDays, termVersionId: BASE.termVersionId, acceptanceId: BASE.acceptanceId, termHash: BASE.termHash, policyRevision: BASE.policyRevision, policyHash: BASE.policyHash };
  const payment = { metadata: { core_stake_admission_id: ADMISSION_ID, network: "mainnet", action: "core_investment", project_code: BASE.projectCode, duration_days: BASE.durationDays, term_version_id: BASE.termVersionId, acceptance_id: BASE.acceptanceId, term_hash: BASE.termHash, policy_revision: BASE.policyRevision, policy_hash: BASE.policyHash } };
  assert.equal(assertCoreStakePaymentMetadata(payment, expected), true);
  assert.throws(() => assertCoreStakePaymentMetadata({ metadata: { ...payment.metadata, core_stake_admission_id: "other" } }, expected), { code: "PAYMENT_METADATA_MISMATCH" });
});
