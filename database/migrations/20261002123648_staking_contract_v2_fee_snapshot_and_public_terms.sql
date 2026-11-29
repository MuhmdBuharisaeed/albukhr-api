
ALTER TABLE public.withdrawal_requests
  ADD COLUMN IF NOT EXISTS fee_policy_id uuid
    REFERENCES public.albukhr_fee_policies(id) ON DELETE RESTRICT;

CREATE INDEX IF NOT EXISTS withdrawal_requests_fee_policy_idx
  ON public.withdrawal_requests(fee_policy_id, network, created_at DESC);

CREATE OR REPLACE FUNCTION public.get_public_core_staking_terms_v2(
  p_project_id uuid,
  p_network text DEFAULT 'mainnet'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public','pg_catalog'
AS $function$
declare
  v_network text := lower(trim(coalesce(p_network,'')));
  v_project public.projects%rowtype;
begin
  if v_network not in ('mainnet','testnet') then
    raise exception using errcode='22023', message='Invalid network.';
  end if;

  select * into v_project
  from public.projects
  where id=p_project_id
    and lower(trim(network))=v_network
    and project_type='core';

  if not found then
    raise exception using errcode='P0002', message='Core project not found for this network.';
  end if;

  return jsonb_build_object(
    'success',true,
    'project_id',v_project.id,
    'project_code',v_project.project_code,
    'project_type',v_project.project_type,
    'network',v_project.network,
    'project_status',v_project.status,
    'terms',coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'term_version_id',tv.id,
          'term_key',tv.term_key,
          'version_number',tv.version_number,
          'duration_days',tv.duration_days,
          'min_stake',tv.min_stake,
          'max_stake',tv.max_stake,
          'reward_model',tv.reward_model,
          'reward_rate',tv.reward_rate,
          'reward_definition',tv.reward_definition,
          'early_withdrawal_policy',tv.early_withdrawal_policy,
          'capital_withdrawal_policy',tv.capital_withdrawal_policy,
          'reward_withdrawal_policy',tv.reward_withdrawal_policy,
          'funding_start_at',tv.funding_start_at,
          'funding_end_at',tv.funding_end_at,
          'disclosure_version',tv.disclosure_version,
          'consent_version',tv.consent_version,
          'effective_from',tv.effective_from,
          'effective_until',tv.effective_until
        )
        order by tv.duration_days,tv.version_number desc
      )
      from (
        select distinct on (duration_days)
          id,term_key,version_number,duration_days,min_stake,max_stake,
          reward_model,reward_rate,reward_definition,
          early_withdrawal_policy,capital_withdrawal_policy,
          reward_withdrawal_policy,funding_start_at,funding_end_at,
          disclosure_version,consent_version,effective_from,effective_until
        from public.project_staking_term_versions
        where project_id=v_project.id
          and network=v_network
          and term_status='published'
          and effective_from <= now()
          and (effective_until is null or effective_until > now())
        order by duration_days,version_number desc
      ) tv
    ),'[]'::jsonb)
  );
end;
$function$;

REVOKE ALL ON FUNCTION public.get_public_core_staking_terms_v2(uuid,text) FROM anon,authenticated;
GRANT EXECUTE ON FUNCTION public.get_public_core_staking_terms_v2(uuid,text) TO anon,authenticated;

