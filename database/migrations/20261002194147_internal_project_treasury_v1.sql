create table if not exists public.internal_project_treasury (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null unique,
  network text not null default 'mainnet',
  treasury_wallet text not null,
  required_liquidity numeric not null default 0,
  verified_liquidity numeric not null default 0,
  status text not null default 'active',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint internal_project_treasury_network_ck check (network='mainnet'),
  constraint internal_project_treasury_required_ck check (required_liquidity >= 0),
  constraint internal_project_treasury_verified_ck check (verified_liquidity >= 0),
  constraint internal_project_treasury_status_ck check (status in ('active','locked','inactive')),
  constraint internal_project_treasury_project_fkey
    foreign key (project_id, network) references public.projects(id, network) on delete restrict
);
create index if not exists internal_project_treasury_project_idx
 on public.internal_project_treasury(project_id, network);
