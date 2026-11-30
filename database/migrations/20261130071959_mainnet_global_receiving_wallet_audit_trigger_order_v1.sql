-- Fix lifecycle audit ordering: the event table references the registry parent row.
-- AFTER trigger guarantees that row exists before the event insert; any failure rolls back the same statement.
DROP TRIGGER IF EXISTS global_receiving_wallet_registry_lifecycle_guard
ON albukhr_security.global_receiving_wallet_registry;

CREATE TRIGGER global_receiving_wallet_registry_lifecycle_guard
AFTER INSERT OR UPDATE OR DELETE
ON albukhr_security.global_receiving_wallet_registry
FOR EACH ROW
EXECUTE FUNCTION albukhr_security.guard_global_receiving_wallet_registry();

COMMENT ON TRIGGER global_receiving_wallet_registry_lifecycle_guard
ON albukhr_security.global_receiving_wallet_registry IS
'Runs after the registry parent row exists so its immutable audit event can satisfy the event-to-registry foreign key. Authorization or audit failure rolls back the entire registry statement.';
