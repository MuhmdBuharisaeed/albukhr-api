
"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const ROOT = path.resolve(__dirname, "..");

const server = fs.readFileSync(
  path.join(ROOT, "server.js"),
  "utf8"
);

const corsPolicy = fs.readFileSync(
  path.join(ROOT, "src/admin-cors-policy.js"),
  "utf8"
);

const migration = fs.readFileSync(
  path.join(
    ROOT,
    "database/migrations/20261209062500_core_project_disclosure_server_verification_v1.sql"
  ),
  "utf8"
);

const preflight = fs.readFileSync(
  path.join(
    ROOT,
    "database/mainnet_core_disclosure_gate_preflight.sql"
  ),
  "utf8"
);

// Normalize SQL whitespace so formatting and line breaks do not
// cause false-negative static contract checks.
function normalizeSql(source) {
  return source.replace(/\s+/g, " ").trim();
}

const normalizedMigration = normalizeSql(migration);
const normalizedPreflight = normalizeSql(preflight);

test("server imports and mounts the Core Disclosure gateway once", () => {
  assert.match(
    server,
    /createCoreDisclosureGatewayRouter\s*\}\s*=\s*require\("\.\/src\/core-disclosure-gateway"\)/
  );

  assert.equal(
    (server.match(/createCoreDisclosureGatewayRouter\(/g) || []).length,
    1
  );

  assert.match(
    server,
    /app\.use\(\s*"\/api\/core-projects",\s*createCoreDisclosureGatewayRouter\(\{\s*express,\s*supabase\s*\}\)\s*\)/
  );
});

test("raw PDF parser is mounted before express.json and matches the upload route", () => {
  const rawIndex = server.indexOf(
    '"/api/core-projects/:projectId/preparation/:sectionVersionId/disclosure-documents"'
  );

  // Match the actual JSON middleware registration, not comments.
  const jsonMatch = server.match(/app\.use\(\s*express\.json\(/);
  const jsonIndex = jsonMatch ? jsonMatch.index : -1;

  assert.notEqual(
    rawIndex,
    -1,
    "Core Disclosure raw parser path must exist"
  );

  assert.notEqual(
    jsonIndex,
    -1,
    "JSON parser middleware must exist"
  );

  assert.ok(
    rawIndex < jsonIndex,
    "raw PDF parser must run before JSON parsing"
  );

  const nextSectionIndex = server.indexOf(
    "/* =========================================================",
    rawIndex
  );

  const rawBlock = server.slice(
    rawIndex,
    nextSectionIndex === -1 ? undefined : nextSectionIndex
  );

  assert.match(
    rawBlock,
    /express\.raw\(\s*\{\s*type:\s*\(\)\s*=>\s*true,\s*limit:\s*"10mb"/
  );
});

test("CORS policy scopes the Admin exception to Core Disclosure paths without credentialed cookies", () => {
  assert.match(
    corsPolicy,
    /CORE_DISCLOSURE_PATH\s*=\s*"\/api\/core-projects"/
  );

  assert.match(
    corsPolicy,
    /isCoreDisclosureRoute\s*=\s*isExactOrChildPath\(pathname, CORE_DISCLOSURE_PATH\)/
  );

  assert.match(
    corsPolicy,
    /return isExactOrChildPath\(pathname, ADMIN_SESSION_PATH\)\s*\|\|\s*isExactOrChildPath\(pathname, PROJECT_UPDATES_PATH\)/
  );

  assert.doesNotMatch(
    corsPolicy,
    /isCoreDisclosureRoute[\s\S]{0,300}return true/
  );
});

test("migration keeps registration Mainnet-only, service-role-only and hash-bound to the saved Section 11 draft", () => {
  assert.match(
    normalizedMigration,
    /coalesce\(auth\.role\(\),''\)\s*<>\s*'service_role'/i
  );

  assert.match(
    normalizedMigration,
    /lower\(pg_catalog\.btrim\(p\.network\)\)='mainnet'/i
  );

  assert.match(
    normalizedMigration,
    /v_expected_hash\s+IS DISTINCT FROM\s+p_content_sha256/i
  );

  assert.match(
    normalizedMigration,
    /REVOKE ALL ON FUNCTION[\s\S]*FROM PUBLIC, anon, authenticated/i
  );

  assert.match(
    normalizedMigration,
    /GRANT EXECUTE ON FUNCTION[\s\S]*TO service_role/i
  );
});

test("read-only preflight checks parser and composite FK dependencies before migration", () => {
  assert.match(
    normalizedPreflight,
    /to_regprocedure\(\s*'albukhr_security\.parse_core_preparation_evidence_path\(text\)'\s*\)/
  );

  assert.match(
    normalizedPreflight,
    /composite_section_version_project_key_exists/
  );

  assert.match(
    normalizedPreflight,
    /pg_catalog\.strpos\(\s*pg_catalog\.pg_get_indexdef\(i\.indexrelid\),\s*'\(id, project_id\)'\s*\)\s*>\s*0/
  );

  assert.match(
    normalizedPreflight,
    /core_project_preparation_evidence/
  );

  assert.match(
    normalizedPreflight,
    /core_project_preparation_events/
  );

  // The preflight file must remain read-only.
  assert.doesNotMatch(
    normalizedPreflight,
    /\b(ALTER|INSERT|UPDATE|DELETE|DROP|CREATE|GRANT|REVOKE)\s+/i
  );
});
