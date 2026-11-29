
CREATE OR REPLACE FUNCTION albukhr_security.get_core_project_lifecycle_workspace()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'albukhr_security', 'public', 'pg_catalog'
AS $function$
declare
  v_user_id uuid := auth.uid();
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
      on ara.user_id = au.user_id
    where au.user_id = v_user_id
      and au.status = 'active'
      and ara.active = true
      and ara.role in ('super_admin','approval_admin','finance_admin')
  ) then
    raise exception 'Core Project lifecycle authorization denied';
  end if;

  return jsonb_build_object(
    'authorized', true,
    'network', 'mainnet',
    'project_type', 'core',
    'term_contract', 'staking_v2',
    'records', coalesce((
      select jsonb_agg(to_jsonb(x) order by x.core_slot nulls last, x.name)
      from (
        select
          p.id as project_id,
          p.project_code,
          p.slug,
          p.name,
          p.description,
          p.project_type,
          p.core_slot,
          p.network,
          p.status,
          p.logo_url,
          p.logo_path,
          p.created_at,
          p.updated_at,
          t.id as treasury_id,
          t.treasury_wallet,
          t.required_liquidity,
          t.verified_liquidity,
          t.status as treasury_status,
          coalesce(st.active_term_count,0) as active_staking_term_count,
          coalesce(st.total_term_count,0) as total_staking_term_count,
          coalesce(st.term_durations,'[]'::jsonb) as active_staking_terms,
          (
            p.status in ('approved','active')
            and t.id is not null
            and t.network = 'mainnet'
            and t.status in ('active','locked')
            and nullif(btrim(t.treasury_wallet),'') is not null
            and t.required_liquidity > 0
          ) as treasury_ready,
          (
            t.id is not null
            and t.verified_liquidity >= t.required_liquidity
          ) as liquidity_ready,
          (
            coalesce(st.active_term_count,0) > 0
          ) as staking_terms_ready,
          (
            p.status = 'approved'
            and t.id is not null
            and t.network = 'mainnet'
            and t.status in ('active','locked')
            and nullif(btrim(t.treasury_wallet),'') is not null
            and t.required_liquidity > 0
            and t.verified_liquidity >= t.required_liquidity
            and coalesce(st.active_term_count,0) > 0
          ) as activation_ready
        from public.projects p
        left join public.project_treasury t
          on t.project_id = p.id
        left join lateral (
          select
            count(*) filter (
              where term_status = 'published'
                and effective_from <= now()
                and (effective_until is null or effective_until > now())
            ) as active_term_count,
            count(*) as total_term_count,
            coalesce(
              jsonb_agg(
                jsonb_build_object(
                  'term_version_id', id,
                  'term_key', term_key,
                  'version_number', version_number,
                  'duration_days', duration_days,
                  'min_stake', min_stake,
                  'max_stake', max_stake,
                  'reward_model', reward_model,
                  'reward_rate', reward_rate,
                  'term_status', term_status
                )
                order by duration_days, version_number
              ) filter (
                where term_status = 'published'
                  and effective_from <= now()
                  and (effective_until is null or effective_until > now())
              ),
              '[]'::jsonb
            ) as term_durations
          from public.project_staking_term_versions
          where project_id = p.id
            and network = 'mainnet'
        ) st on true
        where p.network = 'mainnet'
          and p.project_type = 'core'
          and p.core_slot between 1 and 7
      ) x
    ), '[]'::jsonb)
  );
end;
$function$;

