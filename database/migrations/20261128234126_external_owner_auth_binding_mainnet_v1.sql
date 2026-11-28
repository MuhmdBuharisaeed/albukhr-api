-- ALBUKHR E4.3.13 — Mainnet External Owner Auth Binding (Hardened)
-- Additive, Mainnet-only installation. Includes session-bound challenges,
-- independent funding-plan reconciliation, reviewer-row locking, and
-- Super-Admin-controlled binding suspension/revocation/rebind authorization.

BEGIN;

CREATE TABLE IF NOT EXISTS albukhr_security.external_owner_auth_bindings (
  binding_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  canonical_user_id uuid NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  auth_user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
  pi_uid_verified text NOT NULL CHECK (length(btrim(pi_uid_verified)) > 0),
  network text NOT NULL DEFAULT 'mainnet' CHECK (network = 'mainnet'),
  source_application_id uuid NOT NULL REFERENCES public.external_project_applications(id) ON DELETE RESTRICT,
  binding_version integer NOT NULL DEFAULT 1 CHECK (binding_version > 0),
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'suspended', 'revoked')),
  verified_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  revoked_at timestamptz,
  rebind_authorized_at timestamptz,
  rebind_authorized_by uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  rebind_reason text,
  CONSTRAINT external_owner_binding_rebind_authorization_consistency
    CHECK ((rebind_authorized_at IS NULL AND rebind_authorized_by IS NULL AND rebind_reason IS NULL)
      OR (rebind_authorized_at IS NOT NULL AND rebind_authorized_by IS NOT NULL
        AND length(btrim(COALESCE(rebind_reason, ''))) >= 10)),
  CONSTRAINT external_owner_binding_revocation_consistency
    CHECK ((status = 'revoked' AND revoked_at IS NOT NULL) OR (status <> 'revoked' AND revoked_at IS NULL))
);

CREATE UNIQUE INDEX IF NOT EXISTS external_owner_auth_bindings_active_canonical_uidx
  ON albukhr_security.external_owner_auth_bindings(canonical_user_id)
  WHERE status = 'active';

CREATE UNIQUE INDEX IF NOT EXISTS external_owner_auth_bindings_active_auth_uidx
  ON albukhr_security.external_owner_auth_bindings(auth_user_id)
  WHERE status = 'active';

CREATE INDEX IF NOT EXISTS external_owner_auth_bindings_pi_uid_idx
  ON albukhr_security.external_owner_auth_bindings(pi_uid_verified, network, status);

CREATE TABLE IF NOT EXISTS albukhr_security.external_owner_auth_binding_challenges (
  challenge_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  canonical_user_id uuid NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  auth_user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
  -- Stored as an immutable session identifier; intentionally no FK so Auth sign-out/session cleanup is never blocked by retained audit history.
  source_auth_session_id uuid NOT NULL,
  source_application_id uuid NOT NULL REFERENCES public.external_project_applications(id) ON DELETE RESTRICT,
  pi_uid_verified text NOT NULL CHECK (length(btrim(pi_uid_verified)) > 0),
  network text NOT NULL DEFAULT 'mainnet' CHECK (network = 'mainnet'),
  challenge_hash text NOT NULL CHECK (challenge_hash ~ '^[a-f0-9]{64}$'),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'consumed', 'expired', 'superseded')),
  attempt_count integer NOT NULL DEFAULT 0 CHECK (attempt_count BETWEEN 0 AND 5),
  created_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL,
  consumed_at timestamptz,
  CONSTRAINT external_owner_auth_challenge_expiry_check CHECK (expires_at > created_at),
  CONSTRAINT external_owner_auth_challenge_consumption_check
    CHECK ((status = 'consumed' AND consumed_at IS NOT NULL) OR (status <> 'consumed' AND consumed_at IS NULL))
);

CREATE INDEX IF NOT EXISTS external_owner_auth_binding_challenges_lookup_idx
  ON albukhr_security.external_owner_auth_binding_challenges
    (challenge_id, canonical_user_id, auth_user_id, source_auth_session_id, source_application_id, status);

CREATE INDEX IF NOT EXISTS external_owner_auth_binding_challenges_pending_idx
  ON albukhr_security.external_owner_auth_binding_challenges(canonical_user_id, auth_user_id, created_at DESC)
  WHERE status = 'pending';

