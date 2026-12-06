"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const {
  isAllowedAdminOriginForPath,
  adminOriginRouteUsesCredentials
} = require("../src/admin-cors-policy");

const ADMIN = "https://admin.albukhr.com";

test("allows the configured Admin origin on Admin Session routes", () => {
  assert.equal(isAllowedAdminOriginForPath({
    path: "/api/admin/session",
    origin: ADMIN,
    adminOrigin: ADMIN
  }), true);
  assert.equal(isAllowedAdminOriginForPath({
    path: "/api/admin/session/mfa",
    origin: ADMIN,
    adminOrigin: ADMIN
  }), true);
});

test("allows the configured Admin origin on Project Updates routes", () => {
  assert.equal(isAllowedAdminOriginForPath({
    path: "/api/project-updates",
    origin: ADMIN,
    adminOrigin: ADMIN
  }), true);
  assert.equal(isAllowedAdminOriginForPath({
    path: "/api/project-updates/moderation/history",
    origin: ADMIN,
    adminOrigin: ADMIN
  }), true);
});

test("allows the configured Admin origin on the exact read-only A2U inspector route", () => {
  assert.equal(isAllowedAdminOriginForPath({
    path: "/api/a2u/reconcile-inspect",
    origin: ADMIN,
    adminOrigin: ADMIN
  }), true);
});

test("does not broaden the inspector exception to neighboring or nested routes", () => {
  for (const path of [
    "/api/a2u/reconcile-inspect/",
    "/api/a2u/reconcile-inspect/other",
    "/api/a2u/reconcile-inspect-v2",
    "/api/a2u/reconcile"
  ]) {
    assert.equal(isAllowedAdminOriginForPath({
      path,
      origin: ADMIN,
      adminOrigin: ADMIN
    }), false, path);
  }
});

test("rejects a different origin even on the inspector route", () => {
  assert.equal(isAllowedAdminOriginForPath({
    path: "/api/a2u/reconcile-inspect",
    origin: "https://evil.example",
    adminOrigin: ADMIN
  }), false);
});

test("rejects the Admin origin when no configured Admin origin exists", () => {
  assert.equal(isAllowedAdminOriginForPath({
    path: "/api/a2u/reconcile-inspect",
    origin: ADMIN,
    adminOrigin: ""
  }), false);
});

test("inspector permission does not enable credentialed CORS", () => {
  assert.equal(adminOriginRouteUsesCredentials("/api/a2u/reconcile-inspect"), false);
  assert.equal(adminOriginRouteUsesCredentials("/api/admin/session"), true);
  assert.equal(adminOriginRouteUsesCredentials("/api/project-updates/moderation/history"), true);
});
