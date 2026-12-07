"use strict";

const crypto = require("node:crypto");

const MAINNET = "mainnet";
const ASSET_CODE = "PI";
const ACTION = "core_investment";
const SECURITY_SCHEMA = "albukhr_security";
const LIST_RPC = "list_core_stake_admission_reconciliation_candidates_v1";
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const HASH = /^[0-9a-f]{64}$/i;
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

function clean(value, field, max = 200) {
  const result = String(value ?? "").trim();
  if (!result || result.length > max) {
    throw httpError(400, "INVALID_CANDIDATE", `Candidate ${field} is invalid.`);
  }
  return result;
}

function uuid(value, field) {
  const result = clean(value, field, 64).toLowerCase();
  if (!UUID.test(result)) throw httpError(400, "INVALID_CANDIDATE", `Candidate ${field} is invalid.`);
  return result;
}

function hash(value, field) {
  const result = clean(value, field, 64).toLowerCase();
  if (!HASH.test(result)) throw httpError(400, "INVALID_CANDIDATE", `Candidate ${field} is invalid.`);
  return result;
}

function normalizeCandidate(row) {
  if (!row || typeof row !== "object" || Array.isArray(row)) {
    throw httpError(400, "INVALID_CANDIDATE", "Reconciliation RPC returned an invalid candidate.");
  }

  const network = clean(row.network, "network", 20).toLowerCase();
  const assetCode = clean(row.asset_code, "asset_code", 12).toUpperCase();
  const projectType = clean(row.project_type, "project_type", 20).toLowerCase();
  const state = clean(row.state, "state", 40).toLowerCase();
  const amount = String(row.amount ?? "").trim();
  const durationDays = Number(row.duration_days);
  const payerPiUid = clean(row.payer_pi_uid, "payer_pi_uid", 200);
  const paymentId = clean(row.payment_id, "payment_id", 200);

  if (network !== MAINNET || assetCode !== ASSET_CODE || projectType !== "core") {
    throw httpError(403, "CANDIDATE_SCOPE_REJECTED", "Only Mainnet Core PI admissions can be reconciled.");
  }
  if (!["payment_bound", "uncertain"].includes(state)) {
    throw httpError(409, "CANDIDATE_STATE_REJECTED", "Admission is not in a reconcilable state.");
  }
  if (!DECIMAL.test(amount) || !/[1-9]/.test(amount) || !Number.isFinite(Number(amount)) || Number(amount) <= 0) {
    throw httpError(400, "INVALID_CANDIDATE", "Candidate amount is invalid.");
  }
  if (!Number.isInteger(durationDays) || !DURATIONS.has(durationDays)) {
    throw httpError(400, "INVALID_CANDIDATE", "Candidate duration is not in the approved Mainnet allowlist.");
  }

  const candidate = {
    admissionId: uuid(row.admission_id, "admission_id"),
    projectId: uuid(row.project_id, "project_id"),
    projectCode: clean(row.project_code, "project_code", 100),
    projectType,
    payerPiUid,
    network,
    assetCode,
    amount,
    durationDays,
    termVersionId: uuid(row.term_version_id, "term_version_id"),
    acceptanceId: uuid(row.acceptance_id, "acceptance_id"),
    termHash: hash(row.term_hash, "term_hash"),
    policyRevision: clean(row.policy_revision, "policy_revision", 40),
    policyHash: hash(row.policy_hash, "policy_hash"),
    sessionFingerprint: hash(row.session_fingerprint, "session_fingerprint"),
    paymentId,
    state,
  };
  return Object.freeze(candidate);
}


function assertCoreStakePaymentMetadata(payment, expected) {
  const metadata = payment?.metadata;
  if (!metadata || typeof metadata !== "object" || Array.isArray(metadata)) {
    throw httpError(403, "PAYMENT_METADATA_MISSING", "Pi payment metadata is missing or invalid.");
  }
  const checks = [
    ["core_stake_admission_id", expected.admissionId],
    ["network", MAINNET],
    ["action", ACTION],
    ["project_code", expected.projectCode],
    ["core_stake_admission_version", "v1"],
    ["term_version_id", expected.termVersionId],
    ["acceptance_id", expected.acceptanceId],
    ["term_hash", expected.termHash],
    ["policy_revision", expected.policyRevision],
    ["policy_hash", expected.policyHash],
  ];
  for (const [field, value] of checks) {
    if (String(metadata[field] ?? "") !== String(value)) {
      throw httpError(403, "PAYMENT_METADATA_MISMATCH", `Pi payment metadata does not match ${field}.`);
    }
  }
  const metadataDuration = metadata.duration_days ?? metadata.duration;
  if (Number(metadataDuration) !== Number(expected.durationDays)) {
    throw httpError(403, "PAYMENT_METADATA_MISMATCH", "Pi payment metadata does not match duration.");
  }
  return true;
}

