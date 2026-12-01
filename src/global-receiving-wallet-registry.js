"use strict";

const MAINNET = "mainnet";
const PI_ASSET = "PI";
const U2A_PURPOSE = "pi_u2a_receiving";
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function serviceError(status, code, message) {
  const error = new Error(message);
  error.status = status;
  error.code = code;
  return error;
}

function clean(value) {
  return String(value ?? "").trim();
}

function unwrapRpc(data) {
  return Array.isArray(data) ? (data[0] ?? null) : data;
}

function assertClient(client) {
  if (!client || typeof client.rpc !== "function") {
    throw serviceError(503, "SUPABASE_UNAVAILABLE", "ALBUKHR trusted database client is unavailable.");
  }
}

function normalizeWalletRecord(value) {
  const row = unwrapRpc(value);
  const registryId = clean(row?.registry_id || row?.id).toLowerCase();
  const walletAddress = clean(row?.wallet_address);
  const versionNumber = Number(row?.version_number);
  const network = clean(row?.network).toLowerCase();
  const assetCode = clean(row?.asset_code || PI_ASSET).toUpperCase();
  const purposeCode = clean(row?.purpose_code || U2A_PURPOSE);
  const status = clean(row?.status).toLowerCase();

  if (
    !row || row.success === false || network !== MAINNET ||
    assetCode !== PI_ASSET || purposeCode !== U2A_PURPOSE || status !== "active" ||
    !UUID_PATTERN.test(registryId) || !walletAddress ||
    !Number.isSafeInteger(versionNumber) || versionNumber < 1
  ) {
    throw serviceError(
      503,
      "GLOBAL_RECEIVING_WALLET_NOT_READY",
      "A verified active Mainnet global Pi U2A receiving wallet is not available."
    );
  }

  return Object.freeze({
    network: MAINNET,
    asset_code: PI_ASSET,
    purpose_code: U2A_PURPOSE,
    registry_id: registryId,
    wallet_address: walletAddress,
    version_number: versionNumber,
    status: "active"
  });
}

async function resolveActiveGlobalReceivingWallet(supabase) {
  assertClient(supabase);
  let result;
  try {
    result = await supabase.rpc("resolve_global_receiving_wallet_service_v1");
  } catch (_error) {
    throw serviceError(503, "GLOBAL_RECEIVING_WALLET_LOOKUP_FAILED", "Global receiving-wallet lookup is unavailable.");
  }
  if (result?.error) {
    const code = clean(result.error.code);
    if (code === "P0002" || code === "42501") {
      throw serviceError(503, "GLOBAL_RECEIVING_WALLET_NOT_READY", "A verified active Mainnet global Pi U2A receiving wallet is not available.");
    }
    throw serviceError(502, "GLOBAL_RECEIVING_WALLET_LOOKUP_FAILED", "Global receiving-wallet lookup failed.");
  }
  return normalizeWalletRecord(result?.data);
}

function validateBindingInput(input) {
  const value = input && typeof input === "object" ? input : {};
  const paymentId = clean(value.paymentId);
  const projectType = clean(value.projectType).toLowerCase();
  const projectId = clean(value.projectId).toLowerCase();
  const piUid = clean(value.piUid);
  const action = clean(value.action).toLowerCase();
  const amount = Number(value.amount);

  if (!paymentId || paymentId.length > 200) throw serviceError(400, "PAYMENT_ID_INVALID", "Pi payment ID is required.");
  if (!["core", "internal", "external"].includes(projectType)) throw serviceError(400, "PROJECT_TYPE_INVALID", "A supported Mainnet project type is required.");
  if (!UUID_PATTERN.test(projectId)) throw serviceError(400, "PROJECT_ID_INVALID", "A valid Mainnet project ID is required.");
  if (!piUid || piUid.length > 200) throw serviceError(400, "PI_UID_INVALID", "Verified Pi UID is required.");
  if (!action || action.length > 100) throw serviceError(400, "PAYMENT_ACTION_INVALID", "Payment action is required.");
  if (!Number.isFinite(amount) || amount <= 0 || amount > 1_000_000_000) throw serviceError(400, "PAYMENT_AMOUNT_INVALID", "A valid positive Pi amount is required.");

  return { paymentId, projectType, projectId, piUid, action, amount };
}

