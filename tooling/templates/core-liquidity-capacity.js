"use strict";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function httpError(status, message, code) {
  const error = new Error(message);
  error.status = status;
  if (code) error.code = code;
  return error;
}

function requiredText(value, field, max = 300) {
  const valueText = String(value ?? "").trim();
  if (!valueText || valueText.length > max) throw httpError(400, `${field} is invalid.`);
  return valueText;
}

/**
 * Creates the immutable Mainnet Core payment binding and target-capacity hold
 * in one database transaction through the private SECURITY DEFINER RPC.
 */
async function reserveCoreLiquidityCapacity(supabase, input) {
  if (!supabase || typeof supabase.schema !== "function" || !input || typeof input !== "object") {
    throw httpError(500, "Core liquidity capacity gateway is unavailable.");
  }
  const paymentId = requiredText(input.paymentId, "payment_id", 200);
  const projectId = requiredText(input.projectId, "project_id", 64).toLowerCase();
  const payerPiUid = requiredText(input.payerPiUid, "payer_pi_uid", 200);
  const amount = Number(input.amount);
  const registryId = requiredText(input.registryId, "registry_id", 64).toLowerCase();
  const registryVersion = Number(input.registryVersion);
  const walletAddress = requiredText(input.walletAddress, "wallet_address", 300);
  const metadata = input.metadata ?? {};
  if (!UUID_RE.test(projectId) || !UUID_RE.test(registryId) ||
      !Number.isFinite(amount) || amount <= 0 ||
      !Number.isInteger(registryVersion) || registryVersion <= 0 ||
      !metadata || typeof metadata !== "object" || Array.isArray(metadata)) {
    throw httpError(400, "Core liquidity reservation context is invalid.");
  }

  const { data, error } = await supabase.schema("albukhr_security").rpc("reserve_core_liquidity_capacity_v1", {
    p_payment_id: paymentId,
    p_project_id: projectId,
    p_payer_pi_uid: payerPiUid,
    p_amount: amount,
    p_registry_id: registryId,
    p_registry_version: registryVersion,
    p_wallet_address: walletAddress,
    p_metadata: metadata
  });
  if (error) throw httpError(409, "Core liquidity capacity could not be reserved.", error.code);

  const result = Array.isArray(data) ? data[0] : data;
  if (!result || result.success !== true ||
      String(result.network || "").toLowerCase() !== "mainnet" ||
      String(result.project_id || "").toLowerCase() !== projectId ||
      String(result.payment_id || "") !== paymentId ||
      !UUID_RE.test(String(result.binding_id || "")) ||
      !UUID_RE.test(String(result.capacity_reservation_id || "")) ||
      !["bound", "settled"].includes(String(result.binding_state || "").toLowerCase()) ||
      !["reserved", "settled"].includes(String(result.reservation_state || "").toLowerCase()) ||
      String(result.registry_id || "").toLowerCase() !== registryId ||
      Number(result.registry_version) !== registryVersion ||
      String(result.wallet_address || "") !== walletAddress) {
    throw httpError(502, "Core liquidity capacity RPC returned an invalid binding/reservation contract.");
  }

  return {
    paymentId, projectType: "core", projectId, payerPiUid, amount, action: "add_liquidity",
    registryId, registryVersion, walletAddress,
    state: String(result.binding_state).toLowerCase(),
    transactionId: null,
    capacityReservationId: String(result.capacity_reservation_id).toLowerCase(),
    capacityReservationState: String(result.reservation_state).toLowerCase()
  };
}

module.exports = { reserveCoreLiquidityCapacity };
