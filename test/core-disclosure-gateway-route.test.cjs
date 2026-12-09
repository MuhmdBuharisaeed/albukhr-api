"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const crypto = require("node:crypto");
const {
  createCoreDisclosureGatewayRouter,
  BUCKET
} = require("../src/core-disclosure-gateway");

const PROJECT_ID = "86737826-b6ab-48e0-a649-8e7cb75be14f";
const VERSION_ID = "46aaf51b-7dc0-431f-a93b-7f303470f6c8";
const ADMIN_ID = "720c3e22-1adb-4f11-b89c-087e7ca580db";
const REQUEST_ID = "a87c14c1-7f29-48d5-b46c-c0b26b1d8eb1";
const FILE_ID = "ed42bb2c-f841-49a1-a416-878b642a22ee";

function samplePdf() {
  return Buffer.from("%PDF-1.7\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF\n", "ascii");
}

function fixture({ assurance = "aal2", rpcResult = null, rpcError = null, rpcThrows = null, principal = null } = {}) {
  const state = { uploads: [], removals: [], rpcCalls: [], headers: {} };
  let routeHandler = null;
  const express = {
    Router() {
      return {
        post(path, handler) {
          assert.equal(path, "/:projectId/preparation/:sectionVersionId/disclosure-documents");
          routeHandler = handler;
        }
      };
    }
  };
  const db = {
    storage: {
      from(bucket) {
        assert.equal(bucket, BUCKET);
        return {
          async upload(path, bytes, options) {
            state.uploads.push({ path, bytes: Buffer.from(bytes), options });
            return { data: { path }, error: null };
          },
          async remove(paths) {
            state.removals.push(...paths);
            return { data: paths.map((path) => ({ name: path })), error: null };
          }
        };
      }
    },
    schema(schemaName) {
      assert.equal(schemaName, "albukhr_security");
      return {
        async rpc(name, args) {
          state.rpcCalls.push({ name, args });
          if (rpcThrows) throw rpcThrows;
          return {
            data: rpcResult || {
              success: true,
              replayed: false,
              disclosure_version_id: "13c40a5a-0b3c-4a9e-8070-b2a19015d7f8",
              version_no: 1,
              storage_path: args.p_storage_path
            },
            error: rpcError
          };
        }
      };
    }
  };

  const router = createCoreDisclosureGatewayRouter({
    express,
    supabase: db,
    randomUUID: () => FILE_ID,
    resolveAdminPrincipal: async (_db, token) => {
      assert.equal(token, "test-supabase-access-token");
      return principal || {
        principal_type: "supabase_auth_user",
        principal_id: ADMIN_ID,
        network: "mainnet",
        assurance_level: assurance
      };
    }
  });
  assert.ok(router);
  assert.equal(typeof routeHandler, "function");

  return {
    state,
    handler: routeHandler,
    async request({ headers = {}, body = samplePdf() } = {}) {
      const req = {
        params: { projectId: PROJECT_ID, sectionVersionId: VERSION_ID },
        headers: {
          authorization: "Bearer test-supabase-access-token",
          "content-type": "application/pdf",
          "idempotency-key": REQUEST_ID,
          "x-document-type": "investor_disclosure",
          "x-document-name": encodeURIComponent("Investor Disclosure.pdf"),
          ...headers
        },
        body
      };
      const res = {
        statusCode: 200,
        payload: null,
        set(name, value) { state.headers[name] = value; return this; },
        status(code) { this.statusCode = code; return this; },
        json(value) { this.payload = value; return this; }
      };
      await routeHandler(req, res);
      return res;
    }
  };
}

