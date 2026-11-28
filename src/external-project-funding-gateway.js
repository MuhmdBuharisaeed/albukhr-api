/* ALBUKHR API — External Project Owner Funding Gateway
 * Mainnet-only trusted gateway.
 *
 * Dual proof:
 *   Pi Bearer token -> Pi /v2/me -> canonical pi_uid
 *   Supabase Auth token (JSON body) -> Auth getUser + MFA assurance
 *   -> private SECURITY DEFINER RPCs -> canonical public.users owner
 *
 * No browser-supplied UID, auth UUID, network, owner ID or MFA timestamp is
 * trusted. The API derives them from verified upstream credentials.
 */
"use strict";

const crypto = require("crypto");
const express = require("express");
const rateLimit = require("express-rate-limit");
const { supabase, SUPABASE_URL } = require("./supabase-client");
const { getPioneer } = require("./pi-client");
const {
  parseStepUpMaxAge,
  isValidActiveAuthClaims,
  extractFreshTotpVerification,
  isVerifiedEmailUser,
  isValidChallengeToken
} = require("./external-owner-auth-policy");

const router = express.Router();
const MAINNET = "mainnet";
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const ownerAuthLimiter = rateLimit({
  windowMs: 15 * 60 * 1000,
  limit: 30,
  standardHeaders: "draft-7",
  legacyHeaders: false,
  message: { success: false, network: MAINNET, error: "Too many Owner security requests. Try again later." }
});

function httpError(status, message) {
  const error = new Error(message);
  error.status = status;
  return error;
}

function clean(value) {
  return String(value ?? "").trim();
}

function requireBearer(req) {
  const authorization = clean(req.headers.authorization);
  if (!authorization.toLowerCase().startsWith("bearer ")) {
    throw httpError(401, "Pi authentication token is required.");
  }
  const token = authorization.slice(7).trim();
  if (!token) throw httpError(401, "Pi authentication token is required.");
  return token;
}

async function verifiedPiIdentity(req) {
  let pioneer;
  try {
    pioneer = await getPioneer(requireBearer(req));
  } catch (_) {
    throw httpError(401, "Pi identity verification failed.");
  }
  const piUid = clean(pioneer?.uid);
  if (!piUid) throw httpError(401, "Pi identity verification failed.");
  return Object.freeze({ pi_uid: piUid, network: MAINNET });
}

function applicationId(value) {
  const normalized = clean(value);
  if (!UUID_PATTERN.test(normalized)) throw httpError(400, "Application ID is invalid.");
  return normalized;
}

function requestBody(req) {
  return req.body && typeof req.body === "object" && !Array.isArray(req.body) ? req.body : {};
}

function fundingInput(input) {
  const fieldMap = {
    business_stage: "p_business_stage",
    funding_model: "p_funding_model",
    funding_purpose: "p_funding_purpose",
    declared_existing_asset_base: "p_declared_existing_asset_base",
    declared_existing_liquidity: "p_declared_existing_liquidity",
    funding_window_start: "p_funding_window_start",
    funding_window_end: "p_funding_window_end",
    operating_cycle_days: "p_operating_cycle_days",
    expected_capital_cycle_days: "p_expected_capital_cycle_days",
    required_reserve: "p_required_reserve",
    contingency_reserve: "p_contingency_reserve",
    notes: "p_notes",
    items: "p_items"
  };
  const result = {};
  for (const [clientKey, rpcKey] of Object.entries(fieldMap)) {
    if (Object.prototype.hasOwnProperty.call(input, clientKey)) result[rpcKey] = input[clientKey];
  }
  return result;
}

function rpcFailureStatus(error) {
  switch (String(error?.code || "")) {
    case "42501": return 403;
    case "22023": return 400;
    case "55000": return 409;
    case "23505": return 409;
    case "P0002": return 404;
    default: return 502;
  }
}

async function callTrustedRpc(functionName, args) {
  const { data, error } = await supabase.rpc(functionName, args);
  if (error) {
    const status = rpcFailureStatus(error);
    console.error(`[EXTERNAL FUNDING GATEWAY] ${functionName} failed.`, {
      code: error.code || null
    });
    throw httpError(status, status >= 500
      ? "External Project funding database operation failed."
      : (error.message || "External Project funding request was rejected."));
  }
  const result = Array.isArray(data) ? (data[0] || null) : data;
  if (!result || typeof result !== "object") throw httpError(502, "External Project funding service returned an invalid response.");
  if (result.success === false) throw httpError(409, result.message || "External Project funding request was rejected.");
  return result;
}

