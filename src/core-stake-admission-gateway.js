"use strict";

const {
  createCoreStakeAdmissionService,
  assertCoreStakePaymentMetadata,
} = require("./core-stake-admission");

const MAINNET = "mainnet";
const ASSET_CODE = "PI";
const CORE_ACTION = "core_investment";

function gatewayError(status, code, message) {
  const error = new Error(message);
  error.status = status;
  error.code = code;
  return error;
}

function requestBody(req) {
  return req.body && typeof req.body === "object" && !Array.isArray(req.body)
    ? req.body
    : {};
}

function resolveVerifiedReleaseState(payment) {
  const status = payment?.status;
  if (!status || typeof status !== "object" || Array.isArray(status)) {
    throw gatewayError(502, "PI_PAYMENT_STATUS_UNAVAILABLE", "Pi payment status could not be verified.");
  }
  if (status.cancelled === true || status.user_cancelled === true) return "cancelled";
  if (status.failed === true) return "failed";
  throw gatewayError(409, "PI_PAYMENT_NOT_DEFINITIVELY_FAILED", "Pi API has not confirmed a cancelled or failed payment.");
}

function mapAdmission(admission) {
  return {
    admission_id: admission.admissionId,
    state: admission.state,
    network: admission.network,
    asset_code: admission.assetCode,
    project_id: admission.projectId,
    project_code: admission.projectCode,
    payer_pi_uid: admission.payerPiUid,
    amount: admission.amount,
    duration_days: admission.durationDays,
    term_version_id: admission.termVersionId,
    acceptance_id: admission.acceptanceId,
    term_hash: admission.termHash,
    policy_revision: admission.policyRevision,
    policy_hash: admission.policyHash,
    expires_at: admission.expiresAt,
    idempotent: admission.idempotent === true,
    request_id: admission.requestId || null,
  };
}

