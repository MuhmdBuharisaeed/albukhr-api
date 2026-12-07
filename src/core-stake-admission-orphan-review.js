"use strict";

const crypto = require("node:crypto");

const MAINNET = "mainnet";
const SECURITY_SCHEMA = "albukhr_security";
const LIST_RPC = "list_core_stake_admission_orphan_review_candidates_v1";
const DETAIL_RPC = "get_core_stake_admission_orphan_review_candidate_v1";
const ADMIN_RPC = "is_core_stake_admission_orphan_review_super_admin_v1";
const BEGIN_VERIFY_RPC = "begin_core_stake_admission_orphan_payment_verification_v1";
const FINISH_VERIFY_RPC = "record_core_stake_admission_orphan_payment_result_v1";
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

function canonicalDecimal(value, field) {
  const raw = String(value ?? "").trim();
  const match = raw.match(/^([+-]?)(\d+)(?:\.(\d*))?(?:[eE]([+-]?\d+))?$/);
  if (!match || match[1] === "-") {
    throw httpError(400, "PI_PAYMENT_AMOUNT_INVALID", `${field} is not a valid positive decimal amount.`);
  }

  let digits = `${match[2]}${match[3] || ""}`.replace(/^0+/, "");
  if (!digits) digits = "0";
  let scale = (match[3] || "").length - Number(match[4] || 0);
  if (!Number.isSafeInteger(scale) || Math.abs(scale) > 100) {
    throw httpError(400, "PI_PAYMENT_AMOUNT_INVALID", `${field} is outside the supported decimal range.`);
  }
  if (scale < 0) {
    digits += "0".repeat(-scale);
    scale = 0;
  }
  while (scale > 0 && digits.endsWith("0")) {
    digits = digits.slice(0, -1);
    scale -= 1;
  }
  return `${digits}:${scale}`;
}

function sameDecimal(left, right) {
  return canonicalDecimal(left, "Expected amount") === canonicalDecimal(right, "Pi payment amount");
}

function requireBearer(req) {
  const header = String(req?.headers?.authorization || "").trim();
  const match = header.match(/^Bearer\s+(.+)$/i);
  const token = match ? match[1].trim() : "";
  if (!token) throw httpError(401, "ADMIN_AUTH_REQUIRED", "A valid Mainnet Admin Bearer token is required.");
  return token;
}

async function authorizeSuperAdmin(supabase, req) {
  if (!supabase?.auth?.getUser || !supabase?.auth?.mfa?.getAuthenticatorAssuranceLevel ||
      typeof supabase.schema !== "function") {
    throw httpError(503, "ADMIN_AUTH_UNAVAILABLE", "Mainnet Admin authentication is unavailable.");
  }

  const token = requireBearer(req);
  let verified;
  try {
    verified = await supabase.auth.getUser(token);
  } catch (_) {
    throw httpError(503, "ADMIN_AUTH_UNAVAILABLE", "Mainnet Admin identity verification is temporarily unavailable.");
  }
  const userId = String(verified?.data?.user?.id || "").trim();
  if (verified?.error || !UUID.test(userId)) {
    throw httpError(401, "ADMIN_TOKEN_INVALID", "The Mainnet Admin sign-in token is invalid or expired.");
  }

  let assurance;
  try {
    assurance = await supabase.auth.mfa.getAuthenticatorAssuranceLevel(token);
  } catch (_) {
    throw httpError(503, "ADMIN_MFA_UNAVAILABLE", "Mainnet Admin MFA verification is temporarily unavailable.");
  }
  if (assurance?.error) {
    throw httpError(503, "ADMIN_MFA_UNAVAILABLE", "Mainnet Admin MFA verification is temporarily unavailable.");
  }
  if (String(assurance?.data?.currentLevel || "").toLowerCase() !== "aal2") {
    throw httpError(403, "ADMIN_AAL2_REQUIRED", "Complete multi-factor authentication before reviewing Core admission payments.");
  }

  const { data, error } = await supabase.schema(SECURITY_SCHEMA).rpc(ADMIN_RPC, {
    p_admin_user_id: userId,
  });
  if (error) {
    throw httpError(503, "ADMIN_ROLE_LOOKUP_FAILED", "Mainnet Super Admin authorization could not be confirmed.");
  }
  const allowed = data === true || data?.is_super_admin === true;
  if (!allowed) {
    throw httpError(403, "SUPER_ADMIN_REQUIRED", "Only an active Mainnet Super Admin can verify an orphan Core payment reference.");
  }
  return userId;
}

