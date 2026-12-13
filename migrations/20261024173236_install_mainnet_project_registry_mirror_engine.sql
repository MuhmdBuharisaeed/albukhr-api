CREATE TABLE IF NOT EXISTS public.albukhr_project_registry_sync_state (
  id smallint PRIMARY KEY CHECK (id = 1),
  last_attempt_at timestamptz,
  last_success_at timestamptz,
  lease_until timestamptz,
  last_result jsonb,
  last_error_code text,
  updated_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO public.albukhr_project_registry_sync_state (id)
VALUES (1)
ON CONFLICT (id) DO NOTHING;

ALTER TABLE public.albukhr_project_registry_sync_state ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.albukhr_project_registry_sync_state FROM PUBLIC, anon, authenticated;
GRANT SELECT, UPDATE ON TABLE public.albukhr_project_registry_sync_state TO service_role;

CREATE OR REPLACE FUNCTION public.claim_mainnet_project_registry_sync()
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
  v_claimed boolean := false;
BEGIN
  IF COALESCE(auth.role(), '') <> 'service_role' THEN
    RAISE EXCEPTION 'SERVICE_ROLE_REQUIRED';
  END IF;

  UPDATE public.albukhr_project_registry_sync_state
     SET last_attempt_at = now(),
         lease_until = now() + interval '90 seconds',
         last_error_code = NULL,
         updated_at = now()
   WHERE id = 1
     AND (lease_until IS NULL OR lease_until < now())
     AND (last_success_at IS NULL OR last_success_at < now() - interval '60 seconds')
  RETURNING true INTO v_claimed;

  RETURN COALESCE(v_claimed, false);
END;
$function$;

REVOKE ALL ON FUNCTION public.claim_mainnet_project_registry_sync() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_mainnet_project_registry_sync() TO service_role;

CREATE OR REPLACE FUNCTION public.apply_mainnet_approved_project_mirror(p_projects jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
DECLARE
  v_received integer;
  v_inserted integer;
  v_suspended integer := 0;
BEGIN
  IF COALESCE(auth.role(), '') <> 'service_role' THEN
    RAISE EXCEPTION 'SERVICE_ROLE_REQUIRED';
  END IF;

  IF jsonb_typeof(p_projects) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'INVALID_PROJECT_PAYLOAD';
  END IF;

  v_received := jsonb_array_length(p_projects);
  IF v_received < 1 OR v_received > 250 THEN
    RAISE EXCEPTION 'PROJECT_PAYLOAD_COUNT_INVALID';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_projects) AS e(value)
    WHERE COALESCE(e.value->>'network', '') <> 'mainnet'
       OR COALESCE(e.value->>'status', '') NOT IN ('approved', 'active')
       OR COALESCE(e.value->>'project_type', '') NOT IN ('core', 'internal', 'external')
       OR COALESCE(trim(e.value->>'project_code'), '') = ''
       OR COALESCE(trim(e.value->>'slug'), '') = ''
       OR COALESCE(trim(e.value->>'name'), '') = ''
       OR COALESCE(trim(e.value->>'logo_path'), '') = ''
       OR COALESCE(trim(e.value->>'logo_url'), '') = ''
       OR (e.value->>'logo_url') !~ '^https://ribpntyqdleytsyktdfb[.]supabase[.]co/storage/v1/object/public/'
       OR (e.value->>'project_type' = 'core'
           AND COALESCE((e.value->>'core_slot')::integer, 0) NOT BETWEEN 1 AND 7)
       OR (e.value->>'project_type' <> 'core'
           AND NULLIF(e.value->>'core_slot', '') IS NOT NULL)
  ) THEN
    RAISE EXCEPTION 'PROJECT_PAYLOAD_VALIDATION_FAILED';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_projects) AS e(value)
    GROUP BY e.value->>'project_code'
    HAVING count(*) > 1
  ) OR EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_projects) AS e(value)
    GROUP BY e.value->>'slug'
    HAVING count(*) > 1
  ) OR EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_projects) AS e(value)
    WHERE NULLIF(e.value->>'core_slot', '') IS NOT NULL
    GROUP BY (e.value->>'core_slot')::integer
    HAVING count(*) > 1
  ) THEN
    RAISE EXCEPTION 'DUPLICATE_PROJECT_IDENTITY_OR_CORE_SLOT';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.projects AS p
    JOIN jsonb_array_elements(p_projects) AS e(value)
      ON p.project_code = e.value->>'project_code'
    WHERE p.network = 'testnet'
      AND p.registration_source IS DISTINCT FROM 'mainnet-approved-mirror'
  ) THEN
    RAISE EXCEPTION 'PROJECT_CODE_COLLISION_NOT_A_MIRROR';
  END IF;

  SELECT count(*) INTO v_inserted
  FROM jsonb_array_elements(p_projects) AS e(value)
  WHERE NOT EXISTS (
    SELECT 1 FROM public.projects AS p
    WHERE p.network = 'testnet'
      AND p.project_code = e.value->>'project_code'
  );

  INSERT INTO public.projects (
    project_code, slug, name, description, project_type, core_slot,
    network, status, logo_url, logo_path, logo_width, logo_height,
    logo_format, logo_size_bytes, registration_source, created_at, updated_at
  )
  SELECT
    e.value->>'project_code',
    e.value->>'slug',
    e.value->>'name',
    NULLIF(e.value->>'description', ''),
    e.value->>'project_type',
    NULLIF(e.value->>'core_slot', '')::smallint,
    'testnet',
    e.value->>'status',
    e.value->>'logo_url',
    e.value->>'logo_path',
    NULLIF(e.value->>'logo_width', '')::integer,
    NULLIF(e.value->>'logo_height', '')::integer,
    NULLIF(e.value->>'logo_format', ''),
    NULLIF(e.value->>'logo_size_bytes', '')::bigint,
    'mainnet-approved-mirror',
    now(),
    now()
  FROM jsonb_array_elements(p_projects) AS e(value)
  ON CONFLICT (project_code) DO UPDATE SET
    slug = EXCLUDED.slug,
    name = EXCLUDED.name,
    description = EXCLUDED.description,
    project_type = EXCLUDED.project_type,
    core_slot = EXCLUDED.core_slot,
    network = 'testnet',
    status = EXCLUDED.status,
    logo_url = EXCLUDED.logo_url,
    logo_path = EXCLUDED.logo_path,
    logo_width = EXCLUDED.logo_width,
    logo_height = EXCLUDED.logo_height,
    logo_format = EXCLUDED.logo_format,
    logo_size_bytes = EXCLUDED.logo_size_bytes,
    registration_source = 'mainnet-approved-mirror',
    updated_at = now()
  WHERE public.projects.network = 'testnet'
    AND public.projects.registration_source = 'mainnet-approved-mirror';

  UPDATE public.projects AS p
     SET status = 'suspended',
         updated_at = now()
   WHERE p.network = 'testnet'
     AND p.registration_source = 'mainnet-approved-mirror'
     AND p.status IN ('approved', 'active')
     AND NOT EXISTS (
       SELECT 1 FROM jsonb_array_elements(p_projects) AS e(value)
       WHERE e.value->>'project_code' = p.project_code
     );
  GET DIAGNOSTICS v_suspended = ROW_COUNT;

  RETURN jsonb_build_object(
    'success', true,
    'network', 'testnet',
    'source', 'mainnet',
    'received', v_received,
    'inserted', v_inserted,
    'updated', v_received - v_inserted,
    'suspended', v_suspended
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.apply_mainnet_approved_project_mirror(jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.apply_mainnet_approved_project_mirror(jsonb) TO service_role;
