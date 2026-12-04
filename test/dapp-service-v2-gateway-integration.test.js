"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const Module = require("node:module");

function loadGatewayWithLightweightDependencyStubs() {
  const registered = [];
  const router = {
    get(route, handler) { registered.push({ method: "GET", route, handler }); return this; },
    post(route, handler) { registered.push({ method: "POST", route, handler }); return this; },
    registered
  };
  const expressStub = { Router: () => router };
  const originalLoad = Module._load;
  const gatewayPath = require.resolve("../src/dapp-service-v2-gateway");
  delete require.cache[gatewayPath];
  Module._load = function (request, parent, isMain) {
    if (request === "express") return expressStub;
    if (request === "@supabase/supabase-js") return { createClient: () => { throw new Error("unexpected createClient call in stubbed test"); } };
    return originalLoad.call(this, request, parent, isMain);
  };
  try {
    const gateway = require("../src/dapp-service-v2-gateway");
    return { ...gateway, router };
  } finally {
    Module._load = originalLoad;
  }
}

const REQUEST_ID = "11111111-1111-4111-8111-111111111111";
const QUOTE_ID = "22222222-2222-4222-8222-222222222222";
const PAYMENT_ID = "pi-dapp-service-payment";
const PI_UID = "verified-mainnet-pi-user";
const TXID = "c".repeat(64);
const WALLET = "G" + "C".repeat(55);

function payment(overrides = {}) {
  return {
    identifier: PAYMENT_ID,
    user_uid: PI_UID,
    amount: 17.25,
    memo: "ALBUKHR dApp service",
    metadata: {
      service: "albukhr_dapp_service_v1",
      network: "mainnet",
      request_id: REQUEST_ID,
      quote_id: QUOTE_ID,
      quote_version: 2,
      applicant_pi_uid: PI_UID
    },
    from_address: "G" + "D".repeat(55),
    to_address: "",
    direction: "user_to_app",
    created_at: "2026-12-04T10:00:00.000Z",
    network: "Pi Network",
    status: {
      developer_approved: false,
      transaction_verified: false,
      developer_completed: false,
      cancelled: false,
      user_cancelled: false
    },
    transaction: null,
    ...overrides
  };
}

function makeDb({ requestStatus = "quote_accepted", requestPaymentStatus = "unpaid", paymentRecord = null } = {}) {
  const rpcCalls = [];
  const request = {
    id: REQUEST_ID,
    network: "mainnet",
    applicant_pi_uid: PI_UID,
    request_status: requestStatus,
    payment_status: requestPaymentStatus
  };
  const quote = {
    id: QUOTE_ID,
    request_id: REQUEST_ID,
    version_number: 2,
    quote_status: "accepted",
    currency_or_asset: "PI",
    total_amount: "17.25",
    valid_until: new Date(Date.now() + 60 * 60 * 1000).toISOString()
  };
  return {
    rpcCalls,
    from(table) {
      const builder = {
        select() { return this; },
        eq() { return this; },
        maybeSingle: async () => {
          if (table === "dapp_service_requests") return { data: request, error: null };
          if (table === "dapp_service_quotes") return { data: quote, error: null };
          if (table === "dapp_service_payments") return { data: paymentRecord, error: null };
          throw new Error("Unexpected database table: " + table);
        }
      };
      return builder;
    },
    async rpc(name, args) {
      rpcCalls.push({ name, args });
      return { data: { success: true, payment_status: name.endsWith("confirm_pi_payment") ? "confirmed" : "approved" }, error: null };
    }
  };
}

function response(status, body) {
  return {
    ok: status >= 200 && status < 300,
    status,
    async json() { return body; }
  };
}

function makeRes() {
  return {
    statusCode: 200,
    headers: {},
    body: null,
    set(name, value) { this.headers[name] = value; return this; },
    status(code) { this.statusCode = code; return this; },
    json(body) { this.body = body; return this; }
  };
}

function routerAndHandler(db, route, config = {}) {
  const loaded = loadGatewayWithLightweightDependencyStubs();
  const created = loaded.createDappServiceV2GatewayRouter({
    config: {
      network: "mainnet",
      url: "https://ribpntyqdleytsyktdfb.supabase.co",
      key: "service-role-test-key",
      anon: "anon-test-key",
      piKey: "pi-api-test-key",
      base: "https://api.minepi.com/v2",
      consent: "v1",
      payments: true,
      ...config
    },
    supabase: db
  });
  const selected = created.registered.find(item => item.method === "POST" && item.route === route);
  assert.ok(selected, "expected route to be registered: " + route);
  return selected.handler;
}

