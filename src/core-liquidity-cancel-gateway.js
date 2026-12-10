"use strict";

const express = require("express");
const { supabase } = require("./supabase-client");
const { getPayment, getPioneer } = require("./pi-client");
const { getMainnetReceivingWalletPaymentBinding } = require("./global-receiving-wallet-payment");
const { verifyCancelledCoreLiquidityPaymentDTO } = require("./core-liquidity-cancel-contract");

const MAINNET = "mainnet";

function httpError(status, message) {
  const error = new Error(message);
  error.status = status;
  return error;
}

function clean(value) {
  return String(value == null ? "" : value).trim();
}

function body(req) {
  return req.body && typeof req.body === "object" && !Array.isArray(req.body) ? req.body : {};
}

function requireBearer(req) {
  const header = clean(req.headers?.authorization);
  if (!header.toLowerCase().startsWith("bearer ")) throw httpError(401, "Pi authentication token is required.");
  const token = header.slice(7).trim();
  if (!token) throw httpError(401, "Pi authentication token is required.");
  return token;
}

function positiveAmount(value) {
  const amount = Number(value);
  if (!Number.isFinite(amount) || amount <= 0 || amount > 1_000_000_000) {
    throw httpError(400, "amount is invalid.");
  }
  return amount;
}

function createCoreLiquidityCancellationRouter(overrides = {}) {
  const router = express.Router();
  const db = overrides.supabase || supabase;
  const getPioneerFn = overrides.getPioneer || getPioneer;
  const getPaymentFn = overrides.getPayment || getPayment;
  const lookupBindingFn = overrides.getMainnetReceivingWalletPaymentBinding || getMainnetReceivingWalletPaymentBinding;
  const verifyCancelledPaymentFn = overrides.verifyCancelledCoreLiquidityPaymentDTO || verifyCancelledCoreLiquidityPaymentDTO;

  async function verifiedPiIdentity(req) {
    let pioneer;
    try {
      pioneer = await getPioneerFn(requireBearer(req));
    } catch (_error) {
      throw httpError(401, "Pi identity could not be verified.");
    }
    const piUid = clean(pioneer?.uid);
    if (!piUid) throw httpError(401, "Pi identity could not be verified.");
    return { pi_uid: piUid };
  }

  async function getCoreProject(projectCode) {
    const { data, error } = await db
      .from("projects")
      .select("id,project_code,project_type,core_slot,network")
      .eq("project_code", projectCode)
      .eq("network", MAINNET)
      .maybeSingle();

    if (error) throw httpError(502, "Mainnet Core Project lookup failed.");
    if (!data) throw httpError(404, "Mainnet Core Project was not found.");
    const slot = Number(data.core_slot);
    if (clean(data.project_type).toLowerCase() !== "core" ||
        clean(data.network).toLowerCase() !== MAINNET ||
        !Number.isInteger(slot) || slot < 1 || slot > 7) {
      throw httpError(403, "Cancellation reconciliation is restricted to the seven Mainnet Core Projects.");
    }
    // Do not block cancellation because a project's current lifecycle status
    // changed after a payment was initiated. This route only reconciles an
    // already-cancelled Pi payment and never changes project status.
    return data;
  }

  async function cancelBinding(input) {
    const { data, error } = await db.schema("albukhr_security").rpc(
      "cancel_core_project_liquidity_payment_binding_v1",
      {
        p_payment_id: input.paymentId,
        p_project_id: input.projectId,
        p_payer_pi_uid: input.piUid,
        p_amount: input.amount
      }
    );
    if (error) {
      const status = error.code === "42501" ? 403 : error.code === "55000" ? 409 : 502;
      throw httpError(status, "The trusted Mainnet Core liquidity binding could not be cancelled.");
    }
    if (!data || typeof data !== "object" || Array.isArray(data) ||
        data.success !== true || clean(data.network).toLowerCase() !== MAINNET ||
        clean(data.payment_id) !== input.paymentId ||
        !["cancelled", "not_bound"].includes(clean(data.state).toLowerCase())) {
      throw httpError(502, "Core liquidity cancellation RPC returned an invalid result.");
    }
    return data;
  }

  router.post("/api/core-liquidity-cancel", async (req, res) => {
    try {
      const identity = await verifiedPiIdentity(req);
      const input = body(req);
      const projectCode = clean(input.project_code).toUpperCase();
      const paymentId = clean(input.payment_id);
      const amount = positiveAmount(input.amount);

      if (!projectCode || projectCode.length > 100 || !paymentId || paymentId.length > 200) {
        throw httpError(400, "project_code or payment_id is invalid.");
      }

      const project = await getCoreProject(projectCode);
      const context = {
        paymentId,
        projectType: "core",
        projectId: project.id,
        payerPiUid: identity.pi_uid,
        amount,
        action: "add_liquidity"
      };

      let payment;
      try {
        payment = await getPaymentFn(paymentId);
      } catch (_error) {
        throw httpError(502, "Pi Platform cancellation status could not be verified.");
      }

      // A binding lookup is optional for idempotent retries. When a binding
      // exists, the Pi recipient must match the exact immutable wallet.
      const binding = await lookupBindingFn(db, context);
      const verified = verifyCancelledPaymentFn(payment, {
        paymentId,
        projectCode,
        piUid: identity.pi_uid,
        amount,
        walletAddress: binding?.walletAddress || ""
      });

      const cancellation = await cancelBinding({
        paymentId: verified.paymentId,
        projectId: project.id,
        piUid: identity.pi_uid,
        amount
      });

      return res.status(200).json({
        success: true,
        network: MAINNET,
        data: {
          ...cancellation,
          project_code: project.project_code,
          payment_id: paymentId,
          amount,
          verified_pi_cancellation: true,
          accounting_effect: "none",
          stake_created: false
        }
      });
    } catch (error) {
      const status = Number(error?.status) || 500;
      if (status >= 500) {
        console.error("[ALBUKHR API] Core liquidity cancellation reconciliation failed", {
          code: error?.code,
          message: error?.message
        });
      }
      return res.status(status).json({
        success: false,
        network: MAINNET,
        error: status >= 500 ? "Core liquidity cancellation could not be reconciled." : error.message
      });
    }
  });

  return router;
}

const coreLiquidityCancellationGatewayRouter = createCoreLiquidityCancellationRouter();

module.exports = {
  coreLiquidityCancellationGatewayRouter,
  createCoreLiquidityCancellationRouter,
  positiveAmount
};
