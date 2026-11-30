-- Prevent duplicate in-flight or active Mainnet receiving-wallet versions
-- for the same public address. Retired/rejected versions may be resubmitted.
CREATE UNIQUE INDEX global_receiving_wallet_registry_nonterminal_address_uq
ON albukhr_security.global_receiving_wallet_registry (
  network,
  asset_code,
  purpose_code,
  lower(wallet_address)
)
WHERE status IN ('candidate','verified','active');

COMMENT ON INDEX albukhr_security.global_receiving_wallet_registry_nonterminal_address_uq IS
'Prevents duplicate in-flight or active Mainnet receiving-wallet candidates for the same public address. A retired or rejected version may be resubmitted only as a new version.';
