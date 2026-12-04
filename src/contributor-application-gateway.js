/* ALBUKHR API — Contributor Form One gateway. Mainnet only. */
"use strict";

const crypto = require("crypto");
const express = require("express");
const rateLimit = require("express-rate-limit");
const { getPioneer } = require("./pi-client");
const { supabase } = require("./supabase-client");

const router = express.Router();
const MAINNET = "mainnet";
const PRIVACY_VERSION = "contributor_application_privacy_v2";
const ALLOWED_AREAS = new Set([
  "technology", "security", "business", "research", "design",
  "finance", "operations", "community", "agriculture", "legal"
]);
const WALLET_ADDRESS_PATTERN = /^G[A-Z2-7]{55}$/;
const E164_PHONE_PATTERN = /^\+[1-9]\d{7,14}$/;

const submitLimiter = rateLimit({
  windowMs: 15 * 60 * 1000,
  limit: 5,
  standardHeaders: "draft-7",
  legacyHeaders: false,
  message: { success: false, network: MAINNET, error: "Too many application attempts. Please try again later." }
});
const statusLimiter = rateLimit({
  windowMs: 60 * 1000,
  limit: 20,
  standardHeaders: "draft-7",
  legacyHeaders: false,
  message: { success: false, network: MAINNET, error: "Too many status requests. Please try again shortly." }
});
const restoreLimiter = rateLimit({
  windowMs: 15 * 60 * 1000,
  limit: 5,
  standardHeaders: "draft-7",
  legacyHeaders: false,
  message: { success: false, network: MAINNET, error: "Too many application restoration attempts. Please try again later." }
});

function httpError(status, message) {
  const error = new Error(message);
  error.status = status;
  return error;
}
function requestBody(req) {
  return req.body && typeof req.body === "object" && !Array.isArray(req.body) ? req.body : {};
}
function requiredText(value, field, min, max) {
  const text = String(value ?? "").trim();
  if (text.length < min || text.length > max) throw httpError(400, `${field} must be ${min}–${max} characters.`);
  return text;
}
function normalizeAreas(value) {
  if (!Array.isArray(value)) throw httpError(400, "Select between 1 and 5 contribution areas.");
  const areas = [...new Set(value.map((item) => String(item ?? "").trim().toLowerCase()).filter(Boolean))];
  if (areas.length < 1 || areas.length > 5 || areas.some((item) => !ALLOWED_AREAS.has(item))) {
    throw httpError(400, "Choose between 1 and 5 valid contribution areas.");
  }
  return areas;
}
function normalizeWalletAddress(value) {
  const address = String(value ?? "").trim().toUpperCase();
  if (!WALLET_ADDRESS_PATTERN.test(address)) {
    throw httpError(400, "Enter a valid 56-character Pi Mainnet public wallet address beginning with G.");
  }
  return address;
}
function normalizePhoneNumber(value) {
  const phone = String(value ?? "").trim().replace(/[\s().-]/g, "");
  if (!E164_PHONE_PATTERN.test(phone)) {
    throw httpError(400, "Enter a phone number in international E.164 format, e.g. +2348012345678.");
  }
  return phone;
}
function requireBearer(req) {
  const authorization = String(req.headers.authorization || "").trim();
  if (!authorization.toLowerCase().startsWith("bearer ")) throw httpError(401, "Pi authentication is required.");
  const token = authorization.slice(7).trim();
  if (!token || token.length > 4096) throw httpError(401, "Pi authentication token is invalid.");
  return token;
}
async function verifyPiIdentity(req) {
  let pioneer;
  try {
    pioneer = await getPioneer(requireBearer(req));
  } catch (error) {
    console.warn("[CONTRIBUTOR APPLICATION] Pi token verification failed.", { status: error?.status, code: error?.code });
    throw httpError(401, "Pi Mainnet identity could not be verified.");
  }
  const piUid = String(pioneer?.uid || "").trim();
  if (!piUid || piUid.length > 200) throw httpError(401, "Verified Pi identity is unavailable.");
  const walletAddress = String(pioneer?.wallet_address || "").trim().toUpperCase();
  if (walletAddress && !WALLET_ADDRESS_PATTERN.test(walletAddress)) {
    throw httpError(401, "Pi returned an invalid public wallet address.");
  }
  return {
    pi_uid: piUid,
    username: pioneer?.username ? String(pioneer.username).trim() : null,
    wallet_address: walletAddress || null
  };
}
async function callRpc(name, params) {
  const result = await supabase.schema("albukhr_security").rpc(name, params);
  if (result?.error) {
    const error = new Error(result.error.message || `Database function ${name} failed.`);
    error.code = result.error.code;
    error.details = result.error.details;
    throw error;
  }
  return result?.data;
}
function sendError(res, error, genericMessage) {
  const status = Number(error?.status);
  if (status >= 400 && status < 500) return res.status(status).json({ success: false, network: MAINNET, error: error.message });
  if (error?.code === "23505") {
    return res.status(409).json({
      success: false,
      network: MAINNET,
      error: "An application for this Pi Mainnet wallet is already on record. A new application may be submitted only after the latest application has been rejected."
    });
  }
  console.error("[CONTRIBUTOR APPLICATION] Gateway failed.", { code: error?.code, message: error?.message });
  return res.status(502).json({ success: false, network: MAINNET, error: genericMessage });
}

