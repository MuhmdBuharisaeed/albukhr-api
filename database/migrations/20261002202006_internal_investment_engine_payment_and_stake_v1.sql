
begin;

create table if not exists public.internal_investment_runtime (
  id uuid primary key default gen_random_uuid(),
  network text not null default 'mainnet',
  engine_code text not null default 'CONTRIBUTOR_INTERNAL_V1',
  engine_version text not null default 'v1',
  status text not null default 'not_ready',
  enabled_at timestamptz null,
  updated_at timestamptz not null default now(),
  constraint internal_investment_runtime_network_ck check (network='mainnet'),
  constraint internal_investment_runtime_engine_ck check (engine_code='CONTRIBUTOR_INTERNAL_V1'),
  constraint internal_investment_runtime_status_ck check (status in ('not_ready','ready','disabled')),
  constraint internal_investment_runtime_unique unique (network,engine_code)
);

insert into public.internal_investment_runtime(network,engine_code,engine_version,status)
values('mainnet','CONTRIBUTOR_INTERNAL_V1','v1','not_ready')
on conflict (network,engine_code) do nothing;

revoke all on table public.internal_investment_runtime from public, anon, authenticated, service_role;
grant select on table public.internal_investment_runtime to postgres;

create or replace function albukhr_security.activate_internal_project(
  p_project_id uuid,
  p_reason text default null
)
returns jsonb
language plpgsql
security definer
set search_path = albukhr_security, public, pg_catalog
as $function$
declare
  v_uid uuid:=auth.uid();
  v_p public.projects%rowtype;
  v_c albukhr_security.contributors%rowtype;
  v_e albukhr_security.contributor_project_entitlements%rowtype;
  v_cp albukhr_security.contributor_profiles%rowtype;
  v_t public.internal_project_treasury%rowtype;
  v_n integer;
  v_engine record;
