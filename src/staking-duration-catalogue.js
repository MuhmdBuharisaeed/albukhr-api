"use strict";

// Only these six durations are eligible for new Mainnet Core stake offers.
// Historical contracts using 60 or 430 days remain stored and readable; they
// are deliberately not part of the new-admission allowlist.
const SUPPORTED_STAKING_DURATIONS = Object.freeze([
  30, 90, 180, 365, 730, 1095,
]);

// Read/reporting classification only. Never use this list to create a new stake.
const HISTORICAL_STAKING_DURATIONS = Object.freeze([60, 430]);

const DURATION_SET = new Set(SUPPORTED_STAKING_DURATIONS);
const HISTORICAL_DURATION_SET = new Set(HISTORICAL_STAKING_DURATIONS);

function isSupportedStakingDuration(value) {
  const days = Number(value);
  return Number.isInteger(days) && DURATION_SET.has(days);
}

function isHistoricalStakingDuration(value) {
  const days = Number(value);
  return Number.isInteger(days) && HISTORICAL_DURATION_SET.has(days);
}

module.exports = {
  SUPPORTED_STAKING_DURATIONS,
  HISTORICAL_STAKING_DURATIONS,
  isSupportedStakingDuration,
  isHistoricalStakingDuration,
};
