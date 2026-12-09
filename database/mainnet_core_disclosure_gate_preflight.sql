-- READ-ONLY preflight for the Core Disclosure / Consent verification gateway.
-- Mainnet Supabase only. This file contains SELECT statements only.

-- 1. Required tables and schemas.
SELECT
  to_regclass('albukhr_security.core_project_disclosure_versions') AS disclosure_registry,
  to_regclass('albukhr_security.core_project_preparation_section_versions') AS preparation_versions,
  to_regclass('albukhr_security.core_project_preparation_evidence') AS preparation_evidence,
  to_regclass('albukhr_security.core_project_preparation_events') AS preparation_events,
  to_regclass('storage.objects') AS storage_objects;

-- 2. Existing disclosure records. Historical records are preserved.
SELECT
  count(*)::bigint AS existing_disclosure_records,
  count(*) FILTER (WHERE network='mainnet')::bigint AS mainnet_records,
  count(*) FILTER (WHERE disclosure_type='investor_disclosure')::bigint AS investor_disclosure_records,
  count(*) FILTER (WHERE disclosure_type='consent_terms')::bigint AS consent_terms_records
FROM albukhr_security.core_project_disclosure_versions;

-- 3. Storage bucket must remain private, PDF-capable and capped at 10 MiB.
SELECT id,name,public,file_size_limit,allowed_mime_types
FROM storage.buckets
WHERE id='core-project-preparation-evidence';

-- 4. Section 11 schema must continue to use its current long_text linkage field.
SELECT section_code,field_code,field_type,is_required,min_length,max_length,help_text
FROM albukhr_security.core_project_preparation_field_catalog
WHERE section_code='staking_terms'
  AND field_code='disclosure_consent_linkage';

-- 5. Existing Core project profiles and Section 11 state (no changes).
SELECT p.core_slot,p.project_code,p.status,s.section_state,
       s.current_version_id,s.approved_version_id,
       v.version_state,v.created_by
FROM public.projects p
JOIN albukhr_security.core_project_preparation_profiles pr
  ON pr.project_id=p.id AND pr.network='mainnet'
JOIN albukhr_security.core_project_preparation_sections s
  ON s.profile_id=pr.id AND s.section_code='staking_terms'
LEFT JOIN albukhr_security.core_project_preparation_section_versions v
  ON v.id=s.current_version_id AND v.project_id=p.id
WHERE p.project_type='core' AND p.network='mainnet' AND p.core_slot BETWEEN 1 AND 7
ORDER BY p.core_slot;

-- 6. Existing document registry immutability and RLS.
SELECT c.relrowsecurity AS rls_enabled,c.relforcerowsecurity AS rls_forced,
       has_table_privilege('authenticated','albukhr_security.core_project_disclosure_versions','INSERT') AS authenticated_insert,
       has_table_privilege('authenticated','albukhr_security.core_project_disclosure_versions','UPDATE') AS authenticated_update,
       has_table_privilege('service_role','albukhr_security.core_project_disclosure_versions','INSERT') AS service_role_insert,
       has_table_privilege('service_role','albukhr_security.core_project_disclosure_versions','UPDATE') AS service_role_update
FROM pg_class c
WHERE c.oid='albukhr_security.core_project_disclosure_versions'::regclass;

-- 7. Existing bucket object access policies.
SELECT schemaname,tablename,policyname,roles,cmd,qual,with_check
FROM pg_policies
WHERE schemaname='storage' AND tablename='objects'
  AND policyname ILIKE '%Core preparation evidence%'
ORDER BY policyname;

-- 8. Existing append-only preparation event object types include disclosure_version.
SELECT conname,pg_get_constraintdef(oid) AS definition
FROM pg_constraint
WHERE conrelid='albukhr_security.core_project_preparation_events'::regclass
  AND conname='core_prep_event_object_type_ck';
