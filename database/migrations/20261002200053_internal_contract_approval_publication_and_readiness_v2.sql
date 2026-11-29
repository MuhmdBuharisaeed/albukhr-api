
begin;

revoke execute on function albukhr_security.activate_internal_project(uuid,text) from public, anon, service_role;
grant execute on function albukhr_security.activate_internal_project(uuid,text) to authenticated, postgres;

revoke execute on function albukhr_security.create_internal_contract_term_v2(uuid,text,integer,numeric,numeric,numeric) from public, anon, service_role;
grant execute on function albukhr_security.create_internal_contract_term_v2(uuid,text,integer,numeric,numeric,numeric) to authenticated, postgres;

drop function if exists albukhr_security.test_internal_v2();

create or replace function albukhr_security.approve_internal_contract_term_v2(
  p_term_version_id uuid,
  p_reason text default null
)
returns jsonb
language plpgsql
security definer
set search_path = albukhr_security, public, pg_catalog
as $function$
declare
  v_uid uuid := auth.uid();
  v_term public.project_staking_term_versions%rowtype;
  v_project public.projects%rowtype;
  v_reason text := nullif(left(trim(coalesce(p_reason,'')),1000),'');
  v_request_id uuid := gen_random_uuid();
begin
  if v_uid is null then raise exception 'Authenticated session required.'; end if;
  if coalesce(auth.jwt()->>'aal','') <> 'aal2' then raise exception 'AAL2 verification required.'; end if;

  if not exists (
    select 1
    from albukhr_security.admin_users au
    join albukhr_security.admin_role_assignments ara on ara.user_id=au.user_id
    where au.user_id=v_uid
      and au.status='active'
      and ara.active=true
      and ara.role in ('super_admin','approval_admin','finance_admin')
  ) then raise exception 'Internal contract approval authorization denied.'; end if;

  select * into v_term
  from public.project_staking_term_versions
  where id=p_term_version_id
  for update;

  if not found then raise exception 'Internal contract term version not found.'; end if;
  if v_term.network <> 'mainnet' then raise exception 'Only Mainnet Internal contract terms may be approved.'; end if;

  select * into v_project
  from public.projects
  where id=v_term.project_id
  for update;

  if not found
     or v_project.network <> 'mainnet'
     or v_project.project_type <> 'internal'
     or v_project.project_code <> v_term.project_code
     or v_project.registration_source <> 'contributor_internal'
  then raise exception 'Internal contract term project identity is invalid.'; end if;

  if v_project.status not in ('approved','active') then
    raise exception 'Internal Project must be APPROVED or ACTIVE before contract approval.';
  end if;
  if v_term.term_status <> 'draft' then raise exception 'Only DRAFT Internal contract terms can be approved.'; end if;
  if v_term.duration_days not in (30,60,90,180,365,430) then raise exception 'Unsupported duration.'; end if;
  if v_term.min_stake <= 0 then raise exception 'Minimum stake must be positive.'; end if;
  if v_term.max_stake is not null and v_term.max_stake < v_term.min_stake then raise exception 'Maximum stake cannot be below minimum stake.'; end if;
  if v_term.reward_model <> 'fixed_rate' or v_term.reward_rate is null or v_term.reward_rate < 0 or v_term.reward_rate > 1 then
    raise exception 'Internal contract currently supports fixed-rate rewards only.';
  end if;

  update public.project_staking_term_versions
  set term_status='approved',
      updated_at=now(),
      metadata=metadata || jsonb_build_object('approved_by',v_uid,'approval_request_id',v_request_id)
  where id=v_term.id and term_status='draft';

  insert into albukhr_security.admin_audit_log(
    actor_user_id,action,target_table,target_id,request_id,success,details
  )
  values(
    v_uid,'approve_internal_contract_term_v2','public.project_staking_term_versions',
    v_term.id::text,v_request_id,true,
    jsonb_build_object(
      'project_id',v_term.project_id,'project_code',v_term.project_code,'term_key',v_term.term_key,
      'version_number',v_term.version_number,'previous_status','draft','new_status','approved',
      'reason',v_reason,'network','mainnet'
    )
  );

  return jsonb_build_object(
    'success',true,'authorized',true,'contract','v2','network','mainnet',
    'term_version_id',v_term.id,'project_id',v_term.project_id,'project_code',v_term.project_code,
    'term_key',v_term.term_key,'version_number',v_term.version_number,'status','approved',
    'request_id',v_request_id
  );
