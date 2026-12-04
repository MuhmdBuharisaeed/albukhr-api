"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const ROOT = path.resolve(__dirname, "../..");
const read = (relative) => fs.readFileSync(path.join(ROOT, relative), "utf8");
const html = read("website/contributor-apply.html");
const formJs = read("website/assets/contributor-apply.js");
const apiJs = read("api/src/contributor-application-gateway.js");
const adminJs = read("admin/js/admin-contributor-applications.js");
const migration = read("supabase/migrations/20261204065546_mainnet_contributor_applicant_contact_location_profile_v1.sql");

test("Form One requires E.164 phone and all five residential location fields", () => {
  for (const id of ["phoneNumber", "country", "stateRegion", "localGovernmentDistrict", "cityTown", "areaNeighborhood"]) {
    assert.match(html, new RegExp(`id="${id}"[^>]*required`));
  }
  assert.match(html, /\+2348012345678/);
  assert.match(formJs, /\^\\\+\[1-9\]\\d\{7,14\}\$/);
  assert.match(formJs, /state_region:\s*stateRegion/);
  assert.match(formJs, /local_government_district:\s*localGovernmentDistrict/);
  assert.match(formJs, /city_town:\s*cityTown/);
  assert.match(formJs, /area_neighborhood:\s*areaNeighborhood/);
});

test("API enforces the current privacy version and validates every new field", () => {
  assert.match(apiJs, /contributor_application_privacy_v2/);
  assert.match(apiJs, /normalizePhoneNumber\(input\.phone_number\)/);
  assert.match(apiJs, /requiredText\(input\.state_region/);
  assert.match(apiJs, /requiredText\(input\.local_government_district/);
  assert.match(apiJs, /requiredText\(input\.city_town/);
  assert.match(apiJs, /requiredText\(input\.area_neighborhood/);
  for (const arg of ["p_phone_number", "p_state_region", "p_local_government_district", "p_city_town", "p_area_neighborhood"]) {
    assert.ok(apiJs.includes(`${arg}:`), `Expected RPC argument ${arg}`);
  }
});

test("Admin application queue renders applicant phone and all locality components", () => {
  for (const field of ["phone_number", "state_region", "local_government_district", "city_town", "area_neighborhood"]) {
    assert.ok(adminJs.includes(field), `Expected Admin rendering for ${field}`);
  }
  assert.match(adminJs, /Not provided in legacy application/);
  assert.match(adminJs, /roleList\(\)\.includes\("super_admin"\)/);
  assert.match(adminJs, /currentLevel !== "aal2"/);
});

test("Mainnet SQL migration preserves legacy records and limits new submission RPC to service_role", () => {
  for (const col of ["phone_number", "state_region", "local_government_district", "city_town", "area_neighborhood"]) {
    assert.match(migration, new RegExp(`ADD COLUMN IF NOT EXISTS ${col} text`));
  }
  assert.match(migration, /NOT VALID/);
  assert.match(migration, /GRANT EXECUTE[\s\S]*TO service_role/);
  assert.match(migration, /FROM PUBLIC, anon, authenticated/);
  assert.match(migration, /Legacy RPC compatibility function unexpectedly disappeared/i);
});
