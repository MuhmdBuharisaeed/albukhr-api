"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { createCoreStakeAdmissionReconciliationRouter } = require("../src/core-stake-admission-reconciliation");

const IDS = {
  project: "10000000-0000-4000-8000-000000000001",
  term: "20000000-0000-4000-8000-000000000002",
  acceptance: "30000000-0000-4000-8000-000000000003",
  admission: "40000000-0000-4000-8000-000000000004",
};
const TERM_HASH = "a".repeat(64);
const POLICY_HASH = "b".repeat(64);
const SESSION = "c".repeat(64);
const KEY = "test-reconciliation-secret-not-for-production";
const WALLET = "G" + "D".repeat(55);

function candidate(state = "payment_bound") {
  return {
    admission_id: IDS.admission,
    project_id: IDS.project,
    project_code: "AZMAN-4080",
    project_type: "core",
    payer_pi_uid: "verified-mainnet-pi-uid",
    network: "mainnet",
    asset_code: "PI",
    amount: "12.5",
    duration_days: 90,
    term_version_id: IDS.term,
    acceptance_id: IDS.acceptance,
    term_hash: TERM_HASH,
    policy_revision: "1.0",
    policy_hash: POLICY_HASH,
    session_fingerprint: SESSION,
    payment_id: "pi-payment-123",
    state,
  };
}

function makePayment(status = {}) {
  return {
    identifier: "pi-payment-123",
    user_uid: "verified-mainnet-pi-uid",
    amount: 12.5,
    network: "Pi Network",
    direction: "user_to_app",
    to_address: WALLET,
    metadata: {
      network: "mainnet",
      action: "core_investment",
      project_code: "AZMAN-4080",
      core_stake_admission_id: IDS.admission,
      core_stake_admission_version: "v1",
      duration: 90,
      term_version_id: IDS.term,
      acceptance_id: IDS.acceptance,
      term_hash: TERM_HASH,
      policy_revision: "1.0",
      policy_hash: POLICY_HASH,
    },
    status: {
      developer_approved: true,
      transaction_verified: true,
      developer_completed: true,
      cancelled: false,
      user_cancelled: false,
      ...status,
    },
    transaction: { txid: "verified-tx-123", verified: true },
  };
}

