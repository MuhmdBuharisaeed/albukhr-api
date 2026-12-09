"use strict";

/*
 * ALBUKHR Mainnet Core Disclosure / Consent upload gateway.
 *
 * The browser sends raw PDF bytes with a Supabase Auth bearer token. This
 * gateway verifies the administrator's AAL2 session, hashes the actual bytes
 * on the server, uploads to the existing private Core evidence bucket, then
 * calls a service-role-only RPC that rechecks project scope and draft lineage.
 * No browser-supplied hash, actor ID, network, or storage path is trusted.
 */

const crypto = require("node:crypto");

const MAINNET = "mainnet";
const BUCKET = "core-project-preparation-evidence";
const MAX_DOCUMENT_BYTES = 10 * 1024 * 1024;
const ALLOWED_DOCUMENT_TYPES = new Set(["investor_disclosure", "consent_terms"]);
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function clean(value) {
  return String(value == null ? "" : value).trim();
}

function gatewayError(status, code, message) {
  const error = new Error(message);
  error.status = status;
  error.code = code;
  return error;
}

function requireUuid(value, label) {
  const normalized = clean(value).toLowerCase();
  if (!UUID_PATTERN.test(normalized)) {
    throw gatewayError(400, "INVALID_ID", `${label} is invalid.`);
  }
  return normalized;
}

function requireBearer(req) {
  const header = clean(req && req.headers && req.headers.authorization);
  const match = header.match(/^Bearer\s+(.+)$/i);
  const token = match ? clean(match[1]) : "";
  if (!token) throw gatewayError(401, "AUTH_TOKEN_REQUIRED", "A valid administrator bearer token is required.");
  return token;
}

function documentType(value) {
  const type = clean(value).toLowerCase();
  if (!ALLOWED_DOCUMENT_TYPES.has(type)) {
    throw gatewayError(400, "DOCUMENT_TYPE_NOT_ALLOWED", "Document type must be investor_disclosure or consent_terms.");
  }
  return type;
}

function documentName(value) {
  let name = clean(value);
  if (!name) throw gatewayError(400, "DOCUMENT_NAME_REQUIRED", "A document filename is required.");
  // The client sends an encoded header to avoid invalid HTTP header bytes.
  try { name = decodeURIComponent(name); } catch (_) {
    throw gatewayError(400, "DOCUMENT_NAME_INVALID", "Document filename encoding is invalid.");
  }
  name = name.replace(/[\\/\u0000-\u001f\u007f]/g, "_").replace(/\s+/g, " ").trim();
  if (name.length < 2 || name.length > 240) {
    throw gatewayError(400, "DOCUMENT_NAME_INVALID", "Document filename must contain 2–240 characters.");
  }
  if (!/\.pdf$/i.test(name)) name += ".pdf";
  if (name.length > 240) name = name.slice(0, 236) + ".pdf";
  return name;
}

function validatePdfBytes(input) {
  if (!Buffer.isBuffer(input)) {
    throw gatewayError(400, "PDF_BODY_REQUIRED", "Upload the PDF file as the raw request body.");
  }
  if (input.length < 16 || input.length > MAX_DOCUMENT_BYTES) {
    throw gatewayError(413, "PDF_SIZE_INVALID", "The PDF must be between 16 bytes and 10 MiB.");
  }
  // PDF headers may be preceded by a small binary-comment prefix; ISO 32000
  // readers permit the header within the first 1024 bytes.
  const headerWindow = input.subarray(0, Math.min(input.length, 1024)).toString("latin1");
  if (!headerWindow.includes("%PDF-")) {
    throw gatewayError(415, "PDF_SIGNATURE_INVALID", "The uploaded bytes do not have a valid PDF header.");
  }
  const tail = input.subarray(Math.max(0, input.length - 2048)).toString("latin1");
  if (!tail.includes("%%EOF")) {
    throw gatewayError(415, "PDF_EOF_MISSING", "The uploaded file does not contain a PDF end-of-file marker.");
  }
  return input;
}

function sha256Hex(buffer) {
  return crypto.createHash("sha256").update(buffer).digest("hex");
}

function buildStoragePath(projectId, sectionVersionId, fileId) {
  const project = requireUuid(projectId, "Project ID");
  const version = requireUuid(sectionVersionId, "Preparation version ID");
  const file = requireUuid(fileId, "File ID");
  return `mainnet/${project}/staking_terms/${version}/${file}.pdf`;
}

