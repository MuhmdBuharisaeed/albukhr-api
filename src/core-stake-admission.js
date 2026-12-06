"use strict";

/*
 * ALBUKHR Core Stake Admission — trusted RPC bridge (offline draft).
 * Additive and intentionally not mounted by the current API. The required
 * database RPCs are not deployed on Mainnet; this must remain disabled until
 * its matching migration and API route wiring are approved and tested.
 */
const crypto = require("node:crypto");

const SECURITY_SCHEMA = "albukhr_security";
const MAINNET = "mainnet";
const ASSET_CODE = "PI";
// Only currently approved new-stake durations. Legacy 60/430-day terms remain historical only.
const DURATIONS = new Set([30, 90, 180, 365, 730, 1095]);
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const HASH = /^[0-9a-f]{64}$/i;
const DECIMAL = /^(?:0|[1-9]\d*)(?:\.\d+)?$/;
const RPC = Object.freeze({
  reserve: "reserve_core_stake_admission_v1",
  bind: "bind_core_stake_admission_payment_v1",
  uncertain: "mark_core_stake_admission_uncertain_v1",
  release: "release_core_stake_admission_v1",
});

function fail(code, message, cause) {
  const error = new Error(message);
  error.name = "CoreStakeAdmissionError";
  error.code = code;
  if (cause !== undefined) error.cause = cause;
  return error;
}
function text(value, field, max = 200) {
  const result = String(value ?? "").trim();
  if (!result || result.length > max) throw fail("INVALID_INPUT", `${field} is invalid.`);
  return result;
}
function uuid(value, field) {
  const result = text(value, field, 64).toLowerCase();
  if (!UUID.test(result)) throw fail("INVALID_INPUT", `${field} must be a UUID.`);
  return result;
}
function hash(value, field) {
  const result = text(value, field, 64).toLowerCase();
  if (!HASH.test(result)) throw fail("INVALID_INPUT", `${field} must be a SHA-256 digest.`);
  return result;
}
// Preserve the supplied decimal text. Do not invent a PI precision quantum.
function piAmount(value) {
  const result = typeof value === "number" ? String(value) : String(value ?? "").trim();
  if (!DECIMAL.test(result) || !/[1-9]/.test(result)) {
    throw fail("INVALID_INPUT", "amount must be a positive decimal PI value.");
  }
  return result;
}
function duration(value) {
  const result = Number(value);
  if (!Number.isInteger(result) || !DURATIONS.has(result)) {
    throw fail("INVALID_INPUT", "duration_days is unsupported.");
  }
  return result;
}
function normalizeCommon(input) {
  if (!input || typeof input !== "object" || Array.isArray(input)) throw fail("INVALID_INPUT", "Admission input is required.");
  const network = text(input.network, "network", 20).toLowerCase();
  if (network !== MAINNET) throw fail("NETWORK_NOT_ALLOWED", "Core stake admission is Mainnet-only.");
  const assetCode = text(input.assetCode || ASSET_CODE, "asset_code", 12).toUpperCase();
  if (assetCode !== ASSET_CODE) throw fail("ASSET_NOT_ALLOWED", "Core stake admission accepts PI only.");
  return {
    projectId: uuid(input.projectId, "project_id"),
    projectCode: text(input.projectCode, "project_code", 80),
    network: MAINNET,
    assetCode: ASSET_CODE,
    payerPiUid: text(input.payerPiUid, "payer_pi_uid", 200),
    amount: piAmount(input.amount),
    durationDays: duration(input.durationDays),
    termVersionId: uuid(input.termVersionId, "term_version_id"),
    acceptanceId: uuid(input.acceptanceId, "acceptance_id"),
    termHash: hash(input.termHash, "term_hash"),
    policyRevision: text(input.policyRevision, "policy_revision", 40),
    policyHash: hash(input.policyHash, "policy_hash"),
  };
}
function getRpc(supabase) {
  if (!supabase || typeof supabase.schema !== "function") throw fail("DATABASE_UNAVAILABLE", "Trusted Mainnet database client is unavailable.");
  const scoped = supabase.schema(SECURITY_SCHEMA);
  if (!scoped || typeof scoped.rpc !== "function") throw fail("DATABASE_UNAVAILABLE", "Trusted Core admission schema is unavailable.");
  return scoped.rpc.bind(scoped);
}
function assertObject(data, fn) {
  if (!data || typeof data !== "object" || Array.isArray(data) || data.success !== true) {
    throw fail("INVALID_RPC_RESPONSE", `${fn} returned an invalid response.`);
  }
}
function assertIdentity(data, expected, fn) {
  const checks = [
    ["network", expected.network, v => String(v || "").toLowerCase()],
    ["asset_code", expected.assetCode, v => String(v || "").toUpperCase()],
    ["project_id", expected.projectId, v => String(v || "").toLowerCase()],
    ["project_code", expected.projectCode, v => String(v || "")],
    ["payer_pi_uid", expected.payerPiUid, v => String(v || "")],
    ["amount", expected.amount, v => String(v ?? "")],
    ["duration_days", expected.durationDays, v => Number(v)],
    ["term_version_id", expected.termVersionId, v => String(v || "").toLowerCase()],
    ["acceptance_id", expected.acceptanceId, v => String(v || "").toLowerCase()],
    ["term_hash", expected.termHash, v => String(v || "").toLowerCase()],
    ["policy_revision", expected.policyRevision, v => String(v || "")],
    ["policy_hash", expected.policyHash, v => String(v || "").toLowerCase()],
  ];
  for (const [field, wanted, normalize] of checks) {
    if (normalize(data[field]) !== normalize(wanted)) throw fail("RPC_IDENTITY_MISMATCH", `${fn} response does not match ${field}.`);
  }
}
function normalizeResult(data, expected, states, fn, now, options = {}) {
  assertObject(data, fn);
  assertIdentity(data, expected, fn);
  const admissionId = uuid(data.admission_id, "admission_id");
  const state = text(data.state, "state", 40).toLowerCase();
  if (!states.includes(state)) throw fail("INVALID_ADMISSION_STATE", `${fn} returned an invalid state.`);
  const paymentId = data.payment_id == null ? null : text(data.payment_id, "payment_id", 200);
  const expires = Date.parse(String(data.expires_at || ""));
  const exactExpiredBindingReplay = options.allowExpiredIdempotentBinding === true &&
    state === "payment_bound" && data.idempotent === true &&
    paymentId !== null && paymentId === options.expectedPaymentId;
  if (!Number.isFinite(expires) || (expires <= now() && !exactExpiredBindingReplay)) {
    throw fail("ADMISSION_EXPIRED", `${fn} returned an expired reservation.`);
  }
  return Object.freeze({
    success: true, admissionId, state, network: MAINNET, assetCode: ASSET_CODE,
    projectId: expected.projectId, projectCode: expected.projectCode,
    payerPiUid: expected.payerPiUid, amount: expected.amount,
    durationDays: expected.durationDays, termVersionId: expected.termVersionId,
    acceptanceId: expected.acceptanceId, termHash: expected.termHash,
    policyRevision: expected.policyRevision, policyHash: expected.policyHash,
    paymentId, expiresAt: new Date(expires).toISOString(), idempotent: data.idempotent === true,
    requestId: expected.requestId || null,
  });
}
async function invoke(rpc, name, args) {
  let result;
  try { result = await rpc(name, args); }
  catch (cause) { throw fail("ADMISSION_RPC_FAILED", `${name} could not be completed.`, cause); }
  if (result?.error) throw fail("ADMISSION_RPC_FAILED", `${name} was rejected by the trusted database.`, result.error);
  return result?.data;
}

