"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const migration = fs.readFileSync(path.join(__dirname, "../database/migrations/20261209062500_core_project_disclosure_server_verification_v1.sql"), "utf8");

test("migration adds server-verification metadata without changing existing immutable rows", () => {
  assert.match(migration, /ADD COLUMN IF NOT EXISTS preparation_section_version_id uuid/i);
  assert.match(migration, /ADD COLUMN IF NOT EXISTS verification_method text/i);
  assert.match(migration, /CREATE UNIQUE INDEX IF NOT EXISTS core_disclosure_registration_request_uq/i);
  assert.match(migration, /core_disclosure_preparation_version_fk/i);
  assert.match(migration, /core_disclosure_server_verified_fields_ck/i);
});

test("registration RPC is Mainnet-, Core Admin-, AAL2- and saved-draft-scoped", () => {
  assert.match(migration, /coalesce\(auth\.role\(\),''\) <> 'service_role'/i);
  assert.match(migration, /lower\(coalesce\(p_assurance_level,''\)\) <> 'aal2'/i);
  assert.match(migration, /role::text='core_admin'/i);
  assert.match(migration, /b\.core_project_id=p_project_id/i);
  assert.match(migration, /p\.core_slot BETWEEN 1 AND 7/i);
  assert.match(migration, /v_section\.section_state<>'draft'/i);
  assert.match(migration, /v_section\.current_version_id<>p_preparation_section_version_id/i);
  assert.match(migration, /server_sha256/i);
});

test("RPC execution is revoked from public/anon/authenticated and granted only to service_role", () => {
  assert.match(migration, /REVOKE ALL ON FUNCTION[\s\S]*FROM PUBLIC, anon, authenticated;/i);
  assert.match(migration, /GRANT EXECUTE ON FUNCTION[\s\S]*TO service_role;/i);
  assert.doesNotMatch(migration, /GRANT EXECUTE ON FUNCTION[\s\S]*TO authenticated/i);
});

test("the registration RPC pins the verified bytes to the exact Section 11 text hash", () => {
  assert.match(migration, /disclosure_consent_linkage/);
  assert.match(migration, /v_document_linkage->p_disclosure_type->>'sha256'/);
  assert.match(migration, /v_expected_hash IS DISTINCT FROM p_content_sha256/);
});