CREATE TABLE IF NOT EXISTS albukhr_security.external_owner_auth_binding_events (
  event_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  binding_id uuid REFERENCES albukhr_security.external_owner_auth_bindings(binding_id) ON DELETE RESTRICT,
  challenge_id uuid REFERENCES albukhr_security.external_owner_auth_binding_challenges(challenge_id) ON DELETE RESTRICT,
  canonical_user_id uuid REFERENCES public.users(id) ON DELETE RESTRICT,
  auth_user_id uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  source_application_id uuid REFERENCES public.external_project_applications(id) ON DELETE RESTRICT,
  network text NOT NULL DEFAULT 'mainnet' CHECK (network = 'mainnet'),
  event_type text NOT NULL CHECK (event_type IN (
    'binding_challenge_issued',
    'binding_challenge_failed',
    'binding_challenge_consumed',
    'binding_created',
    'binding_conflict',
    'funding_plan_submitted',
    'binding_suspended',
    'binding_revoked',
    'binding_rebind_authorized'
  )),
  actor_auth_user_id uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  outcome text NOT NULL CHECK (outcome IN ('success', 'denied')),
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS external_owner_auth_binding_events_owner_idx
  ON albukhr_security.external_owner_auth_binding_events(canonical_user_id, created_at DESC);

CREATE OR REPLACE FUNCTION albukhr_security.prevent_external_owner_auth_event_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, albukhr_security, pg_temp
AS $function$
BEGIN
  RAISE EXCEPTION USING errcode = '42501', message = 'External Owner authentication events are append-only.';
END;
$function$;

DROP TRIGGER IF EXISTS external_owner_auth_binding_events_append_only
  ON albukhr_security.external_owner_auth_binding_events;
CREATE TRIGGER external_owner_auth_binding_events_append_only
  BEFORE UPDATE OR DELETE ON albukhr_security.external_owner_auth_binding_events
  FOR EACH ROW EXECUTE FUNCTION albukhr_security.prevent_external_owner_auth_event_mutation();

ALTER TABLE albukhr_security.external_owner_auth_bindings ENABLE ROW LEVEL SECURITY;
ALTER TABLE albukhr_security.external_owner_auth_bindings FORCE ROW LEVEL SECURITY;
ALTER TABLE albukhr_security.external_owner_auth_binding_challenges ENABLE ROW LEVEL SECURITY;
ALTER TABLE albukhr_security.external_owner_auth_binding_challenges FORCE ROW LEVEL SECURITY;
ALTER TABLE albukhr_security.external_owner_auth_binding_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE albukhr_security.external_owner_auth_binding_events FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE albukhr_security.external_owner_auth_bindings FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE albukhr_security.external_owner_auth_binding_challenges FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE albukhr_security.external_owner_auth_binding_events FROM PUBLIC, anon, authenticated, service_role;
GRANT USAGE ON SCHEMA albukhr_security TO service_role;

CREATE OR REPLACE FUNCTION albukhr_security.create_external_owner_auth_binding_challenge(
  p_pi_uid text,
  p_auth_user_id uuid,
  p_auth_session_id uuid,
  p_application_id uuid,
  p_challenge_hash text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, albukhr_security, pg_temp
AS $function$
DECLARE
  v_user_id uuid;
  v_user_count integer;
  v_app public.external_project_applications%ROWTYPE;
  v_email_confirmed_at timestamptz;
  v_existing albukhr_security.external_owner_auth_bindings%ROWTYPE;
  v_challenge_id uuid;
BEGIN
  IF COALESCE(auth.jwt()->>'role', '') <> 'service_role' THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Trusted Mainnet API gateway required.';
  END IF;

  IF NULLIF(btrim(COALESCE(p_pi_uid, '')), '') IS NULL
     OR p_auth_user_id IS NULL OR p_application_id IS NULL
     OR p_challenge_hash IS NULL OR p_challenge_hash !~ '^[a-f0-9]{64}$' THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'Verified Owner identity and challenge fields are required.';
  END IF;

  SELECT count(*)::integer INTO v_user_count
  FROM public.users u
  WHERE u.pi_uid = btrim(p_pi_uid) AND u.network = 'mainnet';
  IF v_user_count <> 1 THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Canonical Mainnet Pi identity could not be resolved uniquely.';
  END IF;

  -- Serialize all Owner binding and challenge creation for this canonical Pi identity.
  SELECT u.id INTO v_user_id
  FROM public.users u
  WHERE u.pi_uid = btrim(p_pi_uid) AND u.network = 'mainnet'
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Canonical Mainnet Pi identity could not be resolved.';
  END IF;

  PERFORM 1
  FROM albukhr_security.external_owner_auth_bindings b
  WHERE b.canonical_user_id = v_user_id OR b.auth_user_id = p_auth_user_id
  ORDER BY b.created_at, b.binding_id
  FOR UPDATE;

  SELECT a.* INTO v_app
  FROM public.external_project_applications a
  WHERE a.id = p_application_id
    AND a.network = 'mainnet'
    AND a.applicant_user_id = v_user_id
  FOR SHARE;
  IF NOT FOUND OR v_app.status NOT IN ('approved', 'converted') THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Approved Mainnet External Project ownership is required.';
  END IF;
  IF v_app.status = 'converted' AND v_app.converted_project_id IS NULL THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Converted External Project registry link is missing.';
  END IF;

  IF v_app.converted_project_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.projects p
    WHERE p.id = v_app.converted_project_id
      AND p.network = 'mainnet'
      AND p.project_type = 'external'
      AND p.owner_albukhr_user_id = v_user_id
  ) THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Converted External Project owner does not match the canonical Pi identity.';
  END IF;

  SELECT u.email_confirmed_at INTO v_email_confirmed_at
  FROM auth.users u WHERE u.id = p_auth_user_id;
  IF NOT FOUND OR v_email_confirmed_at IS NULL THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'A verified Supabase Auth email identity is required.';
  END IF;

  IF EXISTS (SELECT 1 FROM albukhr_security.admin_users au WHERE au.user_id = p_auth_user_id) THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Admin Auth identities cannot be bound as External Owner identities.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM auth.sessions s
    WHERE s.id = p_auth_session_id AND s.user_id = p_auth_user_id
      AND (s.not_after IS NULL OR s.not_after > now())
  ) THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Active Supabase Auth session is required.';
  END IF;

  IF EXISTS (
    SELECT 1 FROM albukhr_security.external_owner_auth_bindings b
    WHERE (b.canonical_user_id = v_user_id OR b.auth_user_id = p_auth_user_id)
      AND b.status = 'suspended'
  ) THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'A suspended Owner binding must be formally revoked before recovery.';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM (
      SELECT b.rebind_authorized_at
      FROM albukhr_security.external_owner_auth_bindings b
      WHERE b.canonical_user_id = v_user_id AND b.status = 'revoked'
      ORDER BY b.revoked_at DESC, b.created_at DESC
      LIMIT 1
    ) latest_revocation
    WHERE latest_revocation.rebind_authorized_at IS NULL
  ) THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'A Super Admin must authorize a new Owner identity before rebinding.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM albukhr_security.external_owner_auth_bindings b
    WHERE b.auth_user_id = p_auth_user_id AND b.status = 'revoked'
  ) THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'A revoked Supabase Auth identity cannot be reused for Owner access.';
  END IF;

  SELECT b.* INTO v_existing
  FROM albukhr_security.external_owner_auth_bindings b
  WHERE b.status = 'active'
    AND (b.canonical_user_id = v_user_id OR b.auth_user_id = p_auth_user_id)
  ORDER BY b.created_at DESC
  LIMIT 1
  FOR UPDATE;

  IF FOUND THEN
    IF v_existing.canonical_user_id = v_user_id AND v_existing.auth_user_id = p_auth_user_id THEN
      RETURN jsonb_build_object('success', true, 'already_bound', true, 'binding_active', true);
    END IF;
    RAISE EXCEPTION USING errcode = '55000', message = 'An active Owner identity binding already exists. Secure recovery is required.';
  END IF;

  UPDATE albukhr_security.external_owner_auth_binding_challenges
  SET status = 'superseded'
  WHERE canonical_user_id = v_user_id
    AND auth_user_id = p_auth_user_id
    AND source_application_id = p_application_id
    AND status = 'pending';

  INSERT INTO albukhr_security.external_owner_auth_binding_challenges (
    canonical_user_id, auth_user_id, source_auth_session_id, source_application_id,
    pi_uid_verified, network, challenge_hash, status, expires_at
  ) VALUES (
    v_user_id, p_auth_user_id, p_auth_session_id, p_application_id,
    btrim(p_pi_uid), 'mainnet', p_challenge_hash, 'pending', now() + interval '2 minutes'
  ) RETURNING challenge_id INTO v_challenge_id;

  INSERT INTO albukhr_security.external_owner_auth_binding_events (
    canonical_user_id, auth_user_id, source_application_id,
    network, event_type, outcome, metadata
  ) VALUES (
    v_user_id, p_auth_user_id, p_application_id,
    'mainnet', 'binding_challenge_issued', 'success', jsonb_build_object('expires_in_seconds', 120)
  );

  RETURN jsonb_build_object('success', true, 'already_bound', false,
    'binding_active', false, 'challenge_id', v_challenge_id, 'expires_in_seconds', 120);
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.complete_external_owner_auth_binding(
  p_pi_uid text,
  p_auth_user_id uuid,
  p_auth_session_id uuid,
  p_application_id uuid,
  p_challenge_id uuid,
  p_challenge_hash text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, albukhr_security, pg_temp
AS $function$
DECLARE
  v_challenge albukhr_security.external_owner_auth_binding_challenges%ROWTYPE;
  v_user_id uuid;
  v_email_confirmed_at timestamptz;
  v_existing albukhr_security.external_owner_auth_bindings%ROWTYPE;
  v_binding_id uuid;
  v_binding_version integer;
BEGIN
  IF COALESCE(auth.jwt()->>'role', '') <> 'service_role' THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Trusted Mainnet API gateway required.';
  END IF;
  IF NULLIF(btrim(COALESCE(p_pi_uid, '')), '') IS NULL
     OR p_auth_user_id IS NULL OR p_application_id IS NULL OR p_challenge_id IS NULL
     OR p_challenge_hash IS NULL OR p_challenge_hash !~ '^[a-f0-9]{64}$' THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'Verified Owner identity and challenge fields are required.';
  END IF;

  -- Read only to identify the canonical Owner; then acquire locks in the same
  -- order as challenge creation (canonical user -> binding rows -> challenge row).
  SELECT c.* INTO v_challenge
  FROM albukhr_security.external_owner_auth_binding_challenges c
  WHERE c.challenge_id = p_challenge_id
    AND c.source_application_id = p_application_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'Owner identity challenge is missing, expired, or already used.';
  END IF;

  SELECT u.id INTO v_user_id
  FROM public.users u
  WHERE u.pi_uid = btrim(p_pi_uid) AND u.network = 'mainnet'
  FOR UPDATE;
  IF NOT FOUND OR v_user_id <> v_challenge.canonical_user_id THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Canonical Mainnet Pi identity changed or no longer matches the challenge.';
  END IF;

  PERFORM 1
  FROM albukhr_security.external_owner_auth_bindings b
  WHERE b.canonical_user_id = v_user_id OR b.auth_user_id = p_auth_user_id
  ORDER BY b.created_at, b.binding_id
  FOR UPDATE;

  SELECT c.* INTO v_challenge
  FROM albukhr_security.external_owner_auth_binding_challenges c
  WHERE c.challenge_id = p_challenge_id
    AND c.source_application_id = p_application_id
  FOR UPDATE;
  IF NOT FOUND OR v_challenge.status <> 'pending' THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'Owner identity challenge is missing, expired, or already used.';
  END IF;

  IF v_challenge.expires_at <= now() THEN
    UPDATE albukhr_security.external_owner_auth_binding_challenges
    SET status = 'expired' WHERE challenge_id = p_challenge_id;
    RETURN jsonb_build_object('success', false, 'message', 'Owner identity challenge has expired. Request a new challenge.');
  END IF;

  IF v_challenge.auth_user_id <> p_auth_user_id
     OR v_challenge.source_auth_session_id <> p_auth_session_id
     OR v_challenge.pi_uid_verified <> btrim(p_pi_uid)
     OR v_challenge.challenge_hash <> p_challenge_hash THEN
    UPDATE albukhr_security.external_owner_auth_binding_challenges
    SET attempt_count = LEAST(attempt_count + 1, 5),
        status = CASE WHEN attempt_count + 1 >= 5 THEN 'expired' ELSE status END
    WHERE challenge_id = p_challenge_id;
    INSERT INTO albukhr_security.external_owner_auth_binding_events (
      challenge_id, canonical_user_id, auth_user_id, source_application_id,
      network, event_type, outcome, metadata
    ) VALUES (
      p_challenge_id, v_challenge.canonical_user_id, p_auth_user_id, p_application_id,
      'mainnet', 'binding_challenge_failed', 'denied', jsonb_build_object('reason', 'proof_mismatch')
    );
    RETURN jsonb_build_object('success', false, 'message', 'Owner identity challenge proof did not match.');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.external_project_applications a
    WHERE a.id = p_application_id AND a.applicant_user_id = v_user_id
      AND a.network = 'mainnet' AND a.status IN ('approved', 'converted')
      AND (a.status <> 'converted' OR a.converted_project_id IS NOT NULL)
      AND (a.converted_project_id IS NULL OR EXISTS (
        SELECT 1 FROM public.projects p
        WHERE p.id = a.converted_project_id AND p.network = 'mainnet'
          AND p.project_type = 'external' AND p.owner_albukhr_user_id = v_user_id
      ))
  ) THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Mainnet External Project ownership could not be re-verified.';
  END IF;

  SELECT u.email_confirmed_at INTO v_email_confirmed_at
  FROM auth.users u WHERE u.id = p_auth_user_id;
  IF NOT FOUND OR v_email_confirmed_at IS NULL
     OR EXISTS (SELECT 1 FROM albukhr_security.admin_users au WHERE au.user_id = p_auth_user_id) THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'A verified non-Admin Supabase Auth identity is required.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM auth.sessions s
    WHERE s.id = p_auth_session_id AND s.user_id = p_auth_user_id
      AND (s.not_after IS NULL OR s.not_after > now())
  ) THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Active Supabase Auth session is required.';
  END IF;

  IF EXISTS (
    SELECT 1 FROM albukhr_security.external_owner_auth_bindings b
    WHERE (b.canonical_user_id = v_user_id OR b.auth_user_id = p_auth_user_id)
      AND b.status = 'suspended'
  ) THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'A suspended Owner binding must be formally revoked before recovery.';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM (
      SELECT b.rebind_authorized_at
      FROM albukhr_security.external_owner_auth_bindings b
      WHERE b.canonical_user_id = v_user_id AND b.status = 'revoked'
      ORDER BY b.revoked_at DESC, b.created_at DESC
      LIMIT 1
    ) latest_revocation
    WHERE latest_revocation.rebind_authorized_at IS NULL
  ) THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'A Super Admin must authorize a new Owner identity before rebinding.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM albukhr_security.external_owner_auth_bindings b
    WHERE b.auth_user_id = p_auth_user_id AND b.status = 'revoked'
  ) THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'A revoked Supabase Auth identity cannot be reused for Owner access.';
  END IF;

  SELECT b.* INTO v_existing
  FROM albukhr_security.external_owner_auth_bindings b
  WHERE b.status = 'active'
    AND (b.canonical_user_id = v_user_id OR b.auth_user_id = p_auth_user_id)
  ORDER BY b.created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF FOUND THEN
    IF v_existing.canonical_user_id = v_user_id AND v_existing.auth_user_id = p_auth_user_id THEN
      UPDATE albukhr_security.external_owner_auth_binding_challenges
      SET status = 'consumed', consumed_at = now()
      WHERE challenge_id = p_challenge_id;
      INSERT INTO albukhr_security.external_owner_auth_binding_events (
        binding_id, challenge_id, canonical_user_id, auth_user_id, source_application_id,
        network, event_type, outcome, metadata
      ) VALUES (
        v_existing.binding_id, p_challenge_id, v_user_id, p_auth_user_id, p_application_id,
        'mainnet', 'binding_challenge_consumed', 'success', jsonb_build_object('already_bound', true)
      );
      RETURN jsonb_build_object('success', true, 'already_bound', true, 'binding_active', true);
    END IF;
    RAISE EXCEPTION USING errcode = '55000', message = 'An active Owner identity binding already exists. Secure recovery is required.';
  END IF;

  SELECT COALESCE(MAX(b.binding_version), 0) + 1 INTO v_binding_version
  FROM albukhr_security.external_owner_auth_bindings b
  WHERE b.canonical_user_id = v_user_id;

  INSERT INTO albukhr_security.external_owner_auth_bindings (
    canonical_user_id, auth_user_id, pi_uid_verified, network,
    source_application_id, binding_version, status, verified_at
  ) VALUES (
    v_user_id, p_auth_user_id, btrim(p_pi_uid), 'mainnet',
    p_application_id, v_binding_version, 'active', now()
  ) RETURNING binding_id INTO v_binding_id;

  UPDATE albukhr_security.external_owner_auth_binding_challenges
  SET status = 'consumed', consumed_at = now()
  WHERE challenge_id = p_challenge_id;

  INSERT INTO albukhr_security.external_owner_auth_binding_events (
    binding_id, challenge_id, canonical_user_id, auth_user_id, source_application_id,
    network, event_type, outcome, metadata
  ) VALUES (
    v_binding_id, p_challenge_id, v_user_id, p_auth_user_id, p_application_id,
    'mainnet', 'binding_created', 'success', jsonb_build_object('binding_version', v_binding_version)
  );

  RETURN jsonb_build_object('success', true, 'already_bound', false,
    'binding_active', true, 'binding_version', v_binding_version);
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.get_external_owner_auth_binding_status(
  p_pi_uid text,
  p_auth_user_id uuid,
  p_auth_session_id uuid,
  p_application_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, albukhr_security, pg_temp
AS $function$
DECLARE
  v_user_id uuid;
  v_binding albukhr_security.external_owner_auth_bindings%ROWTYPE;
BEGIN
  IF COALESCE(auth.jwt()->>'role', '') <> 'service_role' THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Trusted Mainnet API gateway required.';
  END IF;
  IF NULLIF(btrim(COALESCE(p_pi_uid, '')), '') IS NULL OR p_auth_user_id IS NULL OR p_application_id IS NULL THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'Verified Owner identity and application are required.';
  END IF;
  SELECT u.id INTO v_user_id FROM public.users u
  WHERE u.pi_uid = btrim(p_pi_uid) AND u.network = 'mainnet';
  IF NOT FOUND THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Mainnet Pi identity could not be resolved.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM auth.sessions s
    WHERE s.id = p_auth_session_id AND s.user_id = p_auth_user_id
      AND (s.not_after IS NULL OR s.not_after > now())
  ) THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Active Supabase Auth session is required.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.external_project_applications a
    WHERE a.id = p_application_id AND a.applicant_user_id = v_user_id
      AND a.network = 'mainnet' AND a.status IN ('approved', 'converted')
      AND (a.status <> 'converted' OR a.converted_project_id IS NOT NULL)
      AND (a.converted_project_id IS NULL OR EXISTS (
        SELECT 1 FROM public.projects p
        WHERE p.id = a.converted_project_id AND p.network = 'mainnet'
          AND p.project_type = 'external' AND p.owner_albukhr_user_id = v_user_id
      ))
  ) THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Mainnet External Project ownership is required.';
  END IF;
  IF EXISTS (SELECT 1 FROM albukhr_security.admin_users au WHERE au.user_id = p_auth_user_id) THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Admin Auth identities cannot be used for External Owner access.';
  END IF;
  SELECT b.* INTO v_binding
  FROM albukhr_security.external_owner_auth_bindings b
  WHERE b.canonical_user_id = v_user_id
    AND b.auth_user_id = p_auth_user_id
    AND b.pi_uid_verified = btrim(p_pi_uid)
    AND b.network = 'mainnet'
    AND b.status = 'active'
  ORDER BY b.created_at DESC LIMIT 1;
  RETURN jsonb_build_object(
    'success', true,
    'network', 'mainnet',
    'binding_active', v_binding.binding_id IS NOT NULL,
    'binding_status', CASE WHEN v_binding.binding_id IS NULL THEN 'unbound' ELSE v_binding.status END,
    'binding_version', v_binding.binding_version
  );
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.submit_external_project_funding_plan_owner_trusted(
  p_pi_uid text,
  p_auth_user_id uuid,
  p_auth_session_id uuid,
  p_application_id uuid,
  p_step_up_method text,
  p_step_up_verified_at timestamptz,
  p_step_up_max_age_seconds integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, albukhr_security, pg_temp
AS $function$
DECLARE
  v_user_id uuid;
  v_app public.external_project_applications%ROWTYPE;
  v_project public.projects%ROWTYPE;
  v_plan public.external_project_funding_plans%ROWTYPE;
  v_binding albukhr_security.external_owner_auth_bindings%ROWTYPE;
  v_dd albukhr_security.external_project_due_diligence_cases%ROWTYPE;
  v_risk albukhr_security.external_project_risk_profiles%ROWTYPE;
  v_item_count integer;
  v_item_row_count integer;
  v_itemized_line_total numeric;
  v_computed_line_total numeric;
  v_item_integrity boolean;
  v_computed_itemized_total numeric;
BEGIN
  IF COALESCE(auth.jwt()->>'role', '') <> 'service_role' THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Trusted Mainnet API gateway required.';
  END IF;
  IF NULLIF(btrim(COALESCE(p_pi_uid, '')), '') IS NULL
     OR p_auth_user_id IS NULL OR p_application_id IS NULL
     OR lower(COALESCE(p_step_up_method, '')) <> 'totp'
     OR p_step_up_verified_at IS NULL
     OR p_step_up_max_age_seconds IS NULL
     OR p_step_up_max_age_seconds < 60 OR p_step_up_max_age_seconds > 900 THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'Fresh verified Mainnet Owner TOTP step-up is required.';
  END IF;
  IF p_step_up_verified_at > now() + interval '30 seconds'
     OR p_step_up_verified_at < now() - make_interval(secs => p_step_up_max_age_seconds) THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Owner TOTP step-up verification is no longer fresh.';
  END IF;

  SELECT u.id INTO v_user_id
  FROM public.users u
  WHERE u.pi_uid = btrim(p_pi_uid) AND u.network = 'mainnet'
  FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Canonical Mainnet Pi identity could not be resolved.';
  END IF;

  SELECT b.* INTO v_binding
  FROM albukhr_security.external_owner_auth_bindings b
  WHERE b.canonical_user_id = v_user_id
    AND b.auth_user_id = p_auth_user_id
    AND b.pi_uid_verified = btrim(p_pi_uid)
    AND b.network = 'mainnet'
    AND b.status = 'active'
  FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Active Owner identity binding is required.';
  END IF;
  IF EXISTS (SELECT 1 FROM albukhr_security.admin_users au WHERE au.user_id = p_auth_user_id) THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Admin Auth identities cannot submit Owner funding plans.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM auth.sessions s
    WHERE s.id = p_auth_session_id AND s.user_id = p_auth_user_id
      AND (s.not_after IS NULL OR s.not_after > now())
  ) THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Active Supabase Auth session is required.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM auth.users au
    WHERE au.id = p_auth_user_id AND au.email_confirmed_at IS NOT NULL
  ) THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Verified Supabase Auth email identity is required.';
  END IF;

  SELECT a.* INTO v_app
  FROM public.external_project_applications a
  WHERE a.id = p_application_id
    AND a.applicant_user_id = v_user_id
    AND a.network = 'mainnet'
    AND a.status IN ('approved', 'converted')
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Approved Mainnet External Project application ownership is required.';
  END IF;
  IF v_app.converted_project_id IS NOT NULL THEN
    SELECT p.* INTO v_project
    FROM public.projects p
    WHERE p.id = v_app.converted_project_id
      AND p.network = 'mainnet'
      AND p.project_type = 'external'
      AND p.owner_albukhr_user_id = v_user_id
    FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING errcode = '42501', message = 'Converted External Project owner does not match the canonical Pi identity.';
    END IF;
  ELSIF v_app.status = 'converted' THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Converted External Project registry link is missing.';
  END IF;

  SELECT p.* INTO v_plan
  FROM public.external_project_funding_plans p
  WHERE p.application_id = p_application_id
    AND p.network = 'mainnet'
    AND p.applicant_user_id = v_user_id
  ORDER BY p.version_number DESC, p.created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING errcode = 'P0002', message = 'Funding plan not found.';
  END IF;
  IF v_plan.project_id IS DISTINCT FROM v_app.converted_project_id THEN
    RAISE EXCEPTION USING errcode = '42501', message = 'Funding plan registry project does not match the approved External Project application.';
  END IF;
  IF v_plan.status NOT IN ('draft', 'revision_requested') THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'The current funding plan cannot be submitted in its current status.';
  END IF;

  -- Freeze every item row while the database independently reconciles totals.
  PERFORM 1
  FROM public.external_project_funding_items i
  WHERE i.funding_plan_id = v_plan.id
  ORDER BY i.line_number
  FOR SHARE;

  IF v_plan.itemized_capital_requirement IS NULL OR v_plan.itemized_capital_requirement <= 0
     OR v_plan.declared_capital_requirement IS NULL OR v_plan.declared_capital_requirement <= 0 THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'Funding plan must have positive declared and itemized capital requirements.';
  END IF;

  IF upper(COALESCE(v_app.funding_asset, '')) <> 'PI' THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'The Owner funding-plan submission gateway currently accepts PI-denominated funding only.';
  END IF;
  IF v_app.funding_required IS NULL OR v_app.funding_required <= 0
     OR v_app.funding_required::text IN ('NaN', 'Infinity', '-Infinity')
     OR v_plan.declared_capital_requirement IS DISTINCT FROM v_app.funding_required THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'Declared funding must exactly match the approved application funding requirement.';
  END IF;
  IF v_plan.required_reserve IS NULL OR v_plan.required_reserve < 0
     OR v_plan.contingency_reserve IS NULL OR v_plan.contingency_reserve < 0
     OR v_plan.required_reserve::text IN ('NaN', 'Infinity', '-Infinity')
     OR v_plan.contingency_reserve::text IN ('NaN', 'Infinity', '-Infinity') THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'Funding reserves must be finite and nonnegative.';
  END IF;

  SELECT
    count(*)::integer,
    count(*) FILTER (WHERE i.application_id = p_application_id AND i.network = 'mainnet')::integer,
    COALESCE(sum(i.line_total) FILTER (WHERE i.application_id = p_application_id AND i.network = 'mainnet'), 0),
    COALESCE(sum(i.quantity * i.unit_cost) FILTER (WHERE i.application_id = p_application_id AND i.network = 'mainnet'), 0),
    COALESCE(bool_and(
      i.quantity > 0
      AND i.unit_cost >= 0
      AND i.line_total >= 0
      AND i.quantity::text NOT IN ('NaN', 'Infinity', '-Infinity')
      AND i.unit_cost::text NOT IN ('NaN', 'Infinity', '-Infinity')
      AND i.line_total::text NOT IN ('NaN', 'Infinity', '-Infinity')
      AND i.line_total = i.quantity * i.unit_cost
      AND length(btrim(i.category)) > 0
      AND length(btrim(i.description)) > 0
    ) FILTER (WHERE i.application_id = p_application_id AND i.network = 'mainnet'), false)
  INTO v_item_row_count, v_item_count, v_itemized_line_total, v_computed_line_total, v_item_integrity
  FROM public.external_project_funding_items i
  WHERE i.funding_plan_id = v_plan.id;

  IF v_item_row_count <> v_item_count OR v_item_count < 1 OR v_item_count > 100 OR NOT v_item_integrity THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'Funding plan line items are missing, mismatched, or contain invalid line totals.';
  END IF;
  IF v_itemized_line_total IS DISTINCT FROM v_computed_line_total THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'Funding line-item totals do not reconcile to quantity multiplied by unit cost.';
  END IF;

  v_computed_itemized_total := v_computed_line_total
    + v_plan.required_reserve + v_plan.contingency_reserve;
  IF v_plan.itemized_capital_requirement IS DISTINCT FROM v_computed_itemized_total THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'Stored itemized capital requirement does not reconcile to the current line items and reserves.';
  END IF;
  IF v_computed_itemized_total IS DISTINCT FROM v_app.funding_required THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'The itemized funding budget and the approved declared funding target must match exactly before submission.';
  END IF;

  SELECT d.* INTO v_dd
  FROM albukhr_security.external_project_due_diligence_cases d
  WHERE d.application_id = p_application_id AND d.network = 'mainnet'
  ORDER BY d.version_number DESC, d.created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF NOT FOUND OR v_dd.status <> 'ready' OR v_dd.overall_state <> 'verified' THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'The latest Due Diligence version must be READY and verified.';
  END IF;

  SELECT r.* INTO v_risk
  FROM albukhr_security.external_project_risk_profiles r
  WHERE r.application_id = p_application_id AND r.network = 'mainnet'
  ORDER BY r.version_number DESC, r.created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF NOT FOUND OR v_risk.status <> 'ready' OR v_risk.assessment_state <> 'verified' THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'The latest Risk Assessment version must be READY and verified.';
  END IF;

  UPDATE public.external_project_funding_plans
  SET status = 'submitted',
      submitted_at = now(),
      updated_at = now(),
      incremental_capital_requirement = NULL,
      validated_capital_requirement = NULL,
      approved_capital_requirement = NULL,
      approved_at = NULL,
      approved_by = NULL
  WHERE id = v_plan.id;

  INSERT INTO public.external_project_audit_log (
    application_id, actor_user_id, action, old_status, new_status, details
  ) VALUES (
    p_application_id, v_user_id, 'funding_plan_submitted',
    v_plan.status, 'submitted',
    jsonb_build_object(
      'funding_plan_id', v_plan.id,
      'version_number', v_plan.version_number,
      'itemized_capital_requirement', v_plan.itemized_capital_requirement,
      'declared_capital_requirement', v_plan.declared_capital_requirement,
      'application_funding_required', v_app.funding_required,
      'item_line_count', v_item_count,
      'line_items_total', v_computed_line_total,
      'required_reserve', v_plan.required_reserve,
      'contingency_reserve', v_plan.contingency_reserve,
      'computed_itemized_capital_requirement', v_computed_itemized_total,
      'owner_auth_binding', true,
      'step_up_method', 'totp',
      'step_up_verified_at', p_step_up_verified_at,
      'dd_version', v_dd.version_number,
      'risk_version', v_risk.version_number
    )
  );

  INSERT INTO albukhr_security.external_owner_auth_binding_events (
    canonical_user_id, auth_user_id, source_application_id,
    network, event_type, outcome, metadata
  ) VALUES (
    v_user_id, p_auth_user_id, p_application_id,
    'mainnet', 'funding_plan_submitted', 'success',
    jsonb_build_object('funding_plan_id', v_plan.id, 'plan_version', v_plan.version_number,
      'dd_version', v_dd.version_number, 'risk_version', v_risk.version_number)
  );

  RETURN public.gateway_get_my_external_funding_plan_trusted(p_pi_uid, p_application_id);
