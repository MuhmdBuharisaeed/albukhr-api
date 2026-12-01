/* ALBUKHR — Contributor Internal Investment Gateway v1.2
 * Mainnet-only. Global U2A receiving-wallet binding; Core remains isolated.
 */
"use strict";

const express = require("express");
const { supabase } = require("./supabase-client");
const { resolvePublishedTerm } = require("./published-term-projection");
const { isSupportedStakingDuration } = require("./staking-duration-catalogue");
const {
  sessionFingerprint,
  validateStakingPolicyAcceptance,
  assertPaymentAcceptanceMetadata,
} = require("./staking-policy-acceptance");
const {
  getPayment,
  approvePayment,
  completePayment,
  getPioneer,
  verifyU2APaymentDTO
} = require("./pi-client");
const {
  resolveMainnetReceivingWallet,
  bindMainnetReceivingWalletPayment,
  getMainnetReceivingWalletPaymentBinding
} = require("./global-receiving-wallet-payment");

const router = express.Router();
const MAINNET = "mainnet";
const INTERNAL_ACTION = "investment";

function httpError(status, message) {
  const error = new Error(message);
  error.status = status;
  return error;
}

function body(req) {
  return req.body && typeof req.body === "object" && !Array.isArray(req.body) ? req.body : {};
}

function clean(value, field, max = 200) {
  const text = String(value ?? "").trim();
  if (!text || text.length > max) throw httpError(400, `${field} is invalid.`);
  return text;
}

function positiveAmount(value) {
  const amount = Number(value);
  if (!Number.isFinite(amount) || amount <= 0 || amount > 1_000_000_000) throw httpError(400, "amount is invalid.");
  return amount;
}

function duration(value) {
  const days = Number(value);
  if (!isSupportedStakingDuration(days)) throw httpError(400, "duration is invalid.");
  return days;
}

function uuidValue(value, field) {
  const text = String(value ?? "").trim().toLowerCase();
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(text)) throw httpError(400, `${field} is invalid.`);
  return text;
}

function requireBearer(req) {
  const header = String(req.headers.authorization || "").trim();
  if (!header.toLowerCase().startsWith("bearer ")) throw httpError(401, "Pi authentication token is required.");
  const token = header.slice(7).trim();
  if (!token) throw httpError(401, "Pi authentication token is required.");
  return token;
}

async function verifiedPiIdentity(req) {
  const token = requireBearer(req);
  let pioneer;
  try { pioneer = await getPioneer(token); }
  catch { throw httpError(401, "Pi identity could not be verified."); }
  const piUid = String(pioneer?.uid || "").trim();
  if (!piUid) throw httpError(401, "Pi identity could not be verified.");
  return { pi_uid: piUid, session_fingerprint: sessionFingerprint(token) };
}

async function getInternalProject(projectCode, { requireActive = false } = {}) {
  const { data, error } = await supabase
    .from("projects")
    .select("id,project_code,project_type,status,network,registration_source,owner_albukhr_user_id")
    .eq("project_code", projectCode)
    .eq("network", MAINNET)
    .maybeSingle();
  if (error) throw httpError(502, "ALBUKHR project lookup failed.");
  if (!data) throw httpError(404, "Mainnet project was not found.");
  if (String(data.project_type || "").toLowerCase() !== "internal" || String(data.registration_source || "").toLowerCase() !== "contributor_internal") {
    throw httpError(403, "This route is only for Contributor Internal Projects.");
  }
  if (String(data.network || "").toLowerCase() !== MAINNET) throw httpError(403, "Only Mainnet Internal Projects are accepted.");
  const status = String(data.status || "").toLowerCase();
  if (requireActive && status !== "active") throw httpError(403, "Internal Project is not ACTIVE for investment.");
  if (!requireActive && !["approved", "active"].includes(status)) throw httpError(403, "Internal Project is not eligible for investment processing.");
  return data;
}

async function getInternalTreasury(projectId) {
  const { data, error } = await supabase
    .from("internal_project_treasury")
    .select("treasury_wallet,required_liquidity,verified_liquidity,status,network")
    .eq("project_id", projectId)
    .eq("network", MAINNET)
    .maybeSingle();
  if (error) throw httpError(502, "ALBUKHR Internal treasury lookup failed.");
  if (!data) throw httpError(409, "Internal Project treasury is not configured.");
  // treasury_wallet remains a legacy-recipient reference; new U2A payments use the central receiver.
  if (String(data.network || "").toLowerCase() !== MAINNET) throw httpError(403, "Only Mainnet Internal treasury is accepted.");
  if (!["active", "locked"].includes(String(data.status || "").toLowerCase())) throw httpError(409, "Internal Project treasury is not active.");
  return data;
}