async function bindGlobalReceivingWalletPayment(supabase, input, wallet) {
  assertClient(supabase);
  const binding = validateBindingInput(input);
  const registry = normalizeWalletRecord(wallet);
  let result;
  try {
    result = await supabase.rpc("bind_global_receiving_wallet_payment_v1", {
      p_payment_id: binding.paymentId,
      p_project_type: binding.projectType,
      p_project_id: binding.projectId,
      p_payer_pi_uid: binding.piUid,
      p_amount: binding.amount,
      p_action: binding.action,
      p_registry_id: registry.registry_id,
      p_registry_version: registry.version_number,
      p_wallet_address: registry.wallet_address,
      p_metadata: { source: "albukhr-api", network: MAINNET, purpose_code: U2A_PURPOSE }
    });
  } catch (_error) {
    throw serviceError(502, "GLOBAL_RECEIVING_WALLET_BIND_FAILED", "Pi payment could not be bound to the verified global receiving wallet.");
  }
  if (result?.error) {
    const status = result.error.code === "23505" ? 409 : result.error.code === "42501" ? 403 : 502;
    throw serviceError(status, "GLOBAL_RECEIVING_WALLET_BIND_FAILED", "Pi payment could not be bound to the verified global receiving wallet.");
  }
  const row = unwrapRpc(result?.data);
  if (!row || row.success === false || clean(row.payment_id) !== binding.paymentId || clean(row.wallet_address) !== registry.wallet_address || Number(row.registry_version) !== registry.version_number) {
    throw serviceError(502, "GLOBAL_RECEIVING_WALLET_BIND_INVALID", "The payment binding response was invalid.");
  }
  return row;
}

async function getGlobalReceivingWalletPaymentBinding(supabase, input) {
  assertClient(supabase);
  const binding = validateBindingInput(input);
  let result;
  try {
    result = await supabase.rpc("get_global_receiving_wallet_payment_binding_v1", {
      p_payment_id: binding.paymentId,
      p_project_type: binding.projectType,
      p_project_id: binding.projectId,
      p_payer_pi_uid: binding.piUid,
      p_amount: binding.amount,
      p_action: binding.action
    });
  } catch (_error) {
    throw serviceError(502, "GLOBAL_RECEIVING_WALLET_BINDING_LOOKUP_FAILED", "The payment's receiving-wallet binding could not be loaded.");
  }
  if (result?.error) {
    const status = result.error.code === "P0002" ? 409 : result.error.code === "42501" ? 403 : 502;
    throw serviceError(status, "GLOBAL_RECEIVING_WALLET_BINDING_NOT_FOUND", "A matching Mainnet receiving-wallet payment binding was not found.");
  }
  const row = unwrapRpc(result?.data);
  const registryId = clean(row?.registry_id).toLowerCase();
  const walletAddress = clean(row?.wallet_address);
  const registryVersion = Number(row?.registry_version);
  if (!row || row.success === false || clean(row.payment_id) !== binding.paymentId || !UUID_PATTERN.test(registryId) || !walletAddress || !Number.isSafeInteger(registryVersion) || registryVersion < 1) {
    throw serviceError(502, "GLOBAL_RECEIVING_WALLET_BINDING_INVALID", "The stored payment binding is incomplete or invalid.");
  }
  return Object.freeze({
    payment_id: binding.paymentId,
    project_type: binding.projectType,
    project_id: binding.projectId,
    payer_pi_uid: binding.piUid,
    amount: binding.amount,
    action: binding.action,
    network: MAINNET,
    registry_id: registryId,
    registry_version: registryVersion,
    wallet_address: walletAddress,
    state: clean(row.state).toLowerCase()
  });
}

function assertPaymentMatchesGlobalReceivingBinding(payment, binding) {
  if (!payment || typeof payment !== "object" || Array.isArray(payment)) {
    throw serviceError(502, "PI_PAYMENT_DTO_INVALID", "Pi Platform returned an invalid payment response.");
  }
  if (clean(payment.identifier) !== clean(binding?.payment_id)) {
    throw serviceError(403, "PI_PAYMENT_ID_MISMATCH", "Pi payment identifier does not match the stored receiving-wallet binding.");
  }
  if (clean(payment.network).toLowerCase() !== "pi network" || clean(payment.direction).toLowerCase() !== "user_to_app") {
    throw serviceError(403, "PI_PAYMENT_DIRECTION_OR_NETWORK_INVALID", "Only Mainnet Pi User-to-App payments are accepted.");
  }
  if (clean(payment.to_address) !== clean(binding?.wallet_address)) {
    throw serviceError(403, "PI_PAYMENT_RECIPIENT_MISMATCH", "Pi payment recipient does not match the receiving wallet bound at approval.");
  }
  if (clean(payment.user_uid) !== clean(binding?.payer_pi_uid)) {
    throw serviceError(403, "PI_PAYMENT_SENDER_MISMATCH", "Pi payment sender does not match the receiving-wallet payment binding.");
  }
  if (Number(payment.amount) !== Number(binding?.amount)) {
    throw serviceError(400, "PI_PAYMENT_AMOUNT_MISMATCH", "Pi payment amount does not match the receiving-wallet payment binding.");
  }
  return true;
}

module.exports = {
  MAINNET,
  PI_ASSET,
  U2A_PURPOSE,
  resolveActiveGlobalReceivingWallet,
  bindGlobalReceivingWalletPayment,
  getGlobalReceivingWalletPaymentBinding,
  assertPaymentMatchesGlobalReceivingBinding,
  validateBindingInput
};