async function callOwnerSecurityRpc(functionName, args) {
  const db = supabase.schema("albukhr_security");
  const { data, error } = await db.rpc(functionName, args);
  if (error) {
    const status = rpcFailureStatus(error);
    console.error(`[EXTERNAL OWNER AUTH] ${functionName} failed.`, { code: error.code || null });
    throw httpError(status, status >= 500
      ? "External Owner identity service is temporarily unavailable."
      : (error.message || "External Owner identity request was rejected."));
  }
  const result = Array.isArray(data) ? (data[0] || null) : data;
  if (!result || typeof result !== "object") throw httpError(502, "External Owner identity service returned an invalid response.");
  if (result.success === false) throw httpError(409, result.message || "External Owner identity request was rejected.");
  return result;
}

async function verifiedSupabaseOwner(req) {
  const token = clean(requestBody(req).supabase_access_token);
  if (!token || token.length > 12000) throw httpError(401, "Supabase Owner authentication is required.");

  let verified;
  try {
    verified = await supabase.auth.getUser(token);
  } catch (_) {
    throw httpError(503, "Supabase Owner authentication could not be verified.");
  }
  const user = verified?.data?.user;
  if (verified?.error || !isVerifiedEmailUser(user)) {
    throw httpError(401, "A valid Supabase Auth session with a verified email is required.");
  }

  let claimsResult;
  try {
    claimsResult = await supabase.auth.getClaims(token);
  } catch (_) {
    throw httpError(503, "Owner Auth session claims could not be verified.");
  }
  const claims = claimsResult?.data?.claims;
  if (claimsResult?.error || !isValidActiveAuthClaims(
    claims,
    user.id,
    `${SUPABASE_URL}/auth/v1`,
    Math.floor(Date.now() / 1000)
  )) {
    throw httpError(401, "The Supabase Owner session is invalid, expired or no longer active.");
  }

  let assurance;
  try {
    assurance = await supabase.auth.mfa.getAuthenticatorAssuranceLevel(token);
  } catch (_) {
    throw httpError(503, "Owner MFA assurance could not be verified.");
  }
  if (assurance?.error || !assurance?.data) {
    throw httpError(503, "Owner MFA assurance could not be verified.");
  }

  return Object.freeze({
    auth_user_id: String(user.id),
    auth_session_id: String(claims.session_id),
    assurance: assurance.data
  });
}

function noStore(res) {
  res.set("Cache-Control", "no-store, no-cache, must-revalidate, private");
  res.set("Pragma", "no-cache");
  res.set("Expires", "0");
}

function respond(handler) {
  return async (req, res) => {
    noStore(res);
    try {
      const identity = await verifiedPiIdentity(req);
      const data = await handler(req, identity);
      return res.status(200).json({ success: true, network: MAINNET, data });
    } catch (error) {
      const status = Number(error?.status);
      if (status >= 400 && status < 500) {
        return res.status(status).json({ success: false, network: MAINNET, error: error.message });
      }
      console.error("[EXTERNAL FUNDING GATEWAY] Request failed.", { status: status || null });
      return res.status(502).json({ success: false, network: MAINNET, error: "External Project funding operation failed." });
    }
  };
}

function respondOwner(handler) {
  return async (req, res) => {
    noStore(res);
    try {
      const identity = await verifiedPiIdentity(req);
      const owner = await verifiedSupabaseOwner(req);
      const data = await handler(req, identity, owner);
      return res.status(200).json({ success: true, network: MAINNET, data });
    } catch (error) {
      const status = Number(error?.status);
      if (status >= 400 && status < 500) {
        return res.status(status).json({ success: false, network: MAINNET, error: error.message });
      }
      console.error("[EXTERNAL OWNER AUTH] Request failed.", { status: status || null });
      return res.status(502).json({ success: false, network: MAINNET, error: "External Owner security operation failed." });
    }
  };
}

router.get(
  "/:applicationId/funding-plan",
  respond(async (req, identity) => callTrustedRpc("gateway_get_my_external_funding_plan_trusted", {
    p_pi_uid: identity.pi_uid,
    p_application_id: applicationId(req.params.applicationId)
  }))
);

