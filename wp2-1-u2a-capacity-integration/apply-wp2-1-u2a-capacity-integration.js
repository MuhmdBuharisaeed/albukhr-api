"use strict";

/*
 * ALBUKHR WP2-1 — isolated U2A capacity reservation wiring.
 * Applies only to the exact API source contract checked below.
 * It does not modify withdrawal, A2U, project-owner, or environment files.
 */
const fs = require("node:fs");
const path = require("node:path");

function replaceExactly(source, before, after, label) {
  const first = source.indexOf(before);
  if (first < 0 || source.indexOf(before, first + before.length) >= 0) {
    throw new Error(`${label}: expected exactly one source anchor; found ${first < 0 ? 0 : "multiple"}. No files written.`);
  }
  return source.slice(0, first) + after + source.slice(first + before.length);
}

function apply(rootDir, write = true) {
  const root = path.resolve(rootDir);
  const corePath = path.join(root, "src/core-liquidity-gateway.js");
  const helperPath = path.join(root, "src/core-liquidity-capacity.js");
  const templatePath = path.join(root, "tooling/templates/core-liquidity-capacity.js");
  const capacityTestPath = path.join(root, "tests/core-liquidity-capacity.test.cjs");
  const routeTestPath = path.join(root, "test/core-liquidity-capacity-reservation-route.test.cjs");
  const runnerPath = path.join(root, "scripts/run-offline-tests.js");

  for (const file of [corePath, templatePath, capacityTestPath, runnerPath]) {
    if (!fs.existsSync(file)) throw new Error(`Required source file missing: ${file}`);
  }
  for (const file of [helperPath, routeTestPath]) {
    if (fs.existsSync(file)) throw new Error(`Refusing to overwrite existing file: ${file}`);
  }

  let core = fs.readFileSync(corePath, "utf8");
  let capacityTest = fs.readFileSync(capacityTestPath, "utf8");
  let runner = fs.readFileSync(runnerPath, "utf8");
  const helper = fs.readFileSync(templatePath, "utf8");

  core = replaceExactly(core,
    "  bindMainnetReceivingWalletPayment,\n",
    "",
    "Core Liquidity binding import");
  core = replaceExactly(core,
    'const ENGINE = "CORE_LIQUIDITY_V1";\n',
    'const ENGINE = "CORE_LIQUIDITY_V1";\nconst { reserveCoreLiquidityCapacity } = require("./core-liquidity-capacity");\n',
    "Core Liquidity capacity helper import");
  core = replaceExactly(core,
    "  const bindPaymentFn = overrides.bindMainnetReceivingWalletPayment || bindMainnetReceivingWalletPayment;\n",
    "  const reserveCapacityFn = overrides.reserveCoreLiquidityCapacity || reserveCoreLiquidityCapacity;\n",
    "Core Liquidity capacity dependency");
  core = replaceExactly(core,
    "binding = await bindPaymentFn(db, {\n          ...context,\n          registryId: registry.registryId,\n          registryVersion: registry.registryVersion,\n          walletAddress: registry.walletAddress,\n          metadata: bindingMetadata(project, authorizedReadiness)\n        });",
    "binding = await reserveCapacityFn(db, {\n          ...context,\n          registryId: registry.registryId,\n          registryVersion: registry.registryVersion,\n          walletAddress: registry.walletAddress,\n          metadata: bindingMetadata(project, authorizedReadiness)\n        });",
    "Core Liquidity atomic capacity reservation call");

  capacityTest = replaceExactly(capacityTest,
    'require("../tooling/templates/core-liquidity-capacity");',
    'require("../src/core-liquidity-capacity");',
    "Capacity unit test helper import");

  runner = replaceExactly(runner,
    '  "test/core-liquidity-gateway-readiness-contract.test.js",\n',
    '  "test/core-liquidity-gateway-readiness-contract.test.js",\n' +
    '  "test/core-liquidity-capacity-reservation-route.test.cjs",\n' +
    '  "tests/core-liquidity-capacity.test.cjs",\n' +
    '  "tests/wp2-migration-static.test.cjs",\n',
    "Offline test runner capacity test registration");

  const pending = [
    [corePath, core],
    [capacityTestPath, capacityTest],
    [runnerPath, runner],
    [helperPath, helper],
    [routeTestPath, ROUTE_TEST]
  ];

  if (write) {
    const temp = [];
    try {
      for (const [file, content] of pending) {
        fs.mkdirSync(path.dirname(file), { recursive: true });
        const tempPath = `${file}.wp2-1.tmp`;
        fs.writeFileSync(tempPath, content, "utf8");
        temp.push([tempPath, file]);
      }
      for (const [tempPath, file] of temp) fs.renameSync(tempPath, file);
    } catch (error) {
      for (const [tempPath] of temp) {
        try { fs.rmSync(tempPath, { force: true }); } catch {}
      }
      throw error;
    }
  }

  return {
    root,
    write,
    changed: pending.map(([file]) => path.relative(root, file))
  };
}