END;
$function$;

-- Emergency Owner binding controls are available only to the single active
-- Super Admin using an AAL2 session. Rebinding after revocation requires a
-- separately audited explicit authorization; a revoked Auth UUID is never reused.
CREATE OR REPLACE FUNCTION albukhr_security.suspend_external_owner_auth_binding(
  p_binding_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, albukhr_security, pg_temp
AS $function$
DECLARE
  v_actor uuid;
  v_binding albukhr_security.external_owner_auth_bindings%ROWTYPE;
BEGIN
  v_actor := albukhr_security._assert_single_active_super_admin_aal2();
  IF p_binding_id IS NULL OR length(btrim(COALESCE(p_reason, ''))) < 10 THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'Binding ID and a detailed suspension reason are required.';
  END IF;
  SELECT b.* INTO v_binding
  FROM albukhr_security.external_owner_auth_bindings b
  WHERE b.binding_id = p_binding_id AND b.network = 'mainnet'
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING errcode = 'P0002', message = 'Mainnet Owner binding was not found.';
  END IF;
  IF v_binding.status = 'suspended' THEN
    RETURN jsonb_build_object('success', true, 'already_suspended', true, 'binding_id', p_binding_id);
  END IF;
  IF v_binding.status <> 'active' THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'Only an active Owner binding can be suspended.';
  END IF;
  UPDATE albukhr_security.external_owner_auth_bindings
  SET status = 'suspended'
  WHERE binding_id = p_binding_id;
  INSERT INTO albukhr_security.external_owner_auth_binding_events (
    binding_id, canonical_user_id, auth_user_id, source_application_id,
    network, event_type, actor_auth_user_id, outcome, metadata
  ) VALUES (
    p_binding_id, v_binding.canonical_user_id, v_binding.auth_user_id, v_binding.source_application_id,
    'mainnet', 'binding_suspended', v_actor, 'success', jsonb_build_object('reason', btrim(p_reason))
  );
  RETURN jsonb_build_object('success', true, 'binding_id', p_binding_id, 'status', 'suspended');
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.revoke_external_owner_auth_binding(
  p_binding_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, albukhr_security, pg_temp
AS $function$
DECLARE
  v_actor uuid;
  v_binding albukhr_security.external_owner_auth_bindings%ROWTYPE;
BEGIN
  v_actor := albukhr_security._assert_single_active_super_admin_aal2();
  IF p_binding_id IS NULL OR length(btrim(COALESCE(p_reason, ''))) < 10 THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'Binding ID and a detailed revocation reason are required.';
  END IF;
  SELECT b.* INTO v_binding
  FROM albukhr_security.external_owner_auth_bindings b
  WHERE b.binding_id = p_binding_id AND b.network = 'mainnet'
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING errcode = 'P0002', message = 'Mainnet Owner binding was not found.';
  END IF;
  IF v_binding.status = 'revoked' THEN
    RETURN jsonb_build_object('success', true, 'already_revoked', true, 'binding_id', p_binding_id);
  END IF;
  UPDATE albukhr_security.external_owner_auth_bindings
  SET status = 'revoked', revoked_at = now()
  WHERE binding_id = p_binding_id;
  INSERT INTO albukhr_security.external_owner_auth_binding_events (
    binding_id, canonical_user_id, auth_user_id, source_application_id,
    network, event_type, actor_auth_user_id, outcome, metadata
  ) VALUES (
    p_binding_id, v_binding.canonical_user_id, v_binding.auth_user_id, v_binding.source_application_id,
    'mainnet', 'binding_revoked', v_actor, 'success', jsonb_build_object('reason', btrim(p_reason))
  );
  RETURN jsonb_build_object('success', true, 'binding_id', p_binding_id, 'status', 'revoked');
END;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.authorize_external_owner_auth_rebinding(
  p_binding_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, albukhr_security, pg_temp
AS $function$
DECLARE
  v_actor uuid;
  v_binding albukhr_security.external_owner_auth_bindings%ROWTYPE;
  v_latest_revoked_binding_id uuid;
BEGIN
  v_actor := albukhr_security._assert_single_active_super_admin_aal2();
  IF p_binding_id IS NULL OR length(btrim(COALESCE(p_reason, ''))) < 10 THEN
    RAISE EXCEPTION USING errcode = '22023', message = 'Binding ID and a detailed rebind authorization reason are required.';
  END IF;
  SELECT b.* INTO v_binding
  FROM albukhr_security.external_owner_auth_bindings b
  WHERE b.binding_id = p_binding_id AND b.network = 'mainnet'
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING errcode = 'P0002', message = 'Mainnet Owner binding was not found.';
  END IF;
  SELECT b.binding_id INTO v_latest_revoked_binding_id
  FROM albukhr_security.external_owner_auth_bindings b
  WHERE b.canonical_user_id = v_binding.canonical_user_id
    AND b.status = 'revoked'
  ORDER BY b.revoked_at DESC, b.created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF v_binding.status <> 'revoked'
     OR v_binding.rebind_authorized_at IS NOT NULL
     OR v_latest_revoked_binding_id IS DISTINCT FROM p_binding_id THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'Only the latest revoked binding without prior rebind authorization may be authorized.';
  END IF;
  UPDATE albukhr_security.external_owner_auth_bindings
  SET rebind_authorized_at = now(), rebind_authorized_by = v_actor, rebind_reason = btrim(p_reason)
  WHERE binding_id = p_binding_id;
  INSERT INTO albukhr_security.external_owner_auth_binding_events (
    binding_id, canonical_user_id, auth_user_id, source_application_id,
    network, event_type, actor_auth_user_id, outcome, metadata
  ) VALUES (
    p_binding_id, v_binding.canonical_user_id, v_binding.auth_user_id, v_binding.source_application_id,
    'mainnet', 'binding_rebind_authorized', v_actor, 'success', jsonb_build_object('reason', btrim(p_reason))
  );
  RETURN jsonb_build_object('success', true, 'binding_id', p_binding_id, 'rebind_authorized', true);
END;
$function$;

-- SECURITY DEFINER entry points are service-to-service only. Remove the
-- default PUBLIC execute grant and do not expose direct browser invocation.
REVOKE ALL ON FUNCTION albukhr_security.prevent_external_owner_auth_event_mutation() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION albukhr_security.create_external_owner_auth_binding_challenge(text, uuid, uuid, uuid, text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION albukhr_security.complete_external_owner_auth_binding(text, uuid, uuid, uuid, uuid, text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION albukhr_security.get_external_owner_auth_binding_status(text, uuid, uuid, uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION albukhr_security.submit_external_project_funding_plan_owner_trusted(text, uuid, uuid, uuid, text, timestamptz, integer) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION albukhr_security.suspend_external_owner_auth_binding(uuid, text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION albukhr_security.revoke_external_owner_auth_binding(uuid, text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION albukhr_security.authorize_external_owner_auth_rebinding(uuid, text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION albukhr_security.create_external_owner_auth_binding_challenge(text, uuid, uuid, uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION albukhr_security.complete_external_owner_auth_binding(text, uuid, uuid, uuid, uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION albukhr_security.get_external_owner_auth_binding_status(text, uuid, uuid, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION albukhr_security.submit_external_project_funding_plan_owner_trusted(text, uuid, uuid, uuid, text, timestamptz, integer) TO service_role;
GRANT EXECUTE ON FUNCTION albukhr_security.suspend_external_owner_auth_binding(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION albukhr_security.revoke_external_owner_auth_binding(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION albukhr_security.authorize_external_owner_auth_rebinding(uuid, text) TO authenticated;

-- Retire the old AAL2 submission route: it compared auth.uid() directly with
-- public.users.id and accepted a caller-supplied network. The new route above
-- binds verified Pi + Supabase Auth identities and is Mainnet-only.
REVOKE ALL ON FUNCTION public.gateway_submit_my_external_funding_plan(text, uuid, text)
  FROM PUBLIC, anon, authenticated, service_role;

COMMIT;
