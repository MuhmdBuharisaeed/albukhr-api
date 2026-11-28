"use strict";


const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function isValidActiveAuthClaims(claims, userId, expectedIssuer, nowSeconds) {
  if (!claims || typeof claims !== "object" || !userId || !expectedIssuer || !Number.isFinite(nowSeconds)) return false;
  const audience = Array.isArray(claims.aud) ? claims.aud : [claims.aud];
  const expiry = Number(claims.exp);
  const issuedAt = Number(claims.iat);
  return claims.sub === String(userId) &&
    String(claims.role || "").toLowerCase() === "authenticated" &&
    audience.includes("authenticated") &&
    String(claims.iss || "") === String(expectedIssuer) &&
    claims.is_anonymous !== true &&
    UUID_PATTERN.test(String(claims.session_id || "")) &&
    Number.isFinite(expiry) && expiry > nowSeconds &&
    Number.isFinite(issuedAt) && issuedAt > 0 && issuedAt <= nowSeconds + 30;
}

function parseStepUpMaxAge(value) {
  const raw = String(value == null ? "" : value).trim();
  if (!/^\d+$/.test(raw)) return null;
  const seconds = Number(raw);
  if (!Number.isSafeInteger(seconds) || seconds < 60 || seconds > 900) return null;
  return seconds;
}

function extractFreshTotpVerification(assurance, nowMs, maxAgeSeconds) {
  const data = assurance && assurance.data ? assurance.data : assurance;
  if (!data || String(data.currentLevel || "").toLowerCase() !== "aal2") return null;
  if (!Number.isFinite(nowMs) || !Number.isInteger(maxAgeSeconds) || maxAgeSeconds < 60 || maxAgeSeconds > 900) {
    return null;
  }

  const methods = Array.isArray(data.currentAuthenticationMethods)
    ? data.currentAuthenticationMethods
    : [];
  const candidates = methods.filter((entry) => {
    if (typeof entry === "string") return entry.toLowerCase() === "totp";
    return entry && String(entry.method || "").toLowerCase() === "totp";
  });

  let newestTimestamp = null;
  for (const entry of candidates) {
    const raw = typeof entry === "string" ? null : entry.timestamp;
    const numeric = Number(raw);
    if (!Number.isFinite(numeric) || numeric <= 0) continue;
    const seconds = numeric > 1e12 ? numeric / 1000 : numeric;
    if (newestTimestamp === null || seconds > newestTimestamp) newestTimestamp = seconds;
  }
  if (newestTimestamp === null) return null;

  const nowSeconds = nowMs / 1000;
  const ageSeconds = nowSeconds - newestTimestamp;
  if (ageSeconds < -30 || ageSeconds > maxAgeSeconds) return null;

  return Object.freeze({
    method: "totp",
    verifiedAt: new Date(newestTimestamp * 1000).toISOString(),
    ageSeconds: Math.max(0, Math.floor(ageSeconds))
  });
}

function isVerifiedEmailUser(user) {
  if (!user || !user.id || user.is_anonymous === true) return false;
  return Boolean(user.email_confirmed_at || user.confirmed_at);
}

function isValidChallengeToken(value) {
  return typeof value === "string" && /^[a-f0-9]{64}$/.test(value);
}

module.exports = {
  parseStepUpMaxAge,
  isValidActiveAuthClaims,
  extractFreshTotpVerification,
  isVerifiedEmailUser,
  isValidChallengeToken
};
