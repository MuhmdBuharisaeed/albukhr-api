"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const Module = require("node:module");

function loadGateway(dependencies = {}) {
  const routeRegistry = {
    posts: new Map(), gets: new Map(), middlewares: [],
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
        db.calls.push({ fn, params });
        return { data: { success: true, network: "mainnet", application: { application_ref: "CA-TEST123" } }, error: null };
      }};
    }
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
    const target = require.resolve("../src/contributor-application-gateway.js");
    delete require.cache[target];
    loaded = require(target);
  } finally { Module._load = originalLoad; }
  return { router: loaded.contributorApplicationGatewayRouter, db, pi };
}

async function invoke(handler, req) {
  const res = {
    statusCode: 200, body: null,
    status(code) { this.statusCode = code; return this; },
    json(value) { this.body = value; return this; }
  };
  let nextCalled = false;
  await handler(req, res, () => { nextCalled = true; });
  return { res, nextCalled };
}

const validPayload = {
  full_name: "Test Applicant",
  contact_email: "test@example.com",
  phone_number: "+2348012345678",
  pi_wallet_address: "G" + "A".repeat(55),
  country: "Nigeria",
  state_region: "Kaduna State",
  local_government_district: "Zaria LGA",
  city_town: "Zaria",
  area_neighborhood: "Kofar Doka",
  occupation: "Software Developer",
  primary_expertise: "Web development",
  experience_summary: "A detailed account of relevant professional experience, practical skills and previous work in technology.",
  contribution_areas: ["technology", "business"],
  contribution_statement: "I will contribute to ALBUKHR by developing reliable software tools and supporting product delivery.",
  privacy_version: "contributor_application_privacy_v2",
  privacy_consent: true
};

test("public Form One submits full phone and location profile without Pi bearer token", async () => {
  const { router, db, pi } = loadGateway();
  const handler = router.posts.get("/api/contributor/applications").at(-1);
  const { res } = await invoke(handler, { method: "POST", path: "/api/contributor/applications", headers: {}, body: validPayload });
  assert.equal(res.statusCode, 201);
  assert.equal(res.body.success, true);
  assert.equal(db.calls.length, 1);
  assert.equal(db.calls[0].fn, "gateway_submit_contributor_preapplication");
  assert.equal(db.calls[0].params.p_phone_number, validPayload.phone_number);
  assert.equal(db.calls[0].params.p_state_region, validPayload.state_region);
  assert.equal(db.calls[0].params.p_local_government_district, validPayload.local_government_district);
  assert.equal(db.calls[0].params.p_city_town, validPayload.city_town);
  assert.equal(db.calls[0].params.p_area_neighborhood, validPayload.area_neighborhood);
  assert.equal(pi.calls.length, 0, "Pi identity lookup must not run at Form One submission.");
});

test("public Form One rejects a phone number without international country code", async () => {
  const { router, db } = loadGateway();
  const handler = router.posts.get("/api/contributor/applications").at(-1);
  const { res } = await invoke(handler, { method: "POST", path: "/api/contributor/applications", headers: {}, body: { ...validPayload, phone_number: "08012345678" } });
  assert.equal(res.statusCode, 400);
  assert.equal(db.calls.length, 0);
});

test("public Form One rejects an incomplete residential location before writing", async () => {
  const { router, db } = loadGateway();
  const handler = router.posts.get("/api/contributor/applications").at(-1);
  const { res } = await invoke(handler, { method: "POST", path: "/api/contributor/applications", headers: {}, body: { ...validPayload, local_government_district: "" } });
  assert.equal(res.statusCode, 400);
  assert.equal(db.calls.length, 0);
});

test("public Form One rejects an invalid wallet before writing", async () => {
  const { router, db, pi } = loadGateway();
  const handler = router.posts.get("/api/contributor/applications").at(-1);
  const { res } = await invoke(handler, { method: "POST", path: "/api/contributor/applications", headers: {}, body: { ...validPayload, pi_wallet_address: "G-invalid-wallet" } });
  assert.equal(res.statusCode, 400);
  assert.equal(db.calls.length, 0);
  assert.equal(pi.calls.length, 0);
});

test("public Form One rejects malformed email before writing", async () => {
  const { router, db } = loadGateway();
  const handler = router.posts.get("/api/contributor/applications").at(-1);
  const { res } = await invoke(handler, { method: "POST", path: "/api/contributor/applications", headers: {}, body: { ...validPayload, contact_email: "invalid@exampleXcom" } });
  assert.equal(res.statusCode, 400);
  assert.equal(db.calls.length, 0);
});

test("invitation onboarding guard verifies Pi identity and sends wallet address to database", async () => {
  const { router, db, pi } = loadGateway();
  const guard = router.middlewares[0];
  let reachedNext = false;
  const req = {
    method: "POST", path: "/api/contributor/bootstrap",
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
  const req = { method: "POST", path: "/api/contributor/accept", headers: {}, body: { invitation_token: "albukhr_contributor_" + "a".repeat(64) } };
  const res = { statusCode: 200, body: null, status(code) { this.statusCode = code; return this; }, json(v) { this.body = v; return this; } };
  let reachedNext = false;
  await guard(req, res, () => { reachedNext = true; });
  assert.equal(reachedNext, false);
  assert.equal(res.statusCode, 401);
});
