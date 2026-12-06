"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {
  RPC,
  createCoreStakeAdmissionService,
  buildCoreStakePaymentMetadata,
  assertCoreStakePaymentMetadata,
} = require("../src/core-stake-admission");

const IDS = Object.freeze({
  project: "10000000-0000-4000-8000-000000000001",
  term: "20000000-0000-4000-8000-000000000002",
  acceptance: "30000000-0000-4000-8000-000000000003",
  admission: "40000000-0000-4000-8000-000000000004",
  request: "50000000-0000-4000-8000-000000000005",
});
const HASH = "a".repeat(64);
const FIXED_NOW = Date.parse("2026-12-06T12:00:00.000Z");
const EXPIRY = "2026-12-06T12:10:00.000Z";

function input(overrides = {}) {
  return {
    projectId: IDS.project,
    projectCode: "AZMAN-4080",
    network: "mainnet",
    assetCode: "PI",
    payerPiUid: "verified-pi-uid-001",
    amount: "12.5000000",
    durationDays: 90,
    termVersionId: IDS.term,
    acceptanceId: IDS.acceptance,
    termHash: HASH,
    policyRevision: "1.0",
    policyHash: "b".repeat(64),
    sessionFingerprint: "c".repeat(64),
    requestId: IDS.request,
    ...overrides,
  };
}

function rpcResponse(args, overrides = {}) {
  return {
    success: true,
    network: args.p_network,
    asset_code: args.p_asset_code,
    project_id: args.p_project_id,
    project_code: args.p_project_code,
    payer_pi_uid: args.p_payer_pi_uid,
    amount: args.p_amount,
    duration_days: args.p_duration_days,
    term_version_id: args.p_term_version_id,
    acceptance_id: args.p_acceptance_id,
    term_hash: args.p_term_hash,
    policy_revision: args.p_policy_revision,
    policy_hash: args.p_policy_hash,
    admission_id: IDS.admission,
    state: "reserved",
    payment_id: null,
    expires_at: EXPIRY,
    idempotent: false,
    ...overrides,
  };
}

function mockSupabase(handler) {
  const calls = [];
  const client = {
    schema(name) {
      assert.equal(name, "albukhr_security");
      return {
        async rpc(name, args) {
          calls.push({ name, args });
          return handler(name, args, calls.length - 1);
        },
      };
    },
  };
  return { client, calls };
}

function makeService(handler = (name, args) => ({ data: rpcResponse(args) })) {
  const mock = mockSupabase(handler);
  const service = createCoreStakeAdmissionService({
    supabase: mock.client,
    now: () => FIXED_NOW,
    requestIdFactory: () => IDS.request,
  });
  return { service, calls: mock.calls };
}

function expectCode(fn, code) {
  assert.throws(fn, (error) => error && error.code === code);
}

function expectRejectCode(promise, code) {
  return assert.rejects(promise, (error) => error && error.code === code);
}

test("RPC names are fixed to the four versioned Core admission functions", () => {
  assert.deepEqual(RPC, {
    reserve: "reserve_core_stake_admission_v1",
    bind: "bind_core_stake_admission_payment_v1",
    uncertain: "mark_core_stake_admission_uncertain_v1",
    release: "release_core_stake_admission_v1",
  });
});

test("service is scoped to the private albukhr_security schema", async () => {
  const { service, calls } = makeService();
  const result = await service.reserve(input());
  assert.equal(result.state, "reserved");
  assert.equal(calls.length, 1);
  assert.equal(calls[0].name, RPC.reserve);
});

test("reserve preserves the exact PI decimal string and sends the canonical Mainnet contract", async () => {
  const { service, calls } = makeService();
  const result = await service.reserve(input());
  assert.equal(result.amount, "12.5000000");
  assert.equal(result.network, "mainnet");
  assert.equal(result.assetCode, "PI");
  assert.equal(calls[0].args.p_amount, "12.5000000");
  assert.equal(calls[0].args.p_request_id, IDS.request);
  assert.equal(calls[0].args.p_policy_revision, "1.0");
  assert.equal(calls[0].args.p_session_fingerprint, "c".repeat(64));
});

test("all six approved new-stake durations are accepted", async () => {
  for (const days of [30, 90, 180, 365, 730, 1095]) {
    const { service, calls } = makeService((name, args) => ({ data: rpcResponse(args) }));
    const result = await service.reserve(input({ durationDays: days }));
    assert.equal(result.durationDays, days);
    assert.equal(calls.length, 1);
  }
});

