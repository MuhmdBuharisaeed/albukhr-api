"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {
  SUPPORTED_STAKING_DURATIONS,
  HISTORICAL_STAKING_DURATIONS,
  isSupportedStakingDuration,
  isHistoricalStakingDuration,
} = require("../src/staking-duration-catalogue");

test("new Core staking allowlist contains only approved Mainnet durations", () => {
  assert.deepEqual(SUPPORTED_STAKING_DURATIONS, [30, 90, 180, 365, 730, 1095]);
});

test("legacy 60/430-day terms are classified as historical, not new offers", () => {
  assert.deepEqual(HISTORICAL_STAKING_DURATIONS, [60, 430]);
  for (const duration of HISTORICAL_STAKING_DURATIONS) {
    assert.equal(isHistoricalStakingDuration(duration), true);
    assert.equal(isSupportedStakingDuration(duration), false);
  }
});

test("new-offer validator accepts only listed integer durations and numeric strings", () => {
  for (const duration of SUPPORTED_STAKING_DURATIONS) {
    assert.equal(isSupportedStakingDuration(duration), true);
    assert.equal(isSupportedStakingDuration(String(duration)), true);
  }
});

test("new-offer validator rejects unsupported, fractional and malformed values", () => {
  for (const value of [0, -30, 31, 60, 120, 360, 430, 500, 1096, 30.5, "", "abc", null, undefined]) {
    assert.equal(isSupportedStakingDuration(value), false, `unexpectedly accepted ${String(value)}`);
  }
});

test("historical classifier does not misclassify current approved durations", () => {
  for (const duration of SUPPORTED_STAKING_DURATIONS) {
    assert.equal(isHistoricalStakingDuration(duration), false);
  }
});
