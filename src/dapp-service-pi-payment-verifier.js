"use strict";

const TXID = /^[a-f0-9]{64}$/i;
const STATUS_FLAGS = [
  "developer_approved",
  "transaction_verified",
  "developer_completed",
  "cancelled",
  "user_cancelled"
];

const clean = (value, limit = 1000) =>
  typeof value === "string"
    ? value.replace(/\0/g, "").trim().slice(0, limit)
    : "";

const obj = value =>
  value && typeof value === "object" && !Array.isArray(value) ? value : {};

function reject(message, status = 400) {
  const error = new Error(message);
  error.status = status;
  throw error;
}

/**
 * Retain the official Pi PaymentDTO fields needed for a durable audit record.
 * The legacy Supabase RPCs consume transaction.txid, transaction.verified,
 * and status.developer_completed; those paths remain unchanged.
 */
function snapshotDappServicePiPayment(payment) {
  const p = obj(payment);
  const transaction = p.transaction && typeof p.transaction === "object" && !Array.isArray(p.transaction)
    ? p.transaction
    : null;

  return {
    identifier: clean(p.identifier, 180),
    user_uid: clean(p.user_uid, 180) || null,
    direction: clean(p.direction, 32) || null,
    amount: Number(p.amount),
    memo: clean(p.memo, 500),
    metadata: obj(p.metadata),
    from_address: clean(p.from_address, 180) || null,
    to_address: clean(p.to_address, 180) || null,
    network: clean(p.network, 80) || null,
    status: obj(p.status),
    transaction: transaction
      ? {
          txid: clean(transaction.txid, 160) || null,
          verified: transaction.verified === true,
          link: clean(transaction._link, 500) || null
        }
      : null
  };
}

/**
 * Validate a Mainnet User-to-App PaymentDTO against the authenticated Pi user,
 * request and accepted quote. `developer_approved` is intentionally not
 * required on the initial approval callback: this API route is responsible
 * for asking Pi to approve it after validation.
 */
function verifyDappServicePiPayment(payment, id, pioneer, request, quote) {
  if (!payment || typeof payment !== "object" || Array.isArray(payment)) {
    reject("Pi Platform returned an invalid payment response.", 502);
  }

  if (!clean(payment.identifier, 180) || payment.identifier !== id) {
    reject("Pi payment identifier does not match the requested payment.", 403);
  }

  const paymentAmount = payment.amount;
  const quoteAmount = Number(quote?.total_amount);
  const quoteVersion = Number(quote?.version_number);
  const metadata = payment.metadata;
  const metadataVersion = Number(obj(metadata).quote_version);

  if (
    typeof paymentAmount !== "number" || !Number.isFinite(paymentAmount) || paymentAmount <= 0 ||
    !Number.isFinite(quoteAmount) || quoteAmount <= 0 ||
    Math.abs(paymentAmount - quoteAmount) >= 0.00000005
  ) {
    reject("Pi payment amount does not match the accepted quote.", 403);
  }

  if (payment.network !== "Pi Network") {
    reject("Only Pi Network Mainnet payments are accepted.", 403);
  }

  if (payment.direction !== "user_to_app") {
    reject("Payment is not a User-to-App Pi payment.", 403);
  }

  const expectedUid = clean(pioneer?.uid, 180);
  if (!expectedUid || typeof payment.user_uid !== "string" || payment.user_uid !== expectedUid) {
    reject("Pi payment sender does not match the authenticated applicant.", 403);
  }

  if (!metadata || typeof metadata !== "object" || Array.isArray(metadata)) {
    reject("Pi payment metadata is missing or invalid.", 403);
  }

  if (
    metadata.service !== "albukhr_dapp_service_v1" ||
    metadata.network !== "mainnet" ||
    String(metadata.request_id || "") !== String(request?.id || "") ||
    String(metadata.quote_id || "") !== String(quote?.id || "") ||
    String(metadata.applicant_pi_uid || "") !== expectedUid
  ) {
    reject("Pi payment metadata does not match the Mainnet request and accepted quote.", 403);
  }

  if (
    !Number.isFinite(metadataVersion) ||
    !Number.isFinite(quoteVersion) ||
    metadataVersion !== quoteVersion
  ) {
    reject("Pi payment quote version does not match the accepted quote.", 403);
  }

  const status = payment.status;
  if (!status || typeof status !== "object" || Array.isArray(status)) {
    reject("Pi payment status flags are missing or invalid.", 502);
  }

  for (const key of STATUS_FLAGS) {
    if (typeof status[key] !== "boolean") {
      reject(`Pi payment status flag '${key}' is missing or invalid.`, 502);
    }
  }

  if (status.cancelled === true || status.user_cancelled === true) {
    reject("Pi payment was cancelled.", 409);
  }

  // A DTO claiming completion must also prove the verified chain transaction.
  // Before completion, transaction/to_address can legitimately be unavailable.
  if (status.developer_completed === true) {
    const transaction = payment.transaction;
    const txid = clean(transaction?.txid, 160);

    if (status.developer_approved !== true) {
      reject("Completed Pi payment is missing server approval.", 409);
    }
    if (
      status.transaction_verified !== true ||
      !transaction ||
      transaction.verified !== true ||
      !TXID.test(txid)
    ) {
      reject("Completed Pi payment does not have a verified blockchain transaction.", 409);
    }
    if (!clean(payment.to_address, 180)) {
      reject("Completed Pi payment is missing its recipient address.", 409);
    }
  }

  return snapshotDappServicePiPayment(payment);
}

module.exports = {
  snapshotDappServicePiPayment,
  verifyDappServicePiPayment
};
