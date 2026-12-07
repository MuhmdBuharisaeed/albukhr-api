"use strict";

const crypto = require("node:crypto");

const MAINNET = "mainnet";
const SECURITY_SCHEMA = "albukhr_security";
const LIST_RPC = "list_core_stake_admission_orphan_review_candidates_v1";
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const DECIMAL = /^(?:0|[1-9]\d*)(?:\.\d+)?$/;
const DURATIONS = new Set([30, 90, 180, 365, 730, 1095]);

function httpError(status, code, message) {
  const error = new Error(message);
  error.status = status;
  error.code = code;
  return error;
}

function safeEqual(left, right) {
  const a = Buffer.from(String(left || ""), "utf8");
  const b = Buffer.from(String(right || ""), "utf8");
  return a.length > 0 && a.length === b.length && crypto.timingSafeEqual(a, b);
}

function requiredText(value, field, maxLength) {
  const result = String(value ?? "").trim();
  if (!result || result.length > maxLength) {
    throw httpError(502, "ORPHAN_REVIEW_RPC_INVALID", `Orphan review RPC returned an invalid ${field}.`);
  }
  return result;
}

function requiredUuid(value, field) {
  const result = requiredText(value, field, 64).toLowerCase();
  if (!UUID.test(result)) {
    throw httpError(502, "ORPHAN_REVIEW_RPC_INVALID", `Orphan review RPC returned an invalid ${field}.`);
  }
  return result;
}

function requiredTimestamp(value, field) {
  const result = requiredText(value, field, 64);
  if (!Number.isFinite(Date.parse(result))) {
    throw httpError(502, "ORPHAN_REVIEW_RPC_INVALID", `Orphan review RPC returned an invalid ${field}.`);
  }
  return result;
}

function normalizeOrphanReviewCandidate(row) {
  if (!row || typeof row !== "object" || Array.isArray(row)) {
    throw httpError(502, "ORPHAN_REVIEW_RPC_INVALID", "Orphan review RPC returned an invalid candidate.");
  }

  const network = String(row.network ?? "").trim().toLowerCase();
  const assetCode = String(row.asset_code ?? "").trim().toUpperCase();
  const projectType = String(row.project_type ?? "").trim().toLowerCase();
  const state = String(row.state ?? "").trim().toLowerCase();

  if (network !== MAINNET || assetCode !== "PI" || projectType !== "core" ||
      state !== "uncertain" || row.payment_id !== null) {
    throw httpError(502, "ORPHAN_REVIEW_SCOPE_INVALID", "Orphan review RPC returned a candidate outside the exact Mainnet Core uncertain null-payment scope.");
  }

  const amount = String(row.amount ?? "").trim();
  if (!DECIMAL.test(amount) || !/[1-9]/.test(amount) ||
      !Number.isFinite(Number(amount)) || Number(amount) <= 0) {
    throw httpError(502, "ORPHAN_REVIEW_AMOUNT_INVALID", "Orphan review RPC returned an invalid amount.");
  }

  const durationDays = Number(row.duration_days);
  if (!Number.isInteger(durationDays) || !DURATIONS.has(durationDays)) {
    throw httpError(502, "ORPHAN_REVIEW_DURATION_INVALID", "Orphan review RPC returned an unsupported duration.");
  }

  return Object.freeze({
    admission_id: requiredUuid(row.admission_id, "admission_id"),
    project_id: requiredUuid(row.project_id, "project_id"),
    project_code: requiredText(row.project_code, "project_code", 100),
    payer_pi_uid: requiredText(row.payer_pi_uid, "payer_pi_uid", 200),
    network,
    asset_code: assetCode,
    project_type: projectType,
    amount,
    duration_days: durationDays,
    term_version_id: requiredUuid(row.term_version_id, "term_version_id"),
    acceptance_id: requiredUuid(row.acceptance_id, "acceptance_id"),
    state,
    payment_id: null,
    expires_at: requiredTimestamp(row.expires_at, "expires_at"),
    created_at: requiredTimestamp(row.created_at, "created_at"),
    updated_at: requiredTimestamp(row.updated_at, "updated_at"),
    latest_event_type: row.latest_event_type == null
      ? null
      : requiredText(row.latest_event_type, "latest_event_type", 40),
    latest_event_at: row.latest_event_at == null
      ? null
      : requiredTimestamp(row.latest_event_at, "latest_event_at"),
  });
}

