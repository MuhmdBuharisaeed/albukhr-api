create or replace function albukhr_security.get_internal_project_lifecycle_workspace()
returns jsonb
language sql
stable
security definer
set search_path=albukhr_security,public,pg_catalog
as $f$
select case
when auth.uid() is null then jsonb_build_object('success',false,'authorized',false,'message','Authenticated session required.')
when coalesce(auth.jwt()->>'aal','') <> 'aal2' then jsonb_build_object('success',false,'authorized',false,'message','AAL2 verification required.')
when not exists (
 select 1 from albukhr_security.admin_users au
 join albukhr_security.admin_role_assignments ar on ar.user_id=au.user_id
 where au.user_id=auth.uid() and au.status::text='active' and ar.active=true
 and ar.role::text in ('super_admin','approval_admin','finance_admin')
) then jsonb_build_object('success',false,'authorized',false,'message','Internal project lifecycle authorization denied.')
else jsonb_build_object(
 'success',true,'authorized',true,'network','mainnet',
 'records',coalesce((
  select jsonb_agg(to_jsonb(x) order by x.created_at)
  from (
   select p.id project_id,p.project_code,p.slug,p.name,p.status,p.network,p.owner_albukhr_user_id,
          p.logo_url,p.logo_path,p.logo_width,p.logo_height,p.logo_format,p.logo_size_bytes,
          p.created_at,t.treasury_wallet,t.required_liquidity,t.verified_liquidity,t.status treasury_status,
          c.id contributor_id,c.status contributor_status,e.status entitlement_status,cp.profile_status,
          (select count(*) from public.project_staking_term_versions tv where tv.project_id=p.id and tv.project_code=p.project_code and tv.network='mainnet' and tv.term_status='approved') approved_term_count,
          (select count(*) from public.project_staking_term_versions tv where tv.project_id=p.id and tv.project_code=p.project_code and tv.network='mainnet' and tv.term_status='published' and tv.effective_from<=now() and (tv.effective_until is null or tv.effective_until>now())) published_term_count
   from public.projects p
   left join public.internal_project_treasury t on t.project_id=p.id and t.network='mainnet'
   left join albukhr_security.contributors c on c.albukhr_user_id=p.owner_albukhr_user_id
   left join albukhr_security.contributor_project_entitlements e on e.project_id=p.id and e.network='mainnet'
   left join albukhr_security.contributor_profiles cp on cp.contributor_id=c.id and cp.network='mainnet'
   where p.project_type='internal' and p.network='mainnet' and p.registration_source='contributor_internal'
  ) x
 ),'[]'::jsonb)
)
end;
$f$;
