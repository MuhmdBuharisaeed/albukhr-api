/*
ALBUKHR Core Stake Admission — PostgreSQL Mainnet migration v1.1
STATUS: Controlled Mainnet cutover migration. Apply only after the API gate is live.
Target: existing Mainnet project ribpntyqdleytsyktdfb.
Scope: Mainnet Core investment admission only.

This migration was re-reviewed against the existing Mainnet schema on
2026-12-06 and the deployed ALBUKHR App/API admission integration v1.1.
The API admission feature gate must be ON before this migration is applied.

Important:
- Does not create a new Supabase project or schema.
- Does not modify Internal/External investment writers.
- Does not alter historical duration rows or legacy duration CHECK constraints.
- Keeps admissions in albukhr_security; no direct browser table access.
- Proposed reservation lifetime is 10 minutes and requires product/API approval.
- Reservation expiry never automatically releases or deletes an admission.
- The existing public Core writer is renamed to a locked internal implementation
  and wrapped. This is a cutover-sensitive operation and MUST NOT be applied
  before the updated API/App deployment is ready and the dependency/ACL audit
  is complete.
*/

-- ---------------------------------------------------------------------------
-- A. Admission records and append-only event journal
-- ---------------------------------------------------------------------------

CREATE TABLE albukhr_security.core_stake_admissions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  project_id uuid NOT NULL REFERENCES public.projects(id) ON DELETE RESTRICT,
  project_code text NOT NULL CHECK (length(btrim(project_code)) BETWEEN 1 AND 100),
  project_type text NOT NULL DEFAULT 'core' CHECK (project_type = 'core'),
  user_id uuid NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  payer_pi_uid text NOT NULL CHECK (length(btrim(payer_pi_uid)) BETWEEN 1 AND 200),
  network text NOT NULL DEFAULT 'mainnet' CHECK (network = 'mainnet'),
  asset_code text NOT NULL DEFAULT 'PI' CHECK (asset_code = 'PI'),
  amount numeric NOT NULL CHECK (amount > 0 AND amount::text NOT IN ('NaN','Infinity','-Infinity')),
  duration_days integer NOT NULL CHECK (duration_days IN (30,90,180,365,730,1095)),
  term_version_id uuid NOT NULL REFERENCES public.project_staking_term_versions(id) ON DELETE RESTRICT,
  acceptance_id uuid NOT NULL REFERENCES albukhr_security.project_staking_policy_acceptances(id) ON DELETE RESTRICT,
  term_hash text NOT NULL CHECK (term_hash ~ '^[0-9a-f]{64}$'),
  policy_revision text NOT NULL CHECK (length(btrim(policy_revision)) BETWEEN 1 AND 40),
  policy_hash text NOT NULL CHECK (policy_hash ~ '^[0-9a-f]{64}$'),
  session_fingerprint text NOT NULL CHECK (session_fingerprint ~ '^[0-9a-f]{64}$'),
  intent_hash text NOT NULL CHECK (intent_hash ~ '^[0-9a-f]{64}$'),
  request_id uuid NOT NULL,
  payment_id text NULL CHECK (payment_id IS NULL OR length(btrim(payment_id)) BETWEEN 1 AND 200),
  state text NOT NULL DEFAULT 'reserved'
    CHECK (state IN ('reserved','payment_bound','uncertain','settled','released')),
  expires_at timestamptz NOT NULL,
  core_payment_record_id uuid NULL REFERENCES public.core_investment_payments(id) ON DELETE RESTRICT,
  stake_id uuid NULL REFERENCES public.stakes(id) ON DELETE RESTRICT,
  payment_bound_at timestamptz NULL,
  settled_at timestamptz NULL,
  released_at timestamptz NULL,
  release_verified_at timestamptz NULL,
  release_verified_state text NULL CHECK (release_verified_state IS NULL OR release_verified_state IN ('cancelled','failed')),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT core_stake_admissions_request_uq UNIQUE (network, request_id),
  CONSTRAINT core_stake_admissions_settlement_pair_ck CHECK (
    (state = 'settled' AND core_payment_record_id IS NOT NULL AND stake_id IS NOT NULL AND settled_at IS NOT NULL)
    OR (state <> 'settled' AND core_payment_record_id IS NULL AND stake_id IS NULL AND settled_at IS NULL)
  ),
  CONSTRAINT core_stake_admissions_release_ck CHECK (
    (state = 'released' AND released_at IS NOT NULL AND release_verified_at IS NOT NULL AND release_verified_state IN ('cancelled','failed'))
    OR (state <> 'released' AND released_at IS NULL AND release_verified_at IS NULL AND release_verified_state IS NULL)
  ),
  CONSTRAINT core_stake_admissions_bound_at_ck CHECK (
    (state IN ('payment_bound','uncertain','settled','released') AND payment_bound_at IS NOT NULL)
    OR (state = 'reserved' AND payment_bound_at IS NULL)
  ),
  CONSTRAINT core_stake_admissions_expiry_ck CHECK (expires_at > created_at)
);

CREATE UNIQUE INDEX core_stake_admissions_payment_uq
  ON albukhr_security.core_stake_admissions(network, payment_id)
  WHERE payment_id IS NOT NULL;

CREATE UNIQUE INDEX core_stake_admissions_open_intent_uq
  ON albukhr_security.core_stake_admissions(network, intent_hash)
  WHERE state IN ('reserved','payment_bound','uncertain');

CREATE INDEX core_stake_admissions_project_state_idx
  ON albukhr_security.core_stake_admissions(project_id, state, created_at DESC);
CREATE INDEX core_stake_admissions_user_state_idx
  ON albukhr_security.core_stake_admissions(user_id, state, created_at DESC);
CREATE INDEX core_stake_admissions_expiry_idx
  ON albukhr_security.core_stake_admissions(state, expires_at)
  WHERE state IN ('reserved','payment_bound','uncertain');

CREATE TABLE albukhr_security.core_stake_admission_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  admission_id uuid NOT NULL REFERENCES albukhr_security.core_stake_admissions(id) ON DELETE RESTRICT,
  event_type text NOT NULL CHECK (event_type IN ('reserved','payment_bound','uncertain','released','settled')),
  from_state text NULL CHECK (from_state IS NULL OR from_state IN ('reserved','payment_bound','uncertain')),
  to_state text NOT NULL CHECK (to_state IN ('reserved','payment_bound','uncertain','released','settled')),
  request_id uuid NOT NULL,
  actor_type text NOT NULL CHECK (actor_type IN ('trusted_api','trusted_pi_api','database_settlement')),
  actor_reference text NULL CHECK (actor_reference IS NULL OR length(actor_reference) <= 200),
  event_payload jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(event_payload) = 'object'),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE INDEX core_stake_admission_events_admission_idx
  ON albukhr_security.core_stake_admission_events(admission_id, created_at, id);

