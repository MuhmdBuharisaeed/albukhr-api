"use strict";

const path = require("node:path");
const fs = require("node:fs");
const { spawnSync } = require("node:child_process");

const ROOT = path.resolve(__dirname, "..");
const TEST_FILES = [
  "test/mainnet-financial-readiness.test.js",
  "test/published-term-projection.test.js",
  "test/project-updates-admin-access.test.js",
  "test/project-updates-cleanup-client.test.js",
  "test/project-updates-validation.test.js",
  "test/wallet-balance-service.test.js",
  "test/staking-policy-acceptance-core.test.js",
  "test/staking-duration-catalogue.test.js",
  "test/core-stake-admission.test.js",
  "test/core-stake-admission-gateway.test.js",
  "test/core-stake-admission-integration-wiring.test.cjs",
  "test/core-stake-admission-gateway-integration.test.cjs",
  "test/core-stake-admission-reconciliation.test.cjs",
  "test/core-stake-admission-orphan-review.test.cjs",
  "test/core-disclosure-gateway.test.cjs",
  "test/core-disclosure-gateway-route.test.cjs",
  "test/core-disclosure-gateway.integration.test.cjs",
  "test/core-disclosure-migration-static.test.cjs",
  "test/global-receiving-wallet-registry.test.js",
  "test/global-receiving-wallet-payment.test.js",
  "test/global-receiving-wallet-gateway-contract.test.js",
  "test/core-liquidity-readiness.test.js",
  "test/core-liquidity-gateway-readiness-contract.test.js",
  "test/core-liquidity-cancel-contract.test.js",
  "test/core-liquidity-cancel-gateway.test.js",
  "test/core-project-auto-activation-contract.test.cjs",
  "test/dapp-service-pi-payment-verifier.test.js",
  "test/dapp-service-v2-gateway-contract.test.js",
  "test/dapp-service-v2-gateway-integration.test.js",
  "test/external-owner-identity-helper-acl.test.js",
  "tests/a2u-reconciliation-inspector.test.js",
  "tests/a2u-reconciliation-queue-projection.test.js",
  "tests/a2u-reconciliation-router-transform.test.js",
  "tests/a2u-runtime-gate.test.js",
  "tests/a2u-source-gate.test.js",
  "tests/a2u-uncertain-outcome.test.js",
  "tests/admin-cors-policy.test.js",
  "tests/admin-session-policy.test.js",
  "tests/current-schema-admin-contract.test.js",
  "tests/contributor-preinvite-gateway.test.js",
  "tests/core-disclosure-server-wiring.test.cjs",
  "tests/e4313-migration-static.test.cjs",
  "tests/full-gateway-regression.test.js",
  "tests/legacy-route-patch.test.js",
  "tests/mainnet-identity-gateway.test.js",
  "tests/mainnet-a2u-inspector-admin-lookup-grants.test.cjs",
  "tests/mainnet-withdrawal-review-attempt-guard.test.cjs",
  "tests/pi-client-auth.test.js",
  "tests/verify_patch.test.js",
  "tests/withdrawal-balance-model.test.js",
  "tests/withdrawal-history-contract.test.js"
];

const missing = TEST_FILES.filter((file) => !fs.existsSync(path.join(ROOT, file)));
if (missing.length) {
  console.error("[tests] Required API test files are missing:");
  for (const file of missing) console.error(`  - ${file}`);
  process.exit(2);
}

console.log(`[tests] Running ${TEST_FILES.length} API-local/offline test files.`);
console.log("[tests] Cross-repository tests that require website/admin/supabase companion roots are intentionally excluded from this API-only run.");

const result = spawnSync(process.execPath, ["--test", ...TEST_FILES], {
  cwd: ROOT,
  env: process.env,
  encoding: "utf8",
  maxBuffer: 12 * 1024 * 1024
});

if (result.stdout) process.stdout.write(result.stdout);
if (result.stderr) process.stderr.write(result.stderr);
if (result.error) {
  console.error("[tests] Could not start the Node test runner:", result.error.message);
  process.exit(2);
}
process.exit(result.status === null ? 2 : result.status);
