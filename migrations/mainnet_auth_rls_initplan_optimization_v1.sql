-- ALBUKHR Mainnet RLS query-planning optimization
--
-- Scope: ten existing SELECT policies in Mainnet-owned Admin and External
-- Project tables. This changes only how auth.uid() is evaluated by PostgreSQL:
-- the scalar subquery form lets PostgreSQL plan it as an initplan rather than
-- re-evaluating it for every candidate row.
--
-- Preserved exactly: policy names, target tables, permissive mode, role list,
-- command (SELECT), access predicates, helper functions, grants, and RLS state.
-- No policies are added or removed. No table data is changed.
-- Testnet-specific policy testnet_grants_select_self_or_super is intentionally
-- excluded from this Mainnet-only change.

ALTER POLICY admin_users_select_self_or_super
ON albukhr_security.admin_users
USING (
  (user_id = (SELECT auth.uid()))
  OR albukhr_security.is_super_admin()
);

ALTER POLICY role_assignments_select_authorized
ON albukhr_security.admin_role_assignments
USING (
  (user_id = (SELECT auth.uid()))
  OR albukhr_security.is_super_admin()
);

ALTER POLICY core_bindings_select_authorized
ON albukhr_security.core_admin_bindings
USING (
  (user_id = (SELECT auth.uid()))
  OR albukhr_security.is_super_admin()
);

ALTER POLICY scoped_bindings_select_authorized
ON albukhr_security.scoped_admin_bindings
USING (
  (user_id = (SELECT auth.uid()))
  OR albukhr_security.is_super_admin()
);

ALTER POLICY external_application_owner_or_admin_select
ON public.external_project_applications
USING (
  (applicant_user_id = (SELECT auth.uid()))
  OR albukhr_security.is_super_admin((SELECT auth.uid()))
  OR albukhr_security.has_admin_role('external_admin'::text, (SELECT auth.uid()))
);

ALTER POLICY external_team_owner_or_admin_select
ON public.external_project_application_team
USING (
  EXISTS (
    SELECT 1
    FROM external_project_applications a
    WHERE a.id = external_project_application_team.application_id
      AND (
        (a.applicant_user_id = (SELECT auth.uid()))
        OR albukhr_security.is_super_admin((SELECT auth.uid()))
        OR albukhr_security.has_admin_role('external_admin'::text, (SELECT auth.uid()))
      )
  )
);

ALTER POLICY external_document_owner_or_admin_select
ON public.external_project_application_documents
USING (
  EXISTS (
    SELECT 1
    FROM external_project_applications a
    WHERE a.id = external_project_application_documents.application_id
      AND (
        (a.applicant_user_id = (SELECT auth.uid()))
        OR albukhr_security.is_super_admin((SELECT auth.uid()))
        OR albukhr_security.has_admin_role('external_admin'::text, (SELECT auth.uid()))
      )
  )
);

ALTER POLICY external_reviews_owner_or_admin_select
ON public.external_project_reviews
USING (
  EXISTS (
    SELECT 1
    FROM external_project_applications a
    WHERE a.id = external_project_reviews.application_id
      AND (
        (a.applicant_user_id = (SELECT auth.uid()))
        OR albukhr_security.is_super_admin((SELECT auth.uid()))
        OR albukhr_security.has_admin_role('external_admin'::text, (SELECT auth.uid()))
      )
  )
);

ALTER POLICY external_decisions_owner_or_admin_select
ON public.external_project_approval_decisions
USING (
  EXISTS (
    SELECT 1
    FROM external_project_applications a
    WHERE a.id = external_project_approval_decisions.application_id
      AND (
        (a.applicant_user_id = (SELECT auth.uid()))
        OR albukhr_security.is_super_admin((SELECT auth.uid()))
        OR albukhr_security.has_admin_role('external_admin'::text, (SELECT auth.uid()))
      )
  )
);

ALTER POLICY external_audit_owner_or_admin_select
ON public.external_project_audit_log
USING (
  EXISTS (
    SELECT 1
    FROM external_project_applications a
    WHERE a.id = external_project_audit_log.application_id
      AND (
        (a.applicant_user_id = (SELECT auth.uid()))
        OR albukhr_security.is_super_admin((SELECT auth.uid()))
        OR albukhr_security.has_admin_role('external_admin'::text, (SELECT auth.uid()))
      )
  )
);
