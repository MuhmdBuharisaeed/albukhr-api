"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const {
  createCoreStakeAdmissionOrphanReviewRouter,
  normalizeOrphanReviewCandidate,
} = require("../src/core-stake-admission-orphan-review");

const KEY = "test-orphan-review-secret-not-for-production";
const IDS = {
  admission: "40000000-0000-4000-8000-000000000004",
  project: "10000000-0000-4000-8000-000000000001",
  term: "20000000-0000-4000-8000-000000000002",
  acceptance: "30000000-0000-4000-8000-000000000003",
};

function candidate(overrides = {}) {
  return {
    admission_id: IDS.admission,
    project_id: IDS.project,
    project_code: "AZMAN-4080",
    payer_pi_uid: "verified-mainnet-pi-uid",
    network: "mainnet",
    asset_code: "PI",
    project_type: "core",
    amount: "12.5",
    duration_days: 90,
    term_version_id: IDS.term,
    acceptance_id: IDS.acceptance,
    state: "uncertain",
    payment_id: null,
    expires_at: "2026-12-07T09:00:00.000Z",
    created_at: "2026-12-07T08:40:00.000Z",
    updated_at: "2026-12-07T08:41:00.000Z",
    latest_event_type: "uncertain",
    latest_event_at: "2026-12-07T08:41:00.000Z",
    ...overrides,
  };
}

function resRecorder() {
  return {
    statusCode: 200,
    body: null,
    status(code) { this.statusCode = code; return this; },
    json(body) { this.body = body; return this; },
  };
}

function request(key = KEY, query = {}) {
  return {
    query,
    get(name) { return name.toLowerCase() === "x-api-key" ? key : null; },
  };
}