function createCoreStakeAdmissionService({ supabase, now = () => Date.now(), requestIdFactory = () => crypto.randomUUID() } = {}) {
  const rpc = getRpc(supabase);
  async function reserve(input) {
    const common = normalizeCommon(input);
    const sessionFingerprint = hash(input.sessionFingerprint, "session_fingerprint");
    const requestId = uuid(input.requestId || requestIdFactory(), "request_id");
    const expected = { ...common, requestId };
    const data = await invoke(rpc, RPC.reserve, {
      p_project_id: common.projectId, p_project_code: common.projectCode,
      p_network: common.network, p_asset_code: common.assetCode,
      p_payer_pi_uid: common.payerPiUid, p_amount: common.amount,
      p_duration_days: common.durationDays, p_term_version_id: common.termVersionId,
      p_acceptance_id: common.acceptanceId, p_term_hash: common.termHash,
      p_policy_revision: common.policyRevision, p_policy_hash: common.policyHash,
      p_session_fingerprint: sessionFingerprint, p_request_id: requestId,
    });
    return normalizeResult(data, expected, ["reserved"], RPC.reserve, now);
  }
  async function bindPayment(input) {
    const common = normalizeCommon(input);
    const admissionId = uuid(input.admissionId, "admission_id");
    const paymentId = text(input.paymentId, "payment_id", 200);
    const requestId = uuid(input.requestId || requestIdFactory(), "request_id");
    const data = await invoke(rpc, RPC.bind, {
      p_admission_id: admissionId, p_project_id: common.projectId,
      p_project_code: common.projectCode, p_network: common.network,
      p_asset_code: common.assetCode, p_payer_pi_uid: common.payerPiUid,
      p_payment_id: paymentId, p_amount: common.amount,
      p_duration_days: common.durationDays, p_term_version_id: common.termVersionId,
      p_acceptance_id: common.acceptanceId, p_term_hash: common.termHash,
      p_policy_revision: common.policyRevision, p_policy_hash: common.policyHash,
      p_request_id: requestId,
    });
    const result = normalizeResult(data, common, ["payment_bound"], RPC.bind, now, {
      allowExpiredIdempotentBinding: true,
      expectedPaymentId: paymentId,
    });
    if (result.admissionId !== admissionId || result.paymentId !== paymentId) {
      throw fail("PAYMENT_BINDING_MISMATCH", "Admission is bound to a different intent or Pi payment.");
    }
    return result;
  }
  async function markUncertain(input) {
    const common = normalizeCommon(input);
    const admissionId = uuid(input.admissionId, "admission_id");
    const paymentId = input.paymentId == null ? null : text(input.paymentId, "payment_id", 200);
    const reasonCode = text(input.reasonCode, "reason_code", 80);
    const reasons = new Set(["pi_payment_outcome_unknown", "pi_completion_outcome_unknown", "stake_writer_outcome_unknown"]);
    if (!reasons.has(reasonCode)) throw fail("INVALID_REASON", "Uncertain admission reason is not permitted.");
    const requestId = uuid(input.requestId || requestIdFactory(), "request_id");
    const data = await invoke(rpc, RPC.uncertain, {
      p_admission_id: admissionId, p_project_id: common.projectId,
      p_network: common.network, p_payer_pi_uid: common.payerPiUid,
      p_payment_id: paymentId, p_reason_code: reasonCode, p_request_id: requestId,
    });
    assertObject(data, RPC.uncertain);
    if (String(data.network || "").toLowerCase() !== MAINNET ||
        String(data.project_id || "").toLowerCase() !== common.projectId ||
        String(data.admission_id || "").toLowerCase() !== admissionId ||
        String(data.payer_pi_uid || "") !== common.payerPiUid ||
        String(data.state || "").toLowerCase() !== "uncertain" ||
        (paymentId !== null && String(data.payment_id || "") !== paymentId)) {
      throw fail("RPC_IDENTITY_MISMATCH", "Uncertain admission response does not match the intent.");
    }
    return Object.freeze({ admissionId, state: "uncertain", network: MAINNET, projectId: common.projectId, paymentId });
  }
  // Only after trusted server-side Pi API verification of cancelled/failed.
  async function releaseVerifiedCancelled(input) {
    const common = normalizeCommon(input);
    const admissionId = uuid(input.admissionId, "admission_id");
    const paymentId = text(input.paymentId, "payment_id", 200);
    const verifiedState = text(input.verifiedPaymentState, "verified_payment_state", 40).toLowerCase();
    // Fail closed: a truthy string/object is not proof of server-side verification.
    if (input.verifiedByTrustedPiApi !== true || !["cancelled", "failed"].includes(verifiedState)) {
      throw fail("UNVERIFIED_RELEASE", "Release requires a server-verified cancelled/failed Pi payment.");
    }
    const requestId = uuid(input.requestId || requestIdFactory(), "request_id");
    const data = await invoke(rpc, RPC.release, {
      p_admission_id: admissionId, p_project_id: common.projectId,
      p_network: common.network, p_payer_pi_uid: common.payerPiUid,
      p_payment_id: paymentId, p_verified_payment_state: verifiedState,
      p_request_id: requestId,
    });
    assertObject(data, RPC.release);
    if (String(data.network || "").toLowerCase() !== MAINNET ||
        String(data.project_id || "").toLowerCase() !== common.projectId ||
        String(data.admission_id || "").toLowerCase() !== admissionId ||
        String(data.payment_id || "") !== paymentId ||
        String(data.state || "").toLowerCase() !== "released") {
      throw fail("RPC_IDENTITY_MISMATCH", "Release response does not match the verified payment.");
    }
    return Object.freeze({ admissionId, state: "released", network: MAINNET, projectId: common.projectId, paymentId });
  }
  return Object.freeze({ reserve, bindPayment, markUncertain, releaseVerifiedCancelled });
}

