create or replace function albukhr_security.activate_internal_project(p_project_id uuid,p_reason text default null)
returns jsonb language plpgsql security definer
set search_path=albukhr_security,public,pg_catalog
as $f$
declare
 v_uid uuid:=auth.uid();
 v_p public.projects%rowtype;
 v_c albukhr_security.contributors%rowtype;
 v_e albukhr_security.contributor_project_entitlements%rowtype;
 v_cp albukhr_security.contributor_profiles%rowtype;
 v_t public.internal_project_treasury%rowtype;
 v_n integer;
begin
 if v_uid is null then raise exception 'Authenticated session required.'; end if;
 if coalesce(auth.jwt()->>'aal','') <> 'aal2' then raise exception 'AAL2 verification required.'; end if;
 if not exists(select 1 from albukhr_security.admin_users au join albukhr_security.admin_role_assignments ar on ar.user_id=au.user_id where au.user_id=v_uid and au.status::text='active' and ar.active=true and ar.role::text in ('super_admin','approval_admin','finance_admin'))
 then raise exception 'Internal project activation authorization denied.'; end if;
 select * into v_p from public.projects where id=p_project_id and project_type='internal' and network='mainnet' and registration_source='contributor_internal' for update;
 if not found then raise exception 'Contributor Internal Project was not found.'; end if;
 if v_p.status<>'approved' then raise exception 'Only approved Internal Projects can be activated.'; end if;
 if nullif(trim(coalesce(v_p.description,'')),'') is null then raise exception 'Project description is required.'; end if;
 if v_p.logo_url is null or v_p.logo_path is null or coalesce(v_p.logo_width,0)<400 or coalesce(v_p.logo_height,0)<400 or lower(trim(coalesce(v_p.logo_format,''))) not in ('png','jpg','jpeg','image/png','image/jpeg') or coalesce(v_p.logo_size_bytes,0)<=0 or v_p.logo_size_bytes>1048576 then raise exception 'A valid project logo is required.'; end if;
 select * into v_c from albukhr_security.contributors where albukhr_user_id=v_p.owner_albukhr_user_id limit 1;
 if not found or v_c.status<>'active' then raise exception 'Active Contributor owner is required.'; end if;
 select * into v_e from albukhr_security.contributor_project_entitlements where project_id=v_p.id and network='mainnet' limit 1;
 if not found or v_e.status<>'claimed' then raise exception 'Claimed Contributor project entitlement is required.'; end if;
 select * into v_cp from albukhr_security.contributor_profiles where contributor_id=v_c.id and network='mainnet' limit 1;
 if not found or v_cp.profile_status<>'completed' then raise exception 'Completed Contributor profile is required.'; end if;
 select * into v_t from public.internal_project_treasury where project_id=v_p.id and network='mainnet';
 if not found or v_t.status not in ('active','locked') or nullif(trim(v_t.treasury_wallet),'') is null then raise exception 'Internal Project treasury is not configured.'; end if;
 select count(*) into v_n from public.project_staking_term_versions tv where tv.project_id=v_p.id and tv.project_code=v_p.project_code and tv.network='mainnet' and tv.term_status='published' and tv.effective_from<=now() and (tv.effective_until is null or tv.effective_until>now());
 if v_n=0 then raise exception 'At least one published Internal investment term is required.'; end if;
 update public.projects set status='active',updated_at=now() where id=v_p.id and status='approved';
 insert into albukhr_security.admin_audit_log(actor_user_id,action,target_user_id,target_table,target_id,success,details,created_at)
 values(v_uid,'contributor_internal_project_activated',v_p.owner_albukhr_user_id,'public.projects',v_p.id::text,true,jsonb_build_object('project_code',v_p.project_code,'network','mainnet','previous_status','approved','new_status','active','published_term_count',v_n,'reason',left(trim(coalesce(p_reason,'')),1000)),now());
 return jsonb_build_object('success',true,'authorized',true,'network','mainnet','project_id',v_p.id,'project_code',v_p.project_code,'status','active','message','Contributor Internal Project is now ACTIVE.');
end;
$f$;
