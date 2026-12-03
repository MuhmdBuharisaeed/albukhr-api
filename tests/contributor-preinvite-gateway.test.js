"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const Module = require("node:module");

function loadGateway(dependencies = {}) {
  const routeRegistry = {
    posts: new Map(),
    gets: new Map(),
    middlewares: [],
    post(path, ...handlers) { this.posts.set(path, handlers); return this; },
    get(path, ...handlers) { this.gets.set(path, handlers); return this; },
    use(handler) { this.middlewares.push(handler); return this; }
  };
  const expressDouble = { Router: () => routeRegistry };
  const rateLimitDouble = () => (_req, _res, next) => next();
  const db = dependencies.db || {
    calls: [],
    schema(name) {
      assert.equal(name, "albukhr_security");
      return { async rpc(fn, params) {
        this.calls = this.calls || [];
        db.calls.push({ fn, params });
        return { data: { success: true, network: "mainnet", application: { application_ref: "CA-TEST123" } }, error: null };
      }};
    },
    calls: []
  };
  const pi = dependencies.pi || { calls: [] };
  if (!dependencies.pi) {
    pi.getPioneer = async (token) => {
      pi.calls.push(token);
      return { uid: "verified-pi-uid", username: "verified-pioneer", wallet_address: "G" + "A".repeat(55) };
    };
  }

  const originalLoad = Module._load;
  Module._load = function(request, parent, isMain) {
    if (request === "express") return expressDouble;
    if (request === "express-rate-limit") return rateLimitDouble;
    if (request === "./pi-client" && parent?.filename?.endsWith("contributor-application-gateway.js")) return pi;
    if (request === "./supabase-client" && parent?.filename?.endsWith("contributor-application-gateway.js")) return { supabase: db };
    return originalLoad.call(this, request, parent, isMain);
  };

  let loaded;
  try {
    const target = require.resolve("../api/src/contributor-application-gateway.js");
    delete require.cache[target];
    loaded = require(target);
  } finally {
    Module._load = originalLoad;
  }
  return { router: loaded.contributorApplicationGatewayRouter, db, pi };
}

async function invoke(handler, req) {
  const res = {
    statusCode: 200,
    body: null,
    status(code) { this.statusCode = code; return this; },
    json(value) { this.body = value; return this; }
  };
  let nextCalled = false;
  const next = () => { nextCalled = true; };
  await handler(req, res, next);
  return { res, nextCalled };
}

const validPayload = {
  full_name: "Test Applicant",
  contact_email: "test@example.com",
  pi_wallet_address: "G" + "A".repeat(55),
  country: "Nigeria",
  occupation: "Software Developer",
  primary_expertise: "Web development",
  experience_summary: "A detailed account of relevant professional experience, practical skills and previous work in technology.",
  contribution_areas: ["technology", "business"],
  contribution_statement: "I will contribute to ALBUKHR by developing reliable software tools and supporting product delivery.",
  privacy_version: "contributor_application_privacy_v1",
  privacy_consent: true
};

test("public Form One POST submits without a Pi bearer token", async () => {
  const { router, db, pi } = loadGateway();
  const handler = router.posts.get("/api/contributor/applications").at(-1);
  const { res } = await invoke(handler, { method: "POST", path: "/api/contributor/applications", headers: {}, body: validPayload });
  assert.equal(res.statusCode, 201);
  assert.equal(res.body.success, true);
  assert.equal(db.calls.length, 1);
  assert.equal(db.calls[0].fn, "gateway_submit_contributor_preapplication");
  assert.equal(db.calls[0].params.p_pi_wallet_address, validPayload.pi_wallet_address);
  assert.equal(pi.calls.length, 0, "Pi identity lookup must not run at Form One submission.");
});

test("public Form One rejects an invalid wallet before writing", async () => {
  const { router, db, pi } = loadGateway();
  const handler = router.posts.get("/api/contributor/applications").at(-1);
  const payload = { ...validPayload, pi_wallet_address: "G-invalid-wallet" };
  const { res } = await invoke(handler, { method: "POST", path: "/api/contributor/applications", headers: {}, body: payload });
  assert.equal(res.statusCode, 400);
  assert.equal(db.calls.length, 0);
  assert.equal(pi.calls.length, 0);
});

test("public Form One rejects malformed email before writing", async () => {
  const { router, db } = loadGateway();
  const handler = router.posts.get("/api/contributor/applications").at(-1);
  const payload = { ...validPayload, contact_email: "invalid@exampleXcom" };
  const { res } = await invoke(handler, { method: "POST", path: "/api/contributor/applications", headers: {}, body: payload });
  assert.equal(res.statusCode, 400);
  assert.equal(db.calls.length, 0);
});

test("invitation onboarding guard verifies Pi identity and sends wallet address to database", async () => {
  const { router, db, pi } = loadGateway();
  const guard = router.middlewares[0];
  let reachedNext = false;
  const req = {
    method: "POST",
    path: "/api/contributor/bootstrap",
    headers: { authorization: "Bearer valid-pi-token" },
    body: { invitation_token: "albukhr_contributor_" + "a".repeat(64) }
  };
  const res = { statusCode: 200, body: null, status(code) { this.statusCode = code; return this; }, json(v) { this.body = v; return this; } };
  await guard(req, res, () => { reachedNext = true; });
  assert.equal(reachedNext, true);
  assert.equal(pi.calls[0], "valid-pi-token");
  assert.equal(db.calls.length, 1);
  assert.equal(db.calls[0].fn, "gateway_assert_contributor_invitation_identity");
  assert.equal(db.calls[0].params.p_pi_uid, "verified-pi-uid");
  assert.equal(db.calls[0].params.p_wallet_address, "G" + "A".repeat(55));
});

test("legacy contributor bootstrap remains Pi-authenticated and protected by the existing API guard", async () => {
  const { router } = loadGateway();
  assert.equal(router.middlewares.length, 1);
  const guard = router.middlewares[0];
  let reachedNext = false;
  const req = { method: "POST", path: "/api/contributor/accept", headers: {}, body: { invitation_token: "albukhr_contributor_" + "a".repeat(64) } };
  const res = { statusCode: 200, body: null, status(code) { this.statusCode = code; return this; }, json(v) { this.body = v; return this; } };
  await guard(req, res, () => { reachedNext = true; });
  assert.equal(reachedNext, false);
  assert.equal(res.statusCode, 401);
});