CREATE OR REPLACE FUNCTION albukhr_security.activate_core_project(
  p_project_id uuid,
  p_reason text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'albukhr_security', 'public', 'pg_catalog'
AS $function$
declare
  v_user_id uuid := auth.uid();
  v_project public.projects%rowtype;
  v_treasury public.project_treasury%rowtype;
  v_reason text := nullif(left(trim(coalesce(p_reason,'')),1000),'');
  v_request_id uuid := gen_random_uuid();
  v_term_count integer;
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
      on ara.user_id = au.user_id
    where au.user_id=v_user_id
      and au.status='active'
      and ara.active=true
      and ara.role in ('super_admin','finance_admin','approval_admin')
  ) then
    raise exception 'Core Project activation authorization denied';
  end if;

  select * into v_project
  from public.projects
  where id=p_project_id
  for update;

  if not found then
    raise exception 'Core project not found';
  end if;

  if v_project.network <> 'mainnet'
     or v_project.project_type <> 'core'
     or v_project.core_slot not between 1 and 7
  then
    raise exception 'Only a valid Mainnet Core Project may be activated';
  end if;

  if v_project.status <> 'approved' then
    raise exception 'Only APPROVED Core Projects can be activated';
  end if;

  select * into v_treasury
  from public.project_treasury
  where project_id=p_project_id
  for update;

  if not found
     or v_treasury.network <> 'mainnet'
     or v_treasury.status not in ('active','locked')
  then
    raise exception 'Project treasury is not configured and active';
  end if;

  if nullif(btrim(v_treasury.treasury_wallet),'') is null
     or v_treasury.required_liquidity is null
  then
    raise exception 'Treasury configuration is incomplete';
  end if;

  if coalesce(v_treasury.verified_liquidity,0) < v_treasury.required_liquidity then
    raise exception 'Required liquidity has not been verified';
  end if;

  select count(*) into v_term_count
  from public.project_staking_term_versions tv
  where tv.project_id = v_project.id
    and tv.project_code = v_project.project_code
    and tv.network = 'mainnet'
    and tv.term_status = 'published'
    and tv.effective_from <= now()
    and (tv.effective_until is null or tv.effective_until > now());

  if coalesce(v_term_count,0) = 0 then
    raise exception 'No published staking term exists for this exact Mainnet Core Project';
  end if;

  update public.projects
  set status='active', updated_at=now()
  where id=v_project.id
    and status='approved';

  insert into albukhr_security.admin_audit_log(
    actor_user_id,action,target_table,target_id,request_id,success,details
  )
  values(
    v_user_id,'activate_core_project','public.projects',v_project.id::text,
    v_request_id,true,
    jsonb_build_object(
      'project_id',v_project.id,
      'project_code',v_project.project_code,
      'core_slot',v_project.core_slot,
      'network','mainnet',
      'previous_status','approved',
      'new_status','active',
      'verified_liquidity',v_treasury.verified_liquidity,
      'required_liquidity',v_treasury.required_liquidity,
      'staking_terms_ready',true,
      'staking_contract','v2',
      'published_term_count',v_term_count,
      'reason',v_reason
    )
  );

  return jsonb_build_object(
    'success',true,
    'project_id',v_project.id,
    'project_code',v_project.project_code,
    'previous_status','approved',
    'status','active',
    'verified_liquidity',v_treasury.verified_liquidity,
    'required_liquidity',v_treasury.required_liquidity,
    'published_term_count',v_term_count,
    'contract','v2',
    'request_id',v_request_id
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.settle_project_liquidity_payment(
  p_project_id uuid,
  p_payment_id text,
  p_payer_pi_uid text,
  p_amount numeric,
  p_recipient_wallet text,
  p_pi_status text,
  p_verification_reference text DEFAULT NULL::text,
  p_request_id uuid DEFAULT NULL::uuid,
  p_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $function$
declare
    v_project public.projects%rowtype;
    v_treasury public.project_treasury%rowtype;
    v_existing public.project_liquidity_payments%rowtype;
    v_payment public.project_liquidity_payments%rowtype;
    v_balance numeric(30,9);
    v_new_status text;
    v_now timestamptz := now();
begin
    if p_project_id is null
       or nullif(btrim(coalesce(p_payment_id, '')), '') is null
       or nullif(btrim(coalesce(p_payer_pi_uid, '')), '') is null
       or p_amount is null
       or p_amount <= 0
       or nullif(btrim(coalesce(p_recipient_wallet, '')), '') is null
       or lower(btrim(coalesce(p_pi_status, ''))) <> 'completed'
    then
        raise exception using errcode = '22023', message = 'Invalid verified liquidity payment input';
    end if;

    select * into v_project
    from public.projects
    where id = p_project_id
    for update;

    if not found then
        raise exception using errcode = 'P0002', message = 'Project not found';
    end if;

    if lower(v_project.network) <> 'mainnet'
       or lower(v_project.project_type) <> 'core'
       or v_project.core_slot is null
       or v_project.core_slot < 1
       or v_project.core_slot > 7
    then
        raise exception using errcode = '42501', message = 'Project is not an eligible Mainnet Core Project';
    end if;

    if lower(v_project.status) not in ('approved', 'active') then
        raise exception using errcode = '42501', message = 'Project is not eligible for liquidity settlement';
    end if;

    select * into v_treasury
    from public.project_treasury
    where project_id = p_project_id
    for update;

    if not found then
        raise exception using errcode = 'P0002', message = 'Project treasury is not configured';
    end if;

    if lower(v_treasury.network) <> 'mainnet'
       or v_treasury.status not in ('active','locked')
    then
        raise exception using errcode = '42501', message = 'Project treasury is not active';
    end if;

    if v_treasury.treasury_wallet <> p_recipient_wallet then
        raise exception using errcode = '42501', message = 'Payment recipient does not match project treasury wallet';
    end if;

    select * into v_existing
    from public.project_liquidity_payments
    where payment_id = btrim(p_payment_id)
    for update;

    if found then
        if v_existing.project_id <> p_project_id
           or v_existing.payer_pi_uid <> btrim(p_payer_pi_uid)
           or v_existing.amount <> p_amount
           or v_existing.recipient_wallet <> p_recipient_wallet
           or lower(v_existing.network) <> 'mainnet'
           or lower(v_existing.action) <> 'add_liquidity'
        then
            raise exception using errcode = '23505', message = 'Payment identifier is already bound to different payment data';
        end if;

        return jsonb_build_object(
            'success', true,
            'idempotent', true,
            'payment_id', v_existing.payment_id,
            'project_id', v_existing.project_id,
            'project_status', v_project.status,
            'verified_liquidity', v_treasury.verified_liquidity
        );
    end if;

    insert into public.project_liquidity_payments (
        payment_id, project_id, payer_pi_uid, amount, recipient_wallet,
        network, action, pi_status, verification_status, verified_at,
        verification_reference, metadata, created_at, updated_at
    ) values (
        btrim(p_payment_id), p_project_id, btrim(p_payer_pi_uid), p_amount,
        p_recipient_wallet, 'mainnet', 'add_liquidity', lower(btrim(p_pi_status)),
        'verified', v_now, nullif(btrim(coalesce(p_verification_reference, '')), ''),
        coalesce(p_metadata, '{}'::jsonb) || jsonb_build_object('contract','staking_v2'),
        v_now, v_now
    ) returning * into v_payment;

    v_balance := v_treasury.verified_liquidity + p_amount;

    update public.project_treasury
    set verified_liquidity = v_balance, updated_at = v_now
    where id = v_treasury.id;

    insert into public.project_treasury_transactions (
        project_id, payment_id, transaction_type, amount, balance_after,
        reference, metadata, created_at
    ) values (
        p_project_id, v_payment.id, 'credit', p_amount, v_balance,
        'PI_LIQUIDITY:' || btrim(p_payment_id), coalesce(p_metadata, '{}'::jsonb), v_now
    );

    v_new_status := v_project.status;

    if lower(v_project.status) = 'approved'
       and v_balance >= v_treasury.required_liquidity
       and exists (
         select 1
         from public.project_staking_term_versions tv
         where tv.project_id = v_project.id
           and tv.project_code = v_project.project_code
           and tv.network = 'mainnet'
           and tv.term_status = 'published'
           and tv.effective_from <= v_now
           and (tv.effective_until is null or tv.effective_until > v_now)
       )
    then
        update public.projects
        set status = 'active', updated_at = v_now
        where id = p_project_id
          and status = v_project.status;

        v_new_status := 'active';
    end if;

    insert into albukhr_security.admin_audit_log (
        actor_user_id, action, target_table, target_id, request_id,
        success, details, created_at
    ) values (
        null, 'project_liquidity_settled', 'public.project_liquidity_payments',
        v_payment.id::text, p_request_id, true,
        jsonb_build_object(
            'project_id', p_project_id,
            'project_code', v_project.project_code,
            'payment_id', btrim(p_payment_id),
            'amount', p_amount,
            'verified_liquidity', v_balance,
            'required_liquidity', v_treasury.required_liquidity,
            'previous_project_status', v_project.status,
            'new_project_status', v_new_status,
            'verification_reference', p_verification_reference,
            'staking_terms_required_for_activation', true,
            'staking_contract','v2'
        ),
        v_now
    );

    return jsonb_build_object(
        'success', true,
        'idempotent', false,
        'payment_id', btrim(p_payment_id),
        'project_id', p_project_id,
        'project_code', v_project.project_code,
        'project_status', v_new_status,
        'previous_project_status', v_project.status,
        'amount', p_amount,
        'verified_liquidity', v_balance,
        'required_liquidity', v_treasury.required_liquidity,
        'contract','v2'
    );
end;
$function$;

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
SET search_path TO 'public', 'pg_catalog'
AS $function$
declare
  v_settlement jsonb;
  v_payment public.project_liquidity_payments%rowtype;
  v_project public.projects%rowtype;
  v_user public.users%rowtype;
  v_term public.project_staking_term_versions%rowtype;
  v_stake public.stakes%rowtype;
  v_start timestamptz;
  v_unlock timestamptz;
begin
  if p_project_id is null
     or nullif(trim(p_payment_id),'') is null
     or nullif(trim(p_payer_pi_uid),'') is null then
    raise exception using errcode='22023', message='Required stake payment identity is missing.';
  end if;

  if p_amount is null or p_amount <= 0 then
    raise exception using errcode='22023', message='Stake amount must be positive.';
  end if;

  select * into v_project
  from public.projects
  where id=p_project_id
  for update;

  if not found then
    raise exception using errcode='P0002', message='Project not found.';
  end if;

  if v_project.network <> 'mainnet' or v_project.project_type <> 'core' then
    raise exception using errcode='42501', message='Only Mainnet Core Projects can accept stakes.';
  end if;

  if v_project.core_slot is null or v_project.core_slot < 1 or v_project.core_slot > 7 then
    raise exception using errcode='42501', message='Project Core Slot is invalid.';
  end if;

  if v_project.status <> 'active' then
    raise exception using errcode='42501', message='Project is not ACTIVE for investment.';
  end if;

  select * into v_term
  from public.project_staking_term_versions tv
  where tv.project_id = v_project.id
    and tv.project_code = v_project.project_code
    and tv.network = 'mainnet'
    and tv.duration_days = p_duration_days
    and tv.term_status = 'published'
    and tv.effective_from <= now()
    and (tv.effective_until is null or tv.effective_until > now())
  order by tv.version_number desc
  limit 1;

  if not found then
    raise exception using errcode='42501', message='No published staking term exists for this project and duration.';
  end if;

  if p_amount < v_term.min_stake then
    raise exception using errcode='22023', message='Stake amount is below the project minimum.';
  end if;

  if v_term.max_stake is not null and p_amount > v_term.max_stake then
    raise exception using errcode='22023', message='Stake amount exceeds the project maximum.';
  end if;

  if v_term.reward_model = 'fixed_rate' and v_term.reward_rate is null then
    raise exception using errcode='22023', message='Published staking term has no reward rate.';
  end if;

  select * into v_user
  from public.users
  where pi_uid=trim(p_payer_pi_uid) and network='mainnet'
  for update;

  if not found then
    raise exception using errcode='P0002', message='Authenticated Pi user is not registered on Mainnet.';
  end if;

  v_settlement := public.settle_project_liquidity_payment(
    p_project_id,p_payment_id,p_payer_pi_uid,p_amount,p_recipient_wallet,p_pi_status,
    p_verification_reference,p_request_id,
    coalesce(p_metadata,'{}'::jsonb) ||
    jsonb_build_object(
      'duration_days',p_duration_days,
      'stake_contract','v2',
      'term_version_id',v_term.id,
      'term_version',v_term.version_number
    )
  );

  select * into v_payment
  from public.project_liquidity_payments
  where payment_id=trim(p_payment_id)
  for update;

  if not found or v_payment.verification_status <> 'verified' then
    raise exception using errcode='P0002', message='Verified payment record was not found after settlement.';
  end if;

  if v_payment.project_id <> p_project_id
     or v_payment.payer_pi_uid <> trim(p_payer_pi_uid)
     or v_payment.amount <> p_amount then
    raise exception using errcode='42501', message='Settled payment does not match the requested stake.';
  end if;

  if exists (select 1 from public.stakes where payment_record_id=v_payment.id) then
    select * into v_stake from public.stakes where payment_record_id=v_payment.id;
    return jsonb_build_object(
      'success',true,
      'idempotent',true,
      'contract','v2',
      'stake',to_jsonb(v_stake),
      'settlement',v_settlement
    );
  end if;

  v_start := coalesce(v_payment.verified_at, now());
  v_unlock := v_start + make_interval(days => p_duration_days);

  insert into public.stakes(
    project_id,project_code,user_id,pi_uid,network,amount,duration_days,
    reward_rate,reward_amount,status,payment_record_id,payment_id,start_at,unlock_at,
    term_version_id,contract_snapshot
  ) values (
    v_project.id,v_project.project_code,v_user.id,v_user.pi_uid,'mainnet',
    p_amount,p_duration_days,
    case when v_term.reward_model='fixed_rate' then v_term.reward_rate else 0 end,
    case when v_term.reward_model='fixed_rate'
      then round(p_amount*v_term.reward_rate,7)
      else 0
    end,
    'active',v_payment.id,v_payment.payment_id,v_start,v_unlock,
    v_term.id,
    jsonb_build_object(
      'contract_version','v2',
      'project_id',v_project.id,
      'project_code',v_project.project_code,
      'project_type',v_project.project_type,
      'network','mainnet',
      'term_version_id',v_term.id,
      'term_key',v_term.term_key,
      'term_version',v_term.version_number,
      'duration_days',v_term.duration_days,
      'min_stake',v_term.min_stake,
      'max_stake',v_term.max_stake,
      'reward_model',v_term.reward_model,
      'reward_rate',v_term.reward_rate,
      'reward_definition',v_term.reward_definition,
      'early_withdrawal_policy',v_term.early_withdrawal_policy,
      'capital_withdrawal_policy',v_term.capital_withdrawal_policy,
      'reward_withdrawal_policy',v_term.reward_withdrawal_policy,
      'disclosure_version',v_term.disclosure_version,
      'consent_version',v_term.consent_version,
      'effective_from',v_term.effective_from,
      'effective_until',v_term.effective_until,
      'entered_at',v_start
    )
  ) returning * into v_stake;

  return jsonb_build_object(
    'success',true,
    'idempotent',false,
    'contract','v2',
    'term_version_id',v_term.id,
    'stake',to_jsonb(v_stake),
    'settlement',v_settlement
  );
end;
$function$;