test("registers a server-hashed PDF only after an AAL2 Admin principal is resolved", async () => {
  const f = fixture();
  const response = await f.request();
  const bytes = samplePdf();
  assert.equal(response.statusCode, 201);
  assert.equal(response.payload.success, true);
  assert.equal(response.payload.network, "mainnet");
  assert.equal(f.state.uploads.length, 1);
  assert.equal(f.state.rpcCalls.length, 1);
  assert.equal(f.state.rpcCalls[0].name, "register_core_project_disclosure_verified_v1");
  assert.equal(f.state.rpcCalls[0].args.p_prepared_by, ADMIN_ID);
  assert.equal(f.state.rpcCalls[0].args.p_assurance_level, "aal2");
  assert.equal(f.state.rpcCalls[0].args.p_content_sha256, crypto.createHash("sha256").update(bytes).digest("hex"));
  assert.equal(f.state.headers["Cache-Control"], "no-store, no-cache, must-revalidate, private");
});

test("rejects a missing bearer token before resolving identity or uploading", async () => {
  const f = fixture();
  const response = await f.request({ headers: { authorization: "" } });
  assert.equal(response.statusCode, 401);
  assert.equal(response.payload.code, "AUTH_TOKEN_REQUIRED");
  assert.equal(f.state.uploads.length, 0);
  assert.equal(f.state.rpcCalls.length, 0);
});

test("rejects an AAL1 principal before storage upload", async () => {
  const f = fixture({ assurance: "aal1" });
  const response = await f.request();
  assert.equal(response.statusCode, 403);
  assert.equal(response.payload.code, "AAL2_ADMIN_REQUIRED");
  assert.equal(f.state.uploads.length, 0);
  assert.equal(f.state.rpcCalls.length, 0);
});

test("removes a private upload when the trusted registration RPC returns a definite SQL rejection", async () => {
  const f = fixture({ rpcError: { code: "42501" } });
  const response = await f.request();
  assert.equal(response.statusCode, 403);
  assert.equal(response.payload.code, "DOCUMENT_REGISTRATION_REJECTED");
  assert.equal(f.state.uploads.length, 1);
  assert.deepEqual(f.state.removals, [f.state.uploads[0].path]);
});

test("retains the private PDF when the registration RPC transport fails with an uncertain outcome", async () => {
  const f = fixture({ rpcThrows: new Error("socket closed after request dispatch") });
  const response = await f.request();
  assert.equal(response.statusCode, 503);
  assert.equal(response.payload.code, "DOCUMENT_REGISTRATION_UNCERTAIN");
  assert.equal(f.state.uploads.length, 1);
  assert.equal(f.state.rpcCalls.length, 1);
  assert.deepEqual(f.state.removals, []);
});

test("retains the private PDF when the RPC response cannot confirm whether registration committed", async () => {
  const f = fixture({ rpcResult: { success: false } });
  const response = await f.request();
  assert.equal(response.statusCode, 503);
  assert.equal(response.payload.code, "DOCUMENT_REGISTRATION_UNCONFIRMED");
  assert.equal(f.state.uploads.length, 1);
  assert.deepEqual(f.state.removals, []);
});

test("removes the duplicate object when a later idempotency request replays an existing record", async () => {
  const f = fixture({
    rpcResult: {
      success: true,
      replayed: true,
      disclosure_version_id: "13c40a5a-0b3c-4a9e-8070-b2a19015d7f8",
      version_no: 1,
      storage_path: "mainnet/original/document.pdf"
    }
  });
  const response = await f.request();
  assert.equal(response.statusCode, 200);
  assert.equal(response.payload.data.replayed, true);
  assert.deepEqual(f.state.removals, [f.state.uploads[0].path]);
});

test("rejects a service principal that is not a verified Supabase Auth user", async () => {
  const f = fixture({
    principal: {
      principal_type: "api_key",
      principal_id: ADMIN_ID,
      network: "mainnet",
      assurance_level: "aal2"
    }
  });
  const response = await f.request();
  assert.equal(response.statusCode, 403);
  assert.equal(response.payload.code, "AAL2_ADMIN_REQUIRED");
  assert.equal(f.state.uploads.length, 0);
});
