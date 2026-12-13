DO $policy$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'albukhr_project_registry_sync_state'
      AND policyname = 'registry_sync_state_service_role_only'
  ) THEN
    CREATE POLICY registry_sync_state_service_role_only
      ON public.albukhr_project_registry_sync_state
      FOR ALL
      TO service_role
      USING ((SELECT auth.role()) = 'service_role')
      WITH CHECK ((SELECT auth.role()) = 'service_role');
  END IF;
END;
$policy$;
