"use strict";

const ADMIN_SESSION_PATH = "/api/admin/session";
const PROJECT_UPDATES_PATH = "/api/project-updates";
const CORE_DISCLOSURE_PATH = "/api/core-projects";
const A2U_INSPECT_PATH = "/api/a2u/reconcile-inspect";

function isExactOrChildPath(pathname, basePath) {
  return pathname === basePath || pathname.startsWith(`${basePath}/`);
}

function isAllowedAdminOriginForPath({ path, origin, adminOrigin } = {}) {
  const pathname = String(path || "");
  const requestOrigin = String(origin || "");
  const configuredOrigin = String(adminOrigin || "").trim();

  const isAdminSessionRoute = isExactOrChildPath(pathname, ADMIN_SESSION_PATH);
  const isProjectUpdatesRoute = isExactOrChildPath(pathname, PROJECT_UPDATES_PATH);
  const isCoreDisclosureRoute = isExactOrChildPath(pathname, CORE_DISCLOSURE_PATH);
  const isA2UInspectorRoute = pathname === A2U_INSPECT_PATH;

  return Boolean(configuredOrigin) &&
    requestOrigin === configuredOrigin &&
    (isAdminSessionRoute || isProjectUpdatesRoute || isCoreDisclosureRoute || isA2UInspectorRoute);
}

// Core Disclosure uploads use explicit bearer authentication; they do not
// need cookie credentials. Preserve existing credential behavior elsewhere.
function adminOriginRouteUsesCredentials(path) {
  const pathname = String(path || "");
  return isExactOrChildPath(pathname, ADMIN_SESSION_PATH) ||
    isExactOrChildPath(pathname, PROJECT_UPDATES_PATH);
}

module.exports = {
  isAllowedAdminOriginForPath,
  adminOriginRouteUsesCredentials
};