async function requirePublishedInternalTerm({ project, durationDays, termVersionId }) {
  const { data, error } = await supabase.rpc("get_public_internal_staking_terms_v2", { p_project_id: project.id, p_network: MAINNET });
  if (error) throw httpError(502, "Published Internal investment term lookup failed.");
  const term = resolvePublishedTerm(data, { project, durationDays, termVersionId, expectedProjectType: "internal" });
  if (!term) throw httpError(403, "The accepted term version is not published and effective for this Mainnet Internal Project and duration.");
  return term;
}

function verifyInternalPayment(payment, expected) {
  return verifyU2APaymentDTO(payment, { ...expected, network: MAINNET, action: INTERNAL_ACTION });
}

function dtoProcessingState(payment) {
  const status = payment?.status;
  if (!status || typeof status !== "object" || Array.isArray(status)) throw httpError(502, "Pi payment status flags are missing or invalid.");
  if (status.cancelled === true || status.user_cancelled === true) throw httpError(409, "Pi payment was cancelled.");
  if (status.developer_completed === true) return "completed";
  if (status.developer_approved === true) return "approved";
  return "pending";
}

function paymentBindingContext({ project, paymentId, identity, amount }) {
  return { paymentId, projectType: "internal", projectId: project.id, payerPiUid: identity.pi_uid, amount, action: INTERNAL_ACTION };
}

function bindingMetadata({ project, durationDays, termVersionId, acceptanceId, acceptance }) {
  return {
    source: "albukhr-api", network: MAINNET, engine: "CONTRIBUTOR_INTERNAL_V1",
    project_code: project.project_code, duration_days: durationDays, term_version_id: termVersionId,
    acceptance_id: acceptanceId, term_hash: acceptance.term_hash,
    policy_revision: acceptance.policy_revision, policy_hash: acceptance.policy_hash,
    accepted_at_utc: acceptance.accepted_at_utc
  };
}

function bindingSettlementMetadata(binding) {
  return binding ? {
    registry_id: binding.registryId,
    registry_version: binding.registryVersion,
    wallet_address: binding.walletAddress,
    purpose_code: "pi_u2a_receiving"
  } : null;
}

router.post("/api/internal-payment-approve", async (req, res) => {
  try {
    const identity = await verifiedPiIdentity(req);
    const b = body(req);
    const projectCode = clean(b.project_code, "project_code", 100);
    const paymentId = clean(b.payment_id, "payment_id", 200);
    const amount = positiveAmount(b.amount);
    const durationDays = duration(b.duration);
    const termVersionId = uuidValue(b.term_version_id, "term_version_id");
    const project = await getInternalProject(projectCode, { requireActive: true });
    await requirePublishedInternalTerm({ project, durationDays, termVersionId });
    const acceptanceId = uuidValue(b.acceptance_id, "acceptance_id");
    const acceptance = await validateStakingPolicyAcceptance({
      supabase, acceptanceId, projectId: project.id, termVersionId,
      piUid: identity.pi_uid, sessionFingerprint: identity.session_fingerprint,
    });
    const treasury = await getInternalTreasury(project.id);
    const payment = await getPayment(paymentId);
    assertPaymentAcceptanceMetadata(payment, acceptanceId, acceptance);

    const context = paymentBindingContext({ project, paymentId, identity, amount });
    let binding = await getMainnetReceivingWalletPaymentBinding(supabase, context);
    const state = dtoProcessingState(payment);
    let expectedWallet;
    if (binding) {
      expectedWallet = binding.walletAddress;
    } else if (state === "pending") {
      const registry = await resolveMainnetReceivingWallet(supabase);
      expectedWallet = registry.walletAddress;
      verifyInternalPayment(payment, {
        paymentId, projectCode: project.project_code, treasuryWallet: expectedWallet,
        piUid: identity.pi_uid, amount, durationDays, termVersionId, requireRecipient: true
      });
      binding = await bindMainnetReceivingWalletPayment(supabase, {
        ...context,
        registryId: registry.registryId,
        registryVersion: registry.registryVersion,
        walletAddress: registry.walletAddress,
        metadata: bindingMetadata({ project, durationDays, termVersionId, acceptanceId, acceptance })
      });
      expectedWallet = binding.walletAddress;
    } else {
      if (!treasury.treasury_wallet) throw httpError(409, "Legacy Internal payment has no project treasury wallet for recipient validation.");
      expectedWallet = treasury.treasury_wallet;
    }

    const verified = verifyInternalPayment(payment, {
      paymentId, projectCode: project.project_code, treasuryWallet: expectedWallet,
      piUid: identity.pi_uid, amount, durationDays, termVersionId,
      // Legacy already-approved, unbound payments retain their pre-binding recipient timing.
      requireRecipient: Boolean(binding) || state === "pending" || state === "completed",
      ...(state === "completed" ? { requireCompleted: true } : {})
    });
    if (verified.status === "completed") {
      return res.status(200).json({ success: true, data: { payment_id: paymentId, project_code: project.project_code, already_completed: true, receiving_wallet_binding: binding ? "bound" : "legacy" } });
    }
    const approval = verified.status === "approved" ? payment : await approvePayment(paymentId);
    return res.status(200).json({ success: true, data: { payment_id: paymentId, project_code: project.project_code, approval, receiving_wallet_binding: binding ? "bound" : "legacy" } });
  } catch (error) {
    const status = Number(error?.status) || 500;
    if (status >= 500) console.error("[ALBUKHR API] Internal payment approval error", { code: error?.code, message: error?.message });
    return res.status(status).json({ success: false, error: status >= 500 ? "Internal investment payment approval failed." : error.message });
  }
});

