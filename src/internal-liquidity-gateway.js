/* ALBUKHR — Contributor Internal Liquidity Gateway v1.1
 * Mainnet-only. Global U2A receiving-wallet binding; isolated Internal project ledgers remain unchanged.
 * Server-computed liquidity gap remains the authoritative amount.
 */
"use strict";

const express = require("express");
const { supabase } = require("./supabase-client");
const { getPayment, approvePayment, completePayment, getPioneer } = require("./pi-client");
const {
  resolveMainnetReceivingWallet,
  bindMainnetReceivingWalletPayment,
  getMainnetReceivingWalletPaymentBinding,
  verifyMainnetU2APaymentDTO
} = require("./global-receiving-wallet-payment");

const router = express.Router();
const MAINNET = "mainnet";
const INTERNAL_ACTION = "add_liquidity";
const INTERNAL_LIQUIDITY_ENGINE = "CONTRIBUTOR_INTERNAL_LIQUIDITY_V1";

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

function normalizeAmount(value) {
  const amount = Number(value);
  return Number.isFinite(amount) && amount >= 0 ? amount : null;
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
  return { pi_uid: piUid };
}

async function getInternalProject(projectCode) {
  const { data, error } = await supabase
    .from("projects")
    .select("id,project_code,project_type,status,network,registration_source,owner_albukhr_user_id")
    .eq("project_code", projectCode)
    .eq("network", MAINNET)
    .maybeSingle();
  if (error) throw httpError(502, "ALBUKHR project lookup failed.");
  if (!data) throw httpError(404, "Mainnet project was not found.");
  if (String(data.project_type || "").toLowerCase() !== "internal" ||
      String(data.registration_source || "").toLowerCase() !== "contributor_internal") {
    throw httpError(403, "This route is only for Contributor Internal Projects.");
  }
  if (String(data.network || "").toLowerCase() !== MAINNET) throw httpError(403, "Only Mainnet Internal Projects are accepted.");
  const status = String(data.status || "").toLowerCase();
  if (!["approved", "active"].includes(status)) throw httpError(403, "Internal Project is not eligible for liquidity processing.");
  return data;
}

async function assertContributorOwner(project, piUid) {
  if (!project?.owner_albukhr_user_id) throw httpError(409, "Internal Project Contributor owner is not configured.");
  const { data, error } = await supabase
    .from("users")
    .select("id,pi_uid,network")
    .eq("id", project.owner_albukhr_user_id)
    .eq("network", MAINNET)
    .maybeSingle();
  if (error) throw httpError(502, "Contributor owner lookup failed.");
  if (!data || String(data.pi_uid || "") !== String(piUid || "") || String(data.network || "").toLowerCase() !== MAINNET) {
    throw httpError(403, "Only the Contributor owner can manage Internal Project liquidity.");
  }
  return data;
}

async function getInternalTreasury(projectId) {
  const { data, error } = await supabase
    .from("internal_project_treasury")
    .select("id,treasury_wallet,required_liquidity,verified_liquidity,status,network")
    .eq("project_id", projectId)
    .eq("network", MAINNET)
    .maybeSingle();
  if (error) throw httpError(502, "ALBUKHR Internal treasury lookup failed.");
  if (!data) throw httpError(409, "Internal Project treasury is not configured.");
  // treasury_wallet is retained solely for legacy payments without a wallet binding.
  if (String(data.network || "").toLowerCase() !== MAINNET) throw httpError(403, "Only Mainnet Internal treasury is accepted.");
  if (!["active", "locked"].includes(String(data.status || "").toLowerCase())) throw httpError(409, "Internal Project treasury is not active.");
  return data;
}

function paymentState(payment) {
  const status = payment?.status;
  if (!status || typeof status !== "object" || Array.isArray(status)) throw httpError(502, "Pi payment status flags are missing or invalid.");
  for (const key of ["developer_approved", "transaction_verified", "developer_completed", "cancelled", "user_cancelled"]) {
    if (typeof status[key] !== "boolean") throw httpError(502, `Pi payment status flag '${key}' is missing or invalid.`);
  }
  if (status.cancelled || status.user_cancelled) throw httpError(409, "Pi payment was cancelled.");
  return status.developer_completed ? "completed" : status.developer_approved ? "approved" : "pending";
}

