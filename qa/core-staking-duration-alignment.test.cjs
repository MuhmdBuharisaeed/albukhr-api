"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const catalogue = require("../api/src/staking-duration-catalogue.js");

const appSource = fs.readFileSync(path.join(__dirname, "../app/js/staking.js"), "utf8");
const approved = [30, 90, 180, 365, 730, 1095];

function makeTerm(durationDays) {
  return {
    term_version_id: `00000000-0000-4000-8000-${String(durationDays).padStart(12, "0")}`,
    duration_days: durationDays,
    min_stake: 10,
    max_stake: null,
    reward_model: "fixed_rate",
    reward_rate: 0.05,
  };
}

test("API new-Core-stake duration allowlist and frontend published-term filter match", async () => {
  const offeredRows = [...approved, 60, 430].map(makeTerm);
  const fakeWindow = {
    ALBukhrEnvironment: { getNetwork: () => "mainnet" },
    ALBUKHR_SUPABASE: {
      client: {},
      network: "mainnet",
      rpc: async () => ({
        data: {
          success: true,
          network: "mainnet",
          project_id: "10000000-0000-4000-8000-000000000001",
          project_code: "AZMAN-4080",
          terms: offeredRows,
        },
      }),
    },
    getProjectConfig: () => ({
      project_id: "10000000-0000-4000-8000-000000000001",
      project_code: "AZMAN-4080",
      status: "active",
    }),
    console,
  };

  vm.runInNewContext(appSource, { window: fakeWindow, console, Map, Set, Number, Promise, Object, String, Error });
  const terms = await fakeWindow.AlbukhrStaking.getStakingTerms("azman");
  assert.deepEqual(Array.from(terms, row => row.duration_days), approved);
  assert.equal(fakeWindow.AlbukhrStaking.getTerm("azman", 60), null);
  assert.equal(fakeWindow.AlbukhrStaking.getTerm("azman", 430), null);
});

test("API and app preserve historical classification without admitting legacy durations", () => {
  for (const legacy of [60, 430]) {
    assert.equal(catalogue.isHistoricalStakingDuration(legacy), true);
    assert.equal(catalogue.isSupportedStakingDuration(legacy), false);
  }
  assert.match(appSource, /const DURATIONS=\[30,90,180,365,730,1095\];/);
  assert.match(appSource, /getProjectStakes\(project\)/);
});
