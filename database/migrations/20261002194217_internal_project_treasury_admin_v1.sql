create or replace function albukhr_security.configure_internal_project_treasury(
 p_project_id uuid,p_treasury_wallet text,p_required_liquidity numeric,p_reason text default null
)
returns jsonb language plpgsql security definer
set search_path=albukhr_security,public,pg_catalog
as $f$
declare v_uid uuid:=auth.uid(); v_p public.projects%rowtype; v_c albukhr_security.contributors%rowtype;
begin
 if v_uid is null then raise exception 'Authenticated session required.'; end if;
 if coalesce(auth.jwt()->>'aal','') <> 'aal2' then raise exception 'AAL2 verification required.'; end if;
 if not exists(select 1 from albukhr_security.admin_users au join albukhr_security.admin_role_assignments ar on ar.user_id=au.user_id
   where au.user_id=v_uid and au.status::text='active' and ar.active=true and ar.role::text in ('super_admin','approval_admin','finance_admin'))
 then raise exception 'Internal project treasury authorization denied.'; end if;
 select * into v_p from public.projects where id=p_project_id and project_type='internal' and network='mainnet' and registration_source='contributor_internal' for update;
 if not found then raise exception 'Contributor Internal Project was not found.'; end if;
 if v_p.status not in ('approved','active') then raise exception 'Internal Project must be APPROVED or ACTIVE before treasury configuration.'; end if;
 if length(trim(coalesce(p_treasury_wallet,'')))<10 then raise exception 'Treasury wallet is invalid.'; end if;
 if p_required_liquidity is null or p_required_liquidity<0 then raise exception 'Required liquidity cannot be negative.'; end if;
 select * into v_c from albukhr_security.contributors where albukhr_user_id=v_p.owner_albukhr_user_id limit 1;
 if not found or v_c.status<>'active' then raise exception 'Active Contributor owner is required.'; end if;
 insert into public.internal_project_treasury(project_id,network,treasury_wallet,required_liquidity,status)
 values(v_p.id,'mainnet',trim(p_treasury_wallet),p_required_liquidity,'active')
 on conflict(project_id) do update set treasury_wallet=excluded.treasury_wallet,required_liquidity=excluded.required_liquidity,status='active',updated_at=now();
 insert into albukhr_security.admin_audit_log(actor_user_id,action,target_user_id,target_table,target_id,success,details,created_at)
 values(v_uid,'contributor_internal_treasury_configured',v_p.owner_albukhr_user_id,'public.internal_project_treasury',v_p.id::text,true,
   jsonb_build_object('project_code',v_p.project_code,'network','mainnet','required_liquidity',p_required_liquidity,'reason',left(trim(coalesce(p_reason,'')),1000)),now());
 return jsonb_build_object('success',true,'authorized',true,'network','mainnet','project_id',v_p.id,'project_code',v_p.project_code,'message','Internal Project treasury configured successfully.');
end;
$f$;

revoke execute on function albukhr_security.get_internal_project_lifecycle_workspace() from public,anon;
revoke execute on function albukhr_security.configure_internal_project_treasury(uuid,text,numeric,text) from public,anon;
grant execute on function albukhr_security.get_internal_project_lifecycle_workspace() to authenticated,postgres;
grant execute on function albukhr_security.configure_internal_project_treasury(uuid,text,numeric,text) to authenticated,postgres;
