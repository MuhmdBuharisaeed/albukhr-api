"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const gateway = fs.readFileSync(
  path.resolve(__dirname, "../src/dapp-service-v2-gateway.js"),
  "utf8"
);

test("DApp Service V2 gateway retains its existing Mainnet API routes", () => {
  const routes = [
    'r.get("/health",',
    'r.get("/catalog",',
    'r.post("/requests",',
    'r.get("/requests",',
    'r.post("/requests/:requestId/quotes/:quoteId/respond",',
    'r.post("/payments/approve",',
    'r.post("/payments/complete",',
    'r.post("/payments/cancel",',
    'r.get("/admin/requests",',
    'r.get("/admin/requests/:requestId",',
    'r.post("/admin/requests/:requestId/status",',
    'r.post("/admin/requests/:requestId/quotes",'
  ];

  for (const route of routes) {
    assert.ok(gateway.includes(route), `missing existing route: ${route}`);
  }
  assert.match(gateway, /mountDappProjectPathway\(/);
});

test("payment routes use the shared strict DTO verifier before recording approval and completion", () => {
  assert.match(gateway, /verifyDappServicePiPayment/);
  assert.match(gateway, /const ss = verify\(p, id, u, request, quote\)/);
  assert.match(gateway, /const approvedSnapshot = verify\(approved, id, u, request, quote\)/);
  assert.match(gateway, /const completedSnapshot = verify\(p, id, u, request, quote\)/);
  assert.match(gateway, /p_pi_payment_snapshot: approvedSnapshot/);
  assert.match(gateway, /p_pi_payment_snapshot: completedSnapshot/);
});

test("Pi payment actions remain disabled when the payment feature flag is false", () => {
  assert.equal((gateway.match(/if \(!c\.payments\)/g) || []).length, 3);
  assert.match(gateway, /payments:\s*\n\s*String\(env\.DAPP_SERVICE_PI_PAYMENTS_ENABLED \|\| ""\)\.toLowerCase\(\) === "true"/);
});

test("legacy confirmation RPC JSON paths remain intact", () => {
  assert.match(gateway, /dapp_service_prepare_pi_payment/);
  assert.match(gateway, /dapp_service_record_pi_approval/);
  assert.match(gateway, /dapp_service_confirm_pi_payment/);
  assert.match(gateway, /dapp_service_fail_pi_payment/);
  assert.match(gateway, /p_pi_payment_snapshot: completedSnapshot/);
});

