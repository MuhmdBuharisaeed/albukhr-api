
create table public.project_staking_term_versions (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects(id) on delete restrict,
  project_code text not null,
  network text not null,
  term_key text not null,
  version_number integer not null default 1,
  term_status text not null default 'draft',
  duration_days integer not null,
  min_stake numeric not null,
  max_stake numeric,
  reward_model text not null default 'fixed_rate',
  reward_rate numeric,
  reward_definition jsonb not null default '{}'::jsonb,
  early_withdrawal_policy jsonb not null default '{}'::jsonb,
  capital_withdrawal_policy jsonb not null default '{}'::jsonb,
  reward_withdrawal_policy jsonb not null default '{}'::jsonb,
  funding_start_at timestamptz,
  funding_end_at timestamptz,
  disclosure_version text,
  consent_version text,
  effective_from timestamptz,
  effective_until timestamptz,
  created_by uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  metadata jsonb not null default '{}'::jsonb,

  constraint project_staking_term_versions_network_ck
    check (network in ('mainnet','testnet')),
  constraint project_staking_term_versions_project_code_ck
    check (length(trim(project_code)) > 0),
  constraint project_staking_term_versions_term_key_ck
    check (length(trim(term_key)) > 0),
  constraint project_staking_term_versions_version_ck
    check (version_number > 0),
  constraint project_staking_term_versions_status_ck
    check (term_status in ('draft','under_review','approved','published','paused','retired')),
  constraint project_staking_term_versions_duration_ck
    check (duration_days in (30,60,90,180,365,430)),
  constraint project_staking_term_versions_min_stake_ck
    check (min_stake > 0),
  constraint project_staking_term_versions_max_stake_ck
    check (max_stake is null or max_stake >= min_stake),
  constraint project_staking_term_versions_reward_model_ck
    check (reward_model in ('fixed_rate','fixed_amount','custom')),
  constraint project_staking_term_versions_reward_rate_ck
    check (reward_rate is null or (reward_rate >= 0 and reward_rate <= 1)),
  constraint project_staking_term_versions_effective_period_ck
    check (effective_until is null or effective_from is null or effective_until > effective_from),
  constraint project_staking_term_versions_funding_period_ck
    check (funding_end_at is null or funding_start_at is null or funding_end_at > funding_start_at),
  constraint project_staking_term_versions_published_ready_ck
    check (term_status <> 'published' or effective_from is not null),
  constraint project_staking_term_versions_reward_definition_object_ck
    check (jsonb_typeof(reward_definition) = 'object'),
  constraint project_staking_term_versions_early_policy_object_ck
    check (jsonb_typeof(early_withdrawal_policy) = 'object'),
  constraint project_staking_term_versions_capital_policy_object_ck
    check (jsonb_typeof(capital_withdrawal_policy) = 'object'),
  constraint project_staking_term_versions_reward_policy_object_ck
    check (jsonb_typeof(reward_withdrawal_policy) = 'object'),
  constraint project_staking_term_versions_metadata_object_ck
    check (jsonb_typeof(metadata) = 'object'),
  constraint project_staking_term_versions_unique
    unique (project_id, network, term_key, version_number)
);

create index project_staking_term_versions_project_idx
  on public.project_staking_term_versions(project_id, network, term_status);

create index project_staking_term_versions_lookup_idx
  on public.project_staking_term_versions(project_code, network, duration_days, term_status);

create index project_staking_term_versions_effective_idx
  on public.project_staking_term_versions(network, term_status, effective_from);

create table public.project_staking_term_legacy_map (
  legacy_term_id uuid primary key references public.project_staking_terms(id) on delete restrict,
  term_version_id uuid not null unique references public.project_staking_term_versions(id) on delete restrict,
  mapping_status text not null default 'active',
  mapped_at timestamptz not null default now(),
  metadata jsonb not null default '{}'::jsonb,

  constraint project_staking_term_legacy_map_status_ck
    check (mapping_status in ('active','retired')),
  constraint project_staking_term_legacy_map_metadata_object_ck
    check (jsonb_typeof(metadata) = 'object')
);

create index project_staking_term_legacy_map_version_idx
  on public.project_staking_term_legacy_map(term_version_id, mapping_status);