const ROUTE_TEST = String.raw`"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const http = require("node:http");

// The gateway imports the Mainnet service client at module load. These test-only
// values satisfy client construction; all database calls are injected mocks.
process.env.SUPABASE_URL = "https://ribpntyqdleytsyktdfb.supabase.co";
process.env.SUPABASE_SERVICE_ROLE_KEY = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoic2VydmljZV9yb2xlIn0.test";

const express = require("express");
const { createCoreLiquidityGatewayRouter } = require("../src/core-liquidity-gateway");

const PROJECT_ID = "11111111-1111-4111-8111-111111111111";
const WALLET = "GABCDEFGHIJKLMNOPQRSTUVWXYZ234567ABCDEFGHIJKLMNOPQRSTUVWXYZ";
const SNAPSHOT_ID = "22222222-2222-4222-8222-222222222222";
const SNAPSHOT_HASH = "a".repeat(64);

function mockDatabase() {
  const project = {
    id: PROJECT_ID,
    project_code: "AZMAN-4080",
    name: "Azman Futures Makers Lab",
    project_type: "core",
    status: "approved",
    core_slot: 2,
    network: "mainnet"
  };
  const treasury = {
    id: "treasury-1",
    project_id: PROJECT_ID,
    treasury_wallet: WALLET,
    required_liquidity: 100,
    verified_liquidity: 40,
    status: "active",
    network: "mainnet"
  };

  return {
    from(table) {
      const query = {
        select() { return this; },
        eq() { return this; },
        async maybeSingle() {
          return { data: table === "projects" ? project : treasury, error: null };
        }
      };
      return query;
    }
  };
}

function dependencies(order, reserveError = null) {
  return {
    supabase: mockDatabase(),
    getPioneer: async () => ({ uid: "pi-pioneer-001" }),
    getPayment: async () => ({
      identifier: "pi-u2a-capacity-001",
      amount: 25,
      network: "Pi Network",
      direction: "user_to_app",
      user_uid: "pi-pioneer-001",
      to_address: WALLET,
      metadata: { network: "mainnet", action: "add_liquidity", project_code: "AZMAN-4080" },
      status: {
        developer_approved: false,
        transaction_verified: false,
        developer_completed: false,
        cancelled: false,
        user_cancelled: false
      }
    }),
    approvePayment: async () => {
      order.push("pi_approve");
      return { approved: true };
    },
    completePayment: async () => { throw new Error("completePayment must not run in approve-route test"); },
    resolveMainnetReceivingWallet: async () => ({
      registryId: "33333333-3333-4333-8333-333333333333",
      registryVersion: 4,
      walletAddress: WALLET
    }),
    getMainnetReceivingWalletPaymentBinding: async () => null,
    verifyMainnetU2APaymentDTO: () => ({ status: "pending", recipient: WALLET }),
    getCoreProjectLiquidityPreflight: async () => ({
      allowed: true,
      snapshotId: SNAPSHOT_ID,
      snapshotNo: 1,
      contentSha256: SNAPSHOT_HASH,
      blockers: []
    }),
    requireAuthorizedCoreProjectReadiness: value => value,
    validateCoreProjectLiquidityBinding: async () => ({ allowed: true }),
    reserveCoreLiquidityCapacity: async (_db, input) => {
      order.push("capacity_reserve");
      assert.equal(input.projectType, "core");
      assert.equal(input.projectId, PROJECT_ID);
      assert.equal(input.paymentId, "pi-u2a-capacity-001");
      assert.equal(input.action, "add_liquidity");
      assert.equal(input.metadata.network, "mainnet");
      assert.equal(input.metadata.core_readiness_snapshot.snapshot_id, SNAPSHOT_ID);
      if (reserveError) throw reserveError;
      return {
        state: "bound",
        walletAddress: WALLET,
        capacityReservationId: "44444444-4444-4444-8444-444444444444",
        capacityReservationState: "reserved"
      };
    }
  };
}

async function requestApprove(overrides) {
  const app = express();
  app.use(express.json());
  app.use(createCoreLiquidityGatewayRouter(overrides));
  const server = http.createServer(app);
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  try {
    const address = server.address();
    const response = await fetch("http://127.0.0.1:" + address.port + "/api/core-liquidity-approve", {
      method: "POST",
      headers: {
        authorization: "Bearer test-pi-access-token",
        "content-type": "application/json"
      },
      body: JSON.stringify({
        project_code: "AZMAN-4080",
        payment_id: "pi-u2a-capacity-001",
        amount: 25
      })
    });
    return { status: response.status, body: await response.json() };
  } finally {
    await new Promise((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
  }
}

test("new U2A payment reserves Mainnet Core target capacity before Pi approval", async () => {
  const order = [];
  const result = await requestApprove(dependencies(order));
  assert.equal(result.status, 200);
  assert.equal(result.body.success, true);
  assert.deepEqual(order, ["capacity_reserve", "pi_approve"]);
  assert.equal(result.body.data.receiving_wallet_binding, "bound");
});

test("U2A fails closed and never approves Pi payment when capacity reservation fails", async () => {
  const order = [];
  const error = Object.assign(new Error("capacity target is already reserved"), { status: 409 });
  const result = await requestApprove(dependencies(order, error));
  assert.equal(result.status, 409);
  assert.equal(result.body.success, false);
  assert.match(result.body.error, /capacity target is already reserved/i);
  assert.deepEqual(order, ["capacity_reserve"]);
});
`;

if (require.main === module) {
  const args = process.argv.slice(2);
  const checkOnly = args.includes("--check");
  const root = args.find(arg => !arg.startsWith("--")) || process.cwd();
  try {
    const result = apply(root, !checkOnly);
    process.stdout.write(`${checkOnly ? "WP2-1 preflight passed" : "WP2-1 U2A capacity patch applied"}:\n${result.changed.map(file => ` - ${file}`).join("\n")}\n`);
  } catch (error) {
    process.stderr.write(`${error.message}\n`);
    process.exitCode = 1;
  }
}

module.exports = { apply, replaceExactly };
