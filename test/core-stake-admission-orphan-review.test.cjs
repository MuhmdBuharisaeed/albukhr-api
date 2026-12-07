"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const crypto = require("node:crypto");
const {
  createCoreStakeAdmissionOrphanReviewRouter,
  normalizeOrphanReviewCandidate,
  normalizeVerificationCandidate,
  canonicalDecimal,
  validatePiPayment,
  authorizeSuperAdmin,
} = require("../src/core-stake-admission-orphan-review");

const KEY = "test-orphan-review-secret-not-for-production";
const ADMIN_ID = "50000000-0000-4000-8000-000000000005";
const IDS = {
  admission: "40000000-0000-4000-8000-000000000004",
  project: "10000000-0000-4000-8000-000000000001",
  term: "20000000-0000-4000-8000-000000000002",
  acceptance: "30000000-0000-4000-8000-000000000003",
};
const TERM_HASH = "a".repeat(64);
const POLICY_HASH = "b".repeat(64);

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
    term_hash: TERM_HASH,
    policy_revision: "ALB-FIN-GOV-SPEC-001-v1",
    policy_hash: POLICY_HASH,
    session_fingerprint: "c".repeat(64),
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

function payment(overrides = {}) {
  return {
    identifier: "pi-payment-exact-1",
    user_uid: "verified-mainnet-pi-uid",
    amount: 12.5,
    memo: "Core investment",
    network: "Pi Network",
    direction: "user_to_app",
    to_address: "MAINNET_GLOBAL_RECEIVING_WALLET",
    created_at: "2026-12-07T08:40:30.000Z",
    metadata: {
      network: "mainnet",
      action: "core_investment",
      core_stake_admission_id: IDS.admission,
      core_stake_admission_version: "v1",
      project_code: "AZMAN-4080",
      duration_days: 90,
      term_version_id: IDS.term,
      acceptance_id: IDS.acceptance,
      term_hash: TERM_HASH,
      policy_revision: "ALB-FIN-GOV-SPEC-001-v1",
      policy_hash: POLICY_HASH,
    },
    status: {
      developer_approved: false,
      transaction_verified: false,
      developer_completed: false,
      cancelled: false,
      user_cancelled: false,
    },
    transaction: null,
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
    headers: { authorization: `Bearer ${key}` },
    body: {},
    get(name) { return name.toLowerCase() === "x-api-key" ? key : null; },
  };
}