function validatePaymentIdentity(payment, candidate) {
  if (!payment || typeof payment !== "object" || Array.isArray(payment)) {
    throw httpError(502, "PI_PAYMENT_INVALID", "Pi Platform returned an invalid payment.");
  }
  if (String(payment.identifier || "").trim() !== candidate.paymentId ||
      String(payment.user_uid || "").trim() !== candidate.payerPiUid ||
      String(payment.network || "").trim().toLowerCase() !== "pi network" ||
      String(payment.direction || "").trim().toLowerCase() !== "user_to_app" ||
      Number(payment.amount) !== Number(candidate.amount)) {
    throw httpError(403, "PI_PAYMENT_IDENTITY_MISMATCH", "Pi payment identity does not match the stored admission.");
  }
  assertCoreStakePaymentMetadata(payment, {
    admissionId: candidate.admissionId,
    projectCode: candidate.projectCode,
    durationDays: candidate.durationDays,
    termVersionId: candidate.termVersionId,
    acceptanceId: candidate.acceptanceId,
    termHash: candidate.termHash,
    policyRevision: candidate.policyRevision,
    policyHash: candidate.policyHash,
  });
  const status = payment.status;
  if (!status || typeof status !== "object" || Array.isArray(status)) {
    throw httpError(502, "PI_PAYMENT_STATUS_INVALID", "Pi payment status could not be verified.");
  }
  return status;
}

function resolveReleaseState(status) {
  if (status.cancelled === true || status.user_cancelled === true) return "cancelled";
  if (status.failed === true) return "failed";
  return null;
}

function isCurrentGateFailure(error) {
  const status = Number(error?.status) || 0;
  return status >= 400 && status < 500;
}

function result(candidate, action, detail, extra = {}) {
  return {
    admission_id: candidate.admissionId,
    payment_id: candidate.paymentId,
    action,
    detail,
    ...extra,
  };
}