end;
$function$;

create or replace function albukhr_security.publish_internal_contract_term_v2(
  p_term_version_id uuid,
  p_disclosure_version text,
  p_consent_version text,
  p_effective_from timestamptz default null,
  p_reason text default null
)
returns jsonb
language plpgsql
security definer
set search_path = albukhr_security, public, pg_catalog
as $function$
declare
  v_uid uuid := auth.uid();
  v_term public.project_staking_term_versions%rowtype;
  v_project public.projects%rowtype;
  v_effective_from timestamptz := coalesce(p_effective_from, now());
  v_reason text := nullif(left(trim(coalesce(p_reason,'')),1000),'');
  v_request_id uuid := gen_random_uuid();
begin
  if v_uid is null then raise exception 'Authenticated session required.'; end if;
  if coalesce(auth.jwt()->>'aal','') <> 'aal2' then raise exception 'AAL2 verification required.'; end if;

  if not exists (
    select 1 from albukhr_security.admin_users au
    join albukhr_security.admin_role_assignments ara on ara.user_id=au.user_id
    where au.user_id=v_uid and au.status='active' and ara.active=true
      and ara.role in ('super_admin','approval_admin','finance_admin')
  ) then raise exception 'Internal contract publication authorization denied.'; end if;

  if nullif(btrim(coalesce(p_disclosure_version,'')),'') is null
     or nullif(btrim(coalesce(p_consent_version,'')),'') is null
  then raise exception 'Disclosure and consent versions are required before publication.'; end if;

  select * into v_term
  from public.project_staking_term_versions
  where id=p_term_version_id
  for update;

  if not found then raise exception 'Internal contract term version not found.'; end if;
  if v_term.network <> 'mainnet' then raise exception 'Only Mainnet Internal contract terms may be published.'; end if;
  if v_term.term_status <> 'approved' then raise exception 'Only APPROVED Internal contract terms can be published.'; end if;

  select * into v_project from public.projects where id=v_term.project_id for update;

  if not found
     or v_project.network <> 'mainnet'
     or v_project.project_type <> 'internal'
     or v_project.project_code <> v_term.project_code
     or v_project.registration_source <> 'contributor_internal'
  then raise exception 'Internal contract term project identity is invalid.'; end if;

  if v_project.status not in ('approved','active') then
    raise exception 'Internal Project is not in a publishable lifecycle state.';
  end if;

  if v_effective_from < v_term.created_at then
    raise exception 'Effective publication time cannot precede term creation.';
  end if;

  if exists (
    select 1 from public.project_staking_term_versions tv
    where tv.project_id=v_term.project_id
      and tv.network='mainnet'
      and tv.term_key=v_term.term_key
      and tv.term_status='published'
      and tv.id <> v_term.id
      and tv.effective_from <= v_effective_from
      and (tv.effective_until is null or tv.effective_until > v_effective_from)
  ) then raise exception 'An overlapping published version already exists for this Internal term key.'; end if;

  update public.project_staking_term_versions
  set term_status='published',
      disclosure_version=left(trim(p_disclosure_version),100),
      consent_version=left(trim(p_consent_version),100),
      effective_from=v_effective_from,
      updated_at=now(),
      metadata=metadata || jsonb_build_object('published_by',v_uid,'publication_request_id',v_request_id)
  where id=v_term.id and term_status='approved';

  insert into albukhr_security.admin_audit_log(
    actor_user_id,action,target_table,target_id,request_id,success,details
  )
  values(
    v_uid,'publish_internal_contract_term_v2','public.project_staking_term_versions',
    v_term.id::text,v_request_id,true,
    jsonb_build_object(
      'project_id',v_term.project_id,'project_code',v_term.project_code,'term_key',v_term.term_key,
      'version_number',v_term.version_number,'previous_status','approved','new_status','published',
      'effective_from',v_effective_from,'disclosure_version',left(trim(p_disclosure_version),100),
      'consent_version',left(trim(p_consent_version),100),'reason',v_reason,'network','mainnet'
    )
  );

  return jsonb_build_object(
    'success',true,'authorized',true,'contract','v2','network','mainnet',
    'term_version_id',v_term.id,'project_id',v_term.project_id,'project_code',v_term.project_code,
    'term_key',v_term.term_key,'version_number',v_term.version_number,'status','published',
    'effective_from',v_effective_from,'disclosure_version',left(trim(p_disclosure_version),100),
    'consent_version',left(trim(p_consent_version),100),'request_id',v_request_id
  );
