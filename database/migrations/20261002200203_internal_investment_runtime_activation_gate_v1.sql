
begin;

create table if not exists public.internal_investment_payments (
  id uuid primary key default gen_random_uuid(),
  payment_id text not null,
  project_id uuid not null,
  payer_user_id uuid not null,
  payer_pi_uid text not null,
  network text not null default 'mainnet',
  amount numeric not null,
  recipient_wallet text not null,
  duration_days integer not null,
  pi_status text not null,
  verification_status text not null default 'verified',
  verification_reference text,
  fee_policy_id uuid,
  fee_rate numeric not null default 0,
  fee_amount numeric not null default 0,
  created_at timestamptz not null default now(),
  verified_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  metadata jsonb not null default '{}'::jsonb,
  constraint internal_investment_payments_payment_id_key unique(payment_id),
  constraint internal_investment_payments_project_fk foreign key(project_id) references public.projects(id) on delete restrict,
  constraint internal_investment_payments_user_fk foreign key(payer_user_id) references public.users(id) on delete restrict,
  constraint internal_investment_payments_fee_policy_fk foreign key(fee_policy_id) references public.albukhr_fee_policies(id) on delete restrict,
  constraint internal_investment_payments_amount_ck check(amount>0),
  constraint internal_investment_payments_network_ck check(network='mainnet'),
  constraint internal_investment_payments_duration_ck check(duration_days in (30,60,90,180,365,430)),
  constraint internal_investment_payments_pi_status_ck check(lower(pi_status)='completed'),
  constraint internal_investment_payments_verification_ck check(verification_status in ('verified','rejected')),
  constraint internal_investment_payments_fee_rate_ck check(fee_rate>=0 and fee_rate<=1),
  constraint internal_investment_payments_fee_amount_ck check(fee_amount>=0),
  constraint internal_investment_payments_metadata_ck check(jsonb_typeof(metadata)='object')
);

create index if not exists internal_investment_payments_project_idx
  on public.internal_investment_payments(project_id,created_at desc);

create index if not exists internal_investment_payments_payer_idx
  on public.internal_investment_payments(payer_pi_uid,network,created_at desc);

revoke all on table public.internal_investment_payments from public,anon,authenticated,service_role;
grant select on table public.internal_investment_payments to postgres;

alter table public.stakes
  alter column payment_record_id drop not null;

alter table public.stakes
  add column if not exists internal_investment_payment_id uuid;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname='stakes_internal_investment_payment_id_fkey'
  ) then
    alter table public.stakes
      add constraint stakes_internal_investment_payment_id_fkey
      foreign key(internal_investment_payment_id)
      references public.internal_investment_payments(id)
      on delete restrict;
  end if;
end $$;

create index if not exists stakes_internal_investment_payment_idx
  on public.stakes(internal_investment_payment_id);