function bindingContext({ project, paymentId, identity, amount }) {
  return {
    paymentId,
    projectType: "internal",
    projectId: project.id,
    payerPiUid: identity.pi_uid,
    amount,
    action: INTERNAL_ACTION
  };
}

function bindingMetadata({ project }) {
  return {
    source: "albukhr-api",
    network: MAINNET,
    engine: INTERNAL_LIQUIDITY_ENGINE,
    project_code: project.project_code,
    project_type: "internal",
    registration_source: "contributor_internal",
    settlement_amount_source: "server_computed_remaining_gap"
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

function verifyInternalLiquidityPayment(payment, expected) {
  return verifyMainnetU2APaymentDTO(payment, {
    ...expected,
    action: INTERNAL_ACTION
  });
}

async function getWorkspace(project, piUid) {
  const { data, error } = await supabase.rpc("get_internal_project_liquidity_workspace", {
    p_project_id: project.id,
    p_payer_pi_uid: piUid
  });
  if (error) {
    console.error("[ALBUKHR API] Internal liquidity workspace RPC failed", { code: error.code, message: error.message });
    throw httpError(502, "Internal liquidity workspace is unavailable.");
  }
  return data;
}

/** The API and settlement RPC independently enforce the remaining-liquidity boundary. */
async function getServerComputedLiquidityGap(project, piUid) {
  const workspace = await getWorkspace(project, piUid);
  if (!workspace || typeof workspace !== "object") throw httpError(409, "Internal Project liquidity workspace is not ready.");
  const requiredLiquidity = normalizeAmount(workspace.required_liquidity);
  const verifiedLiquidity = normalizeAmount(workspace.verified_liquidity);
  const workspaceGap = normalizeAmount(workspace.liquidity_gap);
  if (requiredLiquidity === null || verifiedLiquidity === null) throw httpError(409, "Internal Project required and verified liquidity are not ready.");
  const calculatedGap = Math.max(0, requiredLiquidity - verifiedLiquidity);
  if (workspaceGap !== null && Math.abs(workspaceGap - calculatedGap) > 0.000000001) {
    console.error("[ALBUKHR API] Internal liquidity workspace gap mismatch", {
      project_id: project.id, required_liquidity: requiredLiquidity,
      verified_liquidity: verifiedLiquidity, workspace_gap: workspaceGap,
      calculated_gap: calculatedGap
    });
    throw httpError(502, "Internal Project liquidity workspace returned an inconsistent liquidity gap.");
  }
  return { workspace, required_liquidity: requiredLiquidity, verified_liquidity: verifiedLiquidity, liquidity_gap: calculatedGap };
}

async function assertServerAuthoritativeLiquidityAmount(project, piUid, requestedAmount) {
  const amount = positiveAmount(requestedAmount);
  const liquidity = await getServerComputedLiquidityGap(project, piUid);
  if (liquidity.liquidity_gap <= 0) throw httpError(409, "Internal Project liquidity requirement has already been fully verified.");
  if (Math.abs(amount - liquidity.liquidity_gap) > 0.000000001) {
    throw httpError(409, "Liquidity amount does not match the current server-approved remaining liquidity requirement.");
  }
  return { amount, ...liquidity };
}

router.get("/api/internal-liquidity-workspace", async (req, res) => {
  try {
    const identity = await verifiedPiIdentity(req);
    const projectCode = clean(req.query.project_code, "project_code", 100);
    const project = await getInternalProject(projectCode);
    await assertContributorOwner(project, identity.pi_uid);
    const workspace = await getWorkspace(project, identity.pi_uid);
    return res.status(200).json({ success: true, data: workspace });
  } catch (error) {
    const status = Number(error?.status) || 500;
    if (status >= 500) console.error("[ALBUKHR API] Internal liquidity workspace error", error);
    return res.status(status).json({ success: false, error: status >= 500 ? "Unable to load Internal liquidity workspace." : error.message });
  }
});

router.get("/api/internal-liquidity-history", async (req, res) => {
  try {
    const identity = await verifiedPiIdentity(req);
    const projectCode = clean(req.query.project_code, "project_code", 100);
    const project = await getInternalProject(projectCode);
    await assertContributorOwner(project, identity.pi_uid);
    const [paymentsResult, transactionsResult] = await Promise.all([
      supabase.from("internal_project_liquidity_payments")
        .select("id,payment_id,amount,recipient_wallet,network,action,pi_status,verification_status,verified_at,verification_reference,created_at,updated_at")
        .eq("project_id", project.id).eq("network", MAINNET).order("created_at", { ascending: false }).limit(100),
      supabase.from("internal_project_treasury_transactions")
        .select("id,project_id,payment_id,transaction_type,amount,balance_after,reference,network,metadata,created_at")
        .eq("project_id", project.id).eq("network", MAINNET).order("created_at", { ascending: false }).limit(100)
    ]);
    if (paymentsResult.error || transactionsResult.error) throw httpError(502, "Internal liquidity history could not be loaded.");
    return res.status(200).json({ success: true, data: {
      project_code: project.project_code, network: MAINNET,
      payments: paymentsResult.data || [], transactions: transactionsResult.data || []
    }});
  } catch (error) {
    const status = Number(error?.status) || 500;
    if (status >= 500) console.error("[ALBUKHR API] Internal liquidity history error", error);
    return res.status(status).json({ success: false, error: status >= 500 ? "Unable to load Internal liquidity history." : error.message });
  }
});

router.post("/api/internal-liquidity-approve", async (req, res) => {
  try {
    const identity = await verifiedPiIdentity(req);
    const b = body(req);
    const projectCode = clean(b.project_code, "project_code", 100);
    const paymentId = clean(b.payment_id, "payment_id", 200);
    const amount = positiveAmount(b.amount);
    const project = await getInternalProject(projectCode);
    await assertContributorOwner(project, identity.pi_uid);
    const treasury = await getInternalTreasury(project.id);
    const authoritativeLiquidity = await assertServerAuthoritativeLiquidityAmount(project, identity.pi_uid, amount);
    const payment = await getPayment(paymentId);
    const state = paymentState(payment);
    const context = bindingContext({ project, paymentId, identity, amount: authoritativeLiquidity.amount });
    let binding = await getMainnetReceivingWalletPaymentBinding(supabase, context);
    let expectedWallet;

    if (binding) {
      expectedWallet = binding.walletAddress;
    } else if (state === "pending") {
      const registry = await resolveMainnetReceivingWallet(supabase);
      expectedWallet = registry.walletAddress;
      verifyInternalLiquidityPayment(payment, {
        paymentId, projectCode: project.project_code, piUid: identity.pi_uid,
        amount: authoritativeLiquidity.amount, walletAddress: expectedWallet
      });
      binding = await bindMainnetReceivingWalletPayment(supabase, {
        ...context,
        registryId: registry.registryId,
        registryVersion: registry.registryVersion,
        walletAddress: registry.walletAddress,
        metadata: bindingMetadata({ project })
      });
      expectedWallet = binding.walletAddress;
    } else {
      if (!treasury.treasury_wallet) throw httpError(409, "Legacy Internal liquidity payment has no project treasury wallet for recipient validation.");
      expectedWallet = treasury.treasury_wallet;
    }

    const verified = verifyInternalLiquidityPayment(payment, {
      paymentId, projectCode: project.project_code, piUid: identity.pi_uid,
      amount: authoritativeLiquidity.amount, walletAddress: expectedWallet,
      // Legacy approved payments may not expose to_address until completion.
      requireRecipient: Boolean(binding) || state === "pending" || state === "completed"
    });
    const approval = verified.status === "pending" ? await approvePayment(paymentId) : payment;
    return res.status(200).json({ success: true, data: {
      payment_id: paymentId, project_code: project.project_code,
      engine: INTERNAL_LIQUIDITY_ENGINE, amount: authoritativeLiquidity.amount,
      required_liquidity: authoritativeLiquidity.required_liquidity,
      verified_liquidity: authoritativeLiquidity.verified_liquidity,
      liquidity_gap: authoritativeLiquidity.liquidity_gap,
      receiving_wallet_binding: binding ? "bound" : "legacy", approval
    }});
  } catch (error) {
    const status = Number(error?.status) || 500;
    if (status >= 500) console.error("[ALBUKHR API] Internal liquidity approval error", { code: error?.code, message: error?.message });
    return res.status(status).json({ success: false, error: status >= 500 ? "Internal liquidity payment approval failed." : error.message });
  }
});

router.post("/api/internal-liquidity-complete", async (req, res) => {
  try {
    const identity = await verifiedPiIdentity(req);
    const b = body(req);
    const projectCode = clean(b.project_code, "project_code", 100);
    const paymentId = clean(b.payment_id, "payment_id", 200);
    const txid = clean(b.txid, "txid", 300);
    const amount = positiveAmount(b.amount);
    const project = await getInternalProject(projectCode);
    await assertContributorOwner(project, identity.pi_uid);
    const treasury = await getInternalTreasury(project.id);
    const authoritativeLiquidity = await assertServerAuthoritativeLiquidityAmount(project, identity.pi_uid, amount);
    const context = bindingContext({ project, paymentId, identity, amount: authoritativeLiquidity.amount });
    const binding = await getMainnetReceivingWalletPaymentBinding(supabase, context);

    const before = await getPayment(paymentId);
    const beforeState = paymentState(before);
    let expectedWallet = binding?.walletAddress || "";
    if (!expectedWallet) {
      if (beforeState === "pending") throw httpError(409, "A new Mainnet liquidity payment must have a receiving-wallet binding before completion.");
      if (!treasury.treasury_wallet) throw httpError(409, "Legacy Internal liquidity payment has no project treasury wallet for recipient validation.");
      expectedWallet = treasury.treasury_wallet;
    }

    const expected = {
      paymentId, projectCode: project.project_code, piUid: identity.pi_uid,
      amount: authoritativeLiquidity.amount, walletAddress: expectedWallet,
      // Existing approved, unbound payments preserve the old recipient timing.
      requireRecipient: Boolean(binding) || beforeState === "completed"
    };
    const beforeVerified = verifyInternalLiquidityPayment(before, { ...expected, requireApproved: true });
    let completion = before;
    if (beforeVerified.status !== "completed") {
      if (beforeVerified.status !== "approved") throw httpError(409, "Pi liquidity payment must be server-approved before completion.");
      await completePayment(paymentId, txid);
      completion = await getPayment(paymentId);
    }

    const finalPayment = verifyInternalLiquidityPayment(completion, {
      ...expected, requireApproved: true, requireCompleted: true, txid
    });
    const recipient = finalPayment.recipient;
    const transactionId = finalPayment.transactionId;

    const { data, error } = await supabase.rpc("settle_internal_project_liquidity_payment", {
      p_project_id: project.id,
      p_payment_id: paymentId,
      p_payer_pi_uid: identity.pi_uid,
      p_amount: authoritativeLiquidity.amount,
      p_recipient_wallet: recipient,
      p_pi_status: "completed",
      p_verification_reference: transactionId,
      p_request_id: null,
      p_metadata: {
        source: "albukhr-api", engine: INTERNAL_LIQUIDITY_ENGINE,
        project_code: project.project_code, project_type: "internal",
        registration_source: "contributor_internal", network: MAINNET,
        transaction_id: transactionId,
        settlement_amount_source: "server_computed_remaining_gap",
        global_receiving_wallet_binding: bindingSettlementMetadata(binding)
      }
    });
    if (error) {
      console.error("[ALBUKHR API] Internal liquidity settlement RPC failed", { code: error.code, message: error.message });
      throw httpError(502, "ALBUKHR Internal liquidity settlement failed.");
    }
    return res.status(200).json({ success: true, data: {
      payment_id: paymentId, project_code: project.project_code,
      engine: INTERNAL_LIQUIDITY_ENGINE, amount: authoritativeLiquidity.amount,
      required_liquidity: authoritativeLiquidity.required_liquidity,
      verified_liquidity_before: authoritativeLiquidity.verified_liquidity,
      liquidity_gap_before: authoritativeLiquidity.liquidity_gap,
      receiving_wallet_binding: binding ? "bound" : "legacy",
      completion, settlement: data
    }});
  } catch (error) {
    const status = Number(error?.status) || 500;
    if (status >= 500) console.error("[ALBUKHR API] Internal liquidity completion error", { code: error?.code, message: error?.message });
    return res.status(status).json({ success: false, error: status >= 500 ? "Internal liquidity payment completion failed." : error.message });
  }
});

const internalLiquidityGatewayRouter = router;
module.exports = { internalLiquidityGatewayRouter };