begin
  if v_uid is null then raise exception 'Authenticated session required.'; end if;
  if coalesce(auth.jwt()->>'aal','') <> 'aal2' then raise exception 'AAL2 verification required.'; end if;
  if not exists(
    select 1 from albukhr_security.admin_users au
    join albukhr_security.admin_role_assignments ar on ar.user_id=au.user_id
    where au.user_id=v_uid and au.status='active' and ar.active=true
      and ar.role in ('super_admin','approval_admin','finance_admin')
  ) then raise exception 'Internal project activation authorization denied.'; end if;

  select * into v_p
  from public.projects
  where id=p_project_id
    and project_type='internal'
    and network='mainnet'
    and registration_source='contributor_internal'
  for update;
  if not found then raise exception 'Contributor Internal Project was not found.'; end if;
  if v_p.status<>'approved' then raise exception 'Only approved Internal Projects can be activated.'; end if;

  if nullif(trim(coalesce(v_p.description,'')),'') is null then
    raise exception 'Project description is required.';
  end if;
  if v_p.logo_url is null or v_p.logo_path is null
     or coalesce(v_p.logo_width,0)<400 or coalesce(v_p.logo_height,0)<400
     or lower(trim(coalesce(v_p.logo_format,''))) not in ('png','jpg','jpeg','image/png','image/jpeg')
     or coalesce(v_p.logo_size_bytes,0)<=0 or v_p.logo_size_bytes>1048576
  then raise exception 'A valid project logo is required.'; end if;

  select * into v_c from albukhr_security.contributors
  where albukhr_user_id=v_p.owner_albukhr_user_id limit 1;
  if not found or v_c.status<>'active' then raise exception 'Active Contributor owner is required.'; end if;

  select * into v_e from albukhr_security.contributor_project_entitlements
  where project_id=v_p.id and network='mainnet' limit 1;
  if not found or v_e.status<>'claimed' then raise exception 'Claimed Contributor project entitlement is required.'; end if;

  select * into v_cp from albukhr_security.contributor_profiles
  where contributor_id=v_c.id and network='mainnet' limit 1;
  if not found or v_cp.profile_status<>'completed' then raise exception 'Completed Contributor profile is required.'; end if;

  select * into v_t from public.internal_project_treasury
  where project_id=v_p.id and network='mainnet';
  if not found or v_t.status not in ('active','locked')
     or nullif(trim(v_t.treasury_wallet),'') is null
  then raise exception 'Internal Project treasury is not configured.'; end if;

  select count(*) into v_n
  from public.project_staking_term_versions tv
  where tv.project_id=v_p.id
    and tv.project_code=v_p.project_code
    and tv.network='mainnet'
    and tv.term_status='published'
    and tv.effective_from<=now()
    and (tv.effective_until is null or tv.effective_until>now());
  if v_n=0 then raise exception 'At least one published Internal investment term is required.'; end if;

  select * into v_engine
  from public.internal_investment_runtime
  where network='mainnet' and engine_code='CONTRIBUTOR_INTERNAL_V1'
  limit 1;
  if not found or v_engine.status<>'ready' then
    raise exception 'Internal investment engine runtime is not ready for activation.';
  end if;

  update public.projects set status='active',updated_at=now()
  where id=v_p.id and status='approved';

  insert into albukhr_security.admin_audit_log(
    actor_user_id,action,target_user_id,target_table,target_id,success,details,created_at
  )
  values(
    v_uid,'contributor_internal_project_activated',v_p.owner_albukhr_user_id,
    'public.projects',v_p.id::text,true,
    jsonb_build_object(
      'project_code',v_p.project_code,'network','mainnet','previous_status','approved',
      'new_status','active','published_term_count',v_n,
      'investment_engine',v_engine.engine_code,'investment_engine_version',v_engine.engine_version,
      'reason',left(trim(coalesce(p_reason,'')),1000)
    ),now()
  );

  return jsonb_build_object(
    'success',true,'authorized',true,'network','mainnet','project_id',v_p.id,
    'project_code',v_p.project_code,'status','active',
    'investment_engine',v_engine.engine_code,'investment_engine_version',v_engine.engine_version,
    'message','Contributor Internal Project is now ACTIVE.'
  );