// Pi authentication is intentionally deferred until the applicant opens a
// one-time invitation in Pi Browser. Form One collects public wallet and full profile.
router.post("/api/contributor/applications", submitLimiter, async (req, res) => {
  try {
    const input = requestBody(req);
    const fullName = requiredText(input.full_name, "Full name", 2, 120);
    const email = requiredText(input.contact_email, "Contact email", 5, 254).toLowerCase();
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) throw httpError(400, "Enter a valid contact email address.");
    const phoneNumber = normalizePhoneNumber(input.phone_number);
    const walletAddress = normalizeWalletAddress(input.pi_wallet_address);
    const country = requiredText(input.country, "Country", 2, 100);
    const stateRegion = requiredText(input.state_region, "State / Province / Region", 2, 120);
    const localGovernmentDistrict = requiredText(input.local_government_district, "Local Government / District", 2, 120);
    const cityTown = requiredText(input.city_town, "City / Town", 2, 120);
    const areaNeighborhood = requiredText(input.area_neighborhood, "Area / Neighborhood", 2, 160);
    const occupation = requiredText(input.occupation, "Occupation", 2, 120);
    const primaryExpertise = requiredText(input.primary_expertise, "Primary expertise", 2, 120);
    const experience = requiredText(input.experience_summary, "Relevant experience", 50, 2000);
    const statement = requiredText(input.contribution_statement, "Contribution statement", 50, 2000);
    const areas = normalizeAreas(input.contribution_areas);
    const privacyVersion = String(input.privacy_version || "").trim();
    if (privacyVersion !== PRIVACY_VERSION || input.privacy_consent !== true) {
      throw httpError(400, "The current application privacy notice must be accepted.");
    }

    // The token is random and one-time per application record. Only its SHA-256
    // hash is written to Supabase; the raw token is returned once to the applicant.
    const statusLookupToken = crypto.randomBytes(32).toString("hex");
    const statusLookupTokenHash = crypto.createHash("sha256").update(statusLookupToken, "utf8").digest("hex");
    const application = {
      full_name: fullName,
      contact_email: email,
      phone_number: phoneNumber,
      pi_wallet_address: walletAddress,
      country,
      state_region: stateRegion,
      local_government_district: localGovernmentDistrict,
      city_town: cityTown,
      area_neighborhood: areaNeighborhood,
      occupation,
      primary_expertise: primaryExpertise,
      experience_summary: experience,
      contribution_areas: areas,
      contribution_statement: statement,
      privacy_version: privacyVersion,
      privacy_consent: true
    };
    const data = await callRpc("gateway_submit_contributor_preapplication_with_status_token", {
      p_application: application,
      p_status_lookup_token_hash: statusLookupTokenHash
    });

    if (data?.success !== true || !data?.application) {
      const message = data?.code === "duplicate_application"
        ? "An application for this Pi Mainnet wallet is already on record. A new application may be submitted only after the latest application has been rejected."
        : String(data?.message || "Contributor application could not be submitted.");
      return res.status(data?.code === "duplicate_application" ? 409 : 400).json({ success: false, network: MAINNET, error: message });
    }
    return res.status(201).json({ success: true, network: MAINNET, data, status_lookup_token: statusLookupToken });
  } catch (error) {
    return sendError(res, error, "Contributor application service is temporarily unavailable.");
  }
});

