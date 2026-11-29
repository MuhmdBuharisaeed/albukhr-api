
CREATE OR REPLACE FUNCTION albukhr_security.get_core_staking_contract_workspace()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'albukhr_security','public','pg_catalog'
AS $function$
declare
  v_user_id uuid := auth.uid();
begin
  if v_user_id is null then raise exception 'Authenticated session required'; end if;
  if coalesce(auth.jwt()->>'aal','') <> 'aal2' then raise exception 'AAL2 verification required'; end if;

  if not exists (
    select 1
    from albukhr_security.admin_users au
    join albukhr_security.admin_role_assignments ara on ara.user_id=au.user_id
    where au.user_id=v_user_id
      and au.status='active'
      and ara.active=true
      and ara.role in ('super_admin','approval_admin','finance_admin')
  ) then
    raise exception 'Staking contract workspace authorization denied';
  end if;

  return jsonb_build_object(
    'success',true,
    'network','mainnet',
    'contract_version','v2',
    'global_fee_policy',(
      select jsonb_build_object(
        'id',fp.id,
        'fee_code',fp.fee_code,
        'transaction_type',fp.transaction_type,
        'rate',fp.rate,
        'calculation_method',fp.calculation_method,
        'version_number',fp.version_number,
        'status',fp.status,
        'effective_from',fp.effective_from,
        'effective_until',fp.effective_until
      )
      from public.albukhr_fee_policies fp
      where fp.network='mainnet'
        and fp.fee_code='ALBUKHR_GLOBAL_TRANSACTION_FEE'
        and fp.transaction_type='all'
        and fp.status='active'
        and fp.effective_from <= now()
        and (fp.effective_until is null or fp.effective_until > now())
      order by fp.version_number desc
      limit 1
    ),
    'projects',coalesce((
      select jsonb_agg(to_jsonb(x) order by x.core_slot)
      from (
        select
          p.id AS project_id,
          p.project_code,
          p.name,
          p.core_slot,
          p.status AS project_status,
          t.status AS treasury_status,
          t.required_liquidity,
          t.verified_liquidity,
          count(tv.id) FILTER (WHERE tv.term_status='approved') AS approved_terms,
          count(tv.id) FILTER (
            WHERE tv.term_status='published'
              AND tv.effective_from <= now()
              AND (tv.effective_until IS NULL OR tv.effective_until > now())
          ) AS published_terms,
          coalesce((
            select jsonb_agg(jsonb_build_object(
              'id',tv2.id,
              'term_key',tv2.term_key,
              'version_number',tv2.version_number,
              'duration_days',tv2.duration_days,
              'min_stake',tv2.min_stake,
              'max_stake',tv2.max_stake,
              'reward_model',tv2.reward_model,
              'reward_rate',tv2.reward_rate,
              'term_status',tv2.term_status,
              'disclosure_version',tv2.disclosure_version,
              'consent_version',tv2.consent_version,
              'effective_from',tv2.effective_from,
              'effective_until',tv2.effective_until
            ) order by tv2.duration_days,tv2.version_number)
            from public.project_staking_term_versions tv2
            where tv2.project_id=p.id and tv2.network='mainnet'
          ),'[]'::jsonb) AS terms
        from public.projects p
        left join public.project_treasury t on t.project_id=p.id
        left join public.project_staking_term_versions tv
          on tv.project_id=p.id and tv.network='mainnet'
        where p.network='mainnet' and p.project_type='core'
        group by p.id,p.project_code,p.name,p.core_slot,p.status,
                 t.status,t.required_liquidity,t.verified_liquidity
      ) x
    ),'[]'::jsonb)
  );
end;
$function$;

REVOKE ALL ON FUNCTION albukhr_security.get_core_staking_contract_workspace() FROM public,anon;
GRANT EXECUTE ON FUNCTION albukhr_security.get_core_staking_contract_workspace() TO authenticated,postgres;
