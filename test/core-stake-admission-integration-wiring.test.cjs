"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const ROOT = path.resolve(__dirname, "..");
const apiGateway = fs.readFileSync(path.join(ROOT, "src/financial-gateway.js"), "utf8");
const admissionGateway = fs.readFileSync(path.join(ROOT, "src/core-stake-admission-gateway.js"), "utf8");

function position(source, token) {
  const index = source.indexOf(token);
  assert.notEqual(index, -1, `Required integration marker is missing: ${token}`);
  return index;
}

test("API mounts admission middleware before the Core approval and completion routes", () => {
  const mount = position(apiGateway, "router.use(createCoreStakeAdmissionGatewayRouter(");
  const approval = position(apiGateway, 'router.post("/api/pi-payment-approve"');
  const completion = position(apiGateway, 'router.post("/api/pi-payment-complete"');
  assert.ok(mount < approval && mount < completion);
});

test("final Core writer metadata receives the server-confirmed admission ID and version", () => {
  assert.match(apiGateway, /req\.coreStakeAdmission\.admissionId/);
  assert.match(apiGateway, /core_stake_admission_version:\s*"v1"/);
  assert.match(apiGateway, /\.\.\.admissionMetadata/);
});

test("admission API remains feature-gated and Mainnet PI-only", () => {
  assert.match(admissionGateway, /CORE_STAKE_ADMISSION_ENABLED/);
  assert.match(admissionGateway, /const MAINNET = "mainnet"/);
  assert.match(admissionGateway, /const ASSET_CODE = "PI"/);
  assert.match(admissionGateway, /if \(!enabled\(\)\) return unavailable\(res\)/);
});

