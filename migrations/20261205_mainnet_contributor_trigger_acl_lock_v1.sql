-- ALBUKHR Mainnet SECURITY DEFINER trigger-function permission hardening
--
-- Scope: the Mainnet Contributor latest-application rejection guard only.
-- This function is attached to contributor_applications as a BEFORE INSERT
-- trigger. It is not an application RPC and does not need client EXECUTE access.
-- The already-installed trigger remains enabled; only direct function execution
-- for PUBLIC/client/service roles is removed.
--
-- No table data, trigger definition, business predicate, RLS policy, or payment
-- behavior is changed. This migration does not modify Testnet objects.

BEGIN;

REVOKE EXECUTE
ON FUNCTION albukhr_security.enforce_latest_contributor_application_rejected()
FROM PUBLIC, anon, authenticated, service_role;

DO $verify$
BEGIN
  IF has_function_privilege(
       'anon',
       'albukhr_security.enforce_latest_contributor_application_rejected()',
       'EXECUTE'
     ) THEN
    RAISE EXCEPTION 'anon still has EXECUTE on the Contributor trigger function';
  END IF;

  IF has_function_privilege(
       'authenticated',
       'albukhr_security.enforce_latest_contributor_application_rejected()',
       'EXECUTE'
     ) THEN
    RAISE EXCEPTION 'authenticated still has EXECUTE on the Contributor trigger function';
  END IF;

  IF has_function_privilege(
       'service_role',
       'albukhr_security.enforce_latest_contributor_application_rejected()',
       'EXECUTE'
     ) THEN
    RAISE EXCEPTION 'service_role still has EXECUTE on the Contributor trigger function';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_trigger
    WHERE tgrelid = 'albukhr_security.contributor_applications'::regclass
      AND tgname = 'contributor_applications_latest_rejected_only_trg'
      AND tgenabled = 'O'
      AND NOT tgisinternal
  ) THEN
    RAISE EXCEPTION 'Contributor latest-rejected-only trigger is missing or not enabled';
  END IF;
END;
$verify$;

COMMIT;