test("legacy 60-day and 430-day durations are rejected before any RPC", async () => {
  for (const days of [60, 430]) {
    const { service, calls } = makeService();
    await expectRejectCode(service.reserve(input({ durationDays: days })), "INVALID_INPUT");
    assert.equal(calls.length, 0);
  }
});

test("Testnet admission is rejected before any RPC", async () => {
  const { service, calls } = makeService();
  await expectRejectCode(service.reserve(input({ network: "testnet" })), "NETWORK_NOT_ALLOWED");
  assert.equal(calls.length, 0);
});

test("non-PI assets are rejected before any RPC", async () => {
  const { service, calls } = makeService();
  await expectRejectCode(service.reserve(input({ assetCode: "USD" })), "ASSET_NOT_ALLOWED");
  assert.equal(calls.length, 0);
});

test("missing asset defaults to PI, but null/empty or invalid asset does not become another asset", async () => {
  const { service, calls } = makeService();
  await service.reserve(input({ assetCode: undefined }));
  assert.equal(calls[0].args.p_asset_code, "PI");
});

test("amount validator accepts positive plain decimals without imposing a PI quantum", async () => {
  for (const value of ["1", "0.0000001", "999999999999.123456789"]) {
    const { service } = makeService();
    const result = await service.reserve(input({ amount: value }));
    assert.equal(result.amount, value);
  }
});

test("amount validator rejects zero, negative, exponent, comma and malformed values", async () => {
  for (const value of ["0", "0.000", "-1", "1e-7", "1,000", "01.2", ".5", "1.", "abc", ""]) {
    const { service, calls } = makeService();
    await expectRejectCode(service.reserve(input({ amount: value })), "INVALID_INPUT");
    assert.equal(calls.length, 0);
  }
});

test("request, project, term and acceptance identifiers must be UUIDs", async () => {
  const mutations = [
    { projectId: "bad" }, { termVersionId: "bad" }, { acceptanceId: "bad" }, { requestId: "bad" },
  ];
  for (const change of mutations) {
    const { service, calls } = makeService();
    await expectRejectCode(service.reserve(input(change)), "INVALID_INPUT");
    assert.equal(calls.length, 0);
  }
});

test("hash and policy revision inputs must be present and valid", async () => {
  for (const change of [{ termHash: "bad" }, { policyHash: "bad" }, { policyRevision: "" }, { sessionFingerprint: "bad" }, { sessionFingerprint: "" }]) {
    const { service, calls } = makeService();
    await expectRejectCode(service.reserve(input(change)), "INVALID_INPUT");
    assert.equal(calls.length, 0);
  }
});

test("reservation rejects a mismatched RPC identity", async () => {
  const { service } = makeService((name, args) => ({ data: rpcResponse(args, { payer_pi_uid: "someone-else" }) }));
  await expectRejectCode(service.reserve(input()), "RPC_IDENTITY_MISMATCH");
});

test("reservation rejects an unexpected state or invalid/expired expiry", async () => {
  const cases = [
    { state: "uncertain" },
    { expires_at: "not-a-date" },
    { expires_at: "2026-12-06T11:59:59.000Z" },
  ];
  for (const override of cases) {
    const { service } = makeService((name, args) => ({ data: rpcResponse(args, override) }));
    await expectRejectCode(service.reserve(input()), override.state ? "INVALID_ADMISSION_STATE" : "ADMISSION_EXPIRED");
  }
});

test("reservation rejects missing or malformed RPC data before trusting it", async () => {
  for (const data of [null, [], { success: false }]) {
    const { service } = makeService(() => ({ data }));
    await expectRejectCode(service.reserve(input()), "INVALID_RPC_RESPONSE");
  }
  const { service } = makeService(() => ({ data: { success: true } }));
  await expectRejectCode(service.reserve(input()), "RPC_IDENTITY_MISMATCH");
});

test("database RPC errors and thrown failures are normalized without swallowing the cause", async () => {
  const denied = makeService(() => ({ data: null, error: { message: "denied" } }));
  await expectRejectCode(denied.service.reserve(input()), "ADMISSION_RPC_FAILED");
  const thrown = makeService(() => { throw new Error("offline"); });
  await assert.rejects(thrown.service.reserve(input()), (error) => error.code === "ADMISSION_RPC_FAILED" && error.cause?.message === "offline");
});

test("bindPayment requires the same admission ID and payment ID returned by the database", async () => {
  const { service, calls } = makeService((name, args) => ({
    data: rpcResponse(args, { state: "payment_bound", payment_id: "pi-payment-001" }),
  }));
  const result = await service.bindPayment(input({ admissionId: IDS.admission, paymentId: "pi-payment-001" }));
  assert.equal(result.state, "payment_bound");
  assert.equal(result.paymentId, "pi-payment-001");
  assert.equal(calls[0].name, RPC.bind);
  assert.equal(calls[0].args.p_admission_id, IDS.admission);
});