create or replace function public.create_internal_stake_from_completed_payment(
  p_project_id uuid,
  p_payment_id text,
  p_payer_pi_uid text,
  p_amount numeric,
  p_recipient_wallet text,
  p_pi_status text,
  p_verification_reference text,
  p_request_id uuid,
  p_duration_days integer,
  p_metadata jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public,pg_catalog
as $function$
declare
  v_now timestamptz:=now();
  v_project public.projects%rowtype;
  v_treasury public.internal_project_treasury%rowtype;
  v_user public.users%rowtype;
  v_term public.project_staking_term_versions%rowtype;
  v_payment public.internal_investment_payments%rowtype;
  v_stake public.stakes%rowtype;
  v_fee public.albukhr_fee_policies%rowtype;
  v_fee_amount numeric;
begin
  if p_project_id is null
     or nullif(trim(coalesce(p_payment_id,'')),'') is null
     or nullif(trim(coalesce(p_payer_pi_uid,'')),'') is null
     or p_amount is null or p_amount<=0
     or nullif(trim(coalesce(p_recipient_wallet,'')),'') is null
     or lower(trim(coalesce(p_pi_status,'')))<>'completed'
  then
    raise exception using errcode='22023',message='Invalid Internal investment payment input.';
  end if;

  if p_duration_days not in (30,60,90,180,365,430) then
    raise exception using errcode='22023',message='Unsupported Internal investment duration.';
  end if;

  select * into v_project
  from public.projects
  where id=p_project_id
  for update;

  if not found then
    raise exception using errcode='P0002',message='Internal Project not found.';
  end if;

  if v_project.network<>'mainnet'
     or v_project.project_type<>'internal'
     or v_project.registration_source<>'contributor_internal'
  then
    raise exception using errcode='42501',message='Project is not an eligible Mainnet Contributor Internal Project.';
  end if;

  if v_project.status<>'active' then
    raise exception using errcode='42501',message='Internal Project is not ACTIVE for investment.';
  end if;

  select * into v_treasury
  from public.internal_project_treasury
  where project_id=v_project.id
    and network='mainnet'
  for update;

  if not found or v_treasury.status not in ('active','locked')
     or nullif(trim(v_treasury.treasury_wallet),'') is null
  then
    raise exception using errcode='42501',message='Internal Project treasury is not configured.';
  end if;

  if v_treasury.treasury_wallet<>trim(p_recipient_wallet) then
    raise exception using errcode='42501',message='Payment recipient does not match Internal Project treasury wallet.';
  end if;

  select * into v_user
  from public.users
  where pi_uid=trim(p_payer_pi_uid)
    and network='mainnet'
  for update;

  if not found then
    raise exception using errcode='P0002',message='Authenticated Pi user is not registered on Mainnet.';
  end if;

  select * into v_term
  from public.project_staking_term_versions tv
  where tv.project_id=v_project.id
    and tv.project_code=v_project.project_code
    and tv.network='mainnet'
    and tv.duration_days=p_duration_days
    and tv.term_status='published'
    and tv.effective_from<=v_now
    and (tv.effective_until is null or tv.effective_until>v_now)
  order by tv.version_number desc
  limit 1;

  if not found then
    raise exception using errcode='42501',message='No published Internal investment term exists for this project and duration.';
  end if;

  if p_amount<v_term.min_stake then
    raise exception using errcode='22023',message='Investment amount is below the Internal Project minimum.';
  end if;

  if v_term.max_stake is not null and p_amount>v_term.max_stake then
    raise exception using errcode='22023',message='Investment amount exceeds the Internal Project maximum.';
  end if;

  if v_term.reward_model<>'fixed_rate' or v_term.reward_rate is null then
    raise exception using errcode='22023',message='Published Internal investment term has no fixed reward rate.';
  end if;

  select * into v_fee
  from public.albukhr_fee_policies fp
  where fp.fee_code='ALBUKHR_GLOBAL_TRANSACTION_FEE'
    and fp.network='mainnet'
    and fp.scope='global'
    and fp.transaction_type='all'
    and fp.status='active'
    and fp.effective_from<=v_now
    and (fp.effective_until is null or fp.effective_until>v_now)
  order by fp.version_number desc
  limit 1;

  if not found then
    raise exception using errcode='42501',message='Active ALBUKHR global transaction fee policy was not found.';
  end if;

  v_fee_amount:=round(p_amount*v_fee.rate,3);

  select * into v_payment
  from public.internal_investment_payments
  where payment_id=trim(p_payment_id)
  for update;

  if found then
    if v_payment.project_id<>p_project_id
       or v_payment.payer_pi_uid<>trim(p_payer_pi_uid)
       or v_payment.amount<>p_amount
       or v_payment.recipient_wallet<>trim(p_recipient_wallet)
       or v_payment.duration_days<>p_duration_days
       or v_payment.network<>'mainnet'
    then
      raise exception using errcode='23505',message='Payment identifier is already bound to different Internal investment data.';
    end if;

    if exists(select 1 from public.stakes s where s.internal_investment_payment_id=v_payment.id) then
      select * into v_stake from public.stakes where internal_investment_payment_id=v_payment.id limit 1;
      return jsonb_build_object(
        'success',true,'idempotent',true,'contract','internal_v1','network','mainnet',
        'payment',to_jsonb(v_payment),'stake',to_jsonb(v_stake)
      );
    end if;
  else
    insert into public.internal_investment_payments(
      payment_id,project_id,payer_user_id,payer_pi_uid,network,amount,recipient_wallet,
      duration_days,pi_status,verification_status,verification_reference,
      fee_policy_id,fee_rate,fee_amount,created_at,verified_at,updated_at,metadata
    )
    values(
      trim(p_payment_id),v_project.id,v_user.id,v_user.pi_uid,'mainnet',p_amount,
      trim(p_recipient_wallet),p_duration_days,lower(trim(p_pi_status)),'verified',
      nullif(trim(coalesce(p_verification_reference,'')),''),v_fee.id,v_fee.rate,v_fee_amount,
      v_now,v_now,v_now,
      coalesce(p_metadata,'{}'::jsonb) || jsonb_build_object(
        'engine','CONTRIBUTOR_INTERNAL_V1',
        'contract_version','internal_v1',
        'project_code',v_project.project_code,
        'term_version_id',v_term.id,
        'term_version',v_term.version_number,
        'global_fee_policy_id',v_fee.id,
        'global_fee_rate',v_fee.rate,
        'global_fee_amount',v_fee_amount
      )
    )
    returning * into v_payment;
  end if;

  if not exists(
    select 1 from public.albukhr_transaction_fee_ledger fl
    where fl.fee_policy_id=v_fee.id
      and fl.source_table='internal_investment_payments'
      and fl.source_ref=v_payment.id::text
  ) then
    insert into public.albukhr_transaction_fee_ledger(
      fee_policy_id,source_table,source_ref,transaction_type,network,payer_user_id,pi_uid,
      gross_amount,fee_rate,fee_amount,currency,status,created_at,metadata
    )
    values(
      v_fee.id,'internal_investment_payments',v_payment.id::text,'investment','mainnet',
      v_user.id,v_user.pi_uid,p_amount,v_fee.rate,v_fee_amount,'PI','accrued',v_now,
      jsonb_build_object(
        'engine','CONTRIBUTOR_INTERNAL_V1',
        'contract_version','internal_v1',
        'project_id',v_project.id,
        'project_code',v_project.project_code,
        'term_version_id',v_term.id,
        'request_id',p_request_id,
        'verification_reference',p_verification_reference
      )
    );
  end if;

  if exists(select 1 from public.stakes s where s.internal_investment_payment_id=v_payment.id) then
    select * into v_stake from public.stakes where internal_investment_payment_id=v_payment.id limit 1;
    return jsonb_build_object(
      'success',true,'idempotent',true,'contract','internal_v1','network','mainnet',
      'payment',to_jsonb(v_payment),'stake',to_jsonb(v_stake)
    );
  end if;

  insert into public.stakes(
    project_id,project_code,user_id,pi_uid,network,amount,duration_days,reward_rate,
    reward_amount,status,payment_record_id,payment_id,start_at,unlock_at,term_version_id,
    contract_snapshot,internal_investment_payment_id
  )
  values(
    v_project.id,v_project.project_code,v_user.id,v_user.pi_uid,'mainnet',p_amount,
    p_duration_days,v_term.reward_rate,round(p_amount*v_term.reward_rate,7),'active',
    null,v_payment.payment_id,coalesce(v_payment.verified_at,v_now),
    coalesce(v_payment.verified_at,v_now)+make_interval(days=>p_duration_days),
    v_term.id,
    jsonb_build_object(
      'contract_version','internal_v1',
      'engine','CONTRIBUTOR_INTERNAL_V1',
      'project_id',v_project.id,
      'project_code',v_project.project_code,
      'project_type','internal',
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
      'global_fee_policy_id',v_fee.id,
      'global_fee_rate',v_fee.rate,
      'global_fee_amount',v_fee_amount,
      'entered_at',coalesce(v_payment.verified_at,v_now)
    ),
    v_payment.id
  )
  returning * into v_stake;

  return jsonb_build_object(
    'success',true,'idempotent',false,'contract','internal_v1','network','mainnet',
    'fee_policy_id',v_fee.id,'fee_rate',v_fee.rate,'fee_amount',v_fee_amount,
    'payment',to_jsonb(v_payment),'stake',to_jsonb(v_stake)
  );
end;
$function$;

revoke execute on function public.create_internal_stake_from_completed_payment(
  uuid,text,text,numeric,text,text,text,uuid,integer,jsonb
) from public,anon,authenticated;
grant execute on function public.create_internal_stake_from_completed_payment(
  uuid,text,text,numeric,text,text,text,uuid,integer,jsonb
) to service_role,postgres;

commit;
