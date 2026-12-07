"use strict";

const fs = require("node:fs");
const path = require("node:path");

const serverPath = path.resolve(__dirname, "..", "server.js");
const original = fs.readFileSync(serverPath, "utf8");

const importAnchor = 'const { createMainnetApi } = require("./src/mainnet-api");';
const importBlock = `${importAnchor}
const { supabase } = require("./src/supabase-client");
const {
  createCoreStakeAdmissionOrphanReviewRouter
} = require("./src/core-stake-admission-orphan-review");`;

const mountAnchor = `/* =========================================================
   MAINNET FINANCIAL GATEWAY
========================================================= */`;
const mountBlock = `/* =========================================================
   CORE STAKE ADMISSION — ORPHAN REVIEW (READ ONLY)
========================================================= */

/*
 * Read-only visibility for Mainnet Core uncertain admissions whose
 * Pi payment ID is absent. Uses the existing locked Mainnet Supabase
 * service client and the reconciliation feature gate/API key.
 * No Pi API calls, admission mutations, releases, or settlement.
 */
app.use(
  createCoreStakeAdmissionOrphanReviewRouter({ express, supabase })
);


${mountAnchor}`;

const hasImport = original.includes("createCoreStakeAdmissionOrphanReviewRouter");
const hasMount = original.includes("CORE STAKE ADMISSION — ORPHAN REVIEW");
if (hasImport || hasMount) {
  if (hasImport && hasMount) {
    console.log("[orphan-review] server.js is already wired; no changes made.");
    process.exit(0);
  }
  console.error("[orphan-review] Partial wiring detected. No changes made; inspect server.js manually.");
  process.exit(2);
}

if (original.split(importAnchor).length !== 2 || original.split(mountAnchor).length !== 2) {
  console.error("[orphan-review] Expected server.js anchors were not found exactly once. No changes made.");
  process.exit(2);
}

const updated = original
  .replace(importAnchor, importBlock)
  .replace(mountAnchor, mountBlock);

const backupPath = `${serverPath}.before-orphan-review.bak`;
if (fs.existsSync(backupPath)) {
  console.error(`[orphan-review] Backup already exists: ${backupPath}. No changes made.`);
  process.exit(2);
}

fs.writeFileSync(backupPath, original, "utf8");
try {
  fs.writeFileSync(serverPath, updated, "utf8");
} catch (error) {
  fs.writeFileSync(serverPath, original, "utf8");
  console.error("[orphan-review] Failed to update server.js; original restored.", error.message);
  process.exit(2);
}

console.log("[orphan-review] server.js mounted with the shared Mainnet Supabase client.");
console.log(`[orphan-review] Original server.js backup: ${backupPath}`);
