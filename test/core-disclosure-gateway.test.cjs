"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const crypto = require("node:crypto");
const gateway = require("../src/core-disclosure-gateway");
const corsPolicy = require("../src/admin-cors-policy");

const PROJECT_ID = "86737826-b6ab-48e0-a649-8e7cb75be14f";
const VERSION_ID = "46aaf51b-7dc0-431f-a93b-7f303470f6c8";
const FILE_ID = "720c3e22-1adb-4f11-b89c-087e7ca580db";

function samplePdf() {
  return Buffer.from("%PDF-1.7\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF\n", "ascii");
}

test("allows only the two Core investor document categories", () => {
  assert.equal(gateway.documentType("investor_disclosure"), "investor_disclosure");
  assert.equal(gateway.documentType("consent_terms"), "consent_terms");
  assert.throws(() => gateway.documentType("risk_disclosure"), { status: 400, code: "DOCUMENT_TYPE_NOT_ALLOWED" });
  assert.throws(() => gateway.documentType("project_factsheet"), { status: 400, code: "DOCUMENT_TYPE_NOT_ALLOWED" });
});

test("sanitizes encoded PDF names without accepting path traversal", () => {
  assert.equal(gateway.documentName("Investor%20Disclosure%20v1.pdf"), "Investor Disclosure v1.pdf");
  assert.equal(gateway.documentName("Consent%2FTerms"), "Consent_Terms.pdf");
  assert.throws(() => gateway.documentName("%E0%A4%A"), { status: 400, code: "DOCUMENT_NAME_INVALID" });
  assert.throws(() => gateway.documentName(""), { status: 400, code: "DOCUMENT_NAME_REQUIRED" });
});

test("accepts a PDF based on content signature and EOF marker, not filename", () => {
  const pdf = samplePdf();
  assert.equal(gateway.validatePdfBytes(pdf), pdf);
  assert.throws(() => gateway.validatePdfBytes(Buffer.from("this-is-not-a-pdf")), { status: 415, code: "PDF_SIGNATURE_INVALID" });
  assert.throws(() => gateway.validatePdfBytes(Buffer.from("%PDF-1.7 without end marker")), { status: 415, code: "PDF_EOF_MISSING" });
});

test("enforces the 10 MiB upload limit", () => {
  const tooLarge = Buffer.alloc(10 * 1024 * 1024 + 1, 0x20);
  assert.throws(() => gateway.validatePdfBytes(tooLarge), { status: 413, code: "PDF_SIZE_INVALID" });
});

test("computes SHA-256 from the actual PDF bytes", () => {
  const bytes = samplePdf();
  assert.equal(gateway.sha256Hex(bytes), crypto.createHash("sha256").update(bytes).digest("hex"));
  assert.match(gateway.sha256Hex(bytes), /^[0-9a-f]{64}$/);
});

test("builds only a Mainnet staking_terms evidence path", () => {
  assert.equal(
    gateway.buildStoragePath(PROJECT_ID, VERSION_ID, FILE_ID),
    `mainnet/${PROJECT_ID}/staking_terms/${VERSION_ID}/${FILE_ID}.pdf`
  );
  assert.throws(() => gateway.buildStoragePath("bad", VERSION_ID, FILE_ID), { status: 400, code: "INVALID_ID" });
});

test("maps trusted registration errors to safe HTTP statuses", () => {
  assert.equal(gateway.rpcHttpStatus({ code: "42501" }), 403);
  assert.equal(gateway.rpcHttpStatus({ code: "55000" }), 423);
  assert.equal(gateway.rpcHttpStatus({ code: "23505" }), 409);
  assert.equal(gateway.rpcHttpStatus({ code: "P0002" }), 404);
  assert.equal(gateway.rpcHttpStatus({ code: "unknown" }), 502);
});

test("allows only the configured Admin origin to use Core Disclosure routes", () => {
  const args = {
    path: "/api/core-projects/" + PROJECT_ID + "/preparation/" + VERSION_ID + "/disclosure-documents",
    origin: "https://admin.albukhr.com",
    adminOrigin: "https://admin.albukhr.com"
  };
  assert.equal(corsPolicy.isAllowedAdminOriginForPath(args), true);
  assert.equal(corsPolicy.isAllowedAdminOriginForPath({ ...args, origin: "https://evil.example" }), false);
  assert.equal(corsPolicy.adminOriginRouteUsesCredentials(args.path), false);
});