end;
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
  'success',true,'authorized',true,'network','mainnet','project_type','internal',
  'contract_version','v2',
  'investment_engine',coalesce((
    select jsonb_build_object(
      'engine_code',r.engine_code,'engine_version',r.engine_version,'status',r.status,'enabled_at',r.enabled_at
    ) from public.internal_investment_runtime r
    where r.network='mainnet' and r.engine_code='CONTRIBUTOR_INTERNAL_V1'
    limit 1
  ),jsonb_build_object('engine_code','CONTRIBUTOR_INTERNAL_V1','engine_version','v1','status','not_ready')),
  'records',coalesce((
    select jsonb_agg(to_jsonb(x) order by x.created_at)
    from (
      select
        p.id project_id,p.project_code,p.slug,p.name,p.description,p.status,p.network,p.registration_source,
        p.owner_albukhr_user_id,p.internal_number,p.logo_url,p.logo_path,p.logo_width,p.logo_height,
        p.logo_format,p.logo_size_bytes,p.created_at,p.updated_at,
        c.id contributor_id,c.status contributor_status,cp.profile_status,e.status entitlement_status,
        t.id treasury_id,t.treasury_wallet,t.required_liquidity,t.verified_liquidity,t.status treasury_status,
        coalesce(tc.approved_term_count,0) approved_term_count,
        coalesce(tc.published_term_count,0) published_term_count,
        coalesce(tc.terms,'[]'::jsonb) terms,
        (c.status='active' and cp.profile_status='completed' and e.status='claimed') contributor_ready,
        (nullif(trim(coalesce(p.description,'')),'') is not null) project_info_ready,
        (p.logo_url is not null and p.logo_path is not null
          and coalesce(p.logo_width,0)>=400 and coalesce(p.logo_height,0)>=400
          and lower(trim(coalesce(p.logo_format,''))) in ('png','jpg','jpeg','image/png','image/jpeg')
          and coalesce(p.logo_size_bytes,0)>0 and p.logo_size_bytes<=1048576) logo_ready,
        (t.id is not null and t.network='mainnet' and t.status in ('active','locked')
          and nullif(trim(coalesce(t.treasury_wallet,'')),'') is not null and t.required_liquidity>=0) treasury_ready,
        (coalesce(tc.published_term_count,0)>0) staking_terms_ready,
        (coalesce(tc.published_term_count,0)>0) investment_contract_ready,
        (exists(select 1 from public.internal_investment_runtime r where r.network='mainnet'
          and r.engine_code='CONTRIBUTOR_INTERNAL_V1' and r.status='ready')) investment_engine_ready,
        (p.status='approved'
          and c.status='active' and cp.profile_status='completed' and e.status='claimed'
          and nullif(trim(coalesce(p.description,'')),'') is not null
          and p.logo_url is not null and p.logo_path is not null
          and coalesce(p.logo_width,0)>=400 and coalesce(p.logo_height,0)>=400
          and lower(trim(coalesce(p.logo_format,''))) in ('png','jpg','jpeg','image/png','image/jpeg')
          and coalesce(p.logo_size_bytes,0)>0 and p.logo_size_bytes<=1048576
          and t.id is not null and t.network='mainnet' and t.status in ('active','locked')
          and nullif(trim(coalesce(t.treasury_wallet,'')),'') is not null and t.required_liquidity>=0
          and coalesce(tc.published_term_count,0)>0
          and exists(select 1 from public.internal_investment_runtime r where r.network='mainnet'
            and r.engine_code='CONTRIBUTOR_INTERNAL_V1' and r.status='ready')) activation_ready
      from public.projects p
      left join albukhr_security.contributors c on c.albukhr_user_id=p.owner_albukhr_user_id
      left join albukhr_security.contributor_profiles cp on cp.contributor_id=c.id and cp.network='mainnet'
      left join albukhr_security.contributor_project_entitlements e on e.project_id=p.id and e.network='mainnet'
      left join public.internal_project_treasury t on t.project_id=p.id and t.network='mainnet'
      left join lateral(
        select
          count(*) filter(where tv.term_status='approved') approved_term_count,
          count(*) filter(where tv.term_status='published' and tv.effective_from<=now()
            and (tv.effective_until is null or tv.effective_until>now())) published_term_count,
          coalesce(jsonb_agg(jsonb_build_object(
            'term_version_id',tv.id,'term_key',tv.term_key,'version_number',tv.version_number,
            'term_status',tv.term_status,'duration_days',tv.duration_days,'min_stake',tv.min_stake,
            'max_stake',tv.max_stake,'reward_model',tv.reward_model,'reward_rate',tv.reward_rate,
            'reward_definition',tv.reward_definition,'early_withdrawal_policy',tv.early_withdrawal_policy,
            'capital_withdrawal_policy',tv.capital_withdrawal_policy,'reward_withdrawal_policy',tv.reward_withdrawal_policy,
            'disclosure_version',tv.disclosure_version,'consent_version',tv.consent_version,
            'effective_from',tv.effective_from,'effective_until',tv.effective_until,
            'funding_start_at',tv.funding_start_at,'funding_end_at',tv.funding_end_at
          ) order by tv.duration_days,tv.version_number) ,'[]'::jsonb) terms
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

revoke execute on function albukhr_security.activate_internal_project(uuid,text) from public, anon, service_role;
grant execute on function albukhr_security.activate_internal_project(uuid,text) to authenticated, postgres;

revoke execute on function albukhr_security.get_internal_project_lifecycle_workspace() from public, anon, service_role;
grant execute on function albukhr_security.get_internal_project_lifecycle_workspace() to authenticated, postgres;

commit;