function normalizeRpc(data) {
  if (Array.isArray(data)) return data[0] || null;
  return data == null ? null : data;
}

function rpcHttpStatus(error) {
  switch (String(error && error.code || "")) {
    case "42501": return 403;
    case "22023":
    case "22001":
    case "23514": return 400;
    case "23505": return 409;
    case "55000": return 423;
    case "P0002": return 404;
    case "57014": return 503;
    default: return 502;
  }
}

function noStore(res) {
  res.set("Cache-Control", "no-store, no-cache, must-revalidate, private");
  res.set("Pragma", "no-cache");
  res.set("Expires", "0");
}

function sendError(res, error) {
  const status = Number(error && error.status);
  const safeStatus = status >= 400 && status < 600 ? status : 500;
  if (safeStatus >= 500) {
    console.error("[CORE DISCLOSURE GATEWAY] Request failed.", {
      code: clean(error && error.code) || "CORE_DISCLOSURE_INTERNAL_ERROR"
    });
  }
  return res.status(safeStatus).json({
    success: false,
    network: MAINNET,
    code: /^[A-Z0-9_]{2,64}$/.test(clean(error && error.code)) ? clean(error.code) : "CORE_DISCLOSURE_ERROR",
    error: safeStatus >= 500 ? "Core document verification is temporarily unavailable." : clean(error && error.message) || "The request was rejected."
  });
}