async function withFetch(fetchImpl, fn) {
  const previous = global.fetch;
  global.fetch = fetchImpl;
  try { return await fn(); }
  finally { global.fetch = previous; }
}

test("approval route links only a validated Mainnet U2A payment and records the approved official DTO", async () => {
  const db = makeDb();
  let approved = false;
  const handler = routerAndHandler(db, "/payments/approve");

  await withFetch(async (url, options = {}) => {
    if (url.endsWith("/me")) return response(200, { uid: PI_UID, username: "pioneer" });
    if (url.endsWith("/payments/" + PAYMENT_ID + "/approve")) {
      approved = true;
      return response(200, payment({ status: { ...payment().status, developer_approved: true } }));
    }
    if (url.endsWith("/payments/" + PAYMENT_ID)) {
      return response(200, payment({ status: { ...payment().status, developer_approved: approved } }));
    }
    throw new Error("Unexpected Pi endpoint: " + url + " " + options.method);
  }, async () => {
    const res = makeRes();
    await handler({
      headers: { authorization: "Bearer verified-user-token" },
      body: { paymentId: PAYMENT_ID, requestId: REQUEST_ID, quoteId: QUOTE_ID }
    }, res);
    assert.equal(res.statusCode, 200);
    assert.equal(res.body.paymentStatus, "approved");
  });

  assert.deepEqual(db.rpcCalls.map(x => x.name), [
    "dapp_service_prepare_pi_payment",
    "dapp_service_record_pi_approval"
  ]);
  const snapshot = db.rpcCalls[1].args.p_pi_payment_snapshot;
  assert.equal(snapshot.user_uid, PI_UID);
  assert.equal(snapshot.direction, "user_to_app");
  assert.equal(snapshot.network, "Pi Network");
});

test("approval route refuses an App-to-User or Testnet DTO before any payment RPC is written", async () => {
  for (const badFields of [{ direction: "app_to_user" }, { network: "Pi Testnet" }]) {
    const db = makeDb();
    const handler = routerAndHandler(db, "/payments/approve");
    await withFetch(async url => {
      if (url.endsWith("/me")) return response(200, { uid: PI_UID });
      if (url.endsWith("/payments/" + PAYMENT_ID)) return response(200, payment(badFields));
      throw new Error("Unexpected Pi endpoint: " + url);
    }, async () => {
      const res = makeRes();
      await handler({
        headers: { authorization: "Bearer verified-user-token" },
        body: { paymentId: PAYMENT_ID, requestId: REQUEST_ID, quoteId: QUOTE_ID }
      }, res);
      assert.equal(res.statusCode, 403);
    });
    assert.equal(db.rpcCalls.length, 0);
  }
});

test("completion route revalidates the final Pi DTO before the confirmation RPC", async () => {
  const db = makeDb({
    requestPaymentStatus: "pending_verification",
    paymentRecord: {
      payment_id: PAYMENT_ID,
      request_id: REQUEST_ID,
      quote_id: QUOTE_ID,
      applicant_pi_uid: PI_UID,
      payment_status: "approved",
      txid: null
    }
  });
  let completed = false;
  const handler = routerAndHandler(db, "/payments/complete");

  await withFetch(async url => {
    if (url.endsWith("/me")) return response(200, { uid: PI_UID, username: "pioneer" });
    if (url.endsWith("/payments/" + PAYMENT_ID + "/complete")) {
      completed = true;
      return response(200, {});
    }
    if (url.endsWith("/payments/" + PAYMENT_ID)) {
      if (!completed) {
        return response(200, payment({ status: {
          developer_approved: true,
          transaction_verified: false,
          developer_completed: false,
          cancelled: false,
          user_cancelled: false
        } }));
      }
      return response(200, payment({
        to_address: WALLET,
        status: {
          developer_approved: true,
          transaction_verified: true,
          developer_completed: true,
          cancelled: false,
          user_cancelled: false
        },
        transaction: { txid: TXID, verified: true, _link: "https://blockexplorer.minepi.com/tx/" + TXID }
      }));
    }
    throw new Error("Unexpected Pi endpoint: " + url);
  }, async () => {
    const res = makeRes();
    await handler({
      headers: { authorization: "Bearer verified-user-token" },
      body: { paymentId: PAYMENT_ID, txid: TXID }
    }, res);
    assert.equal(res.statusCode, 200);
    assert.equal(res.body.paymentStatus, "confirmed");
  });

  assert.deepEqual(db.rpcCalls.map(x => x.name), ["dapp_service_confirm_pi_payment"]);
  const snapshot = db.rpcCalls[0].args.p_pi_payment_snapshot;
  assert.equal(snapshot.user_uid, PI_UID);
  assert.equal(snapshot.direction, "user_to_app");
  assert.equal(snapshot.network, "Pi Network");
  assert.equal(snapshot.transaction.txid, TXID);
  assert.equal(snapshot.transaction.verified, true);
  assert.equal(snapshot.status.developer_completed, true);
});