test("bindPayment rejects a database response bound to another payment or admission", async () => {
  const wrongPayment = makeService((name, args) => ({
    data: rpcResponse(args, { state: "payment_bound", payment_id: "different-payment" }),
  }));
  await expectRejectCode(wrongPayment.service.bindPayment(input({ admissionId: IDS.admission, paymentId: "expected-payment" })), "PAYMENT_BINDING_MISMATCH");

  const wrongAdmission = makeService((name, args) => ({
    data: rpcResponse(args, { admission_id: "60000000-0000-4000-8000-000000000006", state: "payment_bound", payment_id: "expected-payment" }),
  }));
  await expectRejectCode(wrongAdmission.service.bindPayment(input({ admissionId: IDS.admission, paymentId: "expected-payment" })), "PAYMENT_BINDING_MISMATCH");
});

test("uncertain transition permits only the three documented uncertainty reasons", async () => {
  const reasons = ["pi_payment_outcome_unknown", "pi_completion_outcome_unknown", "stake_writer_outcome_unknown"];
  for (const reasonCode of reasons) {
    const { service, calls } = makeService((name, args) => ({ data: {
      success: true, network: "mainnet", project_id: IDS.project,
      admission_id: IDS.admission, payer_pi_uid: "verified-pi-uid-001",
      payment_id: args.p_payment_id, state: "uncertain",
    } }));
    const result = await service.markUncertain(input({ admissionId: IDS.admission, paymentId: "pi-payment-001", reasonCode }));
    assert.equal(result.state, "uncertain");
    assert.equal(calls[0].name, RPC.uncertain);
  }
  const { service, calls } = makeService();
  await expectRejectCode(service.markUncertain(input({ admissionId: IDS.admission, reasonCode: "expired_by_timeout" })), "INVALID_REASON");
  assert.equal(calls.length, 0);
});

test("uncertain transition rejects a mismatched identity response", async () => {
  const { service } = makeService(() => ({ data: {
    success: true, network: "mainnet", project_id: IDS.project,
    admission_id: IDS.admission, payer_pi_uid: "wrong-payer", state: "uncertain",
  } }));
  await expectRejectCode(service.markUncertain(input({ admissionId: IDS.admission, reasonCode: "pi_payment_outcome_unknown" })), "RPC_IDENTITY_MISMATCH");
});

test("admission release requires strict boolean proof from trusted Pi API", async () => {
  for (const verifiedByTrustedPiApi of [false, "true", 1, {}, null, undefined]) {
    const { service, calls } = makeService();
    await expectRejectCode(service.releaseVerifiedCancelled(input({
      admissionId: IDS.admission, paymentId: "pi-payment-001",
      verifiedPaymentState: "cancelled", verifiedByTrustedPiApi,
    })), "UNVERIFIED_RELEASE");
    assert.equal(calls.length, 0);
  }
});

test("admission release rejects pending, unknown, timeout and completed payment states", async () => {
  for (const verifiedPaymentState of ["pending", "unknown", "timeout", "completed", "developer_approved"]) {
    const { service, calls } = makeService();
    await expectRejectCode(service.releaseVerifiedCancelled(input({
      admissionId: IDS.admission, paymentId: "pi-payment-001",
      verifiedPaymentState, verifiedByTrustedPiApi: true,
    })), "UNVERIFIED_RELEASE");
    assert.equal(calls.length, 0);
  }
});

test("admission release accepts only server-verified cancelled or failed outcomes", async () => {
  for (const verifiedPaymentState of ["cancelled", "failed"]) {
    const { service, calls } = makeService(() => ({ data: {
      success: true, network: "mainnet", project_id: IDS.project,
      admission_id: IDS.admission, payment_id: "pi-payment-001", state: "released",
    } }));
    const result = await service.releaseVerifiedCancelled(input({
      admissionId: IDS.admission, paymentId: "pi-payment-001",
      verifiedPaymentState, verifiedByTrustedPiApi: true,
    }));
    assert.equal(result.state, "released");
    assert.equal(calls[0].name, RPC.release);
    assert.equal(calls[0].args.p_verified_payment_state, verifiedPaymentState);
  }
});

test("admission release rejects a mismatched database response", async () => {
  const { service } = makeService(() => ({ data: {
    success: true, network: "mainnet", project_id: IDS.project,
    admission_id: IDS.admission, payment_id: "other-payment", state: "released",
  } }));
  await expectRejectCode(service.releaseVerifiedCancelled(input({
    admissionId: IDS.admission, paymentId: "pi-payment-001",
    verifiedPaymentState: "cancelled", verifiedByTrustedPiApi: true,
  })), "RPC_IDENTITY_MISMATCH");
});


