"use strict";

const SCHEMA = "albukhr_security";
const MAINNET = "mainnet";
const ASSET_CODE = "PI";
const PURPOSE_CODE = "pi_u2a_receiving";

function httpError(status, message, code) {
  const error = new Error(message);
  error.status = status;
  if (code) error.code = code;
  return error;
}

function clean(value, field, max = 200) {
  const result = String(value ?? "").trim();
  if (!result || result.length > max) throw httpError(400, `${field} is invalid.`);
  return result;
}

function validateInput(input) {
  if (!input || typeof input !== "object" || Array.isArray(input)) {
    throw httpError(400, "Mainnet payment binding context is required.");
  }
  const result = {
    paymentId: clean(input.paymentId, "payment_id"),
    projectType: clean(input.projectType, "project_type", 20).toLowerCase(),
    projectId: clean(input.projectId, "project_id", 64).toLowerCase(),
    payerPiUid: clean(input.payerPiUid, "payer_pi_uid"),
    amount: Number(input.amount),
    action: clean(input.action, "action", 100)
  };
  if (!Number.isFinite(result.amount) || result.amount <= 0) {
    throw httpError(400, "Mainnet payment binding amount is invalid.");
  }
  return result;
}

function schemaClient(supabase) {
  if (!supabase || typeof supabase.schema !== "function") {
    throw httpError(500, "Supabase service client cannot access the receiving-wallet security schema.");
  }
  return supabase.schema(SCHEMA);
}

function mapError(error, operation) {
  if (!error) return null;
  const code = String(error.code || "");
  const message = String(error.message || "");
  if (code === "P0002" && operation === "resolve") {
    return httpError(409, "No active Mainnet Pi U2A receiving wallet is registered.", code);
  }
  if (code === "P0002" && operation === "lookup" && message.includes("A matching Mainnet payment-to-wallet binding was not found.")) {
    return null;
  }
  if (code === "23505") return httpError(409, "Pi payment is already bound to different Mainnet payment data.", code);
  if (code === "42501") return httpError(403, "Mainnet receiving-wallet binding authorization failed.", code);
  if (code === "22023") return httpError(400, "Mainnet receiving-wallet binding input is invalid.", code);
  return httpError(502, `Mainnet receiving-wallet ${operation} failed.`, code || undefined);
}

function normalizeRegistry(data) {
  if (!data || typeof data !== "object" || Array.isArray(data) || data.success !== true ||
      String(data.network || "").toLowerCase() !== MAINNET ||
      String(data.asset_code || "").toUpperCase() !== ASSET_CODE ||
      String(data.purpose_code || "") !== PURPOSE_CODE ||
      String(data.status || "").toLowerCase() !== "active") {
    throw httpError(502, "Mainnet receiving-wallet resolver returned an invalid response.");
  }
  const registryId = clean(data.registry_id, "registry_id", 64).toLowerCase();
  const walletAddress = clean(data.wallet_address, "wallet_address", 128);
  const registryVersion = Number(data.version_number);
  if (!Number.isInteger(registryVersion) || registryVersion <= 0) {
    throw httpError(502, "Mainnet receiving-wallet resolver returned an invalid registry version.");
  }
  return { registryId, registryVersion, walletAddress };
}

function normalizeBinding(data, expected) {
  if (!data || typeof data !== "object" || Array.isArray(data) || data.success !== true ||
      String(data.network || "").toLowerCase() !== MAINNET ||
      String(data.payment_id || "") !== expected.paymentId ||
      String(data.project_type || "").toLowerCase() !== expected.projectType ||
      String(data.project_id || "").toLowerCase() !== expected.projectId ||
      String(data.payer_pi_uid || "") !== expected.payerPiUid ||
      Number(data.amount) !== expected.amount || String(data.action || "") !== expected.action ||
      !["bound", "settled"].includes(String(data.state || "").toLowerCase())) {
    throw httpError(502, "Mainnet payment binding lookup returned mismatched payment data.");
  }
  const registryVersion = Number(data.registry_version);
  if (!Number.isInteger(registryVersion) || registryVersion <= 0) {
    throw httpError(502, "Mainnet payment binding returned an invalid registry version.");
  }
  return {
    paymentId: expected.paymentId,
    projectType: expected.projectType,
    projectId: expected.projectId,
    payerPiUid: expected.payerPiUid,
    amount: expected.amount,
    action: expected.action,
    registryId: clean(data.registry_id, "registry_id", 64).toLowerCase(),
    registryVersion,
    walletAddress: clean(data.wallet_address, "wallet_address", 128),
    state: String(data.state).toLowerCase(),
    transactionId: String(data.transaction_id || "").trim() || null
  };
}

async function resolveMainnetReceivingWallet(supabase) {
  const { data, error } = await schemaClient(supabase).rpc("resolve_global_receiving_wallet_service_v1");
  const mapped = mapError(error, "resolve");
  if (mapped) throw mapped;
  return normalizeRegistry(data);
}

