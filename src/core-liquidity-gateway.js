/* ALBUKHR — Mainnet Core Project Liquidity U2A Gateway v1
 * Core liquidity contributions are settled only to the project liquidity
 * ledger and treasury. This gateway never creates an investment stake.
 * New payments require an immutable Mainnet global receiving-wallet binding
 * containing an authorized Core readiness snapshot.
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
const {
  getCoreProjectLiquidityPreflight,
  requireAuthorizedCoreProjectReadiness,
  validateCoreProjectLiquidityBinding
} = require("./core-liquidity-readiness");

const MAINNET = "mainnet";
const ACTION = "add_liquidity";
const ENGINE = "CORE_LIQUIDITY_V1";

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
  if (!Number.isFinite(amount) || amount <= 0 || amount > 1_000_000_000) {
    throw httpError(400, "amount is invalid.");
  }
  return amount;
}

function normalizeAmount(value, field) {
  const amount = Number(value);
  if (!Number.isFinite(amount) || amount < 0) throw httpError(502, `Core treasury returned an invalid ${field}.`);
  return amount;
}

function requireBearer(req) {
  const header = String(req.headers.authorization || "").trim();
  if (!header.toLowerCase().startsWith("bearer ")) throw httpError(401, "Pi authentication token is required.");
  const token = header.slice(7).trim();
  if (!token) throw httpError(401, "Pi authentication token is required.");
  return token;
}

function paymentState(payment) {
  const status = payment?.status;
  if (!status || typeof status !== "object" || Array.isArray(status)) {
    throw httpError(502, "Pi payment status flags are missing or invalid.");
  }
  for (const key of ["developer_approved", "transaction_verified", "developer_completed", "cancelled", "user_cancelled"]) {
    if (typeof status[key] !== "boolean") throw httpError(502, `Pi payment status flag '${key}' is missing or invalid.`);
  }
  if (status.cancelled || status.user_cancelled) throw httpError(409, "Pi payment was cancelled.");
  return status.developer_completed ? "completed" : status.developer_approved ? "approved" : "pending";
}

function createCoreLiquidityGatewayRouter(overrides = {}) {
  const router = express.Router();
  const db = overrides.supabase || supabase;
  const getPioneerFn = overrides.getPioneer || getPioneer;
  const getPaymentFn = overrides.getPayment || getPayment;
  const approvePaymentFn = overrides.approvePayment || approvePayment;
  const completePaymentFn = overrides.completePayment || completePayment;
  const resolveWalletFn = overrides.resolveMainnetReceivingWallet || resolveMainnetReceivingWallet;
  const bindPaymentFn = overrides.bindMainnetReceivingWalletPayment || bindMainnetReceivingWalletPayment;
  const lookupBindingFn = overrides.getMainnetReceivingWalletPaymentBinding || getMainnetReceivingWalletPaymentBinding;
  const verifyDtoFn = overrides.verifyMainnetU2APaymentDTO || verifyMainnetU2APaymentDTO;
  const getReadinessPreflightFn = overrides.getCoreProjectLiquidityPreflight || getCoreProjectLiquidityPreflight;
  const validateBindingReadinessFn = overrides.validateCoreProjectLiquidityBinding || validateCoreProjectLiquidityBinding;
  const requireAuthorizedReadinessFn = overrides.requireAuthorizedCoreProjectReadiness || requireAuthorizedCoreProjectReadiness;

  async function verifiedPiIdentity(req) {
    const token = requireBearer(req);
    let pioneer;
    try { pioneer = await getPioneerFn(token); }
    catch { throw httpError(401, "Pi identity could not be verified."); }
    const piUid = String(pioneer?.uid || "").trim();
    if (!piUid) throw httpError(401, "Pi identity could not be verified.");
    return { pi_uid: piUid };
  }

  async function getCoreProject(projectCode) {
    const { data, error } = await db
      .from("projects")
      .select("id,project_code,name,project_type,status,core_slot,network")
      .eq("project_code", projectCode)
      .eq("network", MAINNET)
      .maybeSingle();
    if (error) throw httpError(502, "ALBUKHR Mainnet project lookup failed.");
    if (!data) throw httpError(404, "Mainnet Core Project was not found.");
    if (String(data.project_type || "").toLowerCase() !== "core") {
      throw httpError(403, "This route is only for ALBUKHR Core Projects.");
    }
    const slot = Number(data.core_slot);
    if (String(data.network || "").toLowerCase() !== MAINNET || !Number.isInteger(slot) || slot < 1 || slot > 7) {
      throw httpError(403, "Only one of the seven Mainnet Core Projects is eligible.");
    }
    if (!["approved", "active"].includes(String(data.status || "").toLowerCase())) {
      throw httpError(403, "Core Project is not eligible for liquidity contributions.");
    }
    return data;
  }

  async function getCoreTreasury(projectId) {
    const { data, error } = await db
      .from("project_treasury")
      .select("id,project_id,treasury_wallet,required_liquidity,verified_liquidity,status,network")
      .eq("project_id", projectId)
      .eq("network", MAINNET)
      .maybeSingle();
    if (error) throw httpError(502, "Mainnet Core treasury lookup failed.");
    if (!data) throw httpError(409, "Core Project Treasury is not configured.");
    if (String(data.network || "").toLowerCase() !== MAINNET ||
        !["active", "locked"].includes(String(data.status || "").toLowerCase()) ||
        !String(data.treasury_wallet || "").trim()) {
      throw httpError(409, "Core Project Treasury is not ready to receive liquidity.");
    }
    const required = normalizeAmount(data.required_liquidity, "required liquidity");
    const verified = normalizeAmount(data.verified_liquidity, "verified liquidity");
    if (required <= 0) throw httpError(409, "Core Project required liquidity is not configured.");
    return { ...data, required_liquidity: required, verified_liquidity: verified };
  }

  function bindingContext({ project, paymentId, identity, amount }) {
    return {
      paymentId,
      projectType: "core",
      projectId: project.id,
      payerPiUid: identity.pi_uid,
      amount,
      action: ACTION
    };
  }

  function bindingMetadata(project, readiness) {
    return {
      source: "albukhr-api",
      network: MAINNET,
      engine: ENGINE,
      action: ACTION,
      project_code: project.project_code,
      project_type: "core",
      settlement_model: "core_project_liquidity_only",
      stake_created: false,
      core_readiness_snapshot: {
        snapshot_id: readiness.snapshotId,
        content_sha256: readiness.contentSha256
      }
    };
  }

  function settlementBindingMetadata(binding) {
    return {
      registry_id: binding.registryId,
      registry_version: binding.registryVersion,
      wallet_address: binding.walletAddress,
      purpose_code: "pi_u2a_receiving"
    };
  }

  function verifyPayment(payment, expected) {
    return verifyDtoFn(payment, {
      ...expected,
      action: ACTION,
      requireRecipient: true
    });
  }

  async function assertBoundPaymentReadiness(project, paymentId, identity, amount) {
    return validateBindingReadinessFn(db, {
      projectId: project.id,
      paymentId,
      payerPiUid: identity.pi_uid,
      amount
    });
  }

  async function getExistingLiquidityPayment(paymentId) {
    const { data, error } = await db
      .from("project_liquidity_payments")
      .select("id,payment_id,project_id,amount,recipient_wallet,network,action,pi_status,verification_status,verification_reference,metadata,created_at")
      .eq("payment_id", paymentId)
      .eq("network", MAINNET)
      .maybeSingle();
    if (error) throw httpError(502, "Core liquidity settlement history lookup failed.");
    return data || null;
  }

  router.get("/api/core-liquidity-workspace", async (req, res) => {
    try {
      await verifiedPiIdentity(req);
      const projectCode = clean(req.query.project_code, "project_code", 100);
      const project = await getCoreProject(projectCode);
      const treasury = await getCoreTreasury(project.id);
      const readiness = await getReadinessPreflightFn(db, project.id);
      const gap = Math.max(0, treasury.required_liquidity - treasury.verified_liquidity);
      let receivingWallet = { available: false, status: "not_available", wallet_aligned: false };
      try {
        const registry = await resolveWalletFn(db);
        receivingWallet = {
          available: true,
          status: "active",
          registry_version: registry.registryVersion,
          wallet_aligned: treasury.treasury_wallet === registry.walletAddress,
          wallet_address: registry.walletAddress
        };
      } catch (error) {
        receivingWallet = {
          available: false,
          status: "not_active",
          wallet_aligned: false,
          message: error?.status === 409 ? error.message : "Global receiving-wallet status is unavailable."
        };
      }
      return res.status(200).json({
        success: true,
        network: MAINNET,
        data: {
          project: {
            project_id: project.id,
            project_code: project.project_code,
            name: project.name,
            core_slot: project.core_slot,
            status: project.status
          },
          treasury: {
            status: treasury.status,
            required_liquidity: treasury.required_liquidity,
            verified_liquidity: treasury.verified_liquidity,
            liquidity_gap: gap
          },
          core_readiness: {
            status: readiness.allowed ? "ready_for_liquidity" : "blocked",
            authorized: readiness.allowed,
            snapshot_id: readiness.allowed ? readiness.snapshotId : null,
            snapshot_no: readiness.allowed ? readiness.snapshotNo : null,
            blocker_count: readiness.blockers.length
          },
          receiving_wallet: receivingWallet,
          liquidity_contribution_ready: readiness.allowed && receivingWallet.available && receivingWallet.wallet_aligned && gap > 0,
          accounting_effect: "core_liquidity_only",
          stake_created: false
        }
      });
    } catch (error) {
      const status = Number(error?.status) || 500;
      if (status >= 500) console.error("[ALBUKHR API] Core liquidity workspace error", { code: error?.code, message: error?.message });
      return res.status(status).json({ success: false, network: MAINNET, error: status >= 500 ? "Unable to load Core liquidity workspace." : error.message });
    }
  });

  router.get("/api/core-liquidity-history", async (req, res) => {
    try {
      await verifiedPiIdentity(req);
      const projectCode = clean(req.query.project_code, "project_code", 100);
      const project = await getCoreProject(projectCode);
      const [paymentsResult, transactionsResult] = await Promise.all([
        db.from("project_liquidity_payments")
          .select("id,payment_id,amount,recipient_wallet,network,action,pi_status,verification_status,verified_at,verification_reference,metadata,created_at,updated_at")
          .eq("project_id", project.id).eq("network", MAINNET)
          .order("created_at", { ascending: false }).limit(100),
        db.from("project_treasury_transactions")
          .select("id,project_id,payment_id,transaction_type,amount,balance_after,reference,network,metadata,created_at")
          .eq("project_id", project.id).eq("network", MAINNET)
          .order("created_at", { ascending: false }).limit(100)
      ]);
      if (paymentsResult.error || transactionsResult.error) throw httpError(502, "Core liquidity history could not be loaded.");
      return res.status(200).json({
        success: true,
        network: MAINNET,
        data: {
          project_code: project.project_code,
          payments: paymentsResult.data || [],
          transactions: transactionsResult.data || []
        }
      });
    } catch (error) {
      const status = Number(error?.status) || 500;
      if (status >= 500) console.error("[ALBUKHR API] Core liquidity history error", { code: error?.code, message: error?.message });
      return res.status(status).json({ success: false, network: MAINNET, error: status >= 500 ? "Unable to load Core liquidity history." : error.message });
    }
  });

  router.post("/api/core-liquidity-approve", async (req, res) => {
    try {
      const identity = await verifiedPiIdentity(req);
      const input = body(req);
      const projectCode = clean(input.project_code, "project_code", 100);
      const paymentId = clean(input.payment_id, "payment_id", 200);
      const amount = positiveAmount(input.amount);
      const project = await getCoreProject(projectCode);
      const treasury = await getCoreTreasury(project.id);
      const payment = await getPaymentFn(paymentId);
      const state = paymentState(payment);
      const context = bindingContext({ project, paymentId, identity, amount });
      let binding = await lookupBindingFn(db, context);
      let expectedWallet;

      if (binding) {
        await assertBoundPaymentReadiness(project, paymentId, identity, amount);
        expectedWallet = binding.walletAddress;
        if (binding.state === "settled" && state !== "completed") {
          throw httpError(409, "The receiving-wallet binding is settled but Pi Platform does not report a completed payment.");
        }
      } else {
        if (state !== "pending") {
          throw httpError(409, "A new Core liquidity payment must be bound to the active Mainnet global receiving wallet before approval.");
        }
        const readiness = await getReadinessPreflightFn(db, project.id);
        const authorizedReadiness = requireAuthorizedReadinessFn(readiness);
        const registry = await resolveWalletFn(db);
        expectedWallet = registry.walletAddress;
        if (treasury.treasury_wallet !== expectedWallet) {
          throw httpError(409, "Core Project Treasury is not aligned with the active Mainnet global receiving wallet. Reconfigure Treasury before accepting new payments.");
        }
        verifyPayment(payment, {
          paymentId,
          projectCode: project.project_code,
          piUid: identity.pi_uid,
          amount,
          walletAddress: expectedWallet
        });
        binding = await bindPaymentFn(db, {
          ...context,
          registryId: registry.registryId,
          registryVersion: registry.registryVersion,
          walletAddress: registry.walletAddress,
          metadata: bindingMetadata(project, authorizedReadiness)
        });
        expectedWallet = binding.walletAddress;
      }

      const verified = verifyPayment(payment, {
        paymentId,
        projectCode: project.project_code,
        piUid: identity.pi_uid,
        amount,
        walletAddress: expectedWallet,
        ...(state === "completed" ? { requireCompleted: true } : {})
      });

      if (verified.status === "completed") {
        return res.status(200).json({
          success: true,
          network: MAINNET,
          data: {
            payment_id: paymentId,
            project_code: project.project_code,
            already_completed: true,
            receiving_wallet_binding: binding.state,
            accounting_effect: "core_liquidity_only",
            stake_created: false
          }
        });
      }

      const approval = verified.status === "pending" ? await approvePaymentFn(paymentId) : payment;
      return res.status(200).json({
        success: true,
        network: MAINNET,
        data: {
          payment_id: paymentId,
          project_code: project.project_code,
          amount,
          receiving_wallet_binding: binding.state,
          approval
        }
      });
    } catch (error) {
      const status = Number(error?.status) || 500;
      if (status >= 500) console.error("[ALBUKHR API] Core liquidity approval error", { code: error?.code, message: error?.message });
      return res.status(status).json({ success: false, network: MAINNET, error: status >= 500 ? "Core liquidity payment approval failed." : error.message });
    }
  });

  router.post("/api/core-liquidity-complete", async (req, res) => {
    try {
      const identity = await verifiedPiIdentity(req);
      const input = body(req);
      const projectCode = clean(input.project_code, "project_code", 100);
      const paymentId = clean(input.payment_id, "payment_id", 200);
      const txid = clean(input.txid, "txid", 300);
      const amount = positiveAmount(input.amount);
      const project = await getCoreProject(projectCode);
      const treasury = await getCoreTreasury(project.id);
      const context = bindingContext({ project, paymentId, identity, amount });
      const binding = await lookupBindingFn(db, context);
      if (!binding) throw httpError(409, "Core liquidity payment has no immutable Mainnet global receiving-wallet binding.");

      // A payment already bound while its snapshot was authorized may finish
      // against that immutable snapshot; it does not need to pass a newer
      // readiness snapshot after payment initiation.
      await assertBoundPaymentReadiness(project, paymentId, identity, amount);

      const before = await getPaymentFn(paymentId);
      const expected = {
        paymentId,
        projectCode: project.project_code,
        piUid: identity.pi_uid,
        amount,
        walletAddress: binding.walletAddress
      };
      const beforeVerified = verifyPayment(before, { ...expected, requireApproved: true });
      let completion = before;
      if (beforeVerified.status !== "completed") {
        if (beforeVerified.status !== "approved") throw httpError(409, "Pi Core liquidity payment must be server-approved before completion.");
        await completePaymentFn(paymentId, txid);
        completion = await getPaymentFn(paymentId);
      }

      const finalPayment = verifyPayment(completion, {
        ...expected,
        requireApproved: true,
        requireCompleted: true,
        txid
      });
      const transactionId = finalPayment.transactionId;
      const existing = await getExistingLiquidityPayment(paymentId);

      if (existing) {
        const matches = existing.project_id === project.id
          && String(existing.payer_pi_uid || "") === identity.pi_uid
          && Number(existing.amount) === amount
          && existing.recipient_wallet === binding.walletAddress
          && existing.network === MAINNET
          && existing.action === ACTION
          && existing.pi_status === "completed"
          && existing.verification_status === "verified"
          && existing.verification_reference === transactionId;
        if (!matches || binding.state !== "settled" || binding.transactionId !== transactionId) {
          throw httpError(409, "Existing Core liquidity ledger record does not match the completed Pi payment and settled binding.");
        }
        return res.status(200).json({
          success: true,
          network: MAINNET,
          data: {
            payment_id: paymentId,
            project_code: project.project_code,
            amount,
            idempotent: true,
            receiving_wallet_binding: "settled",
            completion,
            settlement: {
              success: true,
              idempotent: true,
              contract: "core_liquidity_v1",
              accounting_effect: "core_liquidity_only",
              stake_created: false
            }
          }
        });
      }

      if (binding.state !== "bound") {
        throw httpError(409, "Core liquidity payment binding is not in a settleable state.");
      }

      const { data, error } = await db.rpc("settle_project_liquidity_payment", {
        p_project_id: project.id,
        p_payment_id: paymentId,
        p_payer_pi_uid: identity.pi_uid,
        p_amount: amount,
        p_recipient_wallet: finalPayment.recipient,
        p_pi_status: "completed",
        p_verification_reference: transactionId,
        p_request_id: null,
        p_metadata: {
          source: "albukhr-api",
          engine: ENGINE,
          project_code: project.project_code,
          project_type: "core",
          network: MAINNET,
          action: ACTION,
          transaction_id: transactionId,
          require_global_receiving_wallet_binding: true,
          global_receiving_wallet_binding: settlementBindingMetadata(binding),
          accounting_effect: "core_liquidity_only",
          stake_created: false
        }
      });
      if (error) {
        console.error("[ALBUKHR API] Core liquidity settlement RPC failed", { code: error.code, message: error.message });
        throw httpError(502, "ALBUKHR Core liquidity settlement failed.");
      }

      return res.status(200).json({
        success: true,
        network: MAINNET,
        data: {
          payment_id: paymentId,
          project_code: project.project_code,
          amount,
          receiving_wallet_binding: "settled",
          completion,
          settlement: data,
          accounting_effect: "core_liquidity_only",
          stake_created: false
        }
      });
    } catch (error) {
      const status = Number(error?.status) || 500;
      if (status >= 500) console.error("[ALBUKHR API] Core liquidity completion error", { code: error?.code, message: error?.message });
      return res.status(status).json({ success: false, network: MAINNET, error: status >= 500 ? "Core liquidity payment completion failed." : error.message });
    }
  });

  return router;
}

const coreLiquidityGatewayRouter = createCoreLiquidityGatewayRouter();

module.exports = {
  coreLiquidityGatewayRouter,
  createCoreLiquidityGatewayRouter,
  paymentState,
  positiveAmount
};
