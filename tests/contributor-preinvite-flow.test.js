"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const ROOT = path.resolve(__dirname, "..");
const read = (relative) => fs.readFileSync(path.join(ROOT, relative), "utf8");
const html = read("website/contributor-apply.html");
const formJs = read("website/assets/contributor-apply.js");
const apiJs = read("api/src/contributor-application-gateway.js");
const adminJs = read("admin/js/admin-contributor-applications.js");
const migration = read("supabase/MAINNET_contributor_preinvite_application_restore.sql");

test("Form One does not load Pi SDK or require a Pi authentication button", () => {
  assert.doesNotMatch(html, /sdk\.minepi\.com\/pi-sdk\.js/i);
  assert.doesNotMatch(html, /connectPiButton|Pi identity not connected|Preparing Pi/i);
  assert.match(html, /No Pi sign-in required at this stage/i);
  assert.match(formJs, /fetch\(`\$\{API_BASE\}\/api\/contributor\/applications`/);
  assert.doesNotMatch(formJs, /Pi\.authenticate|Authorization:\s*`Bearer/);
});

test("Form One requires an applicant email and a public Pi Mainnet wallet address", () => {
  assert.match(html, /id="contactEmail"[^>]*required/);
  assert.match(html, /id="piWalletAddress"[^>]*required/);
  assert.match(formJs, /\^G\[A-Z2-7\]\{55\}\$/);
  assert.match(formJs, /pi_wallet_address:\s*walletAddress/);
});

test("collapsed contribution areas and 1–5 selection remain intact", () => {
  assert.match(html, /<details id="contributionAreas"/);
  assert.match(html, /Tap to open and choose 1–5 skills/);
  assert.match(formJs, /areas\.length < 1 \|\| areas\.length > 5/);
  assert.equal((html.match(/name="areas" value=/g) || []).length, 10);
});

test("API accepts the pre-invitation request without a bearer token and validates wallet format", () => {
  const route = apiJs.slice(apiJs.indexOf('router.post("/api/contributor/applications"'), apiJs.indexOf('// The status endpoint'));
  assert.doesNotMatch(route, /verifyPiIdentity|requireBearer/);
  assert.match(route, /normalizeWalletAddress\(input\.pi_wallet_address\)/);
  assert.match(route, /gateway_submit_contributor_preapplication/);
  assert.match(apiJs, /limit:\s*5/);
});

test("Pi authentication remains mandatory on the invitation onboarding routes", () => {
  assert.match(apiJs, /protectedPaths/);
  assert.match(apiJs, /gateway_assert_contributor_invitation_identity/);
  assert.match(apiJs, /p_wallet_address:\s*identity\.wallet_address/);
  assert.match(apiJs, /pioneer\?\.wallet_address/);
});

test("Admin migration review and invitation actions are Super Admin AAL2 gated", () => {
  assert.match(adminJs, /ensureMfa/);
  assert.match(adminJs, /currentLevel !== "aal2"/);
  assert.match(adminJs, /roleList\(\)\.includes\("super_admin"\)/);
  assert.match(adminJs, /review_contributor_wallet_migration/);
  assert.match(adminJs, /wallet_migration_status/);
  assert.match(adminJs, /create_contributor_invitation_for_application/);
  assert.match(adminJs, /wallet migration before approving/i);
});

test("SQL gates application approval and invitation behind migration verification", () => {
  assert.match(migration, /gateway_submit_contributor_preapplication/);
  assert.match(migration, /applicant_albukhr_user_id DROP NOT NULL/);
  assert.match(migration, /applicant_pi_uid DROP NOT NULL/);
  assert.match(migration, /review_contributor_wallet_migration/);
  assert.match(migration, /wallet_migration_status IS DISTINCT FROM 'verified'/);
  assert.match(migration, /create_contributor_invitation_for_application/);
  assert.match(migration, /application_email_and_verified_wallet/);
  assert.match(migration, /invited_pi_uid=v_pi_uid/);
  assert.match(migration, /legacy_email/);
});
