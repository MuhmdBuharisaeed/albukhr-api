-- ALBUKHR Mainnet — lock direct access to the external-owner identity resolver
--
-- Finding:
--   public.users is RLS-protected and is not directly selectable by
--   authenticated users, but this SECURITY DEFINER helper returned users.id
--   for any supplied PI UID and network. No current app/admin/API repository
--   directly invokes this helper from the client.
--
-- Scope:
--   Revoke only direct EXECUTE from authenticated on this helper.
--   Existing internal callers are preflighted and must remain postgres-owned
--   SECURITY DEFINER functions. Those callers continue to execute the helper
--   as their function owner.
--
-- This changes no rows, RLS policies, table grants, function bodies, payment
-- operations, treasury records, or Testnet data/endpoints. The helper accepts
-- both network labels, but its internal database callers are preserved.

BEGIN;

DO $migration$
DECLARE
  v_signature regprocedure :=
    'public.albukhr_external_project_owner_id(text,text)'::regprocedure;
  v_owner oid;
  v_owner_name text;
  v_security_definer boolean;
  v_caller_count integer;
  v_unsafe_caller_count integer;
  v_public_execute boolean;
BEGIN
  SELECT p.proowner, r.rolname, p.prosecdef
    INTO v_owner, v_owner_name, v_security_definer
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_roles r ON r.oid = p.proowner
  WHERE p.oid = v_signature::oid;

  IF NOT FOUND THEN
    RAISE EXCEPTION
      'Required owner identity resolver is missing: %', v_signature;
  END IF;

  IF v_owner_name <> 'postgres' OR v_security_definer IS DISTINCT FROM true THEN
    RAISE EXCEPTION
      'Unexpected owner or SECURITY DEFINER state for %. Expected postgres-owned SECURITY DEFINER.',
      v_signature;
  END IF;

  -- Fail closed if a new INVOKER/direct-auth caller has been added since the
  -- audit. The current callers are all owned by postgres and SECURITY DEFINER.
  SELECT
    pg_catalog.count(*)::integer,
    pg_catalog.count(*) FILTER (
      WHERE p.prosecdef IS DISTINCT FROM true
         OR p.proowner <> v_owner
         OR pg_catalog.has_function_privilege(
              'authenticated', p.oid, 'EXECUTE'
            )
    )::integer
  INTO v_caller_count, v_unsafe_caller_count
  FROM pg_catalog.pg_proc p
  WHERE p.prokind = 'f'
    AND p.oid <> v_signature::oid
    AND pg_catalog.strpos(
      pg_catalog.pg_get_functiondef(p.oid),
      'public.albukhr_external_project_owner_id'
    ) > 0;

  IF v_caller_count <> 17 OR v_unsafe_caller_count > 0 THEN
    RAISE EXCEPTION
      'Owner resolver caller preflight failed. Expected 17 callers; found %, unsafe caller count: %.',
      v_caller_count, v_unsafe_caller_count;
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM pg_catalog.aclexplode(
      coalesce(
        (SELECT p.proacl FROM pg_catalog.pg_proc p WHERE p.oid = v_signature::oid),
        pg_catalog.acldefault('f', v_owner)
      )
    ) a
    WHERE a.grantee = 0
      AND a.privilege_type = 'EXECUTE'
  ) INTO v_public_execute;

  IF v_public_execute THEN
    RAISE EXCEPTION
      'The resolver has a PUBLIC EXECUTE grant. Refusing to apply a partial ACL lock.';
  END IF;

  IF NOT pg_catalog.has_function_privilege('authenticated', v_signature, 'EXECUTE') THEN
    RAISE NOTICE 'Authenticated direct EXECUTE is already absent; no grant change is needed.';
  END IF;
END;
$migration$;

REVOKE EXECUTE
  ON FUNCTION public.albukhr_external_project_owner_id(text, text)
  FROM authenticated;

DO $verification$
DECLARE
  v_signature regprocedure :=
    'public.albukhr_external_project_owner_id(text,text)'::regprocedure;
  v_owner_name text;
BEGIN
  SELECT r.rolname
    INTO v_owner_name
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_roles r ON r.oid = p.proowner
  WHERE p.oid = v_signature::oid;

  IF pg_catalog.has_function_privilege('authenticated', v_signature, 'EXECUTE') THEN
    RAISE EXCEPTION 'Authenticated still has direct EXECUTE on the owner identity resolver.';
  END IF;

  IF pg_catalog.has_function_privilege('anon', v_signature, 'EXECUTE')
     OR pg_catalog.has_function_privilege('service_role', v_signature, 'EXECUTE') THEN
    RAISE EXCEPTION 'Unexpected anon or service_role EXECUTE privilege detected.';
  END IF;

  IF v_owner_name IS NULL
     OR NOT pg_catalog.has_function_privilege(v_owner_name, v_signature, 'EXECUTE') THEN
    RAISE EXCEPTION 'Function owner execution privilege was not preserved.';
  END IF;
END;
$verification$;

COMMIT;
