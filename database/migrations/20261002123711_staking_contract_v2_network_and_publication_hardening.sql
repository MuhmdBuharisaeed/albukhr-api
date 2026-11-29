
-- Harden V2 network isolation with composite references.
CREATE UNIQUE INDEX IF NOT EXISTS projects_id_network_unique
  ON public.projects(id, network);

CREATE UNIQUE INDEX IF NOT EXISTS project_staking_term_versions_id_network_unique
  ON public.project_staking_term_versions(id, network);

ALTER TABLE public.project_staking_term_versions
  DROP CONSTRAINT IF EXISTS project_staking_term_versions_project_network_fkey;

ALTER TABLE public.project_staking_term_versions
  ADD CONSTRAINT project_staking_term_versions_project_network_fkey
  FOREIGN KEY (project_id, network)
  REFERENCES public.projects(id, network)
  ON DELETE RESTRICT;

ALTER TABLE public.stakes
  DROP CONSTRAINT IF EXISTS stakes_term_version_network_fkey;

ALTER TABLE public.stakes
  ADD CONSTRAINT stakes_term_version_network_fkey
  FOREIGN KEY (term_version_id, network)
  REFERENCES public.project_staking_term_versions(id, network)
  ON DELETE RESTRICT;

CREATE UNIQUE INDEX IF NOT EXISTS albukhr_fee_policies_id_network_unique
  ON public.albukhr_fee_policies(id, network);

ALTER TABLE public.albukhr_transaction_fee_ledger
  DROP CONSTRAINT IF EXISTS albukhr_transaction_fee_ledger_policy_network_fkey;

ALTER TABLE public.albukhr_transaction_fee_ledger
  ADD CONSTRAINT albukhr_transaction_fee_ledger_policy_network_fkey
  FOREIGN KEY (fee_policy_id, network)
  REFERENCES public.albukhr_fee_policies(id, network)
  ON DELETE RESTRICT;

ALTER TABLE public.withdrawal_requests
  DROP CONSTRAINT IF EXISTS withdrawal_requests_fee_policy_network_fkey;

ALTER TABLE public.withdrawal_requests
  ADD CONSTRAINT withdrawal_requests_fee_policy_network_fkey
  FOREIGN KEY (fee_policy_id, network)
  REFERENCES public.albukhr_fee_policies(id, network)
  ON DELETE RESTRICT;

-- The migrated V2 records represent approved legacy configuration, not a
-- new user-facing publication. Explicit publication remains a later step.
UPDATE public.project_staking_term_versions
SET term_status='approved',
    updated_at=now()
WHERE metadata->>'migration'='staking_contract_schema_v2_foundation';

-- Keep the effective timestamp as historical provenance; publication still
-- requires an explicit term_status transition to published.