router.post(
  "/:applicationId/funding-plan",
  respond(async (req, identity) => callTrustedRpc("gateway_save_my_external_funding_plan_trusted", {
    p_pi_uid: identity.pi_uid,
    p_application_id: applicationId(req.params.applicationId),
    ...fundingInput(requestBody(req))
  }))
);

router.post(
  "/:applicationId/owner-auth/status",
  ownerAuthLimiter,
  respondOwner(async (req, identity, owner) => {
    const appId = applicationId(req.params.applicationId);
    const binding = await callOwnerSecurityRpc("get_external_owner_auth_binding_status", {
      p_pi_uid: identity.pi_uid,
      p_auth_user_id: owner.auth_user_id,
      p_auth_session_id: owner.auth_session_id,
      p_application_id: appId
    });
    const maxAge = parseStepUpMaxAge(process.env.ALBUKHR_EXTERNAL_OWNER_STEP_UP_MAX_AGE_SECONDS);
    const fresh = maxAge === null ? null : extractFreshTotpVerification(owner.assurance, Date.now(), maxAge);
    return {
      ...binding,
      assurance_level: String(owner.assurance.currentLevel || "aal1").toLowerCase(),
      next_assurance_level: String(owner.assurance.nextLevel || "aal1").toLowerCase(),
      step_up_policy_configured: maxAge !== null,
      step_up_fresh: Boolean(fresh),
      step_up_age_seconds: fresh ? fresh.ageSeconds : null
    };
  })
);

router.post(
  "/:applicationId/owner-auth/binding/challenge",
  ownerAuthLimiter,
  respondOwner(async (req, identity, owner) => {
    const token = crypto.randomBytes(32).toString("hex");
    const tokenHash = crypto.createHash("sha256").update(token, "utf8").digest("hex");
    const result = await callOwnerSecurityRpc("create_external_owner_auth_binding_challenge", {
      p_pi_uid: identity.pi_uid,
      p_auth_user_id: owner.auth_user_id,
      p_auth_session_id: owner.auth_session_id,
      p_application_id: applicationId(req.params.applicationId),
      p_challenge_hash: tokenHash
    });
    if (result.already_bound === true) return { ...result, challenge_token: null };
    return { ...result, challenge_token: token };
  })
);

router.post(
  "/:applicationId/owner-auth/binding/complete",
  ownerAuthLimiter,
  respondOwner(async (req, identity, owner) => {
    const body = requestBody(req);
    const challengeId = applicationId(body.challenge_id);
    const challengeToken = clean(body.challenge_token);
    if (!isValidChallengeToken(challengeToken)) throw httpError(400, "Owner identity challenge token is invalid.");
    const tokenHash = crypto.createHash("sha256").update(challengeToken, "utf8").digest("hex");
    return callOwnerSecurityRpc("complete_external_owner_auth_binding", {
      p_pi_uid: identity.pi_uid,
      p_auth_user_id: owner.auth_user_id,
      p_auth_session_id: owner.auth_session_id,
      p_application_id: applicationId(req.params.applicationId),
      p_challenge_id: challengeId,
      p_challenge_hash: tokenHash
    });
  })
);

router.post(
  "/:applicationId/funding-plan/submit",
  ownerAuthLimiter,
  respondOwner(async (req, identity, owner) => {
    const maxAge = parseStepUpMaxAge(process.env.ALBUKHR_EXTERNAL_OWNER_STEP_UP_MAX_AGE_SECONDS);
    if (maxAge === null) {
      throw httpError(503, "Owner step-up policy is not configured. Funding submission remains locked.");
    }
    const fresh = extractFreshTotpVerification(owner.assurance, Date.now(), maxAge);
    if (!fresh) throw httpError(403, "Complete a fresh Owner TOTP verification before submitting the funding plan.");
    return callOwnerSecurityRpc("submit_external_project_funding_plan_owner_trusted", {
      p_pi_uid: identity.pi_uid,
      p_auth_user_id: owner.auth_user_id,
      p_auth_session_id: owner.auth_session_id,
      p_application_id: applicationId(req.params.applicationId),
      p_step_up_method: fresh.method,
      p_step_up_verified_at: fresh.verifiedAt,
      p_step_up_max_age_seconds: maxAge
    });
  })
);

module.exports = { externalProjectFundingGatewayRouter: router };
