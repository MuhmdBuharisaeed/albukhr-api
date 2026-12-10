"use strict";

const express = require("express");
const { supabase } = require("./supabase-client");
const { getPayment, getPioneer } = require("./pi-client");
const { verifyCancelledCoreLiquidityPaymentDTO } = require("./core-liquidity-cancel-contract");

const MAINNET = "mainnet";
const CORE_PROJECT_TYPE = "core";
const LIQUIDITY_ACTION = "add_liquidity";
const LOOKUP_RPC = "get_core_project_liquidity_payment_binding_for_cancellation_v1";
const CANCEL_RPC = "cancel_core_project_liquidity_payment_binding_v1";

function httpError(status, message, code) {
  const error = new Error(message);
  error.status = status;
  if (code) error.code = code;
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
  if (!header.toLowerCase().startsWith("bearer ")) {
    throw httpError(401, "Pi authentication token is required.", "PI_TOKEN_REQUIRED");
  }
  const token = header.slice(7).trim();
  if (!token) throw httpError(401, "Pi authentication token is required.", "PI_TOKEN_REQUIRED");
  return token;
}

function positiveAmount(value) {
  const amount = Number(value);
  if (!Number.isFinite(amount) || amount <= 0 || amount > 1_000_000_000) {
    throw httpError(400, "amount is invalid.", "PAYMENT_AMOUNT_INVALID");
  }
  return amount;
}

function mapRpcError(error, operation) {
  const code = clean(error?.code);
  if (code === "42501") return httpError(403, "Trusted Mainnet Core liquidity authorization failed.", code);
  if (code === "22023") return httpError(400, "Mainnet Core liquidity cancellation identity is invalid.", code);
  if (code === "55000") return httpError(409, "A settled or otherwise non-cancellable Core liquidity binding cannot be cancelled.", code);
  if (code === "40001") return httpError(409, "Core liquidity payment binding changed during cancellation. Retry reconciliation.", code);
  return httpError(502, `Mainnet Core liquidity ${operation} failed.`, code || undefined);
}

async function lookupCoreLiquidityBindingForCancellation(db, input) {
  if (!db || typeof db.schema !== "function") {
    throw httpError(500, "Supabase service client cannot access the Mainnet security schema.");
  }

  const { data, error } = await db.schema("albukhr_security").rpc(LOOKUP_RPC, {
    p_payment_id: input.paymentId,
    p_project_id: input.projectId,
    p_payer_pi_uid: input.piUid,
    p_amount: input.amount
  });
  if (error) throw mapRpcError(error, "cancellation binding lookup");

  if (!data || typeof data !== "object" || Array.isArray(data) ||
      data.success !== true || clean(data.network).toLowerCase() !== MAINNET ||
      clean(data.project_type).toLowerCase() !== CORE_PROJECT_TYPE ||
      clean(data.project_id).toLowerCase() !== clean(input.projectId).toLowerCase() ||
      clean(data.payment_id) !== input.paymentId ||
      clean(data.payer_pi_uid) !== input.piUid ||
      Number(data.amount) !== input.amount ||
      clean(data.action) !== LIQUIDITY_ACTION) {
    throw httpError(502, "Mainnet Core liquidity cancellation lookup returned mismatched payment data.");
  }

  const state = clean(data.state).toLowerCase();
  if (state === "not_bound") return null;
  if (!["bound", "settled", "cancelled"].includes(state)) {
    throw httpError(502, "Mainnet Core liquidity cancellation lookup returned an invalid binding state.");
  }

  const walletAddress = clean(data.wallet_address);
  if (!walletAddress || walletAddress.length > 128) {
    throw httpError(502, "The immutable Mainnet receiving wallet is missing from the payment binding.");
  }

  return Object.freeze({ state, walletAddress });
}

function createCoreLiquidityCancellationRouter(overrides = {}) {
  const router = express.Router();
  const db = overrides.supabase || supabase;
  const getPioneerFn = overrides.getPioneer || getPioneer;
  const getPaymentFn = overrides.getPayment || getPayment;
  const lookupBindingFn = overrides.lookupCoreLiquidityBindingForCancellation || lookupCoreLiquidityBindingForCancellation;
  const verifyCancelledPaymentFn = overrides.verifyCancelledCoreLiquidityPaymentDTO || verifyCancelledCoreLiquidityPaymentDTO;

  async function verifiedPiIdentity(req) {
    let pioneer;
    try {
      pioneer = await getPioneerFn(requireBearer(req));
    } catch (_error) {
      throw httpError(401, "Pi identity could not be verified.", "PI_IDENTITY_UNVERIFIED");
    }
    const piUid = clean(pioneer?.uid);
    if (!piUid || piUid.length > 200) {
      throw httpError(401, "Pi identity could not be verified.", "PI_IDENTITY_UNVERIFIED");
    }
    return { pi_uid: piUid };
  }

  async function getCoreProject(projectCode) {
    const { data, error } = await db
      .from("projects")
      .select("id,project_code,project_type,core_slot,network")
      .eq("project_code", projectCode)
      .eq("network", MAINNET)
      .maybeSingle();

    if (error) throw httpError(502, "Mainnet Core Project lookup failed.", "CORE_PROJECT_LOOKUP_FAILED");
    if (!data) throw httpError(404, "Mainnet Core Project was not found.", "CORE_PROJECT_NOT_FOUND");

    const slot = Number(data.core_slot);
    if (clean(data.project_type).toLowerCase() !== CORE_PROJECT_TYPE ||
        clean(data.network).toLowerCase() !== MAINNET ||
        !Number.isInteger(slot) || slot < 1 || slot > 7) {
      throw httpError(403, "Cancellation reconciliation is restricted to the seven Mainnet Core Projects.", "CORE_PROJECT_SCOPE_INVALID");
    }

    // A current lifecycle-status change must not prevent reconciliation of an
    // already-cancelled Pi payment. This route never changes project status.
    return data;
  }

  async function cancelBinding(input) {
    const { data, error } = await db.schema("albukhr_security").rpc(CANCEL_RPC, {
      p_payment_id: input.paymentId,
      p_project_id: input.projectId,
      p_payer_pi_uid: input.piUid,
      p_amount: input.amount
    });
    if (error) throw mapRpcError(error, "cancellation");

    if (!data || typeof data !== "object" || Array.isArray(data) ||
        data.success !== true || clean(data.network).toLowerCase() !== MAINNET ||
        clean(data.payment_id) !== input.paymentId ||
        clean(data.project_id).toLowerCase() !== clean(input.projectId).toLowerCase() ||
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
        throw httpError(400, "project_code or payment_id is invalid.", "PAYMENT_IDENTITY_INVALID");
      }

      const project = await getCoreProject(projectCode);
      let payment;
      try {
        // Do not trust the browser PaymentDTO. Re-fetch the authoritative DTO
        // directly from Pi Platform using the server-side Pi API key.
        payment = await getPaymentFn(paymentId);
      } catch (_error) {
        throw httpError(502, "Pi Platform cancellation status could not be verified.", "PI_PAYMENT_LOOKUP_FAILED");
      }

      const lookupInput = {
        paymentId,
        projectId: project.id,
        piUid: identity.pi_uid,
        amount
      };
      const binding = await lookupBindingFn(db, lookupInput);

      if (binding?.state === "settled") {
        throw httpError(409, "A settled Core liquidity payment binding cannot be cancelled.", "CORE_LIQUIDITY_BINDING_SETTLED");
      }

      // When a binding exists, including on an idempotent retry, the Pi DTO's
      // recipient must match the original immutable wallet address.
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
  lookupCoreLiquidityBindingForCancellation,
  positiveAmount
};