end;
$function$;

create or replace function public.get_public_internal_staking_terms_v2(
  p_project_id uuid,
  p_network text default 'mainnet'
)
returns jsonb
language sql
stable
security definer
set search_path = public, pg_catalog
as $function$
select coalesce(
  (
    select jsonb_build_object(
      'success',true,'network','mainnet','project_id',p.id,
      'project_code',p.project_code,'project_type',p.project_type,'status',p.status,
      'terms',coalesce((
        select jsonb_agg(jsonb_build_object(
          'term_version_id',tv.id,'term_key',tv.term_key,'version_number',tv.version_number,
          'duration_days',tv.duration_days,'min_stake',tv.min_stake,'max_stake',tv.max_stake,
          'reward_model',tv.reward_model,'reward_rate',tv.reward_rate,
          'reward_definition',tv.reward_definition,'disclosure_version',tv.disclosure_version,
          'consent_version',tv.consent_version,'effective_from',tv.effective_from,
          'effective_until',tv.effective_until
        ) order by tv.duration_days,tv.version_number desc)
        from public.project_staking_term_versions tv
        where tv.project_id=p.id
          and tv.project_code=p.project_code
          and tv.network='mainnet'
          and tv.term_status='published'
          and tv.effective_from<=now()
          and (tv.effective_until is null or tv.effective_until>now())
      ),'[]'::jsonb)
    )
    from public.projects p
    where p.id=p_project_id
      and p.network='mainnet'
      and p.project_type='internal'
      and p.registration_source='contributor_internal'
      and lower(trim(coalesce(p_network,'')))='mainnet'
      and p.status in ('approved','active')
  ),
  jsonb_build_object('success',false,'network','mainnet','project_id',p_project_id,'terms','[]'::jsonb)
);
$function$;

