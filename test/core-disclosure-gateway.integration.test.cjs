"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const http = require("node:http");
let express = null;
try { express = require("express"); } catch (_) { /* install project dependencies to run route integration tests */ }

const { createCoreDisclosureGatewayRouter, BUCKET } = require("../src/core-disclosure-gateway");

const PROJECT_ID = "86737826-b6ab-48e0-a649-8e7cb75be14f";
const VERSION_ID = "46aaf51b-7dc0-431f-a93b-7f303470f6c8";
const ADMIN_ID = "720c3e22-1adb-4f11-b89c-087e7ca580db";
const REQUEST_ID = "a87c14c1-7f29-48d5-b46c-c0b26b1d8eb1";

function pdfBytes() {
  return Buffer.from("%PDF-1.7\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF\n", "ascii");
}

async function startServer({ assurance = "aal2", rpcResult = null, rpcError = null } = {}) {
  if (!express) throw new Error("Express dependency is not installed.");
  const state = { uploaded: [], removed: [], rpcCalls: [] };
  const db = {
    storage: {
      from(bucket) {
        assert.equal(bucket, BUCKET);
        return {
          async upload(path, bytes, options) {
            state.uploaded.push({ path, bytes: Buffer.from(bytes), options });
            return { data: { path }, error: null };
          },
          async remove(paths) {
            state.removed.push(...paths);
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
    randomUUID: () => "ed42bb2c-f841-49a1-a416-878b642a22ee",
    resolveAdminPrincipal: async (_db, token) => {
      assert.equal(token, "test-supabase-access-token");
      return {
        principal_type: "supabase_auth_user",
        principal_id: ADMIN_ID,
        network: "mainnet",
        assurance_level: assurance
      };
    }
  });
  const app = express();
  app.use(
    "/api/core-projects/:projectId/preparation/:sectionVersionId/disclosure-documents",
    express.raw({ type: () => true, limit: "10mb" })
  );
  app.use("/api/core-projects", router);
  const server = http.createServer(app);
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  return { server, db, state, url: `http://127.0.0.1:${address.port}/api/core-projects/${PROJECT_ID}/preparation/${VERSION_ID}/disclosure-documents` };
}

if (!express) {
  test("Core disclosure route integration tests require project dependencies", { skip: true }, () => {});
} else {
  test("accepts an AAL2 Core Admin PDF and registers its server-computed digest", async (t) => {
    const fixture = await startServer();
    t.after(() => new Promise((resolve) => fixture.server.close(resolve)));
    const bytes = pdfBytes();
    const response = await fetch(fixture.url, {
      method: "POST",
      headers: {
        Authorization: "Bearer test-supabase-access-token",
        "Content-Type": "application/pdf",
        "Idempotency-Key": REQUEST_ID,
        "X-Document-Type": "investor_disclosure",
        "X-Document-Name": encodeURIComponent("Investor Disclosure.pdf")
      },
      body: bytes
    });
    const body = await response.json();
    assert.equal(response.status, 201);
    assert.equal(body.success, true);
    assert.equal(fixture.state.uploaded.length, 1);
    assert.equal(fixture.state.rpcCalls.length, 1);
    assert.equal(fixture.state.rpcCalls[0].name, "register_core_project_disclosure_verified_v1");
    assert.equal(fixture.state.rpcCalls[0].args.p_prepared_by, ADMIN_ID);
    assert.equal(fixture.state.rpcCalls[0].args.p_assurance_level, "aal2");
    assert.equal(body.data.content_sha256, require("node:crypto").createHash("sha256").update(bytes).digest("hex"));
  });

  test("rejects an AAL1 Admin before storage upload", async (t) => {
    const fixture = await startServer({ assurance: "aal1" });
    t.after(() => new Promise((resolve) => fixture.server.close(resolve)));
    const response = await fetch(fixture.url, {
      method: "POST",
      headers: {
        Authorization: "Bearer test-supabase-access-token",
        "Content-Type": "application/pdf",
        "Idempotency-Key": REQUEST_ID,
        "X-Document-Type": "consent_terms",
        "X-Document-Name": encodeURIComponent("Consent Terms.pdf")
      },
      body: pdfBytes()
    });
    assert.equal(response.status, 403);
    assert.equal(fixture.state.uploaded.length, 0);
    assert.equal(fixture.state.rpcCalls.length, 0);
  });

  test("removes a private upload when the trusted registration RPC rejects it", async (t) => {
    const fixture = await startServer({ rpcError: { code: "42501" } });
    t.after(() => new Promise((resolve) => fixture.server.close(resolve)));
    const response = await fetch(fixture.url, {
      method: "POST",
      headers: {
        Authorization: "Bearer test-supabase-access-token",
        "Content-Type": "application/pdf",
        "Idempotency-Key": REQUEST_ID,
        "X-Document-Type": "consent_terms",
        "X-Document-Name": encodeURIComponent("Consent Terms.pdf")
      },
      body: pdfBytes()
    });
    assert.equal(response.status, 403);
    assert.equal(fixture.state.uploaded.length, 1);
    assert.deepEqual(fixture.state.removed, [fixture.state.uploaded[0].path]);
  });

  test("removes duplicate upload when an idempotency key replays an existing record", async (t) => {
    const fixture = await startServer({
      rpcResult: {
        success: true,
        replayed: true,
        disclosure_version_id: "13c40a5a-0b3c-4a9e-8070-b2a19015d7f8",
        version_no: 1,
        storage_path: "mainnet/original/private-document.pdf"
      }
    });
    t.after(() => new Promise((resolve) => fixture.server.close(resolve)));
    const response = await fetch(fixture.url, {
      method: "POST",
      headers: {
        Authorization: "Bearer test-supabase-access-token",
        "Content-Type": "application/pdf",
        "Idempotency-Key": REQUEST_ID,
        "X-Document-Type": "consent_terms",
        "X-Document-Name": encodeURIComponent("Consent Terms.pdf")
      },
      body: pdfBytes()
    });
    const body = await response.json();
    assert.equal(response.status, 200);
    assert.equal(body.data.replayed, true);
    assert.equal(fixture.state.removed.length, 1);
  });
}