async function bindMainnetReceivingWalletPayment(supabase, input) {
  const expected = validateInput(input);
  if (!["core", "internal", "external"].includes(expected.projectType)) {
    throw httpError(400, "project_type is not supported for Mainnet wallet binding.");
  }
  const registryId = clean(input.registryId, "registry_id", 64).toLowerCase();
  const registryVersion = Number(input.registryVersion);
  const walletAddress = clean(input.walletAddress, "wallet_address", 128);
  if (!Number.isInteger(registryVersion) || registryVersion <= 0) throw httpError(400, "registry_version is invalid.");
  const metadata = input.metadata ?? {};
  if (!metadata || typeof metadata !== "object" || Array.isArray(metadata)) throw httpError(400, "binding metadata must be a JSON object.");
  const { data, error } = await schemaClient(supabase).rpc("bind_global_receiving_wallet_payment_v1", {
    p_payment_id: expected.paymentId,
    p_project_type: expected.projectType,
    p_project_id: expected.projectId,
    p_payer_pi_uid: expected.payerPiUid,
    p_amount: expected.amount,
    p_action: expected.action,
    p_registry_id: registryId,
    p_registry_version: registryVersion,
    p_wallet_address: walletAddress,
    p_metadata: metadata
  });
  const mapped = mapError(error, "bind");
  if (mapped) throw mapped;
  const result = normalizeBinding(data, expected);
  if (result.registryId !== registryId || result.registryVersion !== registryVersion || result.walletAddress !== walletAddress) {
    throw httpError(502, "Mainnet payment binding response does not match the requested registry version.");
  }
  return result;
}

async function getMainnetReceivingWalletPaymentBinding(supabase, input) {
  const expected = validateInput(input);
  const { data, error } = await schemaClient(supabase).rpc("get_global_receiving_wallet_payment_binding_v1", {
    p_payment_id: expected.paymentId,
    p_project_type: expected.projectType,
    p_project_id: expected.projectId,
    p_payer_pi_uid: expected.payerPiUid,
    p_amount: expected.amount,
    p_action: expected.action
  });
  const mapped = mapError(error, "lookup");
  if (error && !mapped) return null;
  if (mapped) throw mapped;
  return normalizeBinding(data, expected);
}

/* Strict DTO contract for Internal Liquidity, whose metadata has no staking duration or term version. */
function verifyMainnetU2APaymentDTO(payment, expected = {}) {
  if (!payment || typeof payment !== "object" || Array.isArray(payment)) throw httpError(502, "Pi Platform returned an invalid payment response.");
  if (clean(payment.identifier, "payment.identifier", 200) !== clean(expected.paymentId, "payment_id", 200)) throw httpError(403, "Pi payment identifier does not match the requested payment.");
  if (Number(payment.amount) !== Number(expected.amount)) throw httpError(400, "Pi payment amount does not match the requested amount.");
  if (String(payment.network || "").trim().toLowerCase() !== "pi network") throw httpError(403, "Only Mainnet Pi Network payments are accepted.");
  if (String(payment.direction || "").trim().toLowerCase() !== "user_to_app") throw httpError(403, "Payment is not a User-to-App Pi payment.");
  if (clean(payment.user_uid, "payment.user_uid", 200) !== clean(expected.piUid, "pi_uid", 200)) throw httpError(403, "Pi payment sender does not match the authenticated Pi account.");

  const metadata = payment.metadata;
  if (!metadata || typeof metadata !== "object" || Array.isArray(metadata)) throw httpError(403, "Pi payment metadata is missing or invalid.");
  if (String(metadata.network || "").trim().toLowerCase() !== MAINNET) throw httpError(403, "Only Mainnet payment metadata is accepted.");
  if (String(metadata.action || "").trim() !== String(expected.action || "")) throw httpError(403, "Unsupported Pi payment action.");
  if (String(metadata.project_code || "").trim() !== String(expected.projectCode || "")) throw httpError(403, "Pi payment project does not match the requested project.");

  const status = payment.status;
  if (!status || typeof status !== "object" || Array.isArray(status)) throw httpError(502, "Pi payment status flags are missing or invalid.");
  for (const key of ["developer_approved", "transaction_verified", "developer_completed", "cancelled", "user_cancelled"]) {
    if (typeof status[key] !== "boolean") throw httpError(502, `Pi payment status flag '${key}' is missing or invalid.`);
  }
  if (status.cancelled || status.user_cancelled) throw httpError(409, "Pi payment was cancelled.");

  const walletAddress = clean(expected.walletAddress, "receiving_wallet", 128);
  const recipient = String(payment.to_address ?? "").trim();
  const recipientRequired = expected.requireRecipient !== false || status.developer_completed === true || expected.requireCompleted === true;
  if (!recipient && recipientRequired) throw httpError(403, "Pi payment recipient is missing.");
  if (recipient && recipient !== walletAddress) throw httpError(403, "Pi payment recipient does not match the bound Mainnet receiving wallet.");

  const state = status.developer_completed ? "completed" : status.developer_approved ? "approved" : "pending";
  if (expected.requireApproved === true && status.developer_approved !== true) throw httpError(409, "Pi payment has not been approved by the server.");
  let transactionId = "";
  const requireCompleted = expected.requireCompleted === true || status.developer_completed === true;
  if (requireCompleted) {
    const transaction = payment.transaction;
    transactionId = String(transaction?.txid || "").trim();
    if (status.developer_completed !== true) throw httpError(409, "Pi payment is not marked completed by Pi Platform.");
    if (status.transaction_verified !== true || !transaction || transaction.verified !== true) throw httpError(409, "Pi blockchain transaction has not been verified.");
    if (!transactionId) throw httpError(409, "Verified Pi payment has no transaction ID.");
    if (expected.txid && transactionId !== String(expected.txid).trim()) throw httpError(403, "Pi transaction ID does not match the submitted transaction.");
  }
  return { status: state, recipient, senderUid: String(payment.user_uid), transactionId };
}

module.exports = {
  resolveMainnetReceivingWallet,
  bindMainnetReceivingWalletPayment,
  getMainnetReceivingWalletPaymentBinding,
  verifyMainnetU2APaymentDTO
};
