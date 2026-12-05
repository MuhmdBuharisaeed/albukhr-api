-- ALBUKHR Mainnet project-invitation validator alignment
--
-- Align the public invitation validator with the acceptance RPCs by rejecting
-- invitations whose issuing Super Admin is no longer active, and invitations
-- without an email binding. This avoids a false "valid" result for an
-- invitation that the acceptance RPCs will reject.
--
-- Scope: albukhr_security.validate_project_invitation(text) only.
-- No invitation/project rows, role assignments, grants, RLS policies, or MFA
-- behavior are changed. Existing anon/authenticated access to the validator
-- is preserved. Mainnet only; no Testnet data or functions are modified.

BEGIN;

DO $migration$
DECLARE
  v_signature regprocedure :=
    'albukhr_security.validate_project_invitation(text)'::regprocedure;
  v_definition text;
  v_marker text := '-- 10. VALID INVITATION';
  v_guard text := $guard$
    IF v_invitation.invited_email IS NULL THEN
      RETURN jsonb_build_object(
        'success', false,
        'valid', false,
        'message', 'This invitation has no email binding. A new email-bound invitation is required.'
      );
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM albukhr_security.admin_users au
      JOIN albukhr_security.admin_role_assignments ara
        ON ara.user_id = au.user_id
      WHERE au.user_id = v_invitation.created_by
        AND au.status::text = 'active'
        AND ara.role = 'super_admin'::albukhr_security.admin_role
        AND ara.active = true
        AND ara.revoked_at IS NULL
    ) THEN
      RETURN jsonb_build_object(
        'success', false,
        'valid', false,
        'message', 'The issuing Super Admin is no longer active. A new invitation is required.'
      );
    END IF;

$guard$;
BEGIN
  v_definition := pg_catalog.pg_get_functiondef(v_signature::oid);

  IF v_definition IS NULL THEN
    RAISE EXCEPTION 'Required invitation validator is missing: %', v_signature;
  END IF;

  IF pg_catalog.strpos(v_definition,
       'The issuing Super Admin is no longer active.') > 0
     OR pg_catalog.strpos(v_definition,
       'This invitation has no email binding.') > 0 THEN
    RAISE EXCEPTION
      'Invitation validator guards already exist; refusing an ambiguous repeat migration.';
  END IF;

  IF pg_catalog.strpos(v_definition, v_marker) = 0
     OR (pg_catalog.length(v_definition)
         - pg_catalog.length(pg_catalog.replace(v_definition, v_marker, '')))
        <> pg_catalog.length(v_marker) THEN
    RAISE EXCEPTION
      'Expected unique invitation-validator insertion marker was not found.';
  END IF;

  v_definition := pg_catalog.replace(
    v_definition,
    v_marker,
    v_guard || '    ' || v_marker
  );

  EXECUTE v_definition;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_proc p
    WHERE p.oid = v_signature::oid
      AND p.prosecdef = true
  ) THEN
    RAISE EXCEPTION 'Invitation validator SECURITY DEFINER property changed unexpectedly.';
  END IF;

  IF pg_catalog.strpos(
       pg_catalog.pg_get_functiondef(v_signature::oid),
       'The issuing Super Admin is no longer active.') = 0
     OR pg_catalog.strpos(
       pg_catalog.pg_get_functiondef(v_signature::oid),
       'This invitation has no email binding.') = 0 THEN
    RAISE EXCEPTION 'Invitation validator guard verification failed.';
  END IF;

  IF NOT has_function_privilege('anon', v_signature, 'EXECUTE')
     OR NOT has_function_privilege('authenticated', v_signature, 'EXECUTE') THEN
    RAISE EXCEPTION
      'Invitation validator execution grants changed unexpectedly; rolling back.';
  END IF;
END;
$migration$;

COMMIT;