function validatePiPayment(payment, candidate, paymentId) {
  if (!payment || typeof payment !== "object" || Array.isArray(payment)) {
    throw httpError(502, "PI_PAYMENT_INVALID", "Pi Platform returned an invalid payment response.");
  }

  if (String(payment.identifier || "").trim() !== paymentId ||
      String(payment.user_uid || "").trim() !== candidate.payer_pi_uid ||
      String(payment.network || "").trim().toLowerCase() !== "pi network" ||
      String(payment.direction || "").trim().toLowerCase() !== "user_to_app") {
    throw httpError(409, "PI_PAYMENT_IDENTITY_MISMATCH", "The Pi payment identifier, sender, network or direction does not match the orphan admission.");
  }
  if (!sameDecimal(candidate.amount, payment.amount)) {
    throw httpError(409, "PI_PAYMENT_AMOUNT_MISMATCH", "The Pi payment amount does not match the immutable admission amount.");
  }

  const metadata = payment.metadata;
  if (!metadata || typeof metadata !== "object" || Array.isArray(metadata)) {
    throw httpError(409, "PI_PAYMENT_METADATA_MISSING", "The Pi payment does not contain verifiable Core admission metadata.");
  }
  const checks = [
    ["network", MAINNET],
    ["action", "core_investment"],
    ["core_stake_admission_id", candidate.admission_id],
    ["core_stake_admission_version", "v1"],
    ["project_code", candidate.project_code],
    ["term_version_id", candidate.term_version_id],
    ["acceptance_id", candidate.acceptance_id],
    ["term_hash", candidate.term_hash],
    ["policy_revision", candidate.policy_revision],
    ["policy_hash", candidate.policy_hash],
  ];
  for (const [field, expected] of checks) {
    if (String(metadata[field] ?? "") !== String(expected)) {
      throw httpError(409, "PI_PAYMENT_METADATA_MISMATCH", `Pi payment metadata does not match ${field}.`);
    }
  }
  const metadataDuration = metadata.duration_days ?? metadata.duration;
  if (Number(metadataDuration) !== candidate.duration_days) {
    throw httpError(409, "PI_PAYMENT_METADATA_MISMATCH", "Pi payment metadata does not match the immutable staking duration.");
  }

  const status = payment.status;
  if (!status || typeof status !== "object" || Array.isArray(status)) {
    throw httpError(502, "PI_PAYMENT_STATUS_INVALID", "Pi payment status flags are missing or invalid.");
  }
  for (const key of ["developer_approved", "transaction_verified", "developer_completed", "cancelled", "user_cancelled"]) {
    if (typeof status[key] !== "boolean") {
      throw httpError(502, "PI_PAYMENT_STATUS_INVALID", `Pi payment status flag '${key}' is missing or invalid.`);
    }
  }

  const wallet = String(payment.to_address || "").trim();
  if (!wallet || wallet.length > 128) {
    throw httpError(409, "PI_PAYMENT_RECIPIENT_MISSING", "Pi payment recipient address is missing or invalid.");
  }

  let transactionId = null;
  if ((status.cancelled === true || status.user_cancelled === true) && status.developer_completed === true) {
    throw httpError(409, "PI_PAYMENT_STATUS_CONTRADICTORY", "Pi payment is simultaneously marked cancelled and completed; manual investigation is required.");
  }
  if (status.developer_completed === true) {
    if (status.developer_approved !== true || status.transaction_verified !== true || payment.transaction?.verified !== true ||
        !String(payment.transaction?.txid || "").trim()) {
      throw httpError(409, "PI_COMPLETION_NOT_VERIFIED", "Pi reports completion but the on-chain transaction is not fully verified.");
    }
    transactionId = String(payment.transaction.txid).trim();
  } else if (payment.transaction && payment.transaction.verified === true && payment.transaction.txid) {
    transactionId = String(payment.transaction.txid).trim();
  }

  const state = status.cancelled === true || status.user_cancelled === true
    ? "cancelled"
    : status.developer_completed === true
      ? "completed"
      : status.developer_approved === true
        ? "approved"
        : "pending";

  return Object.freeze({
    payment_id: paymentId,
    payer_pi_uid: String(payment.user_uid).trim(),
    network: MAINNET,
    direction: "user_to_app",
    amount: String(payment.amount),
    recipient_wallet: wallet,
    state,
    developer_approved: status.developer_approved,
    transaction_verified: status.transaction_verified,
    developer_completed: status.developer_completed,
    cancelled: status.cancelled,
    user_cancelled: status.user_cancelled,
    transaction_id: transactionId,
    created_at: payment.created_at ? String(payment.created_at) : null,
  });
}

