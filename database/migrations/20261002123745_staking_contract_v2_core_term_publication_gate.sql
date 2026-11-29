
CREATE OR REPLACE FUNCTION albukhr_security.publish_core_staking_term_version(
  p_term_version_id uuid,
  p_disclosure_version text,
  p_consent_version text,
  p_effective_from timestamptz DEFAULT NULL,
  p_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'albukhr_security','public','pg_catalog'
AS $function$
declare
  v_user_id uuid := auth.uid();
  v_term public.project_staking_term_versions%rowtype;
  v_project public.projects%rowtype;
  v_effective_from timestamptz := coalesce(p_effective_from, now());
  v_reason text := nullif(left(trim(coalesce(p_reason,'')),1000),'');
  v_request_id uuid := gen_random_uuid();
begin
  if v_user_id is null then
    raise exception 'Authenticated session required';
  end if;

  if coalesce(auth.jwt()->>'aal','') <> 'aal2' then
    raise exception 'AAL2 verification required';
  end if;

  if not exists (
    select 1
    from albukhr_security.admin_users au
    join albukhr_security.admin_role_assignments ara
      on ara.user_id=au.user_id
    where au.user_id=v_user_id
      and au.status='active'
      and ara.active=true
      and ara.role in ('super_admin','approval_admin','finance_admin')
  ) then
    raise exception 'Core staking-term publication authorization denied';
  end if;

  if nullif(btrim(coalesce(p_disclosure_version,'')),'') is null
     or nullif(btrim(coalesce(p_consent_version,'')),'') is null
  then
    raise exception 'Disclosure and consent versions are required before publication';
  end if;

  select * into v_term
  from public.project_staking_term_versions
  where id=p_term_version_id
  for update;

  if not found then
    raise exception 'Staking term version not found';
  end if;

  if v_term.network <> 'mainnet' then
    raise exception 'Only Mainnet Core staking terms can be published by this function';
  end if;

  if v_term.term_status <> 'approved' then
    raise exception 'Only APPROVED staking term versions can be published';
  end if;

  select * into v_project
  from public.projects
  where id=v_term.project_id
  for update;

  if not found
     or v_project.network <> 'mainnet'
     or v_project.project_type <> 'core'
     or v_project.project_code <> v_term.project_code
  then
    raise exception 'Staking term project identity is invalid';
  end if;

  if v_project.status not in ('approved','active') then
    raise exception 'Core project is not in a publishable lifecycle state';
  end if;

  if v_effective_from < v_term.created_at then
    raise exception 'Effective publication time cannot precede term creation';
  end if;

  if exists (
    select 1
    from public.project_staking_term_versions tv
    where tv.project_id=v_term.project_id
      and tv.network='mainnet'
      and tv.term_key=v_term.term_key
      and tv.term_status='published'
      and tv.id <> v_term.id
      and tv.effective_from <= v_effective_from
      and (tv.effective_until is null or tv.effective_until > v_effective_from)
  ) then
    raise exception 'An overlapping published version already exists for this term key';
  end if;

  update public.project_staking_term_versions
  set term_status='published',
      disclosure_version=left(trim(p_disclosure_version),100),
      consent_version=left(trim(p_consent_version),100),
      effective_from=v_effective_from,
      updated_at=now(),
      metadata=metadata || jsonb_build_object(
        'published_by',v_user_id,
        'publication_request_id',v_request_id
      )
  where id=v_term.id
    and term_status='approved';

  insert into albukhr_security.admin_audit_log(
    actor_user_id,action,target_table,target_id,request_id,success,details
  )
  values(
    v_user_id,'publish_core_staking_term_version',
    'public.project_staking_term_versions',v_term.id::text,
    v_request_id,true,
    jsonb_build_object(
      'project_id',v_term.project_id,
      'project_code',v_term.project_code,
      'term_key',v_term.term_key,
      'version_number',v_term.version_number,
      'previous_status','approved',
      'new_status','published',
      'effective_from',v_effective_from,
      'disclosure_version',left(trim(p_disclosure_version),100),
      'consent_version',left(trim(p_consent_version),100),
      'reason',v_reason
    )
  );

  return jsonb_build_object(
    'success',true,
    'contract','v2',
    'term_version_id',v_term.id,
    'project_id',v_term.project_id,
    'project_code',v_term.project_code,
    'term_key',v_term.term_key,
    'version_number',v_term.version_number,
    'status','published',
    'effective_from',v_effective_from,
    'disclosure_version',left(trim(p_disclosure_version),100),
    'consent_version',left(trim(p_consent_version),100),
    'request_id',v_request_id
  );
end;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.publish_core_staking_term_version(uuid,text,text,timestamptz,text)
  FROM public,anon,authenticated;
GRANT EXECUTE ON FUNCTION albukhr_security.publish_core_staking_term_version(uuid,text,text,timestamptz,text)
  TO authenticated,postgres;