function makeHarness({ rows = [candidate()], projectActive = true, initialPayment = makePayment() } = {}) {
  const routes = new Map();
  const calls = { list: 0, complete: 0, writer: 0, release: 0, get: 0 };
  let payment = initialPayment;
  const env = {
    CORE_STAKE_ADMISSION_RECONCILIATION_ENABLED: process.env.CORE_STAKE_ADMISSION_RECONCILIATION_ENABLED,
    CORE_STAKE_ADMISSION_RECONCILIATION_EXECUTION_ENABLED: process.env.CORE_STAKE_ADMISSION_RECONCILIATION_EXECUTION_ENABLED,
    CORE_STAKE_ADMISSION_RECONCILIATION_KEY: process.env.CORE_STAKE_ADMISSION_RECONCILIATION_KEY,
  };
  process.env.CORE_STAKE_ADMISSION_RECONCILIATION_ENABLED = "true";
  process.env.CORE_STAKE_ADMISSION_RECONCILIATION_EXECUTION_ENABLED = "true";
  process.env.CORE_STAKE_ADMISSION_RECONCILIATION_KEY = KEY;

  const express = {
    Router() {
      return {
        post(path, handler) { routes.set(`POST ${path}`, handler); },
      };
    },
  };
  const supabase = {
    schema(schemaName) {
      assert.equal(schemaName, "albukhr_security");
      return {
        async rpc(name, args) {
          if (name === "list_core_stake_admission_reconciliation_candidates_v1") {
            calls.list += 1;
            assert.equal(args.p_limit, 20);
            return { data: { success: true, network: "mainnet", candidates: rows } };
          }
          if (name === "release_core_stake_admission_v1") {
            calls.release += 1;
            return { data: {
              success: true, network: "mainnet", project_id: IDS.project,
              admission_id: IDS.admission, payment_id: "pi-payment-123", state: "released",
            } };
          }
          throw new Error(`Unexpected private RPC: ${name}`);
        },
      };
    },
    async rpc(name, args) {
      assert.equal(name, "create_stake_from_completed_payment");
      assert.equal(args.p_metadata.core_stake_admission_id, IDS.admission);
      calls.writer += 1;
      return { data: { success: true } };
    },
  };

  const router = createCoreStakeAdmissionReconciliationRouter({
    express,
    supabase,
    async getPayment() { calls.get += 1; return payment; },
    async completePayment(paymentId, txid) {
      calls.complete += 1;
      assert.equal(paymentId, "pi-payment-123");
      assert.equal(txid, "verified-tx-123");
      payment = { ...payment, status: { ...payment.status, developer_completed: true } };
      return payment;
    },
    verifyCorePayment(p, expected) {
      assert.equal(expected.paymentId, "pi-payment-123");
      assert.equal(expected.treasuryWallet, WALLET);
      assert.equal(expected.requireRecipient, true);
      if (expected.requireCompleted) assert.equal(p.status.developer_completed, true);
      return {
        status: p.status.developer_completed ? "completed" : "approved",
        recipient: p.to_address,
        transactionId: p.transaction.txid,
      };
    },
    async getProject() {
      return {
        id: IDS.project, project_code: "AZMAN-4080",
        project_type: "core", network: "mainnet",
        status: projectActive ? "active" : "inactive",
      };
    },
    async getTreasury() { return { treasury_wallet: WALLET, status: "active", network: "mainnet" }; },
    async requirePublishedCoreTerm() { return { term_version_id: IDS.term, duration_days: 90 }; },
    async validateStakingPolicyAcceptance() {
      return { term_hash: TERM_HASH, policy_revision: "1.0", policy_hash: POLICY_HASH, accepted_at_utc: "2026-12-06T10:00:00Z" };
    },
    assertPaymentAcceptanceMetadata() {},
    async getMainnetReceivingWalletPaymentBinding() {
      return { walletAddress: WALLET, registryId: "60000000-0000-4000-8000-000000000006", registryVersion: 1 };
    },
    bindingSettlementMetadata(binding) {
      return binding ? { registry_id: binding.registryId, registry_version: binding.registryVersion, wallet_address: binding.walletAddress } : null;
    },
  });

  function restore() {
    for (const [key, value] of Object.entries(env)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
  return { routes, calls, restore };
}

function resRecorder() {
  return {
    statusCode: 200,
    body: null,
    status(code) { this.statusCode = code; return this; },
    json(body) { this.body = body; return this; },
  };
}
function request(body, key = KEY) {
  return { body, get(name) { return name.toLowerCase() === "x-api-key" ? key : null; } };
}

test("reconciliation endpoint defaults to dry-run and does not complete or settle", async () => {
  const h = makeHarness();
  try {
    const res = resRecorder();
    await h.routes.get("POST /api/core-stake-admission/reconcile")(request({}), res);
    assert.equal(res.statusCode, 200);
    assert.equal(res.body.dry_run, true);
    assert.equal(res.body.summary.would_settle, 1);
    assert.equal(h.calls.complete, 0);
    assert.equal(h.calls.writer, 0);
    assert.equal(h.calls.release, 0);
  } finally { h.restore(); }
});

test("reconciliation rejects an incorrect dedicated API key", async () => {
  const h = makeHarness();
  try {
    const res = resRecorder();
    await h.routes.get("POST /api/core-stake-admission/reconcile")(request({ dry_run: true }, "wrong-key"), res);
    assert.equal(res.statusCode, 401);
    assert.equal(h.calls.list, 0);
  } finally { h.restore(); }
});

test("execution settles an already Pi-completed payment through the existing Core writer", async () => {
  const h = makeHarness();
  try {
    const res = resRecorder();
    await h.routes.get("POST /api/core-stake-admission/reconcile")(request({ dry_run: false }, KEY), res);
    assert.equal(res.statusCode, 200);
    assert.equal(res.body.dry_run, false);
    assert.equal(res.body.summary.settled, 1);
    assert.equal(h.calls.writer, 1);
    assert.equal(h.calls.complete, 0);
  } finally { h.restore(); }
});

test("execution completes only an approved payment with verified on-chain transaction", async () => {
  const h = makeHarness({ initialPayment: makePayment({ developer_completed: false }) });
  try {
    const res = resRecorder();
    await h.routes.get("POST /api/core-stake-admission/reconcile")(request({ dry_run: false }, KEY), res);
    assert.equal(res.statusCode, 200);
    assert.equal(res.body.summary.settled, 1);
    assert.equal(h.calls.complete, 1);
    assert.equal(h.calls.writer, 1);
  } finally { h.restore(); }
});

test("inactive Core project blocks automatic settlement", async () => {
  const h = makeHarness({ projectActive: false });
  try {
    const res = resRecorder();
    await h.routes.get("POST /api/core-stake-admission/reconcile")(request({ dry_run: false }, KEY), res);
    assert.equal(res.statusCode, 200);
    assert.equal(res.body.summary.needs_review, 1);
    assert.equal(h.calls.complete, 0);
    assert.equal(h.calls.writer, 0);
  } finally { h.restore(); }
});

test("verified Pi cancellation releases admission but never settles", async () => {
  const h = makeHarness({ initialPayment: makePayment({ cancelled: true, developer_approved: false, developer_completed: false }) });
  try {
    const res = resRecorder();
    await h.routes.get("POST /api/core-stake-admission/reconcile")(request({ dry_run: false }, KEY), res);
    assert.equal(res.statusCode, 200);
    assert.equal(res.body.summary.released, 1);
    assert.equal(h.calls.release, 1);
    assert.equal(h.calls.writer, 0);
    assert.equal(h.calls.complete, 0);
  } finally { h.restore(); }
});

test("wrong Pi sender is quarantined for review and cannot mutate financial state", async () => {
  const badPayment = makePayment();
  badPayment.user_uid = "some-other-pi-uid";
  const h = makeHarness({ initialPayment: badPayment });
  try {
    const res = resRecorder();
    await h.routes.get("POST /api/core-stake-admission/reconcile")(request({ dry_run: false }, KEY), res);
    assert.equal(res.statusCode, 200);
    assert.equal(res.body.summary.needs_review, 1);
    assert.equal(h.calls.complete, 0);
    assert.equal(h.calls.writer, 0);
    assert.equal(h.calls.release, 0);
  } finally { h.restore(); }
});

test("execution is refused when the separate execution feature gate is off", async () => {
  const h = makeHarness();
  try {
    process.env.CORE_STAKE_ADMISSION_RECONCILIATION_EXECUTION_ENABLED = "false";
    const res = resRecorder();
    await h.routes.get("POST /api/core-stake-admission/reconcile")(request({ dry_run: false }, KEY), res);
    assert.equal(res.statusCode, 403);
    assert.equal(res.body.code, "RECONCILIATION_EXECUTION_DISABLED");
    assert.equal(h.calls.list, 0);
    assert.equal(h.calls.complete, 0);
    assert.equal(h.calls.writer, 0);
  } finally { h.restore(); }
});