ALTER TABLE albukhr_security.core_stake_admissions ENABLE ROW LEVEL SECURITY;
ALTER TABLE albukhr_security.core_stake_admissions FORCE ROW LEVEL SECURITY;
ALTER TABLE albukhr_security.core_stake_admission_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE albukhr_security.core_stake_admission_events FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE albukhr_security.core_stake_admissions
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE albukhr_security.core_stake_admission_events
  FROM PUBLIC, anon, authenticated, service_role;

-- No browser-facing SELECT/INSERT/UPDATE/DELETE policies are created. RPCs below
-- execute as the table owner and check the trusted service_role JWT claim.

-- ---------------------------------------------------------------------------
-- B. Immutable identity / controlled state transitions / append-only events
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION albukhr_security.guard_core_stake_admission_update_v1()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  IF ROW(
    NEW.id, NEW.project_id, NEW.project_code, NEW.project_type, NEW.user_id,
    NEW.payer_pi_uid, NEW.network, NEW.asset_code, NEW.amount,
    NEW.duration_days, NEW.term_version_id, NEW.acceptance_id, NEW.term_hash,
    NEW.policy_revision, NEW.policy_hash, NEW.session_fingerprint,
    NEW.intent_hash, NEW.request_id, NEW.expires_at, NEW.created_at
  ) IS DISTINCT FROM ROW(
    OLD.id, OLD.project_id, OLD.project_code, OLD.project_type, OLD.user_id,
    OLD.payer_pi_uid, OLD.network, OLD.asset_code, OLD.amount,
    OLD.duration_days, OLD.term_version_id, OLD.acceptance_id, OLD.term_hash,
    OLD.policy_revision, OLD.policy_hash, OLD.session_fingerprint,
    OLD.intent_hash, OLD.request_id, OLD.expires_at, OLD.created_at
  ) THEN
    RAISE EXCEPTION 'Core stake admission intent is immutable.' USING ERRCODE = '55000';
  END IF;

  IF OLD.payment_id IS NOT NULL AND NEW.payment_id IS DISTINCT FROM OLD.payment_id THEN
    RAISE EXCEPTION 'Core stake admission payment ID is write-once.' USING ERRCODE = '55000';
  END IF;

  IF OLD.state = NEW.state THEN
    IF NOT (OLD.state = 'uncertain' AND OLD.payment_id IS NULL AND NEW.payment_id IS NOT NULL) THEN
      RAISE EXCEPTION 'Core stake admission state must use an approved transition.' USING ERRCODE = '55000';
    END IF;
  END IF;

  IF NOT (
    (OLD.state = 'reserved' AND NEW.state IN ('payment_bound','uncertain')) OR
    (OLD.state = 'payment_bound' AND NEW.state IN ('uncertain','settled','released')) OR
    (OLD.state = 'uncertain' AND NEW.state IN ('settled','released')) OR
    (OLD.state = 'uncertain' AND NEW.state = 'uncertain' AND OLD.payment_id IS NULL AND NEW.payment_id IS NOT NULL)
  ) THEN
    RAISE EXCEPTION 'Invalid Core stake admission state transition: % -> %.', OLD.state, NEW.state
      USING ERRCODE = '55000';
  END IF;

  IF NEW.state IN ('payment_bound','settled','released') AND NEW.payment_id IS NULL THEN
    RAISE EXCEPTION 'Payment-bound, settled or released admission requires a Pi payment ID.'
      USING ERRCODE = '22023';
  END IF;
  IF NEW.state = 'settled' AND (NEW.core_payment_record_id IS NULL OR NEW.stake_id IS NULL OR NEW.settled_at IS NULL) THEN
    RAISE EXCEPTION 'Settled admission requires payment, stake and settlement timestamp.' USING ERRCODE = '22023';
  END IF;
  IF NEW.state = 'released' AND (NEW.released_at IS NULL OR NEW.release_verified_state NOT IN ('cancelled','failed')) THEN
    RAISE EXCEPTION 'Released admission requires trusted cancelled/failed verification state.' USING ERRCODE = '22023';
  END IF;

  RETURN NEW;
END;
$function$;

CREATE TRIGGER core_stake_admissions_guard_update
BEFORE UPDATE ON albukhr_security.core_stake_admissions
FOR EACH ROW EXECUTE FUNCTION albukhr_security.guard_core_stake_admission_update_v1();

CREATE OR REPLACE FUNCTION albukhr_security.prevent_core_stake_admission_event_mutation_v1()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  RAISE EXCEPTION 'Core stake admission events are append-only.' USING ERRCODE = '55000';
END;
$function$;

CREATE TRIGGER core_stake_admission_events_append_only
BEFORE UPDATE OR DELETE ON albukhr_security.core_stake_admission_events
FOR EACH ROW EXECUTE FUNCTION albukhr_security.prevent_core_stake_admission_event_mutation_v1();