function createCoreStakeAdmissionGatewayRouter(deps) {
  const {
    express,
    supabase,
    verifiedPiIdentity,
    getProject,
    getTreasury,
    requirePublishedCoreTerm,
    validateStakingPolicyAcceptance,
    assertPaymentAcceptanceMetadata,
    getPayment,
    verifyCorePayment,
    positiveAmount,
    duration,
    uuidValue,
    clean,
  } = deps || {};

  if (!express || typeof express.Router !== "function") {
    throw new TypeError("Express is required for the Core Stake Admission gateway.");
  }
  const router = express.Router();
  const service = createCoreStakeAdmissionService({ supabase });
  const enabled = () => String(process.env.CORE_STAKE_ADMISSION_ENABLED || "").trim().toLowerCase() === "true";
  const unavailable = (res) => res.status(503).json({
    success: false,
    code: "CORE_STAKE_ADMISSION_DISABLED",
    error: "Core stake admission is not enabled on this API deployment.",
  });

  async function resolveIntent(req, { requireTreasury = false } = {}) {
    const identity = await verifiedPiIdentity(req);
    const b = requestBody(req);
    const projectCode = clean(b.project_code, "project_code", 100);
    const amount = positiveAmount(b.amount);
    const durationDays = duration(b.duration ?? b.duration_days);
    const termVersionId = uuidValue(b.term_version_id, "term_version_id");
    const acceptanceId = uuidValue(b.acceptance_id, "acceptance_id");
    const project = await getProject(projectCode, { requireActive: true });
    const term = await requirePublishedCoreTerm({ project, durationDays, termVersionId });
    const acceptance = await validateStakingPolicyAcceptance({
      supabase,
      acceptanceId,
      projectId: project.id,
      termVersionId,
      piUid: identity.pi_uid,
      sessionFingerprint: identity.session_fingerprint,
    });
    if (requireTreasury) await getTreasury(project.id);

    return {
      identity,
      project,
      term,
      acceptanceId,
      acceptance,
      common: {
        projectId: project.id,
        projectCode: project.project_code,
        network: MAINNET,
        assetCode: ASSET_CODE,
        payerPiUid: identity.pi_uid,
        amount,
        durationDays,
        termVersionId,
        acceptanceId,
        termHash: acceptance.term_hash,
        policyRevision: acceptance.policy_revision,
        policyHash: acceptance.policy_hash,
      },
    };
  }

  router.get("/api/core-stake-admission/status", (_req, res) => {
    return res.status(200).json({
      success: true,
      data: {
        enabled: enabled(),
        network: MAINNET,
        asset_code: ASSET_CODE,
        contract_version: "core_stake_admission_v1",
      },
    });
  });

  router.post("/api/core-stake-admission/reserve", async (req, res) => {
    if (!enabled()) return unavailable(res);
    try {
      const intent = await resolveIntent(req, { requireTreasury: true });
      const b = requestBody(req);
      const requestId = b.request_id == null ? undefined : uuidValue(b.request_id, "request_id");
      const admission = await service.reserve({
        ...intent.common,
        sessionFingerprint: intent.identity.session_fingerprint,
        requestId,
      });
      return res.status(admission.idempotent ? 200 : 201).json({
        success: true,
        data: mapAdmission(admission),
      });
    } catch (error) {
      const status = Number(error?.status) || (error?.code === "ADMISSION_RPC_FAILED" ? 503 : 500);
      if (status >= 500) {
        console.error("[ALBUKHR API] Core admission reservation failed", { code: error?.code, message: error?.message });
      }
      return res.status(status).json({
        success: false,
        code: error?.code || "CORE_ADMISSION_RESERVE_FAILED",
        error: status >= 500 ? "Core investment reservation could not be confirmed." : error.message,
      });
    }
  });

  // Called immediately before the App invokes Pi.createPayment(). This is a
  // conservative transition: once Pi SDK invocation starts, an abandoned
  // browser callback cannot prove that no payment was created.
  router.post("/api/core-stake-admission/mark-uncertain", async (req, res) => {
    if (!enabled()) return unavailable(res);
    try {
      const intent = await resolveIntent(req);
      const b = requestBody(req);
      const admissionId = uuidValue(b.admission_id, "admission_id");
      const result = await service.markUncertain({
        ...intent.common,
        admissionId,
        paymentId: null,
        reasonCode: "pi_payment_outcome_unknown",
      });
      return res.status(200).json({
        success: true,
        data: {
          admission_id: result.admissionId,
          state: result.state,
          network: result.network,
          project_id: result.projectId,
          payment_id: null,
        },
      });
    } catch (error) {
      const status = Number(error?.status) || (error?.code === "ADMISSION_RPC_FAILED" ? 503 : 500);
      if (status >= 500) {
        console.error("[ALBUKHR API] Core admission uncertain transition failed", { code: error?.code, message: error?.message });
      }
      return res.status(status).json({
        success: false,
        code: error?.code || "CORE_ADMISSION_UNCERTAIN_FAILED",
        error: status >= 500 ? "Core payment admission state could not be confirmed." : error.message,
      });
    }
  });

  async function bindOrQuarantinePayment({ identity, project, amount, durationDays, termVersionId, acceptanceId, acceptance, payment, paymentId, verified }) {
    assertPaymentAcceptanceMetadata(payment, acceptanceId, acceptance);
    const admissionId = uuidValue(payment?.metadata?.core_stake_admission_id, "core_stake_admission_id");
    const expected = {
      admissionId,
      projectCode: project.project_code,
      durationDays,
      termVersionId,
      acceptanceId,
      termHash: acceptance.term_hash,
      policyRevision: acceptance.policy_revision,
      policyHash: acceptance.policy_hash,
    };
    try {
      assertCoreStakePaymentMetadata(payment, expected);
    } catch (error) {
      throw gatewayError(403, error?.code || "CORE_ADMISSION_PAYMENT_METADATA_MISMATCH", "Pi payment does not contain the exact Core admission metadata.");
    }

    const intent = {
      projectId: project.id,
      projectCode: project.project_code,
      network: MAINNET,
      assetCode: ASSET_CODE,
      payerPiUid: identity.pi_uid,
      amount,
      durationDays,
      termVersionId,
      acceptanceId,
      termHash: acceptance.term_hash,
      policyRevision: acceptance.policy_revision,
      policyHash: acceptance.policy_hash,
      admissionId,
      paymentId,
    };

    try {
      await service.bindPayment(intent);
    } catch (bindError) {
      // The payment DTO and immutable metadata have already been verified
      // against the signed-in Pi UID and the exact accepted project/term.
      // Preserve it as uncertain when first-binding cannot be confirmed.
      const reasonCode = verified.status === "completed"
        ? "pi_completion_outcome_unknown"
        : "pi_payment_outcome_unknown";
      try {
        await service.markUncertain({ ...intent, reasonCode });
      } catch (uncertainError) {
        console.error("[ALBUKHR API] Core admission quarantine failed", {
          bindCode: bindError?.code,
          quarantineCode: uncertainError?.code,
        });
        throw gatewayError(503, "CORE_ADMISSION_BINDING_UNCONFIRMED", "The Core admission/payment binding could not be confirmed. No settlement was attempted.");
      }
    }

    return admissionId;
  }

  async function paymentAdmissionMiddleware(req, res, next) {
    if (!enabled() || req.method !== "POST") return next();
    try {
      const identity = await verifiedPiIdentity(req);
      const b = requestBody(req);
      const projectCode = clean(b.project_code, "project_code", 100);
      const paymentId = clean(b.payment_id, "payment_id", 200);
      const amount = positiveAmount(b.amount);
      const durationDays = duration(b.duration);
      const termVersionId = uuidValue(b.term_version_id, "term_version_id");
      const acceptanceId = uuidValue(b.acceptance_id, "acceptance_id");
      const project = await getProject(projectCode, { requireActive: true });
      await requirePublishedCoreTerm({ project, durationDays, termVersionId });
      const acceptance = await validateStakingPolicyAcceptance({
        supabase,
        acceptanceId,
        projectId: project.id,
        termVersionId,
        piUid: identity.pi_uid,
        sessionFingerprint: identity.session_fingerprint,
      });
      const payment = await getPayment(paymentId);
      const verified = verifyCorePayment(payment, {
        paymentId,
        projectCode: project.project_code,
        treasuryWallet: "",
        piUid: identity.pi_uid,
        amount,
        durationDays,
        termVersionId,
        requireRecipient: false,
      });
      const admissionId = await bindOrQuarantinePayment({
        identity, project, amount, durationDays, termVersionId,
        acceptanceId, acceptance, payment, paymentId, verified,
      });
      req.coreStakeAdmission = Object.freeze({ admissionId, network: MAINNET });
      return next();
    } catch (error) {
      const status = Number(error?.status) || 500;
      if (status >= 500) {
        console.error("[ALBUKHR API] Core payment admission middleware failed", { code: error?.code, message: error?.message });
      }
      return res.status(status).json({
        success: false,
        code: error?.code || "CORE_ADMISSION_PAYMENT_CHECK_FAILED",
        error: status >= 500 ? "Core payment admission could not be confirmed." : error.message,
      });
    }
  }

  // These middleware layers are registered before the existing Core payment
  // handlers. With the feature flag off, legacy flow is unchanged. With it on,
  // missing/mismatched admission metadata fails closed.
  router.use("/api/pi-payment-approve", paymentAdmissionMiddleware);
  router.use("/api/pi-payment-complete", paymentAdmissionMiddleware);

  router.post("/api/core-stake-admission/reconcile-release", async (req, res) => {
    if (!enabled()) return unavailable(res);
    try {
      const identity = await verifiedPiIdentity(req);
      const b = requestBody(req);
      const paymentId = clean(b.payment_id, "payment_id", 200);
      const admissionId = uuidValue(b.admission_id, "admission_id");
      const payment = await getPayment(paymentId);
      const verifiedState = resolveVerifiedReleaseState(payment);
      const metadata = payment?.metadata;
      if (!metadata || typeof metadata !== "object" || Array.isArray(metadata)) {
        throw gatewayError(403, "PI_PAYMENT_METADATA_MISSING", "Pi payment metadata is missing or invalid.");
      }
      if (String(payment.identifier || "") !== paymentId ||
          String(payment.user_uid || "") !== identity.pi_uid ||
          String(payment.network || "").toLowerCase() !== "pi network" ||
          String(payment.direction || "").toLowerCase() !== "user_to_app" ||
          String(metadata.network || "").toLowerCase() !== MAINNET ||
          String(metadata.action || "").toLowerCase() !== CORE_ACTION ||
          String(metadata.core_stake_admission_id || "") !== admissionId) {
        throw gatewayError(403, "PI_PAYMENT_IDENTITY_MISMATCH", "Pi API payment identity does not match this Mainnet Core admission.");
      }

      const projectCode = clean(metadata.project_code, "project_code", 100);
      const { data: project, error: projectError } = await supabase
        .from("projects")
        .select("id,project_code,project_type,network")
        .eq("project_code", projectCode)
        .eq("network", MAINNET)
        .maybeSingle();
      if (projectError) throw gatewayError(502, "PROJECT_LOOKUP_FAILED", "Mainnet project lookup failed.");
      if (!project || String(project.project_type || "").toLowerCase() !== "core") {
        throw gatewayError(403, "CORE_PROJECT_REQUIRED", "Only an existing Mainnet Core Project can be reconciled.");
      }

      const termVersionId = uuidValue(metadata.term_version_id, "term_version_id");
      const acceptanceId = uuidValue(metadata.acceptance_id, "acceptance_id");
      const common = {
        projectId: project.id,
        projectCode: project.project_code,
        network: MAINNET,
        assetCode: ASSET_CODE,
        payerPiUid: identity.pi_uid,
        amount: positiveAmount(payment.amount),
        durationDays: duration(metadata.duration ?? metadata.duration_days),
        termVersionId,
        acceptanceId,
        termHash: clean(metadata.term_hash, "term_hash", 64).toLowerCase(),
        policyRevision: clean(metadata.policy_revision, "policy_revision", 40),
        policyHash: clean(metadata.policy_hash, "policy_hash", 64).toLowerCase(),
        admissionId,
        paymentId,
        verifiedByTrustedPiApi: true,
        verifiedPaymentState: verifiedState,
      };
      // Check the hash shapes before asking the private RPC to change state.
      if (!/^[0-9a-f]{64}$/.test(common.termHash) || !/^[0-9a-f]{64}$/.test(common.policyHash)) {
        throw gatewayError(403, "PI_PAYMENT_CONTRACT_HASH_INVALID", "Pi payment contract hashes are invalid.");
      }
      const result = await service.releaseVerifiedCancelled(common);
      return res.status(200).json({
        success: true,
        data: {
          admission_id: result.admissionId,
          state: result.state,
          payment_id: result.paymentId,
          network: MAINNET,
        },
      });
    } catch (error) {
      const status = Number(error?.status) || (error?.code === "ADMISSION_RPC_FAILED" ? 503 : 500);
      if (status >= 500) {
        console.error("[ALBUKHR API] Core admission release reconciliation failed", { code: error?.code, message: error?.message });
      }
      return res.status(status).json({
        success: false,
        code: error?.code || "CORE_ADMISSION_RELEASE_FAILED",
        error: status >= 500 ? "Core payment cancellation could not be reconciled." : error.message,
      });
    }
  });

  return router;
}

module.exports = {
  createCoreStakeAdmissionGatewayRouter,
  resolveVerifiedReleaseState,
};