// Legacy status restoration: validates the same contact email + public wallet
// pair, returns only reference/status, and rotates the applicant-held status token.
router.post("/api/contributor/application/restore", restoreLimiter, async (req, res) => {
  try {
    const input = requestBody(req);
    const email = requiredText(input.contact_email, "Contact email", 5, 254).toLowerCase();
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
      throw httpError(400, "Enter the contact email used in the application.");
    }
    const walletAddress = normalizeWalletAddress(input.pi_wallet_address);
    const token = crypto.randomBytes(32).toString("hex");
    const tokenHash = crypto.createHash("sha256").update(token, "utf8").digest("hex");
    const data = await callRpc("gateway_restore_contributor_application_status", {
      p_contact_email: email,
      p_pi_wallet_address: walletAddress,
      p_status_lookup_token_hash: tokenHash
    });
    if (data?.success !== true || !data?.application) {
      return res.status(404).json({ success: false, network: MAINNET, error: data?.message || "Application status could not be restored." });
    }
    return res.status(200).json({ success: true, network: MAINNET, data, status_lookup_token: token });
  } catch (error) {
    return sendError(res, error, "Contributor application restore service is temporarily unavailable.");
  }
});

// Opaque token lookup for status restoration after ordinary refresh.
router.post("/api/contributor/application/lookup", statusLimiter, async (req, res) => {
  try {
    const input = requestBody(req);
    const token = String(input.status_lookup_token ?? "").trim();
    if (!/^[0-9a-f]{64}$/.test(token)) throw httpError(400, "Application status token is invalid.");
    const tokenHash = crypto.createHash("sha256").update(token, "utf8").digest("hex");
    const data = await callRpc("gateway_get_contributor_application_status", {
      p_status_lookup_token_hash: tokenHash
    });
    if (data?.success !== true || !data?.application) {
      return res.status(404).json({ success: false, network: MAINNET, error: data?.message || "Application status could not be restored." });
    }
    return res.status(200).json({ success: true, network: MAINNET, data });
  } catch (error) {
    return sendError(res, error, "Contributor application status service is temporarily unavailable.");
  }
});

// The authenticated legacy status endpoint remains available for older flows.
router.get("/api/contributor/application/status", statusLimiter, async (req, res) => {
  try {
    const identity = await verifyPiIdentity(req);
    const data = await callRpc("gateway_get_my_contributor_application", { p_pi_uid: identity.pi_uid });
    if (data?.success !== true) {
      return res.status(400).json({ success: false, network: MAINNET, error: data?.message || "Application status could not be loaded." });
    }
    return res.status(200).json({ success: true, network: MAINNET, data });
  } catch (error) {
    return sendError(res, error, "Contributor application status service is temporarily unavailable.");
  }
});

// Keep the email-bound legacy invitation path and bind new application
// invitations to the Pi-authenticated wallet. This guard is unchanged in scope.
router.use(async (req, res, next) => {
  const protectedPaths = new Set([
    "/api/contributor/bootstrap",
    "/api/contributor/consent",
    "/api/contributor/accept"
  ]);
  if (req.method !== "POST" || !protectedPaths.has(req.path)) return next();
  try {
    const identity = await verifyPiIdentity(req);
    const input = requestBody(req);
    const token = String(input.invitation_token ?? input.p_invitation_token ?? "").trim();
    if (!token || token.length > 1024) throw httpError(400, "A valid Contributor invitation token is required.");
    const data = await callRpc("gateway_assert_contributor_invitation_identity", {
      p_pi_uid: identity.pi_uid,
      p_invitation_token: token,
      p_wallet_address: identity.wallet_address
    });
    if (data?.success !== true) {
      return res.status(403).json({ success: false, network: MAINNET, error: data?.message || "Contributor invitation identity binding failed." });
    }
    return next();
  } catch (error) {
    return sendError(res, error, "Contributor invitation identity could not be verified.");
  }
});

module.exports = { contributorApplicationGatewayRouter: router };