function createCoreStakeAdmissionOrphanReviewRouter(deps) {
  const { express, supabase } = deps || {};

  if (!express || typeof express.Router !== "function") {
    throw new TypeError("Express is required for Core Stake Admission orphan review.");
  }
  if (!supabase || typeof supabase.schema !== "function") {
    throw new TypeError("Trusted Mainnet Supabase service client is required for orphan review.");
  }

  const router = express.Router();

  router.get("/api/core-stake-admission/orphan-review", async (req, res) => {
    const enabled = String(process.env.CORE_STAKE_ADMISSION_RECONCILIATION_ENABLED || "")
      .trim().toLowerCase() === "true";
    const secret = String(process.env.CORE_STAKE_ADMISSION_RECONCILIATION_KEY || "").trim();

    if (!enabled || !secret) {
      return res.status(503).json({
        success: false,
        code: "CORE_ORPHAN_REVIEW_DISABLED",
        error: "Mainnet Core orphan admission review is not enabled on this API deployment.",
      });
    }

    const supplied = typeof req.get === "function"
      ? req.get("X-API-Key")
      : req.headers?.["x-api-key"];
    if (!safeEqual(supplied, secret)) {
      return res.status(401).json({
        success: false,
        code: "UNAUTHORIZED",
        error: "Orphan review authorization failed.",
      });
    }

    const rawLimit = req.query?.limit;
    const limit = rawLimit === undefined ? 20 : Number(rawLimit);
    if (Array.isArray(rawLimit) || !Number.isInteger(limit) || limit < 1 || limit > 25) {
      return res.status(400).json({
        success: false,
        code: "INVALID_LIMIT",
        error: "limit must be an integer from 1 to 25.",
      });
    }

    try {
      const scoped = supabase.schema(SECURITY_SCHEMA);
      if (!scoped || typeof scoped.rpc !== "function") {
        throw httpError(503, "ORPHAN_REVIEW_LOOKUP_UNAVAILABLE", "Private Mainnet orphan review RPC is unavailable.");
      }

      const { data, error } = await scoped.rpc(LIST_RPC, { p_limit: limit });
      if (error) {
        throw httpError(503, "ORPHAN_REVIEW_LOOKUP_FAILED", "Mainnet orphan review candidate lookup failed.");
      }
      if (!data || typeof data !== "object" || Array.isArray(data) ||
          data.success !== true || String(data.network || "").toLowerCase() !== MAINNET ||
          !Array.isArray(data.candidates)) {
        throw httpError(502, "ORPHAN_REVIEW_LOOKUP_INVALID", "Mainnet orphan review RPC returned an invalid response.");
      }

      const candidates = data.candidates.map(normalizeOrphanReviewCandidate);
      return res.status(200).json({
        success: true,
        network: MAINNET,
        mode: "read_only",
        scanned: candidates.length,
        candidates,
      });
    } catch (error) {
      console.error("[ALBUKHR API] Core orphan admission review lookup failed", {
        code: error?.code || "ORPHAN_REVIEW_LOOKUP_FAILED",
      });
      const status = Number(error?.status) || 503;
      return res.status(status).json({
        success: false,
        network: MAINNET,
        code: error?.code || "CORE_ORPHAN_REVIEW_FAILED",
        error: "Mainnet Core orphan admission review could not be completed.",
      });
    }
  });

  return router;
}

module.exports = {
  createCoreStakeAdmissionOrphanReviewRouter,
  normalizeOrphanReviewCandidate,
};