create table public.albukhr_fee_policies (
  id uuid primary key default gen_random_uuid(),
  fee_code text not null,
  network text not null,
  scope text not null default 'global',
  transaction_type text not null default 'all',
  version_number integer not null default 1,
  rate numeric not null,
  calculation_method text not null default 'percentage_of_gross',
  status text not null default 'draft',
  effective_from timestamptz,
  effective_until timestamptz,
  created_by uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  metadata jsonb not null default '{}'::jsonb,

  constraint albukhr_fee_policies_fee_code_ck
    check (length(trim(fee_code)) > 0),
  constraint albukhr_fee_policies_network_ck
    check (network in ('mainnet','testnet')),
  constraint albukhr_fee_policies_scope_ck
    check (scope = 'global'),
  constraint albukhr_fee_policies_transaction_type_ck
    check (length(trim(transaction_type)) > 0),
  constraint albukhr_fee_policies_version_ck
    check (version_number > 0),
  constraint albukhr_fee_policies_rate_ck
    check (rate >= 0 and rate <= 1),
  constraint albukhr_fee_policies_calculation_ck
    check (calculation_method in ('percentage_of_gross')),
  constraint albukhr_fee_policies_status_ck
    check (status in ('draft','active','retired')),
  constraint albukhr_fee_policies_effective_period_ck
    check (effective_until is null or effective_from is null or effective_until > effective_from),
  constraint albukhr_fee_policies_active_ready_ck
    check (status <> 'active' or effective_from is not null),
  constraint albukhr_fee_policies_metadata_object_ck
    check (jsonb_typeof(metadata) = 'object'),
  constraint albukhr_fee_policies_unique
    unique (fee_code, network, transaction_type, version_number)
);

create unique index albukhr_fee_policies_one_active_idx
  on public.albukhr_fee_policies(network, transaction_type)
  where status = 'active';

create index albukhr_fee_policies_lookup_idx
  on public.albukhr_fee_policies(network, transaction_type, status, effective_from);

create table public.albukhr_transaction_fee_ledger (
  id uuid primary key default gen_random_uuid(),
  fee_policy_id uuid not null references public.albukhr_fee_policies(id) on delete restrict,
  source_table text not null,
  source_ref text not null,
  transaction_type text not null,
  network text not null,
  payer_user_id uuid,
  pi_uid text,
  gross_amount numeric not null,
  fee_rate numeric not null,
  fee_amount numeric not null,
  currency text not null default 'PI',
  status text not null default 'accrued',
  created_at timestamptz not null default now(),
  settled_at timestamptz,
  metadata jsonb not null default '{}'::jsonb,

  constraint albukhr_transaction_fee_ledger_source_ck
    check (length(trim(source_table)) > 0 and length(trim(source_ref)) > 0),
  constraint albukhr_transaction_fee_ledger_transaction_type_ck
    check (length(trim(transaction_type)) > 0),
  constraint albukhr_transaction_fee_ledger_network_ck
    check (network in ('mainnet','testnet')),
  constraint albukhr_transaction_fee_ledger_gross_ck
    check (gross_amount > 0),
  constraint albukhr_transaction_fee_ledger_rate_ck
    check (fee_rate >= 0 and fee_rate <= 1),
  constraint albukhr_transaction_fee_ledger_amount_ck
    check (fee_amount >= 0 and fee_amount <= gross_amount),
  constraint albukhr_transaction_fee_ledger_currency_ck
    check (currency = 'PI'),
  constraint albukhr_transaction_fee_ledger_status_ck
    check (status in ('accrued','settled','reversed')),
  constraint albukhr_transaction_fee_ledger_settled_ck
    check (status <> 'settled' or settled_at is not null),
  constraint albukhr_transaction_fee_ledger_metadata_object_ck
    check (jsonb_typeof(metadata) = 'object'),
  constraint albukhr_transaction_fee_ledger_source_unique
    unique (fee_policy_id, source_table, source_ref)
);

create index albukhr_transaction_fee_ledger_source_idx
  on public.albukhr_transaction_fee_ledger(source_table, source_ref);

create index albukhr_transaction_fee_ledger_payer_idx
  on public.albukhr_transaction_fee_ledger(payer_user_id, network, created_at desc);

create index albukhr_transaction_fee_ledger_network_idx
  on public.albukhr_transaction_fee_ledger(network, transaction_type, created_at desc);

alter table public.stakes
  add column term_version_id uuid references public.project_staking_term_versions(id) on delete restrict,
  add column contract_snapshot jsonb;

alter table public.stakes
  add constraint stakes_contract_snapshot_object_ck
    check (contract_snapshot is null or jsonb_typeof(contract_snapshot) = 'object');

create index stakes_term_version_idx
  on public.stakes(term_version_id, network, created_at desc);

alter table public.project_staking_term_versions enable row level security;
alter table public.project_staking_term_legacy_map enable row level security;
alter table public.albukhr_fee_policies enable row level security;
alter table public.albukhr_transaction_fee_ledger enable row level security;

revoke all on table public.project_staking_term_versions from anon, authenticated;
revoke all on table public.project_staking_term_legacy_map from anon, authenticated;
revoke all on table public.albukhr_fee_policies from anon, authenticated;
revoke all on table public.albukhr_transaction_fee_ledger from anon, authenticated;
