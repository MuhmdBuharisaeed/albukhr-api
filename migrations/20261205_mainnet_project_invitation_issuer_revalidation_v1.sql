-- ALBUKHR Mainnet project-invitation issuer revalidation
--
-- Scope: the three Mainnet project-invitation acceptance RPCs only.
-- Creation already requires an AAL2 active Super Admin. Acceptance must also
-- confirm that the issuing account still has an active Super Admin assignment;
-- otherwise an old, unexpired invitation could outlive the issuer's authority.
--
-- The generic project-invitation path is also hardened to require its email
-- binding, matching the current invitation-creation workflow. This prevents
-- legacy unbound invitations from being accepted through that RPC.
--
-- No invitation rows, project rows, admin assignments, RLS policies, grants,
-- or MFA flow are changed. The existing post-acceptance Admin MFA gate remains.
-- This migration touches Mainnet project-invitation RPC definitions only.

BEGIN;

DO $migration$
DECLARE
  v_item record;
  v_definition text;
  v_replacement text;
  v_issuer_guard text := $guard$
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
        'accepted', false,
        'authorized', false,
        'message', 'The issuing Super Admin is no longer active. A new invitation is required.'
      );
    END IF;

$guard$;
  v_email_guard text := $email_guard$
    IF v_invitation.invited_email IS NULL THEN
      RETURN jsonb_build_object(
        'success', false,
        'authorized', false,
        'message', 'This invitation has no email binding. A new email-bound invitation is required.'
      );
    END IF;

$email_guard$;
BEGIN
  FOR v_item IN
    SELECT *
    FROM (VALUES
      (
        'albukhr_security.accept_core_project_invitation(text)'::regprocedure,
        'accept_core_project_invitation',
        'IF v_invitation.project_id IS NULL THEN'
      ),
      (
        'albukhr_security.accept_core_project_invitation_by_id(uuid)'::regprocedure,
        'accept_core_project_invitation_by_id',
        'IF v_invitation.project_id IS NULL THEN'
      ),
      (
        'albukhr_security.accept_project_invitation(text,text,text,text,text)'::regprocedure,
        'accept_project_invitation',
        '-- 9. LOAD AUTHENTICATED EMAIL'
      )
    ) AS required_functions(function_signature, function_name, insertion_marker)
  LOOP
    v_definition := pg_catalog.pg_get_functiondef(v_item.function_signature::oid);

    IF v_definition IS NULL THEN
      RAISE EXCEPTION 'Required project-invitation function is missing: %',
        v_item.function_signature;
    END IF;

    IF pg_catalog.strpos(v_definition, 'The issuing Super Admin is no longer active.') > 0 THEN
      RAISE EXCEPTION 'Issuer revalidation is already present in %; refusing an ambiguous repeat migration.',
        v_item.function_signature;
    END IF;

    IF pg_catalog.strpos(v_definition, v_item.insertion_marker) = 0
       OR (pg_catalog.length(v_definition)
           - pg_catalog.length(pg_catalog.replace(v_definition, v_item.insertion_marker, '')))
          <> pg_catalog.length(v_item.insertion_marker)
    THEN
      RAISE EXCEPTION 'Expected unique insertion marker was not found in %.',
        v_item.function_signature;
    END IF;

    v_replacement := v_issuer_guard || '    ' || v_item.insertion_marker;
    v_definition := pg_catalog.replace(
      v_definition,
      v_item.insertion_marker,
      v_replacement
    );

    IF v_item.function_name = 'accept_project_invitation' THEN
      IF pg_catalog.strpos(v_definition, 'IF v_invitation.invited_email IS NOT NULL') = 0
         OR (pg_catalog.length(v_definition)
             - pg_catalog.length(pg_catalog.replace(v_definition, 'IF v_invitation.invited_email IS NOT NULL', '')))
            <> pg_catalog.length('IF v_invitation.invited_email IS NOT NULL')
      THEN
        RAISE EXCEPTION 'Expected unique email-binding marker was not found in %.',
          v_item.function_signature;
      END IF;

      v_definition := pg_catalog.replace(
        v_definition,
        'IF v_invitation.invited_email IS NOT NULL',
        v_email_guard || '    IF v_invitation.invited_email IS NOT NULL'
      );
    END IF;

    EXECUTE v_definition;

    IF pg_catalog.strpos(
         pg_catalog.pg_get_functiondef(v_item.function_signature::oid),
         'The issuing Super Admin is no longer active.'
       ) = 0
    THEN
      RAISE EXCEPTION 'Issuer revalidation was not installed in %.',
        v_item.function_signature;
    END IF;

    IF v_item.function_name = 'accept_project_invitation'
       AND pg_catalog.strpos(
         pg_catalog.pg_get_functiondef(v_item.function_signature::oid),
         'This invitation has no email binding.'
       ) = 0
    THEN
      RAISE EXCEPTION 'Mandatory email binding was not installed in %.',
        v_item.function_signature;
    END IF;
  END LOOP;
END;
$migration$;

COMMIT;