CREATE OR REPLACE FUNCTION public.create_my_withdrawal_request(
  p_pi_uid text,
  p_network text,
  p_stake_id uuid,
  p_withdrawal_type text,
  p_requested_amount numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public','pg_catalog'
AS $function$
declare
  v_user_id uuid;
  v_wallet text;
  v_stake public.stakes%rowtype;
  v_fee_policy public.albukhr_fee_policies%rowtype;
  v_fee_rate numeric;
  v_fee_amount numeric;
  v_net_amount numeric;
  v_total_deduction numeric;
  v_request_id uuid;
begin
  if p_network is distinct from 'mainnet' then raise exception 'mainnet_only'; end if;
  if p_pi_uid is null or btrim(p_pi_uid)='' then raise exception 'pi_uid_required'; end if;
  if p_stake_id is null then raise exception 'stake_required'; end if;
  if p_withdrawal_type not in ('reward','capital') then raise exception 'invalid_withdrawal_type'; end if;
  if p_requested_amount is null or p_requested_amount<=0 then raise exception 'requested_amount_invalid'; end if;

  select * into v_fee_policy
  from public.albukhr_fee_policies fp
  where fp.network='mainnet'
    and fp.status='active'
    and fp.transaction_type in (p_withdrawal_type,'all')
    and fp.effective_from <= now()
    and (fp.effective_until is null or fp.effective_until > now())
  order by
    case when fp.transaction_type=p_withdrawal_type then 0 else 1 end,
    fp.version_number desc
  limit 1;

  if not found then raise exception 'fee_policy_unavailable'; end if;
  v_fee_rate:=v_fee_policy.rate;

  v_fee_amount:=round(p_requested_amount*v_fee_rate,3);
  v_net_amount:=p_requested_amount;
  v_total_deduction:=p_requested_amount+v_fee_amount;

  select u.id,u.wallet_address into v_user_id,v_wallet
  from public.users u
  where u.pi_uid=p_pi_uid and u.network='mainnet'
  limit 1;

  if v_user_id is null then raise exception 'user_not_found'; end if;
  if v_wallet is null or btrim(v_wallet)='' then raise exception 'wallet_not_found'; end if;

  select s.* into v_stake
  from public.stakes s
  where s.id=p_stake_id and s.user_id=v_user_id and s.network='mainnet'
  for update;

  if not found then raise exception 'stake_not_found'; end if;
  if v_stake.status not in ('active','matured') then raise exception 'stake_not_withdrawable'; end if;
  if v_stake.unlock_at>now() then raise exception 'stake_not_matured'; end if;

  if exists(
    select 1 from public.withdrawal_requests wr
    where wr.stake_id=v_stake.id
      and wr.withdrawal_type=p_withdrawal_type
      and wr.status in ('pending','approved')
  ) then raise exception 'withdrawal_already_pending_or_approved'; end if;

  if p_withdrawal_type='reward' and v_total_deduction>v_stake.reward_amount then
    raise exception 'requested_amount_plus_fee_exceeds_available_reward';
  end if;

  if p_withdrawal_type='capital' and v_total_deduction>v_stake.amount then
    raise exception 'requested_amount_plus_fee_exceeds_available_capital';
  end if;

  insert into public.withdrawal_requests(
    stake_id,project_id,user_id,pi_uid,project_code,withdrawal_type,
    requested_amount,fee_policy_id,fee_rate,fee_amount,net_amount,
    wallet_address,network,status
  )
  values(
    v_stake.id,v_stake.project_id,v_user_id,p_pi_uid,v_stake.project_code,
    p_withdrawal_type,p_requested_amount,v_fee_policy.id,v_fee_rate,
    v_fee_amount,v_net_amount,v_wallet,'mainnet','pending'
  )
  returning id into v_request_id;

  return jsonb_build_object(
    'success',true,
    'request_id',v_request_id,
    'withdrawal_type',p_withdrawal_type,
    'requested_amount',p_requested_amount,
    'fee_policy_id',v_fee_policy.id,
    'fee_rate',v_fee_rate,
    'fee_amount',v_fee_amount,
    'total_deduction',v_total_deduction,
    'net_amount',v_net_amount,
    'wallet_receive',v_net_amount,
    'wallet_address',v_wallet,
    'status','pending'
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.create_my_withdrawal_request(
  p_pi_uid text,
  p_stake_id uuid,
  p_withdrawal_type text,
  p_requested_amount numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public','pg_catalog'
AS $function$
declare
  v_auth_uid uuid:=auth.uid();
  v_user_id uuid;
  v_wallet text;
  v_stake public.stakes%rowtype;
  v_existing uuid;
  v_available numeric;
  v_fee_policy public.albukhr_fee_policies%rowtype;
  v_fee_rate numeric;
  v_fee_amount numeric;
  v_net_amount numeric;
  v_total_deduction numeric;
  v_request public.withdrawal_requests%rowtype;
begin
  if v_auth_uid is null then raise exception 'Authentication required'; end if;
  if p_pi_uid is null or btrim(p_pi_uid)='' then raise exception 'Pi identity is required'; end if;
  if p_withdrawal_type not in ('reward','capital') then raise exception 'Invalid withdrawal type'; end if;
  if p_requested_amount is null or p_requested_amount<=0 then raise exception 'Requested amount is invalid'; end if;

  select * into v_fee_policy
  from public.albukhr_fee_policies fp
  where fp.network='mainnet'
    and fp.status='active'
    and fp.transaction_type in (p_withdrawal_type,'all')
    and fp.effective_from <= now()
    and (fp.effective_until is null or fp.effective_until > now())
  order by
    case when fp.transaction_type=p_withdrawal_type then 0 else 1 end,
    fp.version_number desc
  limit 1;

  if not found then raise exception 'Fee policy unavailable'; end if;
  v_fee_rate:=v_fee_policy.rate;

  v_fee_amount:=round(p_requested_amount*v_fee_rate,3);
  v_net_amount:=p_requested_amount;
  v_total_deduction:=p_requested_amount+v_fee_amount;

  select u.id,u.wallet_address into v_user_id,v_wallet
  from public.users u
  where u.pi_uid=p_pi_uid and u.network='mainnet';

  if v_user_id is null then raise exception 'Mainnet contributor was not found'; end if;
  if not exists(select 1 from auth.users au where au.id=v_auth_uid) then raise exception 'Authenticated account was not found'; end if;

  select * into v_stake
  from public.stakes s
  where s.id=p_stake_id
    and s.user_id=v_user_id
    and s.pi_uid=p_pi_uid
    and s.network='mainnet'
  for update;

  if not found then raise exception 'Stake was not found for the authenticated contributor'; end if;
  if v_stake.status not in ('active','matured') then raise exception 'Stake is not eligible for withdrawal'; end if;
  if v_stake.unlock_at>now() then raise exception 'Stake is still locked'; end if;
  if v_wallet is null or btrim(v_wallet)='' then raise exception 'A verified Mainnet wallet is required'; end if;

  if p_withdrawal_type='reward' then
    v_available:=v_stake.reward_amount;
  else
    v_available:=v_stake.amount;
  end if;

  if v_total_deduction>v_available then raise exception 'Requested amount plus withdrawal fee exceeds available balance'; end if;

  select wr.id into v_existing
  from public.withdrawal_requests wr
  where wr.stake_id=v_stake.id
    and wr.user_id=v_user_id
    and wr.network='mainnet'
    and wr.withdrawal_type=p_withdrawal_type
    and wr.status in ('pending','approved')
  limit 1;

  if v_existing is not null then raise exception 'An active withdrawal request already exists for this stake and withdrawal type'; end if;

  insert into public.withdrawal_requests(
    stake_id,user_id,pi_uid,project_id,project_code,network,
    withdrawal_type,requested_amount,fee_policy_id,fee_rate,fee_amount,
    net_amount,wallet_address,status
  )
  values(
    v_stake.id,v_user_id,p_pi_uid,v_stake.project_id,v_stake.project_code,
    'mainnet',p_withdrawal_type,p_requested_amount,v_fee_policy.id,v_fee_rate,
    v_fee_amount,v_net_amount,v_wallet,'pending'
  )
  returning * into v_request;

  return jsonb_build_object(
    'success',true,
    'withdrawal_request',jsonb_build_object(
      'id',v_request.id,
      'stake_id',v_request.stake_id,
      'project_id',v_request.project_id,
      'project_code',v_request.project_code,
      'withdrawal_type',v_request.withdrawal_type,
      'requested_amount',v_request.requested_amount,
      'fee_policy_id',v_request.fee_policy_id,
      'fee_rate',v_request.fee_rate,
      'fee_amount',v_request.fee_amount,
      'total_deduction',v_total_deduction,
      'net_amount',v_request.net_amount,
      'wallet_receive',v_request.net_amount,
      'wallet_address',v_request.wallet_address,
      'status',v_request.status,
      'created_at',v_request.created_at
    )
  );
end;
$function$;
