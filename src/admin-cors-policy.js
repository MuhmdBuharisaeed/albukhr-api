"use strict";

const ADMIN_SESSION_PATH = "/api/admin/session";
const PROJECT_UPDATES_PATH = "/api/project-updates";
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
  const isA2UInspectorRoute = pathname === A2U_INSPECT_PATH;

  return Boolean(configuredOrigin) &&
    requestOrigin === configuredOrigin &&
    (isAdminSessionRoute || isProjectUpdatesRoute || isA2UInspectorRoute);
}

// Existing Admin Session and Project Updates routes retain their
// credentialed-CORS behavior. The Pi inspector is Bearer-token-only.
function adminOriginRouteUsesCredentials(path) {
  const pathname = String(path || "");
  return isExactOrChildPath(pathname, ADMIN_SESSION_PATH) ||
    isExactOrChildPath(pathname, PROJECT_UPDATES_PATH);
}

module.exports = {
  isAllowedAdminOriginForPath,
  adminOriginRouteUsesCredentials
};
