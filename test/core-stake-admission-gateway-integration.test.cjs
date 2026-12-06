"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { createCoreStakeAdmissionGatewayRouter } = require("../src/core-stake-admission-gateway");

const IDS = Object.freeze({
  project: "10000000-0000-4000-8000-000000000001",
  term: "20000000-0000-4000-8000-000000000002",
  acceptance: "30000000-0000-4000-8000-000000000003",
  admission: "40000000-0000-4000-8000-000000000004",
  request: "50000000-0000-4000-8000-000000000005",
});
const TERM_HASH = "a".repeat(64);
const POLICY_HASH = "b".repeat(64);

function makeRouter({ enabled = true } = {}) {
  const routes = new Map();
  const middleware = [];
  const rpcCalls = [];
  const previousFlag = process.env.CORE_STAKE_ADMISSION_ENABLED;
  process.env.CORE_STAKE_ADMISSION_ENABLED = enabled ? "true" : "false";

  const express = {
    Router() {
      return {
        get(path, handler) { routes.set(`GET ${path}`, handler); },
        post(path, handler) { routes.set(`POST ${path}`, handler); },
        use(path, handler) { middleware.push({ path, handler }); },
      };
    },
  };
  const supabase = {
    schema(schemaName) {
      assert.equal(schemaName, "albukhr_security");
      return {
        async rpc(name, args) {
          rpcCalls.push({ name, args });
          if (name === "reserve_core_stake_admission_v1") {
            return { data: {
              success: true,
              network: args.p_network,
              asset_code: args.p_asset_code,
              project_id: args.p_project_id,
              project_code: args.p_project_code,
              payer_pi_uid: args.p_payer_pi_uid,
              amount: args.p_amount,
              duration_days: args.p_duration_days,
              term_version_id: args.p_term_version_id,
              acceptance_id: args.p_acceptance_id,
              term_hash: args.p_term_hash,
              policy_revision: args.p_policy_revision,
              policy_hash: args.p_policy_hash,
              admission_id: IDS.admission,
              state: "reserved",
              payment_id: null,
              expires_at: new Date(Date.now() + 120_000).toISOString(),
              idempotent: false,
            } };
          }
          throw new Error(`Unexpected RPC ${name}`);
        },
      };
    },
  };
  const router = createCoreStakeAdmissionGatewayRouter({
    express,
    supabase,
    async verifiedPiIdentity() {
      return { pi_uid: "verified-mainnet-pi-uid", session_fingerprint: "c".repeat(64) };
    },
    async getProject(projectCode) {
      assert.equal(projectCode, "AZMAN-4080");
      return {
        id: IDS.project,
        project_code: "AZMAN-4080",
        project_type: "core",
        status: "active",
        core_slot: 1,
        network: "mainnet",
      };
    },
    async getTreasury(projectId) {
      assert.equal(projectId, IDS.project);
      return { network: "mainnet", status: "active" };
    },
    async requirePublishedCoreTerm({ project, durationDays, termVersionId }) {
      assert.equal(project.id, IDS.project);
      assert.equal(durationDays, 90);
      assert.equal(termVersionId, IDS.term);
      return { term_version_id: IDS.term, duration_days: 90 };
    },
    async validateStakingPolicyAcceptance(input) {
      assert.equal(input.acceptanceId, IDS.acceptance);
      assert.equal(input.projectId, IDS.project);
      assert.equal(input.sessionFingerprint, "c".repeat(64));
      return {
        term_hash: TERM_HASH,
        policy_revision: "1.0",
        policy_hash: POLICY_HASH,
      };
    },
    assertPaymentAcceptanceMetadata() {},
    async getPayment() { throw new Error("Not used in reservation test"); },
    verifyCorePayment() { throw new Error("Not used in reservation test"); },
    positiveAmount(value) { const n = Number(value); if (!Number.isFinite(n) || n <= 0) throw new Error("bad amount"); return n; },
    duration(value) { const n = Number(value); if (!Number.isInteger(n) || n !== 90) throw new Error("bad duration"); return n; },
    uuidValue(value) { if (value !== IDS.term && value !== IDS.acceptance && value !== IDS.request) throw new Error("bad uuid"); return value; },
    clean(value) { const s = String(value ?? "").trim(); if (!s) throw new Error("bad text"); return s; },
  });

  function restore() {
    if (previousFlag === undefined) delete process.env.CORE_STAKE_ADMISSION_ENABLED;
    else process.env.CORE_STAKE_ADMISSION_ENABLED = previousFlag;
  }
  return { router, routes, middleware, rpcCalls, restore };
}

function responseRecorder() {
  return {
    statusCode: 200,
    body: null,
    status(code) { this.statusCode = code; return this; },
    json(value) { this.body = value; return this; },
  };
}

test("enabled API reservation derives session fingerprint server-side and calls the private Mainnet RPC", async () => {
  const h = makeRouter({ enabled: true });
  try {
    const handler = h.routes.get("POST /api/core-stake-admission/reserve");
    assert.equal(typeof handler, "function");
    const res = responseRecorder();
    await handler({ body: {
      project_code: "AZMAN-4080",
      amount: 12.5,
      duration: 90,
      term_version_id: IDS.term,
      acceptance_id: IDS.acceptance,
      request_id: IDS.request,
    } }, res);

    assert.equal(res.statusCode, 201);
    assert.equal(res.body.success, true);
    assert.equal(res.body.data.admission_id, IDS.admission);
    assert.equal(res.body.data.request_id, IDS.request);
    assert.equal(h.rpcCalls.length, 1);
    assert.equal(h.rpcCalls[0].name, "reserve_core_stake_admission_v1");
    assert.equal(h.rpcCalls[0].args.p_network, "mainnet");
    assert.equal(h.rpcCalls[0].args.p_asset_code, "PI");
    assert.equal(h.rpcCalls[0].args.p_session_fingerprint, "c".repeat(64));
  } finally {
    h.restore();
  }
});