function makeHarness({ rows = [candidate()], rpcError = null } = {}) {
  const routes = new Map();
  const calls = { rpc: 0, schema: 0 };
  const env = {
    CORE_STAKE_ADMISSION_RECONCILIATION_ENABLED: process.env.CORE_STAKE_ADMISSION_RECONCILIATION_ENABLED,
    CORE_STAKE_ADMISSION_RECONCILIATION_KEY: process.env.CORE_STAKE_ADMISSION_RECONCILIATION_KEY,
  };
  process.env.CORE_STAKE_ADMISSION_RECONCILIATION_ENABLED = "true";
  process.env.CORE_STAKE_ADMISSION_RECONCILIATION_KEY = KEY;

  const express = {
    Router() {
      return {
        get(path, handler) { routes.set(`GET ${path}`, handler); },
      };
    },
  };
  const supabase = {
    schema(name) {
      calls.schema += 1;
      assert.equal(name, "albukhr_security");
      return {
        async rpc(name, args) {
          calls.rpc += 1;
          assert.equal(name, "list_core_stake_admission_orphan_review_candidates_v1");
          assert.ok(Number.isInteger(args.p_limit));
          assert.ok(args.p_limit >= 1 && args.p_limit <= 25);
          return rpcError
            ? { data: null, error: rpcError }
            : { data: { success: true, network: "mainnet", candidate_count: rows.length, candidates: rows }, error: null };
        },
      };
    },
  };

  const router = createCoreStakeAdmissionOrphanReviewRouter({ express, supabase });
  function restore() {
    for (const [key, value] of Object.entries(env)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
  return { routes, calls, restore };
}

test("normalizer returns only a strict Mainnet Core uncertain null-payment candidate", () => {
  const result = normalizeOrphanReviewCandidate(candidate());
  assert.equal(result.network, "mainnet");
  assert.equal(result.project_type, "core");
  assert.equal(result.asset_code, "PI");
  assert.equal(result.state, "uncertain");
  assert.equal(result.payment_id, null);
  assert.equal(result.payer_pi_uid, "verified-mainnet-pi-uid");
});

test("normalizer rejects a candidate outside the orphan scope", () => {
  assert.throws(
    () => normalizeOrphanReviewCandidate(candidate({ payment_id: "pi-payment-1" })),
    (error) => error.code === "ORPHAN_REVIEW_SCOPE_INVALID"
  );
  assert.throws(
    () => normalizeOrphanReviewCandidate(candidate({ network: "testnet" })),
    (error) => error.code === "ORPHAN_REVIEW_SCOPE_INVALID"
  );
});

test("read-only endpoint returns bounded orphan review candidates", async () => {
  const h = makeHarness({ rows: [candidate()] });
  try {
    const res = resRecorder();
    await h.routes.get("GET /api/core-stake-admission/orphan-review")(request(KEY, { limit: "10" }), res);
    assert.equal(res.statusCode, 200);
    assert.equal(res.body.success, true);
    assert.equal(res.body.network, "mainnet");
    assert.equal(res.body.mode, "read_only");
    assert.equal(res.body.scanned, 1);
    assert.equal(res.body.candidates[0].payment_id, null);
    assert.equal(h.calls.schema, 1);
    assert.equal(h.calls.rpc, 1);
  } finally {
    h.restore();
  }
});

test("incorrect API key is rejected before any database access", async () => {
  const h = makeHarness();
  try {
    const res = resRecorder();
    await h.routes.get("GET /api/core-stake-admission/orphan-review")(request("wrong-key"), res);
    assert.equal(res.statusCode, 401);
    assert.equal(h.calls.schema, 0);
    assert.equal(h.calls.rpc, 0);
  } finally {
    h.restore();
  }
});

test("disabled feature gate blocks the endpoint before database access", async () => {
  const h = makeHarness();
  try {
    process.env.CORE_STAKE_ADMISSION_RECONCILIATION_ENABLED = "false";
    const res = resRecorder();
    await h.routes.get("GET /api/core-stake-admission/orphan-review")(request(), res);
    assert.equal(res.statusCode, 503);
    assert.equal(res.body.code, "CORE_ORPHAN_REVIEW_DISABLED");
    assert.equal(h.calls.schema, 0);
    assert.equal(h.calls.rpc, 0);
  } finally {
    h.restore();
  }
});

test("invalid batch size is rejected before database access", async () => {
  const h = makeHarness();
  try {
    const res = resRecorder();
    await h.routes.get("GET /api/core-stake-admission/orphan-review")(request(KEY, { limit: "26" }), res);
    assert.equal(res.statusCode, 400);
    assert.equal(h.calls.schema, 0);
    assert.equal(h.calls.rpc, 0);
  } finally {
    h.restore();
  }
});

test("RPC failures are returned without leaking database error details", async () => {
  const h = makeHarness({ rpcError: { message: "private SQL detail" } });
  try {
    const res = resRecorder();
    await h.routes.get("GET /api/core-stake-admission/orphan-review")(request(), res);
    assert.equal(res.statusCode, 503);
    assert.equal(res.body.code, "ORPHAN_REVIEW_LOOKUP_FAILED");
    assert.equal(res.body.error.includes("private SQL detail"), false);
    assert.equal(h.calls.rpc, 1);
  } finally {
    h.restore();
  }
});


test("server mounts the orphan-review router with the shared Mainnet Supabase client", () => {
  const serverSource = fs.readFileSync(path.join(__dirname, "..", "server.js"), "utf8");

  assert.match(
    serverSource,
    /const\s*\{\s*supabase\s*\}\s*=\s*require\(["']\.\/src\/supabase-client["']\)/
  );
  assert.match(
    serverSource,
    /createCoreStakeAdmissionOrphanReviewRouter\s*\}\s*=\s*require\(["']\.\/src\/core-stake-admission-orphan-review["']\)/
  );
  assert.match(
    serverSource,
    /app\.use\(\s*createCoreStakeAdmissionOrphanReviewRouter\(\{\s*express,\s*supabase\s*\}\)\s*\)/
  );
});