function normalizeBinding(binding, payment) {
  if (!binding || typeof binding !== "object" || Array.isArray(binding)) {
    throw httpError(409, "MAINNET_WALLET_BINDING_REQUIRED", "No immutable Mainnet receiving-wallet binding exists for this Pi payment; manual evidence review is required.");
  }
  if (String(binding.paymentId || "") !== payment.payment_id ||
      String(binding.projectType || "").toLowerCase() !== "core" ||
      String(binding.projectId || "").toLowerCase() === "" ||
      String(binding.payerPiUid || "") !== payment.payer_pi_uid ||
      !sameDecimal(binding.amount, payment.amount) ||
      String(binding.action || "") !== "core_investment" ||
      !["bound"].includes(String(binding.state || "").toLowerCase()) ||
      String(binding.walletAddress || "") !== payment.recipient_wallet) {
    throw httpError(409, "MAINNET_WALLET_BINDING_MISMATCH", "The Pi payment does not match an active immutable Mainnet receiving-wallet binding.");
  }
  return Object.freeze({
    state: String(binding.state).toLowerCase(),
    registry_version: Number(binding.registryVersion),
    wallet_address: String(binding.walletAddress),
  });
}

function createCoreStakeAdmissionOrphanReviewRouter(deps) {
  const {
    express,
    supabase,
    getPayment = require("./pi-client").getPayment,
    getPaymentBinding = require("./global-receiving-wallet-payment").getMainnetReceivingWalletPaymentBinding,
    authorizeAdmin = authorizeSuperAdmin,
  } = deps || {};

  if (!express || typeof express.Router !== "function") {
    throw new TypeError("Express is required for Core Stake Admission orphan review.");
  }
  if (!supabase || typeof supabase.schema !== "function") {
    throw new TypeError("Trusted Mainnet Supabase service client is required for orphan review.");
  }
  if (typeof getPayment !== "function" || typeof getPaymentBinding !== "function" || typeof authorizeAdmin !== "function") {
    throw new TypeError("Pi payment lookup, receiving-wallet lookup and Admin authorization dependencies are required.");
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

  const verificationFeatureGate = (req, res, next) => {
    const enabled = String(process.env.CORE_STAKE_ADMISSION_RECONCILIATION_ENABLED || "")
      .trim().toLowerCase() === "true";
    if (!enabled) {
      return res.status(503).json({
        success: false,
        network: MAINNET,
        code: "CORE_ORPHAN_REVIEW_DISABLED",
        error: "Mainnet Core orphan admission review is not enabled on this API deployment.",
      });
    }
    return next();
  };

  // This middleware authenticates the Super Admin, then atomically reserves
  // one of five verification attempts per administrator in a rolling
  // 15-minute window. The private SQL RPC writes the STARTED audit event and
  // applies the limit under an advisory transaction lock, across API instances.
  const authorizeAndBeginVerification = async (req, res, next) => {
    try {
      const adminUserId = requiredUuid(
        await authorizeAdmin(supabase, req),
        "admin_user_id"
      );
      const body = req.body && typeof req.body === "object" && !Array.isArray(req.body)
        ? req.body
        : {};
      const rawAdmissionId = String(body.admission_id ?? "").trim();
      const admissionId = UUID.test(rawAdmissionId) ? rawAdmissionId.toLowerCase() : null;
      const rawPaymentId = String(body.payment_id ?? "").trim();
      const paymentIdSha256 = rawPaymentId && rawPaymentId.length <= 200
        ? crypto.createHash("sha256").update(rawPaymentId, "utf8").digest("hex")
        : null;
      const requestId = crypto.randomUUID();

      const scoped = supabase.schema(SECURITY_SCHEMA);
      if (!scoped || typeof scoped.rpc !== "function") {
        throw httpError(503, "ORPHAN_REVIEW_RATE_LIMIT_UNAVAILABLE", "Mainnet orphan verification rate limiting is unavailable.");
      }

      const { data, error } = await scoped.rpc(BEGIN_VERIFY_RPC, {
        p_admin_user_id: adminUserId,
        p_admission_id: admissionId,
        p_payment_id_sha256: paymentIdSha256,
        p_request_id: requestId,
      });
      if (error) {
        throw httpError(503, "ORPHAN_REVIEW_RATE_LIMIT_UNAVAILABLE", "Mainnet orphan verification rate limiting is unavailable.");
      }
      if (!data || typeof data !== "object" || Array.isArray(data) ||
          data.success !== true || String(data.network || "").toLowerCase() !== MAINNET ||
          typeof data.allowed !== "boolean") {
        throw httpError(502, "ORPHAN_REVIEW_RATE_LIMIT_INVALID", "Mainnet orphan verification rate limiting returned an invalid response.");
      }

      if (!data.allowed) {
        const retryAfter = Math.max(1, Math.min(900, Number(data.retry_after_seconds) || 900));
        if (typeof res.set === "function") res.set("Retry-After", String(retryAfter));
        return res.status(429).json({
          success: false,
          network: MAINNET,
          code: "CORE_ORPHAN_VERIFICATION_RATE_LIMITED",
          retry_after_seconds: retryAfter,
          error: "The Mainnet Core payment verification limit has been reached. Try again after the stated interval.",
        });
      }

      req.coreOrphanVerificationAttempt = Object.freeze({
        adminUserId,
        admissionId,
        paymentIdSha256,
        requestId,
      });
      return next();
    } catch (error) {
      const status = Number(error?.status) || 503;
      if (status >= 500) {
        console.error("[ALBUKHR API] Core orphan verification admission failed", {
          code: error?.code || "ORPHAN_REVIEW_RATE_LIMIT_UNAVAILABLE",
        });
      }
      return res.status(status).json({
        success: false,
        network: MAINNET,
        code: error?.code || "ORPHAN_REVIEW_RATE_LIMIT_UNAVAILABLE",
        error: status >= 500
          ? "Mainnet Core orphan payment verification is temporarily unavailable."
          : String(error.message || "The orphan payment verification request was rejected."),
      });
    }
  };

  router.post(
    "/api/core-stake-admission/orphan-review/verify-payment",
    verificationFeatureGate,
    authorizeAndBeginVerification,
    async (req, res) => {
      const attempt = req.coreOrphanVerificationAttempt;
      let auditResultAttempted = false;

      const recordResult = async (success, outcomeCode) => {
        const { data, error } = await supabase.schema(SECURITY_SCHEMA).rpc(FINISH_VERIFY_RPC, {
          p_admin_user_id: attempt.adminUserId,
          p_admission_id: attempt.admissionId,
          p_payment_id_sha256: attempt.paymentIdSha256,
          p_request_id: attempt.requestId,
          p_outcome_code: outcomeCode,
          p_success: success,
        });
        if (error || !data || typeof data !== "object" || data.success !== true ||
            String(data.network || "").toLowerCase() !== MAINNET) {
          throw httpError(503, "ORPHAN_REVIEW_AUDIT_FAILED", "The Mainnet orphan verification audit result could not be recorded.");
        }
      };

      try {
        const body = req.body && typeof req.body === "object" && !Array.isArray(req.body) ? req.body : {};
        const admissionId = requiredUuid(body.admission_id, "admission_id");
        const paymentId = requiredText(body.payment_id, "payment_id", 200);

        if (attempt.admissionId !== admissionId || !attempt.paymentIdSha256) {
          throw httpError(400, "ORPHAN_REVIEW_ATTEMPT_BINDING_INVALID", "The verification request did not match its audited attempt context.");
        }

        const scoped = supabase.schema(SECURITY_SCHEMA);
        const { data, error } = await scoped.rpc(DETAIL_RPC, {
          p_admission_id: admissionId,
          p_payment_id: paymentId,
        });
        if (error) {
          throw httpError(503, "ORPHAN_REVIEW_DETAIL_FAILED", "Mainnet orphan admission detail lookup failed.");
        }
        if (!data || typeof data !== "object" || Array.isArray(data) ||
            data.success !== true || String(data.network || "").toLowerCase() !== MAINNET) {
          throw httpError(502, "ORPHAN_REVIEW_DETAIL_INVALID", "Mainnet orphan admission detail lookup returned an invalid response.");
        }
        if (!data.candidate) {
          throw httpError(404, "ORPHAN_ADMISSION_NOT_FOUND", "The specified open Mainnet Core orphan admission was not found.");
        }
        const candidate = normalizeVerificationCandidate(data.candidate);
        if (candidate.admission_id !== admissionId) {
          throw httpError(502, "ORPHAN_REVIEW_DETAIL_MISMATCH", "The admission detail response did not match the requested admission.");
        }
        if (data.payment_id_already_bound === true || data.core_payment_record_exists === true) {
          throw httpError(409, "PI_PAYMENT_ALREADY_RECORDED", "This Pi payment ID is already associated with an admission or Core payment record; manual investigation is required.");
        }

        let payment;
        try {
          payment = await getPayment(paymentId);
        } catch (error) {
          const upstreamStatus = Number(error?.status);
          if (upstreamStatus === 404) {
            throw httpError(404, "PI_PAYMENT_NOT_FOUND", "Pi Platform could not find the supplied payment ID.");
          }
          throw httpError(503, "PI_PAYMENT_LOOKUP_FAILED", "Pi Platform payment verification is temporarily unavailable.");
        }

        const verifiedPayment = validatePiPayment(payment, candidate, paymentId);
        const binding = await getPaymentBinding(supabase, {
          paymentId,
          projectType: "core",
          projectId: candidate.project_id,
          payerPiUid: candidate.payer_pi_uid,
          amount: Number(candidate.amount),
          action: "core_investment",
        });
        const verifiedBinding = normalizeBinding(binding, verifiedPayment);
        if (String(binding.projectId).toLowerCase() !== candidate.project_id) {
          throw httpError(409, "MAINNET_WALLET_BINDING_PROJECT_MISMATCH", "The immutable receiving-wallet binding belongs to a different Core project.");
        }

        auditResultAttempted = true;
        await recordResult(true, "PAYMENT_VERIFIED_READ_ONLY");

        return res.status(200).json({
          success: true,
          network: MAINNET,
          mode: "read_only_verification",
          reference_attached: false,
          audit: {
            recorded: true,
            request_id: attempt.requestId,
          },
          admission: {
            admission_id: candidate.admission_id,
            project_id: candidate.project_id,
            project_code: candidate.project_code,
            payer_pi_uid: candidate.payer_pi_uid,
            amount: candidate.amount,
            duration_days: candidate.duration_days,
            state: candidate.state,
          },
          payment: verifiedPayment,
          receiving_wallet_binding: verifiedBinding,
          next_step: "A separate, explicitly authorized action is required to append this verified payment reference to the orphan admission.",
        });
      } catch (error) {
        const originalStatus = Number(error?.status) || 503;
        const originalCode = /^[A-Z0-9_]{2,64}$/.test(String(error?.code || ""))
          ? String(error.code)
          : "CORE_ORPHAN_PAYMENT_VERIFICATION_FAILED";

        if (!auditResultAttempted) {
          auditResultAttempted = true;
          try {
            await recordResult(false, originalCode);
          } catch (auditError) {
            console.error("[ALBUKHR API] Core orphan verification audit write failed", {
              code: auditError?.code || "ORPHAN_REVIEW_AUDIT_FAILED",
              request_id: attempt.requestId,
            });
            return res.status(503).json({
              success: false,
              network: MAINNET,
              code: "ORPHAN_REVIEW_AUDIT_FAILED",
              request_id: attempt.requestId,
              error: "The verification attempt was recorded as started, but its final audit result could not be saved. No payment or admission change was made.",
            });
          }
        }

        if (originalStatus >= 500) {
          console.error("[ALBUKHR API] Core orphan payment verification failed", {
            code: originalCode,
            request_id: attempt.requestId,
          });
        }
        return res.status(originalStatus).json({
          success: false,
          network: MAINNET,
          code: originalCode,
          request_id: attempt.requestId,
          error: originalStatus >= 500
            ? "Mainnet Core orphan payment verification could not be completed."
            : String(error.message || "The orphan payment verification request was rejected."),
        });
      }
    }
  );

  return router;
}

function normalizeVerificationCandidate(row) {
  const candidate = normalizeOrphanReviewCandidate(row);
  const termHash = requiredText(row.term_hash, "term_hash", 64).toLowerCase();
  const policyRevision = requiredText(row.policy_revision, "policy_revision", 40);
  const policyHash = requiredText(row.policy_hash, "policy_hash", 64).toLowerCase();
  if (!/^[0-9a-f]{64}$/.test(termHash) || !/^[0-9a-f]{64}$/.test(policyHash)) {
    throw httpError(502, "ORPHAN_REVIEW_RPC_INVALID", "Orphan review RPC returned invalid immutable contract hashes.");
  }
  return Object.freeze({ ...candidate, term_hash: termHash, policy_revision: policyRevision, policy_hash: policyHash });
}

module.exports = {
  createCoreStakeAdmissionOrphanReviewRouter,
  normalizeOrphanReviewCandidate,
  normalizeVerificationCandidate,
  canonicalDecimal,
  validatePiPayment,
  authorizeSuperAdmin,
};