function createCoreStakeAdmissionReconciliationRouter(deps) {
  const {
    express,
    supabase,
    getPayment,
    completePayment,
    verifyCorePayment,
    getProject,
    getTreasury,
    requirePublishedCoreTerm,
    validateStakingPolicyAcceptance,
    assertPaymentAcceptanceMetadata,
    getMainnetReceivingWalletPaymentBinding,
    bindingSettlementMetadata,
  } = deps || {};

  if (!express || typeof express.Router !== "function") {
    throw new TypeError("Express is required for Core Stake Admission reconciliation.");
  }
  for (const [name, fn] of Object.entries({
    getPayment, completePayment, verifyCorePayment, getProject, getTreasury,
    requirePublishedCoreTerm, validateStakingPolicyAcceptance,
    assertPaymentAcceptanceMetadata, getMainnetReceivingWalletPaymentBinding,
    bindingSettlementMetadata,
  })) {
    if (typeof fn !== "function") throw new TypeError(`${name} dependency is required.`);
  }
  if (!supabase || typeof supabase.schema !== "function" || typeof supabase.rpc !== "function") {
    throw new TypeError("Trusted Mainnet Supabase service client is required.");
  }

  const router = express.Router();

  async function releaseCandidate(candidate, verifiedPaymentState) {
    const scoped = supabase.schema(SECURITY_SCHEMA);
    const { data, error } = await scoped.rpc("release_core_stake_admission_v1", {
      p_admission_id: candidate.admissionId,
      p_project_id: candidate.projectId,
      p_network: MAINNET,
      p_payer_pi_uid: candidate.payerPiUid,
      p_payment_id: candidate.paymentId,
      p_verified_payment_state: verifiedPaymentState,
      p_request_id: crypto.randomUUID(),
    });
    if (error) {
      throw httpError(503, "ADMISSION_RELEASE_RPC_FAILED", "Trusted Mainnet admission release RPC failed.");
    }
    if (!data || typeof data !== "object" || Array.isArray(data) ||
        data.success !== true ||
        String(data.network || "").toLowerCase() !== MAINNET ||
        String(data.project_id || "").toLowerCase() !== candidate.projectId ||
        String(data.admission_id || "").toLowerCase() !== candidate.admissionId ||
        String(data.payment_id || "") !== candidate.paymentId ||
        String(data.state || "").toLowerCase() !== "released") {
      throw httpError(502, "ADMISSION_RELEASE_RPC_INVALID", "Trusted release RPC did not confirm the exact admission/payment release.");
    }
    return data;
  }

  async function readCandidates(limit) {
    const scoped = supabase.schema(SECURITY_SCHEMA);
    if (!scoped || typeof scoped.rpc !== "function") {
      throw httpError(503, "CANDIDATE_LOOKUP_UNAVAILABLE", "Private Mainnet reconciliation RPC is unavailable.");
    }
    const { data, error } = await scoped.rpc(LIST_RPC, { p_limit: limit });
    if (error) throw httpError(503, "CANDIDATE_LOOKUP_FAILED", "Mainnet reconciliation candidate lookup failed.");
    if (!data || typeof data !== "object" || Array.isArray(data) ||
        data.success !== true || String(data.network || "").toLowerCase() !== MAINNET ||
        !Array.isArray(data.candidates)) {
      throw httpError(502, "CANDIDATE_LOOKUP_INVALID", "Mainnet reconciliation RPC returned an invalid response.");
    }
    return data.candidates.map(normalizeCandidate);
  }

  async function processCandidate(candidate, dryRun) {
    let payment;
    let status;
    try {
      payment = await getPayment(candidate.paymentId);
    } catch (error) {
      return result(candidate, "retryable_error", "Pi payment lookup failed; no admission or payment state was changed.", {
        code: error?.code || "PI_LOOKUP_FAILED",
      });
    }
    try {
      status = validatePaymentIdentity(payment, candidate);
    } catch (error) {
      return result(candidate, "needs_review", "Pi payment could not be verified against the immutable admission.", {
        code: error?.code || "PI_PAYMENT_VALIDATION_FAILED",
      });
    }

    const releaseState = resolveReleaseState(status);
    if (releaseState) {
      if (dryRun) {
        return result(candidate, "would_release", `Pi API confirms ${releaseState}; no database state was changed in dry-run.`);
      }
      try {
        const released = await releaseCandidate(candidate, releaseState);
        return result(candidate, "released", "Admission released after trusted Pi API cancellation/failure verification.", {
          admission_state: String(released.state).toLowerCase(),
        });
      } catch (error) {
        return result(candidate, "retryable_error", "Verified cancellation could not be committed to the Mainnet admission ledger.", {
          code: error?.code || "RELEASE_FAILED",
        });
      }
    }

    if (status.developer_approved !== true) {
      return result(candidate, "awaiting_approval", "Pi payment is not server-approved; no approval was created by reconciliation.");
    }

    const alreadyCompleted = status.developer_completed === true;
    let transactionId = String(payment?.transaction?.txid || "").trim();

    if (alreadyCompleted) {
      if (status.transaction_verified !== true || payment?.transaction?.verified !== true || !transactionId) {
        return result(candidate, "needs_review", "Pi reports completion without a fully verified transaction ID.");
      }
    } else if (status.transaction_verified !== true || payment?.transaction?.verified !== true || !transactionId) {
      return result(candidate, "awaiting_chain_verification", "Payment is approved, but Pi has not supplied a verified on-chain transaction ID.");
    }

    let project;
    let acceptance;
    let treasury;
    let binding;
    let expectedWallet;
    try {
      project = await getProject(candidate.projectCode, { requireActive: true });
      if (!project || String(project.id || "").toLowerCase() !== candidate.projectId ||
          String(project.project_code || "") !== candidate.projectCode ||
          String(project.project_type || "").toLowerCase() !== "core" ||
          String(project.network || "").toLowerCase() !== MAINNET ||
          String(project.status || "").toLowerCase() !== "active") {
        throw httpError(409, "PROJECT_NOT_ELIGIBLE", "Core project is not currently eligible.");
      }

      await requirePublishedCoreTerm({
        project,
        durationDays: candidate.durationDays,
        termVersionId: candidate.termVersionId,
      });

      acceptance = await validateStakingPolicyAcceptance({
        supabase,
        acceptanceId: candidate.acceptanceId,
        projectId: candidate.projectId,
        termVersionId: candidate.termVersionId,
        piUid: candidate.payerPiUid,
        sessionFingerprint: candidate.sessionFingerprint,
      });
      if (String(acceptance?.term_hash || "").toLowerCase() !== candidate.termHash ||
          String(acceptance?.policy_revision || "") !== candidate.policyRevision ||
          String(acceptance?.policy_hash || "").toLowerCase() !== candidate.policyHash) {
        throw httpError(409, "ACCEPTANCE_SNAPSHOT_CHANGED", "Stored staking acceptance no longer matches the immutable admission.");
      }
      assertPaymentAcceptanceMetadata(payment, candidate.acceptanceId, acceptance);

      treasury = await getTreasury(candidate.projectId);
      const bindingContext = {
        paymentId: candidate.paymentId,
        projectType: "core",
        projectId: candidate.projectId,
        payerPiUid: candidate.payerPiUid,
        amount: Number(candidate.amount),
        action: ACTION,
      };
      binding = await getMainnetReceivingWalletPaymentBinding(supabase, bindingContext);
      expectedWallet = binding?.walletAddress || treasury?.treasury_wallet;
      if (!expectedWallet) {
        throw httpError(409, "RECEIVING_WALLET_UNAVAILABLE", "No immutable payment binding or eligible legacy Core treasury wallet is available.");
      }

      const verified = verifyCorePayment(payment, {
        paymentId: candidate.paymentId,
        projectCode: candidate.projectCode,
        treasuryWallet: expectedWallet,
        piUid: candidate.payerPiUid,
        amount: Number(candidate.amount),
        durationDays: candidate.durationDays,
        termVersionId: candidate.termVersionId,
        requireRecipient: true,
        requireApproved: true,
        ...(alreadyCompleted ? { requireCompleted: true } : {}),
      });
      if (alreadyCompleted) transactionId = verified.transactionId;

      if (dryRun) {
        return result(candidate, alreadyCompleted ? "would_settle" : "would_complete_and_settle",
          alreadyCompleted
            ? "Pi payment is already completed and verified; exact Core admission, project, term, policy, and wallet checks passed. No settlement was written."
            : "Pi transaction is verified and the current Core project/term/policy/wallet checks passed. Pi completion and database settlement were not called.");
      }

      if (!alreadyCompleted) {
        await completePayment(candidate.paymentId, transactionId);
        payment = await getPayment(candidate.paymentId);
        status = validatePaymentIdentity(payment, candidate);
        if (status.developer_completed !== true) {
          throw httpError(409, "PI_COMPLETION_NOT_CONFIRMED", "Pi API did not confirm developer completion after the completion request.");
        }
        const finalVerified = verifyCorePayment(payment, {
          paymentId: candidate.paymentId,
          projectCode: candidate.projectCode,
          treasuryWallet: expectedWallet,
          piUid: candidate.payerPiUid,
          amount: Number(candidate.amount),
          durationDays: candidate.durationDays,
          termVersionId: candidate.termVersionId,
          requireRecipient: true,
          requireApproved: true,
          requireCompleted: true,
          txid: transactionId,
        });
        transactionId = finalVerified.transactionId;
        assertPaymentAcceptanceMetadata(payment, candidate.acceptanceId, acceptance);
      }

      const { data, error } = await supabase.rpc("create_stake_from_completed_payment", {
        p_project_id: candidate.projectId,
        p_payment_id: candidate.paymentId,
        p_payer_pi_uid: candidate.payerPiUid,
        p_amount: Number(candidate.amount),
        p_recipient_wallet: expectedWallet,
        p_pi_status: "completed",
        p_verification_reference: transactionId,
        p_request_id: null,
        p_duration_days: candidate.durationDays,
        p_metadata: {
          source: "albukhr-api",
          engine: "CORE_INVESTMENT_V1",
          project_code: candidate.projectCode,
          duration_days: candidate.durationDays,
          term_version_id: candidate.termVersionId,
          acceptance_id: candidate.acceptanceId,
          term_hash: candidate.termHash,
          policy_revision: candidate.policyRevision,
          policy_hash: candidate.policyHash,
          accepted_at_utc: acceptance.accepted_at_utc,
          transaction_id: transactionId,
          accounting_effect: "core_investment_only",
          global_receiving_wallet_binding: bindingSettlementMetadata(binding),
          core_stake_admission_id: candidate.admissionId,
          core_stake_admission_version: "v1",
          network: MAINNET,
          action: ACTION,
        },
      });
      if (error || !data || typeof data !== "object" || Array.isArray(data) || data.success !== true) {
        throw httpError(502, "CORE_STAKE_SETTLEMENT_FAILED", "Mainnet Core stake settlement was not confirmed by the trusted database writer.");
      }
      return result(candidate, "settled", "Verified Pi payment was committed through the existing atomic Core stake writer.", {
        admission_state: "settled",
      });
    } catch (error) {
      const code = error?.code || "RECONCILIATION_GATE_FAILED";
      if (isCurrentGateFailure(error)) {
        return result(candidate, "needs_review", "Current project, published-term, policy-acceptance, treasury, or wallet controls blocked automatic settlement.", { code });
      }
      return result(candidate, "retryable_error", "Reconciliation could not complete; the admission was left unresolved for a safe retry or admin review.", { code });
    }
  }

  router.post("/api/core-stake-admission/reconcile", async (req, res) => {
    const enabled = String(process.env.CORE_STAKE_ADMISSION_RECONCILIATION_ENABLED || "").trim().toLowerCase() === "true";
    const secret = String(process.env.CORE_STAKE_ADMISSION_RECONCILIATION_KEY || "").trim();
    if (!enabled || !secret) {
      return res.status(503).json({
        success: false,
        code: "CORE_RECONCILIATION_DISABLED",
        error: "Mainnet Core admission reconciliation is not enabled on this API deployment.",
      });
    }

    const supplied = typeof req.get === "function"
      ? req.get("X-API-Key")
      : req.headers?.["x-api-key"];
    if (!safeEqual(supplied, secret)) {
      return res.status(401).json({ success: false, code: "UNAUTHORIZED", error: "Reconciliation authorization failed." });
    }

    const body = req.body && typeof req.body === "object" && !Array.isArray(req.body) ? req.body : {};
    const dryRun = body.dry_run === undefined ? true : body.dry_run;
    if (typeof dryRun !== "boolean") {
      return res.status(400).json({ success: false, code: "INVALID_DRY_RUN", error: "dry_run must be a boolean." });
    }
    if (!dryRun &&
        String(process.env.CORE_STAKE_ADMISSION_RECONCILIATION_EXECUTION_ENABLED || "").trim().toLowerCase() !== "true") {
      return res.status(403).json({
        success: false,
        code: "RECONCILIATION_EXECUTION_DISABLED",
        error: "Execution mode is disabled. Dry-run remains read-only.",
      });
    }

    const limit = body.limit === undefined ? 20 : Number(body.limit);
    if (!Number.isInteger(limit) || limit < 1 || limit > 25) {
      return res.status(400).json({ success: false, code: "INVALID_LIMIT", error: "limit must be an integer from 1 to 25." });
    }

    try {
      const candidates = await readCandidates(limit);
      const results = [];
      for (const candidate of candidates) {
        results.push(await processCandidate(candidate, dryRun));
      }
      const count = (action) => results.filter((item) => item.action === action).length;
      return res.status(200).json({
        success: true,
        network: MAINNET,
        dry_run: dryRun,
        scanned: results.length,
        summary: {
          would_release: count("would_release"),
          released: count("released"),
          would_settle: count("would_settle") + count("would_complete_and_settle"),
          settled: count("settled"),
          awaiting_approval: count("awaiting_approval"),
          awaiting_chain_verification: count("awaiting_chain_verification"),
          needs_review: count("needs_review"),
          retryable_error: count("retryable_error"),
        },
        results,
      });
    } catch (error) {
      console.error("[ALBUKHR API] Core stake admission reconciliation failed", {
        code: error?.code || "CANDIDATE_LOOKUP_FAILED",
      });
      const status = Number(error?.status) || 503;
      return res.status(status).json({
        success: false,
        network: MAINNET,
        code: error?.code || "CORE_RECONCILIATION_FAILED",
        error: "Mainnet Core admission reconciliation could not be completed.",
      });
    }
  });

  return router;
}

module.exports = {
  createCoreStakeAdmissionReconciliationRouter,
  normalizeCandidate,
  validatePaymentIdentity,
  resolveReleaseState,
};
