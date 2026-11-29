create function albukhr_security.create_internal_contract_term_v2(
 p_project_id uuid,p_term_key text,p_duration_days integer,p_min_stake numeric,p_max_stake numeric default null,
 p_reward_rate numeric default null
)
returns jsonb language plpgsql security definer
set search_path=albukhr_security,public,pg_catalog
as $f$
declare v_uid uuid:=auth.uid(); v_p public.projects%rowtype; v_t public.project_staking_term_versions%rowtype; v_key text:=trim(coalesce(p_term_key,''));
begin
 if v_uid is null then raise exception 'Authenticated session required.'; end if;
 if coalesce(auth.jwt()->>'aal','') <> 'aal2' then raise exception 'AAL2 verification required.'; end if;
 if not exists(select 1 from albukhr_security.admin_users au join albukhr_security.admin_role_assignments ar on ar.user_id=au.user_id where au.user_id=v_uid and au.status::text='active' and ar.active=true and ar.role::text in ('super_admin','approval_admin','finance_admin')) then raise exception 'Internal contract authorization denied.'; end if;
 select * into v_p from public.projects where id=p_project_id and project_type='internal' and network='mainnet' and registration_source='contributor_internal' for update;
 if not found then raise exception 'Contributor Internal Project was not found.'; end if;
 if v_p.status not in ('approved','active') then raise exception 'Internal Project must be APPROVED or ACTIVE before contract configuration.'; end if;
 if v_key='' then raise exception 'Term key is required.'; end if;
 if p_duration_days not in (30,60,90,180,365,430) then raise exception 'Unsupported duration.'; end if;
 if p_min_stake is null or p_min_stake<=0 then raise exception 'Minimum stake must be positive.'; end if;
 if p_max_stake is not null and p_max_stake<p_min_stake then raise exception 'Maximum stake cannot be below minimum stake.'; end if;
 if p_reward_rate is null or p_reward_rate<0 or p_reward_rate>1 then raise exception 'Reward rate must be between 0 and 1.'; end if;
 insert into public.project_staking_term_versions(project_id,project_code,network,term_key,version_number,term_status,duration_days,min_stake,max_stake,reward_model,reward_rate,reward_definition,early_withdrawal_policy,capital_withdrawal_policy,reward_withdrawal_policy,created_by,created_at,updated_at,metadata)
 values(v_p.id,v_p.project_code,'mainnet',v_key,coalesce((select max(version_number)+1 from public.project_staking_term_versions where project_id=v_p.id and network='mainnet' and term_key=v_key),1),'draft',p_duration_days,p_min_stake,p_max_stake,'fixed_rate',p_reward_rate,'{}'::jsonb,'{}'::jsonb,'{}'::jsonb,'{}'::jsonb,v_uid,now(),now(),jsonb_build_object('engine','contributor_internal','contract_version','v2'))
 returning * into v_t;
 return jsonb_build_object('success',true,'authorized',true,'network','mainnet','term_version_id',v_t.id,'term_key',v_t.term_key,'version_number',v_t.version_number,'term_status','draft','message','Internal contract term draft created.');
end;
$f$;
