"use strict";

const SECURITY_SCHEMA = "albukhr_security";
const MAINNET = "mainnet";
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const SHA256_RE = /^[0-9a-f]{64}$/i;

function httpError(status, message, code) {
  const error = new Error(message);
  error.status = status;
  if (code) error.code = code;
  return error;
}

function schemaClient(supabase) {
  if (!supabase || typeof supabase.schema !== "function") {
    throw httpError(502, "Mainnet Core readiness database client is unavailable.");
  }
  return supabase.schema(SECURITY_SCHEMA);
}

function requireText(value, field, max = 300) {
  const result = String(value ?? "").trim();
  if (!result || result.length > max) throw httpError(400, `${field} is invalid.`);
  return result;
}

function normalizePreflight(data, projectId) {
  if (!data || typeof data !== "object" || Array.isArray(data) ||
      data.success !== true || String(data.network || "").toLowerCase() !== MAINNET ||
      String(data.project_id || "").toLowerCase() !== projectId ||
      typeof data.allowed !== "boolean" || !Array.isArray(data.blockers)) {
    throw httpError(502, "Mainnet Core readiness preflight returned an invalid response.");
  }

  const result = {
    allowed: data.allowed,
    projectId,
    snapshotId: data.snapshot_id == null ? null : String(data.snapshot_id).trim().toLowerCase(),
    snapshotNo: Number.isInteger(Number(data.snapshot_no)) ? Number(data.snapshot_no) : null,
    contentSha256: data.content_sha256 == null ? null : String(data.content_sha256).trim().toLowerCase(),
    evaluatedAt: data.evaluated_at == null ? null : String(data.evaluated_at),
    blockers: data.blockers
  };

  if (result.allowed) {
    if (!UUID_RE.test(result.snapshotId || "") || !SHA256_RE.test(result.contentSha256 || "") ||
        result.snapshotNo === null || result.snapshotNo < 1 || result.blockers.length !== 0) {
      throw httpError(502, "Authorized Mainnet Core readiness snapshot metadata is incomplete or inconsistent.");
    }
  }

  return result;
}

async function getCoreProjectLiquidityPreflight(supabase, projectId) {
  const id = requireText(projectId, "project_id", 64).toLowerCase();
  const { data, error } = await schemaClient(supabase).rpc("get_core_project_liquidity_preflight_v1", {
    p_project_id: id
  });
  if (error) {
    throw httpError(502, "Mainnet Core liquidity readiness preflight could not be verified.", error.code);
  }
  return normalizePreflight(data, id);
}

function requireAuthorizedCoreProjectReadiness(preflight) {
  if (!preflight || preflight.allowed !== true) {
    throw httpError(409, "Core Project has not passed the Mainnet liquidity-readiness authorization gate.");
  }
  if (!UUID_RE.test(String(preflight.snapshotId || "")) ||
      !SHA256_RE.test(String(preflight.contentSha256 || "")) ||
      !Number.isInteger(preflight.snapshotNo) || preflight.snapshotNo < 1 ||
      !Array.isArray(preflight.blockers) || preflight.blockers.length !== 0) {
    throw httpError(502, "Authorized Core readiness snapshot metadata is incomplete or inconsistent.");
  }
  return {
    snapshotId: preflight.snapshotId,
    snapshotNo: preflight.snapshotNo,
    contentSha256: preflight.contentSha256
  };
}

async function validateCoreProjectLiquidityBinding(supabase, input) {
  if (!input || typeof input !== "object" || Array.isArray(input)) {
    throw httpError(400, "Core liquidity binding validation context is required.");
  }
  const projectId = requireText(input.projectId, "project_id", 64).toLowerCase();
  const paymentId = requireText(input.paymentId, "payment_id", 200);
  const payerPiUid = requireText(input.payerPiUid, "payer_pi_uid", 200);
  const amount = Number(input.amount);
  if (!Number.isFinite(amount) || amount <= 0) throw httpError(400, "Core liquidity binding amount is invalid.");

  const { data, error } = await schemaClient(supabase).rpc("validate_core_project_liquidity_binding_v1", {
    p_project_id: projectId,
    p_payment_id: paymentId,
    p_payer_pi_uid: payerPiUid,
    p_amount: amount
  });
  if (error) {
    throw httpError(502, "The immutable Core liquidity readiness binding could not be validated.", error.code);
  }
  if (!data || typeof data !== "object" || Array.isArray(data) ||
      data.success !== true || String(data.network || "").toLowerCase() !== MAINNET ||
      String(data.project_id || "").toLowerCase() !== projectId ||
      String(data.payment_id || "") !== paymentId ||
      !["bound", "settled"].includes(String(data.binding_state || "").toLowerCase()) ||
      data.allowed !== true ||
      !UUID_RE.test(String(data.snapshot_id || "")) ||
      !SHA256_RE.test(String(data.content_sha256 || ""))) {
    throw httpError(409, "The immutable Core liquidity binding has no valid authorized Mainnet readiness snapshot.");
  }

  return {
    allowed: true,
    projectId,
    paymentId,
    bindingState: String(data.binding_state).toLowerCase(),
    snapshotId: String(data.snapshot_id).toLowerCase(),
    snapshotNo: Number.isInteger(Number(data.snapshot_no)) ? Number(data.snapshot_no) : null,
    contentSha256: String(data.content_sha256).toLowerCase(),
    bindingCreatedAt: data.binding_created_at == null ? null : String(data.binding_created_at)
  };
}

module.exports = {
  getCoreProjectLiquidityPreflight,
  requireAuthorizedCoreProjectReadiness,
  validateCoreProjectLiquidityBinding
};