create or replace function albukhr_security.get_internal_project_lifecycle_workspace()
returns jsonb
language sql
stable
security definer
set search_path = albukhr_security, public, pg_catalog
as $function$
select case
  when auth.uid() is null then jsonb_build_object('success',false,'authorized',false,'message','Authenticated session required.')
  when coalesce(auth.jwt()->>'aal','') <> 'aal2' then jsonb_build_object('success',false,'authorized',false,'message','AAL2 verification required.')
  when not exists(
    select 1 from albukhr_security.admin_users au
    join albukhr_security.admin_role_assignments ar on ar.user_id=au.user_id
    where au.user_id=auth.uid() and au.status='active' and ar.active=true
      and ar.role in ('super_admin','approval_admin','finance_admin')
  ) then jsonb_build_object('success',false,'authorized',false,'message','Internal project lifecycle authorization denied.')
  else jsonb_build_object(
    'success',true,'authorized',true,'network','mainnet','project_type','internal','contract_version','v2',
    'records',coalesce((
      select jsonb_agg(to_jsonb(x) order by x.created_at)
      from (
        select
          p.id as project_id,p.project_code,p.slug,p.name,p.description,p.status,p.network,
          p.registration_source,p.owner_albukhr_user_id,p.internal_number,p.logo_url,p.logo_path,
          p.logo_width,p.logo_height,p.logo_format,p.logo_size_bytes,p.created_at,p.updated_at,
          c.id contributor_id,c.status contributor_status,cp.profile_status,e.status entitlement_status,
          t.id treasury_id,t.treasury_wallet,t.required_liquidity,t.verified_liquidity,t.status treasury_status,
          coalesce(tc.approved_term_count,0) approved_term_count,
          coalesce(tc.published_term_count,0) published_term_count,
          (c.status='active' and cp.profile_status='completed' and e.status='claimed') contributor_ready,
          (nullif(trim(coalesce(p.description,'')),'') is not null
            and p.logo_url is not null and p.logo_path is not null
            and coalesce(p.logo_width,0)>=400 and coalesce(p.logo_height,0)>=400
            and lower(trim(coalesce(p.logo_format,''))) in ('png','jpg','jpeg','image/png','image/jpeg')
            and coalesce(p.logo_size_bytes,0)>0 and p.logo_size_bytes<=1048576) project_info_ready,
          (t.id is not null and t.network='mainnet' and t.status in ('active','locked')
            and nullif(trim(coalesce(t.treasury_wallet,'')),'') is not null
            and t.required_liquidity>=0) treasury_ready,
          (coalesce(tc.published_term_count,0)>0) investment_contract_ready,
          (p.status='approved'
            and c.status='active' and cp.profile_status='completed' and e.status='claimed'
            and nullif(trim(coalesce(p.description,'')),'') is not null
            and p.logo_url is not null and p.logo_path is not null
            and coalesce(p.logo_width,0)>=400 and coalesce(p.logo_height,0)>=400
            and lower(trim(coalesce(p.logo_format,''))) in ('png','jpg','jpeg','image/png','image/jpeg')
            and coalesce(p.logo_size_bytes,0)>0 and p.logo_size_bytes<=1048576
            and t.id is not null and t.network='mainnet' and t.status in ('active','locked')
            and nullif(trim(coalesce(t.treasury_wallet,'')),'') is not null and t.required_liquidity>=0
            and coalesce(tc.published_term_count,0)>0) activation_ready
        from public.projects p
        left join albukhr_security.contributors c on c.albukhr_user_id=p.owner_albukhr_user_id
        left join albukhr_security.contributor_profiles cp on cp.contributor_id=c.id and cp.network='mainnet'
        left join albukhr_security.contributor_project_entitlements e on e.project_id=p.id and e.network='mainnet'
        left join public.internal_project_treasury t on t.project_id=p.id and t.network='mainnet'
        left join lateral(
          select
            count(*) filter(where term_status='approved') approved_term_count,
            count(*) filter(where term_status='published' and effective_from<=now()
              and (effective_until is null or effective_until>now())) published_term_count
          from public.project_staking_term_versions tv
          where tv.project_id=p.id and tv.project_code=p.project_code and tv.network='mainnet'
        ) tc on true
        where p.network='mainnet' and p.project_type='internal'
          and p.registration_source='contributor_internal'
      ) x
    ),'[]'::jsonb)
  )
end;
$function$;

revoke execute on function albukhr_security.get_internal_project_lifecycle_workspace() from public, anon, service_role;
grant execute on function albukhr_security.get_internal_project_lifecycle_workspace() to authenticated, postgres;

revoke execute on function albukhr_security.approve_internal_contract_term_v2(uuid,text) from public, anon, service_role;
grant execute on function albukhr_security.approve_internal_contract_term_v2(uuid,text) to authenticated, postgres;

revoke execute on function albukhr_security.publish_internal_contract_term_v2(uuid,text,text,timestamptz,text) from public, anon, service_role;
grant execute on function albukhr_security.publish_internal_contract_term_v2(uuid,text,text,timestamptz,text) to authenticated, postgres;

revoke execute on function public.get_public_internal_staking_terms_v2(uuid,text) from public;
grant execute on function public.get_public_internal_staking_terms_v2(uuid,text) to anon, authenticated;

commit;