test("completion refuses a final DTO whose official direction changes before confirmation", async () => {
  const db = makeDb({
    requestPaymentStatus: "pending_verification",
    paymentRecord: {
      payment_id: PAYMENT_ID,
      request_id: REQUEST_ID,
      quote_id: QUOTE_ID,
      applicant_pi_uid: PI_UID,
      payment_status: "approved",
      txid: null
    }
  });
  let completed = false;
  const handler = routerAndHandler(db, "/payments/complete");
  await withFetch(async url => {
    if (url.endsWith("/me")) return response(200, { uid: PI_UID });
    if (url.endsWith("/payments/" + PAYMENT_ID + "/complete")) { completed = true; return response(200, {}); }
    if (url.endsWith("/payments/" + PAYMENT_ID)) {
      return response(200, payment({
        direction: completed ? "app_to_user" : "user_to_app",
        status: completed ? {
          developer_approved: true,
          transaction_verified: true,
          developer_completed: true,
          cancelled: false,
          user_cancelled: false
        } : {
          developer_approved: true,
          transaction_verified: false,
          developer_completed: false,
          cancelled: false,
          user_cancelled: false
        },
        ...(completed ? { to_address: WALLET, transaction: { txid: TXID, verified: true, _link: "" } } : {})
      }));
    }
    throw new Error("Unexpected Pi endpoint: " + url);
  }, async () => {
    const res = makeRes();
    await handler({ headers: { authorization: "Bearer verified-user-token" }, body: { paymentId: PAYMENT_ID, txid: TXID } }, res);
    assert.equal(res.statusCode, 403);
  });
  assert.equal(db.rpcCalls.length, 0);
});

test("Render false flag keeps Pi approval disabled even when a Pi API key is present", async () => {
  const loaded = loadGatewayWithLightweightDependencyStubs();
  const config = loaded.readConfig({
    DAPP_SERVICE_NETWORK: "mainnet",
    DAPP_SERVICE_SUPABASE_URL: "https://ribpntyqdleytsyktdfb.supabase.co",
    DAPP_SERVICE_SUPABASE_SERVICE_ROLE_KEY: "service-role-test-key",
    DAPP_SERVICE_SUPABASE_ANON_KEY: "anon-test-key",
    PI_API_KEY: "pi-api-test-key",
    DAPP_SERVICE_PI_API_BASE: "https://api.minepi.com/v2",
    DAPP_SERVICE_PI_PAYMENTS_ENABLED: "false"
  });
  assert.equal(config.payments, false);

  const db = makeDb();
  const handler = routerAndHandler(db, "/payments/approve", { payments: false });
  let paymentApiCalls = 0;
  await withFetch(async url => {
    if (url.endsWith("/me")) return response(200, { uid: PI_UID });
    paymentApiCalls += 1;
    return response(200, payment());
  }, async () => {
    const res = makeRes();
    await handler({
      headers: { authorization: "Bearer verified-user-token" },
      body: { paymentId: PAYMENT_ID, requestId: REQUEST_ID, quoteId: QUOTE_ID }
    }, res);
    assert.equal(res.statusCode, 503);
    assert.equal(res.body.error, "Pi payments are disabled.");
  });
  assert.equal(paymentApiCalls, 0);
  assert.equal(db.rpcCalls.length, 0);
});
