-- ALBUKHR Mainnet Global Receiving Wallet Registry helper ACL hardening
-- Applied migration: 20261130061907
-- The helper is called only by get_global_treasury_workspace_v1() as its
-- SECURITY DEFINER owner. The Admin browser must not invoke this helper directly.
REVOKE ALL ON FUNCTION albukhr_security.get_global_receiving_wallet_registry_status_v1()
  FROM PUBLIC, anon, authenticated;