function makeHarness({ rows = [candidate()], rpcError = null, detail = candidate(),
  detailFlags = {}, piPayment = payment(), binding = null,
  authorizeAdmin = async () => ADMIN_ID, beginAllowed = true, auditWriteError = false } = {}) {
  const routes = new Map();
  const calls = { rpc: [], schema: 0, getPayment: 0, getBinding: 0, authorizeAdmin: 0 };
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
        post(path, ...handlers) { routes.set(`POST ${path}`, handlers); },
      };
    },
  };
  const supabase = {
    schema(name) {
      calls.schema += 1;
      assert.equal(name, "albukhr_security");
      return {
        async rpc(name, args) {
          calls.rpc.push({ name, args });
          if (rpcError) return { data: null, error: rpcError };
          if (name === "list_core_stake_admission_orphan_review_candidates_v1") {
            assert.ok(Number.isInteger(args.p_limit));
            assert.ok(args.p_limit >= 1 && args.p_limit <= 25);
            return { data: { success: true, network: "mainnet", candidate_count: rows.length, candidates: rows }, error: null };
          }
          if (name === "get_core_stake_admission_orphan_review_candidate_v1") {
            assert.equal(args.p_admission_id, IDS.admission);
            return { data: {
              success: true,
              network: "mainnet",
              candidate: detail,
              payment_id_already_bound: detailFlags.payment_id_already_bound === true,
              core_payment_record_exists: detailFlags.core_payment_record_exists === true,
            }, error: null };
          }
          if (name === "is_core_stake_admission_orphan_review_super_admin_v1") {
            return { data: true, error: null };
          }
          if (name === "begin_core_stake_admission_orphan_payment_verification_v1") {
            assert.equal(args.p_admin_user_id, ADMIN_ID);
            return { data: {
              success: true,
              network: "mainnet",
              allowed: beginAllowed,
              attempt_limit: 5,
              window_seconds: 900,
              retry_after_seconds: beginAllowed ? 0 : 420,
            }, error: null };
          }
          if (name === "record_core_stake_admission_orphan_payment_result_v1") {
            if (auditWriteError) return { data: null, error: { message: "private audit write detail" } };
            return { data: { success: true, network: "mainnet", recorded: true, request_id: args.p_request_id }, error: null };
          }
          throw new Error(`Unexpected RPC ${name}`);
        },
      };
    },
  };

  const router = createCoreStakeAdmissionOrphanReviewRouter({
    express,
    supabase,
    authorizeAdmin: async (...args) => { calls.authorizeAdmin += 1; return authorizeAdmin(...args); },
    getPayment: async (paymentId) => { calls.getPayment += 1; assert.equal(paymentId, "pi-payment-exact-1"); return piPayment; },
    getPaymentBinding: async (_db, input) => {
      calls.getBinding += 1;
      assert.equal(input.projectType, "core");
      assert.equal(input.projectId, IDS.project);
      assert.equal(input.payerPiUid, "verified-mainnet-pi-uid");
      assert.equal(input.action, "core_investment");
      return binding;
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

async function invokePost(harness, req, res) {
  const handlers = harness.routes.get("POST /api/core-stake-admission/orphan-review/verify-payment");
  assert.ok(Array.isArray(handlers), "verification route middleware chain must be registered");
  let index = 0;
  async function dispatch() {
    if (index >= handlers.length) return;
    const handler = handlers[index++];
    let nextPromise = null;
    const next = () => {
      nextPromise = dispatch();
      return nextPromise;
    };
    await handler(req, res, next);
    if (nextPromise) await nextPromise;
  }
  await dispatch();
}

function validBinding(overrides = {}) {
  return {
    paymentId: "pi-payment-exact-1",
    projectType: "core",
    projectId: IDS.project,
    payerPiUid: "verified-mainnet-pi-uid",
    amount: 12.5,
    action: "core_investment",
    registryId: "60000000-0000-4000-8000-000000000006",
    registryVersion: 3,
    walletAddress: "MAINNET_GLOBAL_RECEIVING_WALLET",
    state: "bound",
    ...overrides,
  };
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

test("verification candidate requires valid immutable policy and term hashes", () => {
  const result = normalizeVerificationCandidate(candidate());
  assert.equal(result.term_hash, TERM_HASH);
  assert.equal(result.policy_hash, POLICY_HASH);
  assert.throws(() => normalizeVerificationCandidate(candidate({ term_hash: "bad" })), /invalid immutable contract hashes/i);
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

test("decimal comparison is exact and handles exponent notation", () => {
  assert.equal(canonicalDecimal("12.5000", "a"), canonicalDecimal(12.5, "b"));
  assert.equal(canonicalDecimal("0.0000001", "a"), canonicalDecimal(1e-7, "b"));
  assert.notEqual(canonicalDecimal("12.500001", "a"), canonicalDecimal(12.5, "b"));
  assert.throws(() => canonicalDecimal(-1, "amount"), /positive decimal/i);
});

test("Pi PaymentDTO is accepted only when identity, amount, and immutable admission metadata match", () => {
  const result = validatePiPayment(payment(), normalizeVerificationCandidate(candidate()), "pi-payment-exact-1");
  assert.equal(result.payment_id, "pi-payment-exact-1");
  assert.equal(result.state, "pending");
  assert.equal(result.transaction_id, null);
  assert.throws(
    () => validatePiPayment(payment({ user_uid: "someone-else" }), normalizeVerificationCandidate(candidate()), "pi-payment-exact-1"),
    (error) => error.code === "PI_PAYMENT_IDENTITY_MISMATCH"
  );
  assert.throws(
    () => validatePiPayment(payment({ amount: 12.6 }), normalizeVerificationCandidate(candidate()), "pi-payment-exact-1"),
    (error) => error.code === "PI_PAYMENT_AMOUNT_MISMATCH"
  );
  assert.throws(
    () => validatePiPayment(payment({ metadata: { ...payment().metadata, policy_hash: "wrong" } }), normalizeVerificationCandidate(candidate()), "pi-payment-exact-1"),
    (error) => error.code === "PI_PAYMENT_METADATA_MISMATCH"
  );
  assert.throws(
    () => validatePiPayment(payment({ status: { ...payment().status, cancelled: true, developer_completed: true } }), normalizeVerificationCandidate(candidate()), "pi-payment-exact-1"),
    (error) => error.code === "PI_PAYMENT_STATUS_CONTRADICTORY"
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
    assert.equal(h.calls.rpc.length, 1);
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
    assert.equal(h.calls.rpc.length, 0);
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
    assert.equal(h.calls.rpc.length, 0);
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
    assert.equal(h.calls.rpc.length, 0);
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
    assert.equal(h.calls.rpc.length, 1);
  } finally {
    h.restore();
  }
});

test("AAL2 Super Admin can verify a payment reference without attaching it", async () => {
  const h = makeHarness({ binding: validBinding() });
  try {
    const req = request();
    req.body = { admission_id: IDS.admission, payment_id: "pi-payment-exact-1" };
    const res = resRecorder();
    await invokePost(h, req, res);
    assert.equal(res.statusCode, 200);
    assert.equal(res.body.success, true);
    assert.equal(res.body.mode, "read_only_verification");
    assert.equal(res.body.reference_attached, false);
    assert.equal(res.body.payment.payment_id, "pi-payment-exact-1");
    assert.equal(res.body.receiving_wallet_binding.state, "bound");
    assert.equal(h.calls.authorizeAdmin, 1);
    assert.equal(h.calls.getPayment, 1);
    assert.equal(h.calls.getBinding, 1);
    assert.deepEqual(h.calls.rpc.map((x) => x.name), [
      "begin_core_stake_admission_orphan_payment_verification_v1",
      "get_core_stake_admission_orphan_review_candidate_v1",
      "record_core_stake_admission_orphan_payment_result_v1",
    ]);
    const startAudit = h.calls.rpc[0].args;
    const finishAudit = h.calls.rpc[2].args;
    const expectedFingerprint = crypto.createHash("sha256").update("pi-payment-exact-1", "utf8").digest("hex");
    assert.equal(startAudit.p_payment_id_sha256, expectedFingerprint);
    assert.equal(finishAudit.p_payment_id_sha256, expectedFingerprint);
    assert.equal(finishAudit.p_success, true);
    assert.equal(finishAudit.p_outcome_code, "PAYMENT_VERIFIED_READ_ONLY");
    assert.equal(JSON.stringify([startAudit, finishAudit]).includes("pi-payment-exact-1"), false);
    assert.equal(res.body.audit.recorded, true);
    assert.equal(res.body.audit.request_id, startAudit.p_request_id);
  } finally {
    h.restore();
  }
});

test("the DB-backed Super Admin rate limit blocks the sixth attempt before any admission or Pi lookup", async () => {
  const h = makeHarness({ beginAllowed: false, binding: validBinding() });
  try {
    const req = request();
    req.body = { admission_id: IDS.admission, payment_id: "pi-payment-exact-1" };
    const res = resRecorder();
    await invokePost(h, req, res);
    assert.equal(res.statusCode, 429);
    assert.equal(res.body.code, "CORE_ORPHAN_VERIFICATION_RATE_LIMITED");
    assert.equal(res.body.retry_after_seconds, 420);
    assert.equal(h.calls.getPayment, 0);
    assert.equal(h.calls.getBinding, 0);
    assert.deepEqual(h.calls.rpc.map((x) => x.name), [
      "begin_core_stake_admission_orphan_payment_verification_v1",
    ]);
  } finally {
    h.restore();
  }
});

test("failed Pi identity verification is recorded with a hashed payment reference", async () => {
  const h = makeHarness({
    piPayment: payment({ user_uid: "different-pi-uid" }),
    binding: validBinding(),
  });
  try {
    const req = request();
    req.body = { admission_id: IDS.admission, payment_id: "pi-payment-exact-1" };
    const res = resRecorder();
    await invokePost(h, req, res);
    assert.equal(res.statusCode, 409);
    assert.equal(res.body.code, "PI_PAYMENT_IDENTITY_MISMATCH");
    const resultAudit = h.calls.rpc.find((x) => x.name === "record_core_stake_admission_orphan_payment_result_v1");
    assert.ok(resultAudit);
    assert.equal(resultAudit.args.p_success, false);
    assert.equal(resultAudit.args.p_outcome_code, "PI_PAYMENT_IDENTITY_MISMATCH");
    assert.equal(resultAudit.args.p_payment_id_sha256,
      crypto.createHash("sha256").update("pi-payment-exact-1", "utf8").digest("hex"));
    assert.equal(JSON.stringify(resultAudit.args).includes("pi-payment-exact-1"), false);
  } finally {
    h.restore();
  }
});

test("a positive payment check fails closed when the final audit event cannot be persisted", async () => {
  const h = makeHarness({ binding: validBinding(), auditWriteError: true });
  try {
    const req = request();
    req.body = { admission_id: IDS.admission, payment_id: "pi-payment-exact-1" };
    const res = resRecorder();
    await invokePost(h, req, res);
    assert.equal(res.statusCode, 503);
    assert.equal(res.body.code, "ORPHAN_REVIEW_AUDIT_FAILED");
    assert.equal(h.calls.getPayment, 1);
    assert.equal(h.calls.getBinding, 1);
    assert.equal(res.body.success, false);
    assert.equal(res.body.reference_attached, undefined);
  } finally {
    h.restore();
  }
});

test("already-used payment IDs are rejected before contacting Pi", async () => {
  const h = makeHarness({ detailFlags: { payment_id_already_bound: true }, binding: validBinding() });
  try {
    const req = request();
    req.body = { admission_id: IDS.admission, payment_id: "pi-payment-exact-1" };
    const res = resRecorder();
    await invokePost(h, req, res);
    assert.equal(res.statusCode, 409);
    assert.equal(res.body.code, "PI_PAYMENT_ALREADY_RECORDED");
    assert.equal(h.calls.getPayment, 0);
    assert.equal(h.calls.getBinding, 0);
  } finally {
    h.restore();
  }
});

test("unmatched receiving-wallet binding prevents a positive verification result", async () => {
  const h = makeHarness({ binding: null });
  try {
    const req = request();
    req.body = { admission_id: IDS.admission, payment_id: "pi-payment-exact-1" };
    const res = resRecorder();
    await invokePost(h, req, res);
    assert.equal(res.statusCode, 409);
    assert.equal(res.body.code, "MAINNET_WALLET_BINDING_REQUIRED");
    assert.equal(res.body.success, false);
  } finally {
    h.restore();
  }
});

test("verification route is disabled before Admin or Pi access when the feature gate is off", async () => {
  const h = makeHarness({ binding: validBinding() });
  try {
    process.env.CORE_STAKE_ADMISSION_RECONCILIATION_ENABLED = "false";
    const req = request();
    req.body = { admission_id: IDS.admission, payment_id: "pi-payment-exact-1" };
    const res = resRecorder();
    await invokePost(h, req, res);
    assert.equal(res.statusCode, 503);
    assert.equal(h.calls.authorizeAdmin, 0);
    assert.equal(h.calls.getPayment, 0);
    assert.equal(h.calls.rpc.length, 0);
  } finally {
    h.restore();
  }
});

test("Super Admin authorization requires verified token, AAL2 and the trusted active-role RPC", async () => {
  const calls = [];
  const db = {
    auth: {
      async getUser(token) {
        calls.push(["getUser", token]);
        return { data: { user: { id: ADMIN_ID } }, error: null };
      },
      mfa: {
        async getAuthenticatorAssuranceLevel(token) {
          calls.push(["aal", token]);
          return { data: { currentLevel: "aal2" }, error: null };
        },
      },
    },
    schema(name) {
      assert.equal(name, "albukhr_security");
      return { async rpc(name, args) {
        calls.push([name, args]);
        return { data: true, error: null };
      } };
    },
  };
  const userId = await authorizeSuperAdmin(db, request());
  assert.equal(userId, ADMIN_ID);
  assert.equal(calls[2][0], "is_core_stake_admission_orphan_review_super_admin_v1");

  db.auth.mfa.getAuthenticatorAssuranceLevel = async () => ({ data: { currentLevel: "aal1" }, error: null });
  await assert.rejects(() => authorizeSuperAdmin(db, request()), (error) => error.code === "ADMIN_AAL2_REQUIRED");
});

test("rate-and-audit migration is private, serialized, and does not mutate financial records", () => {
  const migrationPath = path.join(
    __dirname,
    "..",
    "migrations",
    "20261207150000_mainnet_core_orphan_payment_verification_rate_audit_v1.sql"
  );
  assert.ok(fs.existsSync(migrationPath), "rate-and-audit migration must ship with the API changes");
  const migration = fs.readFileSync(migrationPath, "utf8");
  assert.match(migration, /pg_advisory_xact_lock/i);
  assert.match(migration, /interval '15 minutes'/i);
  assert.match(migration, /v_recent_count >= 5/i);
  assert.match(migration, /SECURITY DEFINER/i);
  assert.match(migration, /SET search_path TO ''/i);
  assert.match(migration, /auth\.jwt\(\)->>'role'.*service_role/is);
  assert.match(migration, /REVOKE ALL ON FUNCTION[\s\S]*FROM PUBLIC, anon, authenticated, service_role/i);
  assert.match(migration, /GRANT EXECUTE ON FUNCTION[\s\S]*TO service_role, postgres/i);
  assert.match(migration, /payment_id_sha256/);
  assert.doesNotMatch(
    migration,
    /(?:INSERT\s+INTO|UPDATE|DELETE\s+FROM)\s+(?:albukhr_security\.)?core_stake_admissions|(?:INSERT\s+INTO|UPDATE|DELETE\s+FROM)\s+public\.(?:core_investment_payments|stakes|project_treasury|global_treasury)/i
  );
  assert.ok("record_core_stake_admission_orphan_payment_result_v1".length <= 63);
});

test("server mounts the orphan-review router with the shared Mainnet Supabase client", (t) => {
  const serverPath = path.join(__dirname, "..", "server.js");
  if (!fs.existsSync(serverPath)) return t.skip("server.js is present in the complete repository CI checkout.");
  const serverSource = fs.readFileSync(serverPath, "utf8");
  assert.match(serverSource, /const\s*\{\s*supabase\s*\}\s*=\s*require\(["']\.\/src\/supabase-client["']\)/);
  assert.match(serverSource, /createCoreStakeAdmissionOrphanReviewRouter\s*\}\s*=\s*require\(["']\.\/src\/core-stake-admission-orphan-review["']\)/);
  assert.match(serverSource, /app\.use\(\s*createCoreStakeAdmissionOrphanReviewRouter\(\{\s*express,\s*supabase\s*\}\)\s*\)/);
});