function buildCoreStakePaymentMetadata(base, admission) {
  if (!base || typeof base !== "object" || Array.isArray(base)) throw fail("INVALID_INPUT", "Payment metadata must be an object.");
  if (!admission || !["reserved", "uncertain"].includes(admission.state) || !UUID.test(String(admission.admissionId || ""))) {
    throw fail("INVALID_ADMISSION", "A valid reserved/uncertain admission is required before Pi payment creation.");
  }
  if (String(admission.network).toLowerCase() !== MAINNET || String(admission.assetCode).toUpperCase() !== ASSET_CODE) {
    throw fail("NETWORK_NOT_ALLOWED", "Only a Mainnet PI admission can be attached to a Core payment.");
  }
  return Object.freeze({ ...base, network: MAINNET, action: "core_investment",
    core_stake_admission_id: admission.admissionId, core_stake_admission_version: "v1" });
}

function assertCoreStakePaymentMetadata(payment, expected) {
  const metadata = payment?.metadata;
  if (!metadata || typeof metadata !== "object" || Array.isArray(metadata)) throw fail("PAYMENT_METADATA_MISSING", "Pi payment metadata is missing or invalid.");
  const checks = [
    ["core_stake_admission_id", expected.admissionId], ["network", MAINNET],
    ["action", "core_investment"], ["project_code", expected.projectCode],
    ["core_stake_admission_version", "v1"],
    ["term_version_id", expected.termVersionId], ["acceptance_id", expected.acceptanceId],
    ["term_hash", expected.termHash], ["policy_revision", expected.policyRevision],
    ["policy_hash", expected.policyHash],
  ];
  for (const [field, value] of checks) {
    if (String(metadata[field] ?? "") !== String(value)) throw fail("PAYMENT_METADATA_MISMATCH", `Pi payment metadata does not match ${field}.`);
  }
  const metadataDuration = metadata.duration_days ?? metadata.duration;
  if (Number(metadataDuration) !== Number(expected.durationDays)) throw fail("PAYMENT_METADATA_MISMATCH", "Pi payment metadata does not match duration.");
  return true;
}

module.exports = {
  SECURITY_SCHEMA, MAINNET, ASSET_CODE, RPC,
  createCoreStakeAdmissionService, buildCoreStakePaymentMetadata,
  assertCoreStakePaymentMetadata,
};