test("disabled API refuses a reserve request without calling any admission RPC", async () => {
  const h = makeRouter({ enabled: false });
  try {
    const handler = h.routes.get("POST /api/core-stake-admission/reserve");
    const res = responseRecorder();
    await handler({ body: {} }, res);
    assert.equal(res.statusCode, 503);
    assert.equal(res.body.code, "CORE_STAKE_ADMISSION_DISABLED");
    assert.equal(h.rpcCalls.length, 0);
  } finally {
    h.restore();
  }
});

test("Core payment middleware verifies Pi metadata and links the payment to an already-uncertain admission", async () => {
  const previousFlag = process.env.CORE_STAKE_ADMISSION_ENABLED;
  process.env.CORE_STAKE_ADMISSION_ENABLED = "true";
  try {
    const middleware = [];
    const rpcCalls = [];
    const fakeExpress = {
      Router() {
        return {
          get() {},
          post() {},
          use(path, handler) { middleware.push({ path, handler }); },
        };
      },
    };
    const fakeSupabase = {
      schema(schemaName) {
        assert.equal(schemaName, "albukhr_security");
        return {
          async rpc(name, args) {
            rpcCalls.push({ name, args });
            if (name === "bind_core_stake_admission_payment_v1") {
              return { data: null, error: { message: "uncertain admission cannot be first-bound" } };
            }
            if (name === "mark_core_stake_admission_uncertain_v1") {
              return { data: {
                success: true,
                network: "mainnet",
                project_id: IDS.project,
                admission_id: IDS.admission,
                payer_pi_uid: "verified-mainnet-pi-uid",
                payment_id: args.p_payment_id,
                state: "uncertain",
              } };
            }
            throw new Error(`Unexpected RPC ${name}`);
          },
        };
      },
    };
    const payment = {
      identifier: "pi-payment-001",
      amount: 12.5,
      network: "Pi Network",
      direction: "user_to_app",
      user_uid: "verified-mainnet-pi-uid",
      metadata: {
        network: "mainnet",
        action: "core_investment",
        project_code: "AZMAN-4080",
        duration: 90,
        term_version_id: IDS.term,
        acceptance_id: IDS.acceptance,
        term_hash: TERM_HASH,
        policy_revision: "1.0",
        policy_hash: POLICY_HASH,
        core_stake_admission_id: IDS.admission,
        core_stake_admission_version: "v1",
      },
      status: {
        developer_approved: false,
        transaction_verified: false,
        developer_completed: false,
        cancelled: false,
        user_cancelled: false,
      },
    };
    const router = createCoreStakeAdmissionGatewayRouter({
      express: fakeExpress,
      supabase: fakeSupabase,
      async verifiedPiIdentity() {
        return { pi_uid: "verified-mainnet-pi-uid", session_fingerprint: "c".repeat(64) };
      },
      async getProject() {
        return { id: IDS.project, project_code: "AZMAN-4080", project_type: "core", status: "active", core_slot: 1, network: "mainnet" };
      },
      async getTreasury() { return { status: "active", network: "mainnet" }; },
      async requirePublishedCoreTerm() { return { term_version_id: IDS.term, duration_days: 90 }; },
      async validateStakingPolicyAcceptance() {
        return { term_hash: TERM_HASH, policy_revision: "1.0", policy_hash: POLICY_HASH };
      },
      assertPaymentAcceptanceMetadata(actual, acceptanceId) {
        assert.equal(actual.metadata.acceptance_id, acceptanceId);
      },
      async getPayment(paymentId) {
        assert.equal(paymentId, "pi-payment-001");
        return payment;
      },
      verifyCorePayment(actual, expected) {
        assert.equal(actual.identifier, expected.paymentId);
        assert.equal(actual.user_uid, expected.piUid);
        assert.equal(expected.projectCode, "AZMAN-4080");
        assert.equal(actual.metadata.network, "mainnet");
        return { status: "pending", recipient: "" };
      },
      positiveAmount(value) { return Number(value); },
      duration(value) { return Number(value); },
      uuidValue(value) { return value; },
      clean(value) { return String(value ?? "").trim(); },
    });
    assert.ok(router);

    const layer = middleware.find((item) => item.path === "/api/pi-payment-approve");
    assert.equal(typeof layer?.handler, "function");
    const req = { method: "POST", body: {
      project_code: "AZMAN-4080",
      payment_id: "pi-payment-001",
      amount: 12.5,
      duration: 90,
      term_version_id: IDS.term,
      acceptance_id: IDS.acceptance,
    } };
    let nextCalled = false;
    let responseStatus = null;
    let responseBody = null;
    const res = {
      status(value) { responseStatus = value; return this; },
      json(value) { responseBody = value; return this; },
    };
    await layer.handler(req, res, () => { nextCalled = true; });

    assert.equal(nextCalled, true);
    assert.equal(responseStatus, null);
    assert.equal(req.coreStakeAdmission.admissionId, IDS.admission);
    assert.deepEqual(rpcCalls.map((call) => call.name), [
      "bind_core_stake_admission_payment_v1",
      "mark_core_stake_admission_uncertain_v1",
    ]);
    assert.equal(rpcCalls[1].args.p_payment_id, "pi-payment-001");
  } finally {
    if (previousFlag === undefined) delete process.env.CORE_STAKE_ADMISSION_ENABLED;
    else process.env.CORE_STAKE_ADMISSION_ENABLED = previousFlag;
  }
});
