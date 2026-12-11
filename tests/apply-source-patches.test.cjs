"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");
const { apply } = require("../tooling/apply-wp2-source-patches");

test("source patcher safely applies API source changes and registers the offline tests to matching main-source anchors", () => {
  const temp = fs.mkdtempSync(path.join(os.tmpdir(), "albukhr-wp2-"));
  try {
    fs.cpSync(path.join(__dirname, "fixtures/original/src"), path.join(temp, "src"), { recursive: true });
    fs.cpSync(path.join(__dirname, "fixtures/original/scripts"), path.join(temp, "scripts"), { recursive: true });
    const result = apply(temp, true);
    assert.equal(result.changed.length, 5);
    const core = fs.readFileSync(path.join(temp, "src/core-liquidity-gateway.js"), "utf8");
    const financial = fs.readFileSync(path.join(temp, "src/financial-gateway.js"), "utf8");
    const payout = fs.readFileSync(path.join(temp, "src/a2u-payout-service.js"), "utf8");
    const runner = fs.readFileSync(path.join(temp, "scripts/run-offline-tests.js"), "utf8");
    assert.match(core, /reserveCoreLiquidityCapacity/);
    assert.match(core, /reserveCapacityFn\(db/);
    assert.doesNotMatch(core, /bindMainnetReceivingWalletPayment,/);
    assert.doesNotMatch(financial, /WITHDRAWAL_FEE_RATE/);
    assert.match(financial, /data\?\.fee_policy_id/);
    assert.doesNotMatch(payout, /WITHDRAWAL_FEE_RATE/);
    assert.match(payout, /fee_policy_id,fee_rate/);
    assert.match(payout, /const totalDeduction = requestedAmount \+ feeAmount/);
    assert.doesNotMatch(payout, /expectedFeeAmount|WITHDRAWAL_FEE_RATE/);
    assert.match(runner, /tests\/core-liquidity-capacity\.test\.cjs/);
    assert.match(runner, /tests\/wp2-migration-static\.test\.cjs/);
    for (const file of ["core-liquidity-gateway.js", "financial-gateway.js", "a2u-payout-service.js", "core-liquidity-capacity.js"]) {
      const checked = spawnSync(process.execPath, ["--check", path.join(temp, "src", file)], { encoding: "utf8" });
      assert.equal(checked.status, 0, checked.stderr || checked.stdout);
    }
  } finally {
    fs.rmSync(temp, { recursive: true, force: true });
  }
});