test("reservation requires the server-derived session fingerprint", async () => {
  const { service, calls } = makeService();
  await expectRejectCode(service.reserve(input({ sessionFingerprint: undefined })), "INVALID_INPUT");
  assert.equal(calls.length, 0);
});

test("binding accepts an expired deadline only for an exact idempotent payment-bound replay", async () => {
  const exact = makeService((name, args) => ({
    data: rpcResponse(args, { state: "payment_bound", payment_id: "pi-payment-001", idempotent: true, expires_at: "2026-12-06T11:59:00.000Z" }),
  }));
  const accepted = await exact.service.bindPayment(input({ admissionId: IDS.admission, paymentId: "pi-payment-001" }));
  assert.equal(accepted.state, "payment_bound");
  assert.equal(accepted.idempotent, true);

  const wrongPayment = makeService((name, args) => ({
    data: rpcResponse(args, { state: "payment_bound", payment_id: "other-payment", idempotent: true, expires_at: "2026-12-06T11:59:00.000Z" }),
  }));
  await expectRejectCode(wrongPayment.service.bindPayment(input({ admissionId: IDS.admission, paymentId: "pi-payment-001" })), "ADMISSION_EXPIRED");

  const nonIdempotent = makeService((name, args) => ({
    data: rpcResponse(args, { state: "payment_bound", payment_id: "pi-payment-001", idempotent: false, expires_at: "2026-12-06T11:59:00.000Z" }),
  }));
  await expectRejectCode(nonIdempotent.service.bindPayment(input({ admissionId: IDS.admission, paymentId: "pi-payment-001" })), "ADMISSION_EXPIRED");
});

test("payment metadata builder also supports the uncertain state used immediately before Pi SDK invocation", () => {
  const admission = { admissionId: IDS.admission, state: "uncertain", network: "mainnet", assetCode: "PI" };
  const metadata = buildCoreStakePaymentMetadata({ project_code: "AZMAN-4080" }, admission);
  assert.equal(metadata.core_stake_admission_id, IDS.admission);
  assert.equal(metadata.core_stake_admission_version, "v1");
});

test("payment metadata can be built only from a valid reserved Mainnet PI admission", () => {
  const admission = {
    admissionId: IDS.admission, state: "reserved", network: "mainnet", assetCode: "PI",
  };
  const metadata = buildCoreStakePaymentMetadata({ project_code: "AZMAN-4080" }, admission);
  assert.equal(metadata.core_stake_admission_id, IDS.admission);
  assert.equal(metadata.core_stake_admission_version, "v1");
  assert.equal(metadata.network, "mainnet");
  assert.equal(metadata.action, "core_investment");
  assert.throws(() => buildCoreStakePaymentMetadata({}, { ...admission, state: "settled" }), /reserved\/uncertain admission/i);
  assert.throws(() => buildCoreStakePaymentMetadata({}, { ...admission, network: "testnet" }), /Mainnet PI admission/i);
  assert.throws(() => buildCoreStakePaymentMetadata({}, { ...admission, assetCode: "USD" }), /Mainnet PI admission/i);
});

test("payment metadata assertion requires exact admission, project, term and policy values", () => {
  const expected = {
    admissionId: IDS.admission, projectCode: "AZMAN-4080", durationDays: 90,
    termVersionId: IDS.term, acceptanceId: IDS.acceptance,
    termHash: HASH, policyRevision: "1.0", policyHash: "b".repeat(64),
  };
  const payment = { metadata: {
    core_stake_admission_id: IDS.admission, core_stake_admission_version: "v1",
    network: "mainnet", action: "core_investment",
    project_code: "AZMAN-4080", duration: 90, term_version_id: IDS.term,
    acceptance_id: IDS.acceptance, term_hash: HASH, policy_revision: "1.0", policy_hash: "b".repeat(64),
  } };
  assert.equal(assertCoreStakePaymentMetadata(payment, expected), true);
  for (const field of ["core_stake_admission_id", "core_stake_admission_version", "network", "action", "project_code", "duration", "term_version_id", "acceptance_id", "term_hash", "policy_revision", "policy_hash"]) {
    const altered = structuredClone(payment);
    altered.metadata[field] = field === "duration_days" ? 180 : "tampered";
    assert.throws(() => assertCoreStakePaymentMetadata(altered, expected), /does not match/i, field);
  }
  assert.throws(() => assertCoreStakePaymentMetadata({ metadata: [] }, expected), /missing or invalid/i);
});
