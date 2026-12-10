"use strict";

const MAINNET = "mainnet";
const ACTION = "add_liquidity";

function httpError(status, message, code) {
  const error = new Error(message);
  error.status = status;
  if (code) error.code = code;
  return error;
}

function clean(value) {
  return String(value == null ? "" : value).trim();
}

/**
 * Validate the Pi Platform DTO before the trusted API is allowed to release
 * a Core liquidity payment binding. A browser callback alone is not proof
 * that a payment was cancelled.
 */
function verifyCancelledCoreLiquidityPaymentDTO(payment, expected = {}) {
  if (!payment || typeof payment !== "object" || Array.isArray(payment)) {
    throw httpError(502, "Pi Platform returned an invalid cancellation DTO.", "PI_PAYMENT_DTO_INVALID");
  }

  const paymentId = clean(payment.identifier);
  const projectCode = clean(expected.projectCode).toUpperCase();
  const piUid = clean(expected.piUid);
  const amount = Number(expected.amount);

  if (!paymentId || paymentId !== clean(expected.paymentId)) {
    throw httpError(403, "Pi payment identifier does not match the requested cancellation.", "PI_PAYMENT_ID_MISMATCH");
  }
  if (!projectCode || clean(payment.metadata?.project_code).toUpperCase() !== projectCode) {
    throw httpError(403, "Pi payment project does not match the requested Core Project.", "PI_PAYMENT_PROJECT_MISMATCH");
  }
  if (!Number.isFinite(amount) || amount <= 0 || Number(payment.amount) !== amount) {
    throw httpError(400, "Pi payment amount does not match the requested cancellation.", "PI_PAYMENT_AMOUNT_MISMATCH");
  }
  if (!piUid || clean(payment.user_uid) !== piUid) {
    throw httpError(403, "Pi payment sender does not match the authenticated Pioneer.", "PI_PAYMENT_SENDER_MISMATCH");
  }
  if (clean(payment.network).toLowerCase() !== "pi network" || clean(payment.direction).toLowerCase() !== "user_to_app") {
    throw httpError(403, "Only Mainnet Pi User-to-App payments can be reconciled.", "PI_PAYMENT_DIRECTION_OR_NETWORK_INVALID");
  }

  const metadata = payment.metadata;
  if (!metadata || typeof metadata !== "object" || Array.isArray(metadata) ||
      clean(metadata.network).toLowerCase() !== MAINNET ||
      clean(metadata.action) !== ACTION ||
      clean(metadata.project_type).toLowerCase() !== "core" ||
      clean(metadata.engine) !== "CORE_LIQUIDITY_V1") {
    throw httpError(403, "Pi payment metadata is not a Mainnet Core Liquidity V1 payment.", "PI_PAYMENT_METADATA_INVALID");
  }

  const status = payment.status;
  if (!status || typeof status !== "object" || Array.isArray(status)) {
    throw httpError(502, "Pi payment status flags are missing or invalid.", "PI_PAYMENT_STATUS_INVALID");
  }
  for (const key of ["developer_approved", "transaction_verified", "developer_completed", "cancelled", "user_cancelled"]) {
    if (typeof status[key] !== "boolean") {
      throw httpError(502, `Pi payment status flag '${key}' is missing or invalid.`, "PI_PAYMENT_STATUS_INVALID");
    }
  }

  if (status.cancelled !== true && status.user_cancelled !== true) {
    throw httpError(409, "Pi Platform has not confirmed that this payment was cancelled.", "PI_PAYMENT_NOT_CANCELLED");
  }
  if (status.developer_completed === true || status.transaction_verified === true || payment.transaction?.verified === true) {
    throw httpError(409, "A blockchain-verified or completed Pi payment cannot be cancelled.", "PI_PAYMENT_ALREADY_COMPLETED");
  }

  const txid = clean(payment.transaction?.txid);
  if (txid) {
    throw httpError(409, "The cancelled payment contains a transaction reference and requires reconciliation review.", "PI_PAYMENT_TRANSACTION_PRESENT");
  }

  const expectedWallet = clean(expected.walletAddress);
  const recipient = clean(payment.to_address);
  if (expectedWallet && recipient !== expectedWallet) {
    throw httpError(403, "Pi payment recipient does not match its immutable receiving-wallet binding.", "PI_PAYMENT_RECIPIENT_MISMATCH");
  }

  return Object.freeze({
    paymentId,
    projectCode,
    piUid,
    amount,
    cancelled: true,
    recipient
  });
}

module.exports = {
  verifyCancelledCoreLiquidityPaymentDTO
};
