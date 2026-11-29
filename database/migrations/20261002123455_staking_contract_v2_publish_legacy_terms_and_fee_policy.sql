
-- Canonical v1 publication of the existing 21 staking-term configurations.
-- This does NOT alter or delete legacy project_staking_terms rows.

INSERT INTO public.project_staking_term_versions (
  project_id,
  project_code,
  network,
  term_key,
  version_number,
  term_status,
  duration_days,
  min_stake,
  max_stake,
  reward_model,
  reward_rate,
  reward_definition,
  early_withdrawal_policy,
  capital_withdrawal_policy,
  reward_withdrawal_policy,
  funding_start_at,
  funding_end_at,
  disclosure_version,
  consent_version,
  effective_from,
  effective_until,
  metadata
)
SELECT
  p.id,
  p.project_code,
  p.network,
  'D' || st.duration_days::text,
  1,
  'published',
  st.duration_days,
  st.min_stake,
  NULL,
  'fixed_rate',
  st.reward_rate,
  jsonb_build_object(
    'model','fixed_rate',
    'rate',st.reward_rate
  ),
  jsonb_build_object(
    'mode','maturity_only',
    'source','legacy_withdrawal_contract'
  ),
  jsonb_build_object(
    'eligibility','matured',
    'partial_withdrawal',true,
    'source','legacy_withdrawal_contract'
  ),
  jsonb_build_object(
    'eligibility','matured',
    'partial_withdrawal',true,
    'source','legacy_withdrawal_contract'
  ),
  NULL,
  NULL,
  NULL,
  NULL,
  st.created_at,
  NULL,
  jsonb_build_object(
    'migration','staking_contract_schema_v2_foundation',
    'source_table','public.project_staking_terms',
    'legacy_term_id',st.id,
    'legacy_project_code',st.project_code,
    'canonicalized_project_code',p.project_code
  )
FROM public.project_staking_terms st
JOIN public.projects p
  ON p.network = st.network
 AND (
   lower(trim(p.project_code)) = lower(trim(st.project_code))
   OR (
     lower(trim(split_part(st.project_code,'-',1))) =
     lower(trim(split_part(p.project_code,'-',1)))
   )
 )
WHERE st.network='mainnet'
  AND st.active=true
ON CONFLICT (project_id, network, term_key, version_number)
DO NOTHING;

INSERT INTO public.project_staking_term_legacy_map (
  legacy_term_id,
  term_version_id,
  mapping_status,
  metadata
)
SELECT
  st.id,
  tv.id,
  'active',
  jsonb_build_object(
    'migration','staking_contract_schema_v2_foundation',
    'legacy_project_code',st.project_code,
    'canonical_project_code',tv.project_code,
    'duration_days',st.duration_days
  )
FROM public.project_staking_terms st
JOIN public.project_staking_term_versions tv
  ON tv.project_id = (
    SELECT p.id
    FROM public.projects p
    WHERE p.network=st.network
      AND (
        lower(trim(p.project_code)) = lower(trim(st.project_code))
        OR (
          lower(trim(split_part(st.project_code,'-',1))) =
          lower(trim(split_part(p.project_code,'-',1)))
        )
      )
    ORDER BY
      CASE
        WHEN lower(trim(p.project_code)) = lower(trim(st.project_code)) THEN 0
        ELSE 1
      END,
      p.created_at
    LIMIT 1
  )
 AND tv.network=st.network
 AND tv.duration_days=st.duration_days
 AND tv.version_number=1
 AND tv.term_key='D' || st.duration_days::text
WHERE st.network='mainnet'
  AND st.active=true
ON CONFLICT (legacy_term_id)
DO UPDATE SET
  term_version_id=EXCLUDED.term_version_id,
  mapping_status='active',
  mapped_at=now(),
  metadata=EXCLUDED.metadata;

-- The official ALBUKHR 1% transaction fee is represented as a
-- global policy. Existing transaction behavior is not rewritten here.
INSERT INTO public.albukhr_fee_policies (
  fee_code,
  network,
  scope,
  transaction_type,
  version_number,
  rate,
  calculation_method,
  status,
  effective_from,
  metadata
)
VALUES (
  'ALBUKHR_GLOBAL_TRANSACTION_FEE',
  'mainnet',
  'global',
  'all',
  1,
  0.01,
  'percentage_of_gross',
  'active',
  now(),
  jsonb_build_object(
    'policy_origin','official_albukhr_transaction_fee',
    'policy_scope','all_transactions',
    'rate_percent',1
  )
)
ON CONFLICT (fee_code, network, transaction_type, version_number)
DO UPDATE SET
  rate=EXCLUDED.rate,
  scope=EXCLUDED.scope,
  calculation_method=EXCLUDED.calculation_method,
  status=EXCLUDED.status,
  effective_from=EXCLUDED.effective_from,
  metadata=EXCLUDED.metadata,
  updated_at=now();
