/*
  ALBUKHR Mainnet — Core Stake Admission FK index coverage v1
  Applied to App Albukhr Mainnet Supabase project.
  Supabase migration version: 20261207084229

  Additive performance hardening only.
  These indexes support the four declared FK references on the private
  admission ledger. No rows or existing financial RPC definitions are changed.
*/

CREATE INDEX IF NOT EXISTS core_stake_admissions_acceptance_fk_idx
  ON albukhr_security.core_stake_admissions (acceptance_id);

CREATE INDEX IF NOT EXISTS core_stake_admissions_term_version_fk_idx
  ON albukhr_security.core_stake_admissions (term_version_id);

CREATE INDEX IF NOT EXISTS core_stake_admissions_core_payment_record_fk_idx
  ON albukhr_security.core_stake_admissions (core_payment_record_id);

CREATE INDEX IF NOT EXISTS core_stake_admissions_stake_fk_idx
  ON albukhr_security.core_stake_admissions (stake_id);