function createCoreDisclosureGatewayRouter(dependencies = {}) {
  // Lazy require keeps validation helpers importable in offline unit tests.
  const express = dependencies.express || require("express");
  const router = express.Router();
  const randomUUID = typeof dependencies.randomUUID === "function" ? dependencies.randomUUID : crypto.randomUUID;

  function database() {
    if (dependencies.supabase) return dependencies.supabase;
    return require("./supabase-client").supabase;
  }

  async function resolvePrincipal(req) {
    const token = requireBearer(req);
    if (typeof dependencies.resolveAdminPrincipal === "function") {
      return dependencies.resolveAdminPrincipal(database(), token);
    }
    const { resolveSupabaseAdminPrincipal } = require("./project-updates-admin-access");
    return resolveSupabaseAdminPrincipal(database(), token);
  }

  async function removeUploadedObject(path) {
    try {
      const result = await database().storage.from(BUCKET).remove([path]);
      if (result && result.error) {
        console.error("[CORE DISCLOSURE GATEWAY] Orphan document cleanup failed.", {
          code: result.error.code || result.error.statusCode || "STORAGE_REMOVE_FAILED"
        });
      }
    } catch (error) {
      console.error("[CORE DISCLOSURE GATEWAY] Orphan document cleanup failed.", {
        code: error && error.code || "STORAGE_REMOVE_FAILED"
      });
    }
  }

  router.post("/:projectId/preparation/:sectionVersionId/disclosure-documents", async (req, res) => {
    noStore(res);
    let uploadedPath = null;
    let registrationAttempted = false;
    try {
      const projectId = requireUuid(req.params.projectId, "Project ID");
      const sectionVersionId = requireUuid(req.params.sectionVersionId, "Preparation version ID");
      const type = documentType(req.headers["x-document-type"]);
      const name = documentName(req.headers["x-document-name"]);
      const requestId = requireUuid(req.headers["idempotency-key"], "Idempotency key");
      const contentType = clean(req.headers["content-type"]).split(";")[0].toLowerCase();
      if (contentType !== "application/pdf") {
        throw gatewayError(415, "CONTENT_TYPE_NOT_ALLOWED", "Only PDF documents are accepted for Core investor disclosure and consent.");
      }
      const bytes = validatePdfBytes(req.body);
      const principal = await resolvePrincipal(req);
      if (!principal || principal.principal_type !== "supabase_auth_user" ||
          !principal.principal_id || String(principal.assurance_level || "").toLowerCase() !== "aal2") {
        throw gatewayError(403, "AAL2_ADMIN_REQUIRED", "An active AAL2 ALBUKHR administrator session is required.");
      }

      const db = database();
      const digest = sha256Hex(bytes);
      const fileId = randomUUID();
      uploadedPath = buildStoragePath(projectId, sectionVersionId, fileId);
      const upload = await db.storage.from(BUCKET).upload(uploadedPath, bytes, {
        contentType: "application/pdf",
        upsert: false,
        metadata: {
          content_sha256: digest,
          verification_method: "server_sha256",
          request_id: requestId
        }
      });
      if (upload && upload.error) {
        uploadedPath = null;
        throw gatewayError(503, "PRIVATE_STORAGE_UPLOAD_FAILED", "The private Core evidence upload could not be completed.");
      }

      // Once the RPC call starts, a transport failure is an uncertain outcome:
      // Postgres may have committed even if the API never receives the response.
      // Never delete the PDF in that case, because the immutable registry may
      // already reference it. Definite SQL errors are safe to clean up.
      registrationAttempted = true;
      let registered;
      try {
        registered = await db.schema("albukhr_security").rpc("register_core_project_disclosure_verified_v1", {
          p_project_id: projectId,
          p_preparation_section_version_id: sectionVersionId,
          p_disclosure_type: type,
          p_display_name: name,
          p_storage_path: uploadedPath,
          p_content_sha256: digest,
          p_mime_type: "application/pdf",
          p_file_size_bytes: bytes.length,
          p_prepared_by: principal.principal_id,
          p_assurance_level: "aal2",
          p_request_id: requestId
        });
      } catch (_) {
        console.error("[CORE DISCLOSURE GATEWAY] Registration outcome is uncertain.", {
          request_id: requestId
        });
        uploadedPath = null; // Preserve the object pending idempotency reconciliation.
        throw gatewayError(
          503,
          "DOCUMENT_REGISTRATION_UNCERTAIN",
          "Mainnet registration could not be confirmed. The private PDF was retained; reconcile this request before retrying."
        );
      }

      if (registered && registered.error) {
        const status = rpcHttpStatus(registered.error);
        await removeUploadedObject(uploadedPath);
        uploadedPath = null;
        throw gatewayError(status, "DOCUMENT_REGISTRATION_REJECTED", status >= 500
          ? "The verified document could not be registered in Mainnet."
          : "The document registration was rejected by Mainnet governance controls.");
      }

      const result = normalizeRpc(registered && registered.data);
      if (!result || result.success !== true || !result.disclosure_version_id) {
        console.error("[CORE DISCLOSURE GATEWAY] Registration response was not conclusive.", {
          request_id: requestId
        });
        uploadedPath = null; // A committed row may already reference this object.
        throw gatewayError(
          503,
          "DOCUMENT_REGISTRATION_UNCONFIRMED",
          "Mainnet did not confirm the registration outcome. The private PDF was retained for reconciliation."
        );
      }

      // Replayed idempotency requests return the original record. Remove the
      // second object so a network retry cannot leave an orphan private file.
      if (result.replayed === true) {
        await removeUploadedObject(uploadedPath);
        uploadedPath = null;
      } else {
        uploadedPath = null; // The immutable registry/evidence rows now own it.
      }

      return res.status(result.replayed === true ? 200 : 201).json({
        success: true,
        network: MAINNET,
        data: {
          disclosure_version_id: result.disclosure_version_id,
          project_id: projectId,
          preparation_section_version_id: sectionVersionId,
          disclosure_type: type,
          version_no: result.version_no,
          display_name: name,
          mime_type: "application/pdf",
          file_size_bytes: bytes.length,
          content_sha256: digest,
          storage_bucket: BUCKET,
          storage_path: result.storage_path,
          replayed: result.replayed === true,
          message: "PDF bytes were verified server-side and registered to the exact Mainnet Core preparation draft."
        }
      });
    } catch (error) {
      // Before the RPC starts, no registry row can reference this new upload,
      // so normal validation/storage failures can clean it up. After the RPC
      // starts, preserve the object unless the RPC returned a definite SQL
      // error; a lost response must never cause a potentially committed file
      // to be deleted.
      if (uploadedPath && !registrationAttempted) await removeUploadedObject(uploadedPath);
      return sendError(res, error);
    }
  });

  return router;
}

module.exports = {
  MAINNET,
  BUCKET,
  MAX_DOCUMENT_BYTES,
  ALLOWED_DOCUMENT_TYPES,
  documentType,
  documentName,
  validatePdfBytes,
  sha256Hex,
  buildStoragePath,
  rpcHttpStatus,
  createCoreDisclosureGatewayRouter
};