REVOKE ALL ON FUNCTION albukhr_security.guard_core_stake_admission_update_v1() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION albukhr_security.prevent_core_stake_admission_event_mutation_v1() FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- C. Reservation RPC
-- p_session_fingerprint is derived by the trusted API from the verified Pi
-- bearer token and is passed by src/core-stake-admission.js; it is never browser input.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION albukhr_security.reserve_core_stake_admission_v1(
  p_project_id uuid,
  p_project_code text,
  p_network text,
  p_asset_code text,
  p_payer_pi_uid text,
  p_amount numeric,
  p_duration_days integer,
  p_term_version_id uuid,
  p_acceptance_id uuid,
  p_term_hash text,
  p_policy_revision text,
  p_policy_hash text,
  p_session_fingerprint text,
  p_request_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_project public.projects%ROWTYPE;
  v_user public.users%ROWTYPE;
  v_term public.project_staking_term_versions%ROWTYPE;
  v_acceptance albukhr_security.project_staking_policy_acceptances%ROWTYPE;
  v_policy albukhr_security.staking_policy_revisions%ROWTYPE;
  v_existing albukhr_security.core_stake_admissions%ROWTYPE;
  v_validation jsonb;
  v_intent jsonb;
  v_intent_hash text;
  v_id uuid;
  v_expiry timestamptz;
BEGIN
  IF coalesce(auth.jwt()->>'role','') <> 'service_role' THEN
    RAISE EXCEPTION 'Trusted service gateway required.' USING ERRCODE = '42501';
  END IF;
  IF p_network IS DISTINCT FROM 'mainnet' OR p_asset_code IS DISTINCT FROM 'PI' THEN
    RAISE EXCEPTION 'Core stake admission accepts Mainnet PI only.' USING ERRCODE = '42501';
  END IF;
  IF p_project_id IS NULL OR p_term_version_id IS NULL OR p_acceptance_id IS NULL OR p_request_id IS NULL
     OR nullif(btrim(coalesce(p_project_code,'')),'') IS NULL OR length(p_project_code) > 100
     OR nullif(btrim(coalesce(p_payer_pi_uid,'')),'') IS NULL OR length(p_payer_pi_uid) > 200
     OR p_amount IS NULL OR p_amount <= 0 OR p_amount::text IN ('NaN','Infinity','-Infinity')
     OR p_duration_days IS NULL OR p_duration_days NOT IN (30,90,180,365,730,1095)
     OR coalesce(p_term_hash,'') !~ '^[0-9a-f]{64}$'
     OR coalesce(p_policy_hash,'') !~ '^[0-9a-f]{64}$'
     OR coalesce(p_session_fingerprint,'') !~ '^[0-9a-f]{64}$'
     OR nullif(btrim(coalesce(p_policy_revision,'')),'') IS NULL OR length(p_policy_revision) > 40 THEN
    RAISE EXCEPTION 'Invalid Core admission reservation input.' USING ERRCODE = '22023';
  END IF;

  -- Acquire the same coarse user/project lock before taking project/user row locks.
  -- The writer acquires this lock before touching the project row, preventing a
  -- reserve-vs-settlement lock-order inversion. It serializes requests per user/project
  -- but does not impose a one-stake-per-user product rule.
  PERFORM pg_advisory_xact_lock(hashtextextended(
    'albukhr:core_stake_admission:user_project:' || p_project_id::text || ':' || btrim(p_payer_pi_uid), 0));

  SELECT * INTO v_project
  FROM public.projects
  WHERE id = p_project_id AND network = 'mainnet'
  FOR SHARE;
  IF NOT FOUND OR lower(v_project.project_type) <> 'core' OR lower(v_project.status) <> 'active'
     OR v_project.core_slot IS NULL OR v_project.core_slot NOT BETWEEN 1 AND 7
     OR v_project.project_code <> btrim(p_project_code) THEN
    RAISE EXCEPTION 'Project is not an eligible active Mainnet Core Project.' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_user
  FROM public.users
  WHERE pi_uid = btrim(p_payer_pi_uid) AND network = 'mainnet'
  FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Authenticated Mainnet Pi identity is not registered.' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_term
  FROM public.project_staking_term_versions
  WHERE id = p_term_version_id
    AND project_id = v_project.id
    AND project_code = v_project.project_code
    AND network = 'mainnet'
    AND duration_days = p_duration_days
    AND term_status = 'published'
    AND effective_from <= clock_timestamp()
    AND (effective_until IS NULL OR effective_until > clock_timestamp())
  FOR SHARE;
  IF NOT FOUND OR p_amount < v_term.min_stake OR (v_term.max_stake IS NOT NULL AND p_amount > v_term.max_stake) THEN
    RAISE EXCEPTION 'Published Core term is not current or amount is outside its limits.' USING ERRCODE = '55000';
  END IF;

  SELECT * INTO v_acceptance
  FROM albukhr_security.project_staking_policy_acceptances
  WHERE id = p_acceptance_id
    AND project_id = v_project.id
    AND project_code = v_project.project_code
    AND project_type = 'core'
    AND user_id = v_user.id
    AND pi_uid = v_user.pi_uid
    AND network = 'mainnet'
    AND term_version_id = v_term.id
    AND term_hash = lower(p_term_hash)
    AND policy_revision = p_policy_revision
    AND policy_hash = lower(p_policy_hash)
    AND session_fingerprint = lower(p_session_fingerprint)
  FOR SHARE;
  IF NOT FOUND OR v_acceptance.disclosure_version IS DISTINCT FROM v_term.disclosure_version
     OR v_acceptance.consent_version IS DISTINCT FROM v_term.consent_version THEN
    RAISE EXCEPTION 'Exact current-session Core policy acceptance does not match this intent.' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_policy
  FROM albukhr_security.staking_policy_revisions
  WHERE id = v_acceptance.policy_revision_id
    AND policy_document_id = 'ALB-FIN-GOV-SPEC-001'
    AND policy_revision = p_policy_revision
    AND policy_hash = lower(p_policy_hash)
    AND approval_status = 'approved'
  FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The exact staking policy revision is not approved.' USING ERRCODE = '55000';
  END IF;

  v_validation := albukhr_security.validate_staking_policy_acceptance_v2(
    p_acceptance_id, p_project_id, p_term_version_id, p_payer_pi_uid,
    p_session_fingerprint, p_policy_revision, p_policy_hash
  );
  IF coalesce((v_validation->>'valid')::boolean, false) IS NOT TRUE
     OR v_validation->>'term_hash' IS DISTINCT FROM lower(p_term_hash)
     OR v_validation->>'policy_hash' IS DISTINCT FROM lower(p_policy_hash)
     OR v_validation->>'policy_revision' IS DISTINCT FROM p_policy_revision THEN
    RAISE EXCEPTION 'Staking policy acceptance failed final validation.' USING ERRCODE = '42501';
  END IF;

  -- Canonical hash uses jsonb's deterministic key ordering, not browser input.
  v_intent := jsonb_build_object(
    'project_id',v_project.id,'project_code',v_project.project_code,'project_type','core',
    'user_id',v_user.id,'payer_pi_uid',v_user.pi_uid,'network','mainnet','asset_code','PI',
    'amount',p_amount,'duration_days',p_duration_days,'term_version_id',v_term.id,
    'acceptance_id',v_acceptance.id,'term_hash',lower(p_term_hash),
    'policy_revision',p_policy_revision,'policy_hash',lower(p_policy_hash),
    'session_fingerprint',lower(p_session_fingerprint)
  );
  v_intent_hash := encode(extensions.digest(convert_to(v_intent::text,'UTF8'),'sha256'),'hex');

  -- A plain MVCC read avoids waiting on an admission row while holding the
  -- user/project advisory lock; the final writer takes those locks in reverse order.
  SELECT * INTO v_existing
  FROM albukhr_security.core_stake_admissions
  WHERE network='mainnet' AND request_id=p_request_id;
  IF FOUND THEN
    IF v_existing.intent_hash <> v_intent_hash THEN
      RAISE EXCEPTION 'Admission request ID was replayed with a different intent.' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object(
      'success',true,'idempotent',true,'admission_id',v_existing.id,'state',v_existing.state,
      'network',v_existing.network,'asset_code',v_existing.asset_code,'project_id',v_existing.project_id,
      'project_code',v_existing.project_code,'payer_pi_uid',v_existing.payer_pi_uid,
      'amount',v_existing.amount,'duration_days',v_existing.duration_days,
      'term_version_id',v_existing.term_version_id,'acceptance_id',v_existing.acceptance_id,
      'term_hash',v_existing.term_hash,'policy_revision',v_existing.policy_revision,
      'policy_hash',v_existing.policy_hash,'payment_id',v_existing.payment_id,'expires_at',v_existing.expires_at
    );
  END IF;

  IF EXISTS (SELECT 1 FROM albukhr_security.core_stake_admissions a
             WHERE a.network='mainnet' AND a.intent_hash=v_intent_hash
               AND a.state IN ('reserved','payment_bound','uncertain')) THEN
    RAISE EXCEPTION 'An open admission already exists for this exact investment intent.' USING ERRCODE = '23505';
  END IF;

  -- PROPOSED TTL: 10 minutes. Confirm this against actual Pi payment UX/timeouts
  -- before use. Expiry blocks first payment binding; it is not an auto-release.
  v_expiry := clock_timestamp() + interval '10 minutes';
  INSERT INTO albukhr_security.core_stake_admissions (
    project_id,project_code,project_type,user_id,payer_pi_uid,network,asset_code,
    amount,duration_days,term_version_id,acceptance_id,term_hash,policy_revision,
    policy_hash,session_fingerprint,intent_hash,request_id,state,expires_at
  ) VALUES (
    v_project.id,v_project.project_code,'core',v_user.id,v_user.pi_uid,'mainnet','PI',
    p_amount,p_duration_days,v_term.id,v_acceptance.id,lower(p_term_hash),p_policy_revision,
    lower(p_policy_hash),lower(p_session_fingerprint),v_intent_hash,p_request_id,'reserved',v_expiry
  ) RETURNING id INTO v_id;

  INSERT INTO albukhr_security.core_stake_admission_events (
    admission_id,event_type,from_state,to_state,request_id,actor_type,event_payload
  ) VALUES (
    v_id,'reserved',NULL,'reserved',p_request_id,'trusted_api',
    jsonb_build_object('project_id',v_project.id,'amount',p_amount,'duration_days',p_duration_days,'term_version_id',v_term.id)
  );

  RETURN jsonb_build_object(
    'success',true,'idempotent',false,'admission_id',v_id,'state','reserved',
    'network','mainnet','asset_code','PI','project_id',v_project.id,
    'project_code',v_project.project_code,'payer_pi_uid',v_user.pi_uid,'amount',p_amount,
    'duration_days',p_duration_days,'term_version_id',v_term.id,'acceptance_id',v_acceptance.id,
    'term_hash',lower(p_term_hash),'policy_revision',p_policy_revision,
    'policy_hash',lower(p_policy_hash),'payment_id',NULL,'expires_at',v_expiry
  );
EXCEPTION WHEN unique_violation THEN
  RAISE EXCEPTION 'An open admission already exists for this exact intent or request ID.' USING ERRCODE = '23505';
END;
$function$;

-- ---------------------------------------------------------------------------
-- D. Bind one immutable Pi payment ID to the reservation
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION albukhr_security.bind_core_stake_admission_payment_v1(
  p_admission_id uuid,
  p_project_id uuid,
  p_project_code text,
  p_network text,
  p_asset_code text,
  p_payer_pi_uid text,
  p_payment_id text,
  p_amount numeric,
  p_duration_days integer,
  p_term_version_id uuid,
  p_acceptance_id uuid,
  p_term_hash text,
  p_policy_revision text,
  p_policy_hash text,
  p_request_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_admission albukhr_security.core_stake_admissions%ROWTYPE;
  v_validation jsonb;
BEGIN
  IF coalesce(auth.jwt()->>'role','') <> 'service_role' THEN
    RAISE EXCEPTION 'Trusted service gateway required.' USING ERRCODE = '42501';
  END IF;
  IF p_network IS DISTINCT FROM 'mainnet' OR p_asset_code IS DISTINCT FROM 'PI'
     OR p_admission_id IS NULL OR p_project_id IS NULL OR p_term_version_id IS NULL
     OR p_acceptance_id IS NULL OR p_request_id IS NULL OR p_amount IS NULL
     OR p_duration_days IS NULL OR coalesce(p_term_hash,'') !~ '^[0-9a-f]{64}$'
     OR coalesce(p_policy_hash,'') !~ '^[0-9a-f]{64}$' OR nullif(btrim(coalesce(p_policy_revision,'')),'') IS NULL
     OR nullif(btrim(coalesce(p_project_code,'')),'') IS NULL
     OR nullif(btrim(coalesce(p_payer_pi_uid,'')),'') IS NULL
     OR nullif(btrim(coalesce(p_payment_id,'')),'') IS NULL OR length(p_payment_id) > 200 THEN
    RAISE EXCEPTION 'Invalid admission payment binding input.' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_admission
  FROM albukhr_security.core_stake_admissions
  WHERE id=p_admission_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Core stake admission was not found.' USING ERRCODE = 'P0002'; END IF;

  IF v_admission.project_id <> p_project_id OR v_admission.project_code <> btrim(p_project_code)
     OR v_admission.network <> p_network OR v_admission.asset_code <> p_asset_code
     OR v_admission.payer_pi_uid <> btrim(p_payer_pi_uid) OR v_admission.amount <> p_amount
     OR v_admission.duration_days <> p_duration_days OR v_admission.term_version_id <> p_term_version_id
     OR v_admission.acceptance_id <> p_acceptance_id OR v_admission.term_hash <> lower(p_term_hash)
     OR v_admission.policy_revision <> p_policy_revision OR v_admission.policy_hash <> lower(p_policy_hash) THEN
    RAISE EXCEPTION 'Payment binding does not match the immutable admission intent.' USING ERRCODE = '23505';
  END IF;

  IF v_admission.state = 'payment_bound' AND v_admission.payment_id = btrim(p_payment_id) THEN
    RETURN jsonb_build_object(
      'success',true,'idempotent',true,'admission_id',v_admission.id,'state',v_admission.state,
      'network',v_admission.network,'asset_code',v_admission.asset_code,'project_id',v_admission.project_id,
      'project_code',v_admission.project_code,'payer_pi_uid',v_admission.payer_pi_uid,
      'amount',v_admission.amount,'duration_days',v_admission.duration_days,
      'term_version_id',v_admission.term_version_id,'acceptance_id',v_admission.acceptance_id,
      'term_hash',v_admission.term_hash,'policy_revision',v_admission.policy_revision,
      'policy_hash',v_admission.policy_hash,'payment_id',v_admission.payment_id,'expires_at',v_admission.expires_at
    );
  END IF;

  IF v_admission.state <> 'reserved' OR v_admission.expires_at <= clock_timestamp() THEN
    RAISE EXCEPTION 'Only an unexpired reserved admission can be first-bound to a Pi payment.' USING ERRCODE = '55000';
  END IF;

  v_validation := albukhr_security.validate_staking_policy_acceptance_v2(
    v_admission.acceptance_id,v_admission.project_id,v_admission.term_version_id,
    v_admission.payer_pi_uid,v_admission.session_fingerprint,
    v_admission.policy_revision,v_admission.policy_hash
  );
  IF coalesce((v_validation->>'valid')::boolean,false) IS NOT TRUE
     OR v_validation->>'term_hash' IS DISTINCT FROM v_admission.term_hash THEN
    RAISE EXCEPTION 'Exact policy acceptance is no longer valid for payment binding.' USING ERRCODE = '42501';
  END IF;

  UPDATE albukhr_security.core_stake_admissions
  SET payment_id=btrim(p_payment_id),state='payment_bound',
      payment_bound_at=clock_timestamp(),updated_at=clock_timestamp()
  WHERE id=v_admission.id;

  INSERT INTO albukhr_security.core_stake_admission_events (
    admission_id,event_type,from_state,to_state,request_id,actor_type,event_payload
  ) VALUES (
    v_admission.id,'payment_bound','reserved','payment_bound',p_request_id,'trusted_api',
    jsonb_build_object('payment_id',btrim(p_payment_id))
  );

  RETURN jsonb_build_object(
    'success',true,'idempotent',false,'admission_id',v_admission.id,'state','payment_bound',
    'network',v_admission.network,'asset_code',v_admission.asset_code,'project_id',v_admission.project_id,
    'project_code',v_admission.project_code,'payer_pi_uid',v_admission.payer_pi_uid,
    'amount',v_admission.amount,'duration_days',v_admission.duration_days,
    'term_version_id',v_admission.term_version_id,'acceptance_id',v_admission.acceptance_id,
    'term_hash',v_admission.term_hash,'policy_revision',v_admission.policy_revision,
    'policy_hash',v_admission.policy_hash,'payment_id',btrim(p_payment_id),'expires_at',v_admission.expires_at
  );
END;
$function$;

-- ---------------------------------------------------------------------------
-- E. Mark uncertain; do not infer failure from timeout or browser callbacks
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION albukhr_security.mark_core_stake_admission_uncertain_v1(
  p_admission_id uuid,
  p_project_id uuid,
  p_network text,
  p_payer_pi_uid text,
  p_payment_id text,
  p_reason_code text,
  p_request_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_admission albukhr_security.core_stake_admissions%ROWTYPE;
  v_payment_id text := nullif(btrim(coalesce(p_payment_id,'')),'');
BEGIN
  IF coalesce(auth.jwt()->>'role','') <> 'service_role' THEN
    RAISE EXCEPTION 'Trusted service gateway required.' USING ERRCODE = '42501';
  END IF;
  IF p_network IS DISTINCT FROM 'mainnet' OR p_admission_id IS NULL OR p_project_id IS NULL OR p_request_id IS NULL
     OR nullif(btrim(coalesce(p_payer_pi_uid,'')),'') IS NULL
     OR p_reason_code IS NULL OR p_reason_code NOT IN ('pi_payment_outcome_unknown','pi_completion_outcome_unknown','stake_writer_outcome_unknown') THEN
    RAISE EXCEPTION 'Invalid uncertain admission request.' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_admission FROM albukhr_security.core_stake_admissions
  WHERE id=p_admission_id FOR UPDATE;
  IF NOT FOUND OR v_admission.project_id <> p_project_id OR v_admission.network <> 'mainnet'
     OR v_admission.payer_pi_uid <> btrim(p_payer_pi_uid) THEN
    RAISE EXCEPTION 'Admission identity mismatch.' USING ERRCODE = '42501';
  END IF;
  IF v_admission.state IN ('settled','released') THEN
    RAISE EXCEPTION 'Terminal admission cannot become uncertain.' USING ERRCODE = '55000';
  END IF;
  IF v_admission.payment_id IS NOT NULL AND v_payment_id IS NOT NULL AND v_admission.payment_id <> v_payment_id THEN
    RAISE EXCEPTION 'Uncertain payment ID conflicts with the immutable admission payment ID.' USING ERRCODE = '23505';
  END IF;
  IF v_admission.state = 'uncertain' AND (v_payment_id IS NULL OR v_admission.payment_id = v_payment_id) THEN
    RETURN jsonb_build_object('success',true,'idempotent',true,'network','mainnet',
      'project_id',v_admission.project_id,'admission_id',v_admission.id,
      'payer_pi_uid',v_admission.payer_pi_uid,'payment_id',v_admission.payment_id,'state','uncertain');
  END IF;
  IF v_admission.state = 'uncertain' AND v_admission.payment_id IS NULL AND v_payment_id IS NOT NULL THEN
    UPDATE albukhr_security.core_stake_admissions
    SET payment_id=v_payment_id,updated_at=clock_timestamp() WHERE id=v_admission.id;
    INSERT INTO albukhr_security.core_stake_admission_events (
      admission_id,event_type,from_state,to_state,request_id,actor_type,event_payload
    ) VALUES (v_admission.id,'uncertain','uncertain','uncertain',p_request_id,'trusted_api',
      jsonb_build_object('reason_code',p_reason_code,'payment_id',v_payment_id,'payment_id_linked_after_uncertainty',true));
    RETURN jsonb_build_object('success',true,'idempotent',false,'network','mainnet',
      'project_id',v_admission.project_id,'admission_id',v_admission.id,
      'payer_pi_uid',v_admission.payer_pi_uid,'payment_id',v_payment_id,'state','uncertain');
  END IF;
  IF v_admission.state NOT IN ('reserved','payment_bound') THEN
    RAISE EXCEPTION 'Admission cannot enter uncertain from its current state.' USING ERRCODE = '55000';
  END IF;

  UPDATE albukhr_security.core_stake_admissions
  SET payment_id=coalesce(v_admission.payment_id,v_payment_id),
      state='uncertain',payment_bound_at=coalesce(payment_bound_at,clock_timestamp()),
      updated_at=clock_timestamp()
  WHERE id=v_admission.id;

  INSERT INTO albukhr_security.core_stake_admission_events (
    admission_id,event_type,from_state,to_state,request_id,actor_type,event_payload
  ) VALUES (
    v_admission.id,'uncertain',v_admission.state,'uncertain',p_request_id,'trusted_api',
    jsonb_build_object('reason_code',p_reason_code,'payment_id',coalesce(v_admission.payment_id,v_payment_id))
  );

  RETURN jsonb_build_object('success',true,'idempotent',false,'network','mainnet',
    'project_id',v_admission.project_id,'admission_id',v_admission.id,
    'payer_pi_uid',v_admission.payer_pi_uid,'payment_id',coalesce(v_admission.payment_id,v_payment_id),'state','uncertain');
END;
$function$;

-- ---------------------------------------------------------------------------
-- F. Release only on trusted API-confirmed cancelled/failed + no settlement
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION albukhr_security.release_core_stake_admission_v1(
  p_admission_id uuid,
  p_project_id uuid,
  p_network text,
  p_payer_pi_uid text,
  p_payment_id text,
  p_verified_payment_state text,
  p_request_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_admission albukhr_security.core_stake_admissions%ROWTYPE;
  v_wallet_binding albukhr_security.global_receiving_wallet_payment_bindings%ROWTYPE;
BEGIN
  IF coalesce(auth.jwt()->>'role','') <> 'service_role' THEN
    RAISE EXCEPTION 'Trusted service gateway required.' USING ERRCODE = '42501';
  END IF;
  IF p_network IS DISTINCT FROM 'mainnet' OR p_admission_id IS NULL OR p_project_id IS NULL OR p_request_id IS NULL
     OR nullif(btrim(coalesce(p_payer_pi_uid,'')),'') IS NULL
     OR nullif(btrim(coalesce(p_payment_id,'')),'') IS NULL
     OR p_verified_payment_state IS NULL OR lower(p_verified_payment_state) NOT IN ('cancelled','failed') THEN
    RAISE EXCEPTION 'Release requires a matching Mainnet payment and trusted cancelled/failed state.' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_admission FROM albukhr_security.core_stake_admissions
  WHERE id=p_admission_id FOR UPDATE;
  IF NOT FOUND OR v_admission.project_id <> p_project_id OR v_admission.network <> 'mainnet'
     OR v_admission.payer_pi_uid <> btrim(p_payer_pi_uid)
     OR v_admission.payment_id IS NULL OR v_admission.payment_id <> btrim(p_payment_id) THEN
    RAISE EXCEPTION 'Release identity does not match the immutable admission/payment binding.' USING ERRCODE = '42501';
  END IF;

  IF v_admission.state = 'released' AND v_admission.release_verified_state = lower(p_verified_payment_state) THEN
    RETURN jsonb_build_object('success',true,'idempotent',true,'network','mainnet',
      'project_id',v_admission.project_id,'admission_id',v_admission.id,
      'payment_id',v_admission.payment_id,'state','released');
  END IF;
  IF v_admission.state NOT IN ('payment_bound','uncertain') THEN
    RAISE EXCEPTION 'Only a payment-bound or uncertain admission may be released.' USING ERRCODE = '55000';
  END IF;

  IF EXISTS (SELECT 1 FROM public.core_investment_payments cp WHERE cp.network='mainnet' AND cp.payment_id=v_admission.payment_id)
     OR EXISTS (SELECT 1 FROM public.stakes s WHERE s.network='mainnet' AND s.core_investment_payment_id IS NOT NULL
       AND EXISTS (SELECT 1 FROM public.core_investment_payments cp WHERE cp.id=s.core_investment_payment_id AND cp.payment_id=v_admission.payment_id)) THEN
    RAISE EXCEPTION 'A payment/stake settlement exists; admission cannot be released.' USING ERRCODE = '55000';
  END IF;

  SELECT * INTO v_wallet_binding
  FROM albukhr_security.global_receiving_wallet_payment_bindings
  WHERE network='mainnet' AND payment_id=v_admission.payment_id
  FOR UPDATE;
  IF FOUND THEN
    IF v_wallet_binding.project_type <> 'core' OR v_wallet_binding.project_id <> v_admission.project_id
       OR v_wallet_binding.payer_pi_uid <> v_admission.payer_pi_uid
       OR v_wallet_binding.amount <> v_admission.amount OR v_wallet_binding.action <> 'core_investment' THEN
      RAISE EXCEPTION 'Global receiving-wallet binding does not match the admission.' USING ERRCODE = '23505';
    END IF;
    IF v_wallet_binding.state = 'settled' THEN
      RAISE EXCEPTION 'Settled global receiving-wallet binding cannot be cancelled.' USING ERRCODE = '55000';
    ELSIF v_wallet_binding.state = 'bound' THEN
      UPDATE albukhr_security.global_receiving_wallet_payment_bindings
      SET state='cancelled',updated_at=clock_timestamp()
      WHERE id=v_wallet_binding.id AND state='bound';
      IF NOT FOUND THEN RAISE EXCEPTION 'Global wallet binding changed during cancellation.' USING ERRCODE = '40001'; END IF;
    ELSIF v_wallet_binding.state <> 'cancelled' THEN
      RAISE EXCEPTION 'Unsupported global wallet binding state.' USING ERRCODE = '55000';
    END IF;
  END IF;

  UPDATE albukhr_security.core_stake_admissions
  SET state='released',released_at=clock_timestamp(),release_verified_at=clock_timestamp(),
      release_verified_state=lower(p_verified_payment_state),updated_at=clock_timestamp()
  WHERE id=v_admission.id;

  INSERT INTO albukhr_security.core_stake_admission_events (
    admission_id,event_type,from_state,to_state,request_id,actor_type,actor_reference,event_payload
  ) VALUES (
    v_admission.id,'released',v_admission.state,'released',p_request_id,'trusted_pi_api',
    v_admission.payment_id,jsonb_build_object('verified_payment_state',lower(p_verified_payment_state))
  );

  RETURN jsonb_build_object('success',true,'idempotent',false,'network','mainnet',
    'project_id',v_admission.project_id,'admission_id',v_admission.id,
    'payment_id',v_admission.payment_id,'state','released');
END;
$function$;

-- ---------------------------------------------------------------------------
-- G. Final Core stake writer guard + atomic admission consumption
-- This preserves the original writer's Core treasury, global receiving-wallet,
-- payment idempotency, payment insert and stake insert behavior by calling its
-- original body as a private internal function in the same DB transaction.
-- ---------------------------------------------------------------------------

ALTER FUNCTION public.create_stake_from_completed_payment(
  uuid,text,text,numeric,text,text,text,uuid,integer,jsonb
) RENAME TO create_stake_from_completed_payment_legacy_internal_v1;

REVOKE ALL ON FUNCTION public.create_stake_from_completed_payment_legacy_internal_v1(
  uuid,text,text,numeric,text,text,text,uuid,integer,jsonb
) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.create_stake_from_completed_payment(
  p_project_id uuid,
  p_payment_id text,
  p_payer_pi_uid text,
  p_amount numeric,
  p_recipient_wallet text,
  p_pi_status text,
  p_verification_reference text,
  p_request_id uuid,
  p_duration_days integer,
  p_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public','pg_catalog'
AS $function$
DECLARE
  v_meta jsonb := coalesce(p_metadata,'{}'::jsonb);
  v_admission_id uuid;
  v_admission albukhr_security.core_stake_admissions%ROWTYPE;
  v_validation jsonb;
  v_result jsonb;
  v_payment_record_id uuid;
  v_stake_id uuid;
  v_already_settled boolean := false;
BEGIN
  IF coalesce(auth.jwt()->>'role','') <> 'service_role' THEN
    RAISE EXCEPTION 'Trusted service gateway required.' USING ERRCODE = '42501';
  END IF;
  IF jsonb_typeof(v_meta) IS DISTINCT FROM 'object'
     OR nullif(v_meta->>'core_stake_admission_id','') IS NULL
     OR coalesce(v_meta->>'core_stake_admission_version','') <> 'v1'
     OR coalesce(v_meta->>'network','') <> 'mainnet'
     OR coalesce(v_meta->>'action','') <> 'core_investment' THEN
    RAISE EXCEPTION 'Core stake admission ID is required for every new Core stake.' USING ERRCODE = '42501';
  END IF;
  BEGIN
    v_admission_id := (v_meta->>'core_stake_admission_id')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Core stake admission ID is invalid.' USING ERRCODE = '22023';
  END;

  SELECT * INTO v_admission
  FROM albukhr_security.core_stake_admissions
  WHERE id=v_admission_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Core stake admission was not found.' USING ERRCODE = 'P0002'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(
    'albukhr:core_stake_admission:user_project:' || v_admission.project_id::text || ':' || v_admission.payer_pi_uid, 0));

  IF p_pi_status IS NULL OR lower(btrim(p_pi_status)) <> 'completed'
     OR p_project_id IS DISTINCT FROM v_admission.project_id
     OR btrim(coalesce(p_payment_id,'')) IS DISTINCT FROM v_admission.payment_id
     OR btrim(coalesce(p_payer_pi_uid,'')) IS DISTINCT FROM v_admission.payer_pi_uid
     OR p_amount IS DISTINCT FROM v_admission.amount
     OR p_duration_days IS DISTINCT FROM v_admission.duration_days
     OR coalesce(v_meta->>'project_code','') IS DISTINCT FROM v_admission.project_code
     OR coalesce(v_meta->>'duration_days','') IS DISTINCT FROM v_admission.duration_days::text
     OR v_admission.network <> 'mainnet' OR v_admission.asset_code <> 'PI'
     OR v_admission.duration_days NOT IN (30,90,180,365,730,1095)
     OR (v_meta->>'term_version_id')::uuid IS DISTINCT FROM v_admission.term_version_id
     OR (v_meta->>'acceptance_id')::uuid IS DISTINCT FROM v_admission.acceptance_id
     OR lower(coalesce(v_meta->>'term_hash','')) IS DISTINCT FROM v_admission.term_hash
     OR coalesce(v_meta->>'policy_revision','') IS DISTINCT FROM v_admission.policy_revision
     OR lower(coalesce(v_meta->>'policy_hash','')) IS DISTINCT FROM v_admission.policy_hash THEN
    RAISE EXCEPTION 'Completed Core Pi payment does not match its immutable admission.' USING ERRCODE = '23505';
  END IF;

  IF v_admission.state = 'settled' THEN
    v_already_settled := true;
  ELSIF v_admission.state NOT IN ('payment_bound','uncertain') THEN
    RAISE EXCEPTION 'Core admission must be payment_bound or uncertain before settlement.' USING ERRCODE = '55000';
  END IF;

  -- Recheck project/user/policy/term under locks before the existing writer.
  PERFORM 1 FROM public.projects p
  WHERE p.id=v_admission.project_id AND p.network='mainnet'
    AND p.project_type='core' AND p.project_code=v_admission.project_code AND p.status='active'
  FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Core project is no longer active and eligible.' USING ERRCODE = '42501'; END IF;

  PERFORM 1 FROM public.users u
  WHERE u.id=v_admission.user_id AND u.pi_uid=v_admission.payer_pi_uid AND u.network='mainnet'
  FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Mainnet Pi identity no longer matches the admission.' USING ERRCODE = '42501'; END IF;

  PERFORM 1 FROM public.project_staking_term_versions t
  WHERE t.id=v_admission.term_version_id AND t.project_id=v_admission.project_id
    AND t.project_code=v_admission.project_code AND t.network='mainnet'
    AND t.duration_days=v_admission.duration_days AND t.term_status='published'
    AND t.effective_from <= clock_timestamp()
    AND (t.effective_until IS NULL OR t.effective_until > clock_timestamp())
  FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Accepted Core term is no longer published/effective.' USING ERRCODE = '55000'; END IF;

  PERFORM 1 FROM albukhr_security.staking_policy_revisions r
  WHERE r.policy_document_id='ALB-FIN-GOV-SPEC-001'
    AND r.policy_revision=v_admission.policy_revision
    AND r.policy_hash=v_admission.policy_hash AND r.approval_status='approved'
  FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Accepted policy revision is no longer approved.' USING ERRCODE = '55000'; END IF;

  v_validation := albukhr_security.validate_staking_policy_acceptance_v2(
    v_admission.acceptance_id,v_admission.project_id,v_admission.term_version_id,
    v_admission.payer_pi_uid,v_admission.session_fingerprint,
    v_admission.policy_revision,v_admission.policy_hash
  );
  IF coalesce((v_validation->>'valid')::boolean,false) IS NOT TRUE
     OR v_validation->>'term_hash' IS DISTINCT FROM v_admission.term_hash
     OR v_validation->>'policy_hash' IS DISTINCT FROM v_admission.policy_hash
     OR v_validation->>'policy_revision' IS DISTINCT FROM v_admission.policy_revision THEN
    RAISE EXCEPTION 'Exact policy acceptance failed in the final stake transaction.' USING ERRCODE = '42501';
  END IF;

  -- Nested function runs in this transaction. Any downstream failure rolls back
  -- payment, stake, wallet-binding settlement, admission state and event together.
  v_result := public.create_stake_from_completed_payment_legacy_internal_v1(
    p_project_id,p_payment_id,p_payer_pi_uid,p_amount,p_recipient_wallet,
    p_pi_status,p_verification_reference,p_request_id,p_duration_days,v_meta
  );
  IF jsonb_typeof(v_result) IS DISTINCT FROM 'object' OR coalesce((v_result->>'success')::boolean,false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Existing Core investment writer returned an invalid settlement result.' USING ERRCODE = '55000';
  END IF;

  SELECT cp.id INTO v_payment_record_id
  FROM public.core_investment_payments cp
  WHERE cp.network='mainnet' AND cp.payment_id=btrim(p_payment_id)
    AND cp.project_id=v_admission.project_id AND cp.payer_pi_uid=v_admission.payer_pi_uid
    AND cp.amount=v_admission.amount AND cp.duration_days=v_admission.duration_days
    AND cp.term_version_id=v_admission.term_version_id
    AND cp.verification_status='verified' AND cp.pi_status='completed';
  IF v_payment_record_id IS NULL THEN
    RAISE EXCEPTION 'Existing Core writer did not leave the expected verified payment record.' USING ERRCODE = '55000';
  END IF;

  SELECT s.id INTO v_stake_id
  FROM public.stakes s
  WHERE s.network='mainnet' AND s.core_investment_payment_id=v_payment_record_id
    AND s.project_id=v_admission.project_id AND s.user_id=v_admission.user_id
    AND s.amount=v_admission.amount AND s.duration_days=v_admission.duration_days
    AND s.term_version_id=v_admission.term_version_id;
  IF v_stake_id IS NULL THEN
    RAISE EXCEPTION 'Existing Core writer did not leave the matching Core stake.' USING ERRCODE = '55000';
  END IF;

  IF v_already_settled THEN
    IF v_admission.core_payment_record_id IS DISTINCT FROM v_payment_record_id
       OR v_admission.stake_id IS DISTINCT FROM v_stake_id THEN
      RAISE EXCEPTION 'Settled admission points to a different payment or stake.' USING ERRCODE = '23505';
    END IF;
  ELSE
    UPDATE albukhr_security.core_stake_admissions
    SET state='settled',core_payment_record_id=v_payment_record_id,stake_id=v_stake_id,
        settled_at=clock_timestamp(),updated_at=clock_timestamp()
    WHERE id=v_admission.id;

    INSERT INTO albukhr_security.core_stake_admission_events (
      admission_id,event_type,from_state,to_state,request_id,actor_type,actor_reference,event_payload
    ) VALUES (
      v_admission.id,'settled',v_admission.state,'settled',
      coalesce(p_request_id,v_admission.request_id),'database_settlement',p_payment_id,
      jsonb_build_object('core_payment_record_id',v_payment_record_id,'stake_id',v_stake_id)
    );
  END IF;

  RETURN v_result || jsonb_build_object('admission_id',v_admission.id,'admission_state','settled');
END;
$function$;

ALTER FUNCTION public.create_stake_from_completed_payment(
  uuid,text,text,numeric,text,text,text,uuid,integer,jsonb
) OWNER TO postgres;
ALTER FUNCTION public.create_stake_from_completed_payment_legacy_internal_v1(
  uuid,text,text,numeric,text,text,text,uuid,integer,jsonb
) OWNER TO postgres;

REVOKE ALL ON FUNCTION public.create_stake_from_completed_payment(
  uuid,text,text,numeric,text,text,text,uuid,integer,jsonb
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_stake_from_completed_payment(
  uuid,text,text,numeric,text,text,text,uuid,integer,jsonb
) TO service_role, postgres;

-- ---------------------------------------------------------------------------
-- H. RPC grants: private schema, service_role only (plus postgres owner)
-- ---------------------------------------------------------------------------

REVOKE ALL ON FUNCTION albukhr_security.reserve_core_stake_admission_v1(
  uuid,text,text,text,text,numeric,integer,uuid,uuid,text,text,text,text,uuid
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION albukhr_security.reserve_core_stake_admission_v1(
  uuid,text,text,text,text,numeric,integer,uuid,uuid,text,text,text,text,uuid
) TO service_role, postgres;

REVOKE ALL ON FUNCTION albukhr_security.bind_core_stake_admission_payment_v1(
  uuid,uuid,text,text,text,text,text,numeric,integer,uuid,uuid,text,text,text,uuid
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION albukhr_security.bind_core_stake_admission_payment_v1(
  uuid,uuid,text,text,text,text,text,numeric,integer,uuid,uuid,text,text,text,uuid
) TO service_role, postgres;

REVOKE ALL ON FUNCTION albukhr_security.mark_core_stake_admission_uncertain_v1(
  uuid,uuid,text,text,text,text,uuid
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION albukhr_security.mark_core_stake_admission_uncertain_v1(
  uuid,uuid,text,text,text,text,uuid
) TO service_role, postgres;

REVOKE ALL ON FUNCTION albukhr_security.release_core_stake_admission_v1(
  uuid,uuid,text,text,text,text,uuid
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION albukhr_security.release_core_stake_admission_v1(
  uuid,uuid,text,text,text,text,uuid
) TO service_role, postgres;

ALTER FUNCTION albukhr_security.reserve_core_stake_admission_v1(
  uuid,text,text,text,text,numeric,integer,uuid,uuid,text,text,text,text,uuid
) OWNER TO postgres;
ALTER FUNCTION albukhr_security.bind_core_stake_admission_payment_v1(
  uuid,uuid,text,text,text,text,text,numeric,integer,uuid,uuid,text,text,text,uuid
) OWNER TO postgres;
ALTER FUNCTION albukhr_security.mark_core_stake_admission_uncertain_v1(
  uuid,uuid,text,text,text,text,uuid
) OWNER TO postgres;
ALTER FUNCTION albukhr_security.release_core_stake_admission_v1(
  uuid,uuid,text,text,text,text,uuid
) OWNER TO postgres;

-- ---------------------------------------------------------------------------
-- I. Deliberately NOT included in this draft
-- ---------------------------------------------------------------------------
-- 1. No drop/rewrite of legacy duration CHECK constraints on payments/terms.
--    New Core admission/writer paths restrict new commitments to six durations;
--    historical rows using 60/430 remain intact and readable.
-- 2. No reserve-expiry cleanup or auto-release job.
-- 3. No client-facing policies/grants or service-role key exposure.
-- 4. No migration execution, test payment, wallet change, liquidity change,
--    Core activation, Internal/External writer change, or Testnet operation.