router.post("/api/internal-payment-complete", async (req, res) => {
  try {
    const identity = await verifiedPiIdentity(req);
    const b = body(req);
    const projectCode = clean(b.project_code, "project_code", 100);
    const paymentId = clean(b.payment_id, "payment_id", 200);
    const txid = clean(b.txid, "txid", 300);
    const amount = positiveAmount(b.amount);
    const durationDays = duration(b.duration);
    const termVersionId = uuidValue(b.term_version_id, "term_version_id");
    const project = await getInternalProject(projectCode, { requireActive: true });
    await requirePublishedInternalTerm({ project, durationDays, termVersionId });
    const acceptanceId = uuidValue(b.acceptance_id, "acceptance_id");
    const acceptance = await validateStakingPolicyAcceptance({
      supabase, acceptanceId, projectId: project.id, termVersionId,
      piUid: identity.pi_uid, sessionFingerprint: identity.session_fingerprint,
    });
    const treasury = await getInternalTreasury(project.id);
    const context = paymentBindingContext({ project, paymentId, identity, amount });
    const binding = await getMainnetReceivingWalletPaymentBinding(supabase, context);
    const expectedWallet = binding?.walletAddress || treasury.treasury_wallet;
    if (!expectedWallet) throw httpError(409, "Mainnet payment recipient cannot be validated: no binding or legacy project wallet exists.");
    const expected = { paymentId, projectCode: project.project_code, treasuryWallet: expectedWallet, piUid: identity.pi_uid, amount, durationDays, termVersionId };

    const before = await getPayment(paymentId);
    assertPaymentAcceptanceMetadata(before, acceptanceId, acceptance);
    const beforeVerified = verifyInternalPayment(before, { ...expected, requireRecipient: Boolean(binding), requireApproved: true });
    let completion = before;
    if (beforeVerified.status !== "completed") {
      if (beforeVerified.status !== "approved") throw httpError(409, "Pi payment must be server-approved before completion.");
      await completePayment(paymentId, txid);
      completion = await getPayment(paymentId);
    }

    const finalPayment = verifyInternalPayment(completion, {
      ...expected, requireRecipient: true, requireApproved: true, requireCompleted: true, txid
    });
    const transactionId = finalPayment.transactionId;
    assertPaymentAcceptanceMetadata(completion, acceptanceId, acceptance);

    const { data, error } = await supabase.rpc("create_internal_stake_from_completed_payment", {
      p_project_id: project.id, p_payment_id: paymentId, p_payer_pi_uid: identity.pi_uid,
      p_amount: amount, p_recipient_wallet: finalPayment.recipient, p_pi_status: "completed",
      p_verification_reference: transactionId, p_request_id: null, p_duration_days: durationDays,
      p_metadata: {
        source: "albukhr-api", engine: "CONTRIBUTOR_INTERNAL_V1", project_code: projectCode,
        duration_days: durationDays, term_version_id: termVersionId, acceptance_id: acceptanceId,
        term_hash: acceptance.term_hash, policy_revision: acceptance.policy_revision,
        policy_hash: acceptance.policy_hash, accepted_at_utc: acceptance.accepted_at_utc,
        transaction_id: transactionId,
        global_receiving_wallet_binding: bindingSettlementMetadata(binding)
      }
    });
    if (error) {
      console.error("[ALBUKHR API] Internal stake settlement RPC failed", { code: error.code, message: error.message });
      throw httpError(502, "ALBUKHR Internal investment settlement failed.");
    }
    return res.status(200).json({ success: true, data: { completion, stake: data } });
  } catch (error) {
    const status = Number(error?.status) || 500;
    if (status >= 500) console.error("[ALBUKHR API] Internal payment completion error", { code: error?.code, message: error?.message });
    return res.status(status).json({ success: false, error: status >= 500 ? "Internal investment payment completion failed." : error.message });
  }
});

module.exports = { internalInvestmentGatewayRouter: router };
