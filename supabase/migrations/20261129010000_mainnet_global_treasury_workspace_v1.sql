-- ALBUKHR GLOBAL TREASURY — STAGE 1A
-- Read-only Mainnet workspace RPC.
-- Scope: approved/active Mainnet Core, Internal and External projects only.
-- This migration does NOT create a wallet, alter payment gateways, post ledger entries,
-- move funds, activate projects, or change existing Treasury/Custody records.

CREATE OR REPLACE FUNCTION albukhr_security.get_global_treasury_workspace_v1()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_directory jsonb;
  v_item jsonb;
  v_project_id uuid;
  v_project_type text;
  v_custody jsonb;
  v_accounts jsonb;
  v_custody_accounts jsonb;
  v_ledger jsonb;
  v_external_context jsonb;
  v_custody_count integer := 0;
  v_custody_verified_count integer := 0;
  v_reward_reserve_verified_count integer := 0;
  v_wlr_verified_count integer := 0;
  v_project_payload jsonb;
  v_projects jsonb := '[]'::jsonb;
  v_core_count integer := 0;
  v_internal_count integer := 0;
  v_external_count integer := 0;
  v_ledger_configured_count integer := 0;
  v_payment_count bigint := 0;
  v_ledger_transaction_count bigint := 0;
  v_all_custody_account_count integer := 0;
BEGIN
  -- Defense in depth: the existing directory/workspace RPCs repeat this boundary.
  IF v_actor IS NULL
     OR coalesce(auth.jwt()->>'aal', 'aal1') <> 'aal2'
     OR NOT EXISTS (
       SELECT 1
       FROM albukhr_security.admin_users au
       WHERE au.user_id = v_actor
         AND au.status::text = 'active'
         AND au.mfa_required = true
     )
  THEN
    RETURN pg_catalog.jsonb_build_object(
      'success', false,
      'authorized', false,
      'read_only', true,
      'network', 'mainnet',
      'message', 'Active Mainnet Admin with mandatory AAL2 assurance is required.'
    );
  END IF;

  -- This existing server-side directory enforces Super Admin or project-scoped
  -- financial-control visibility. Do not replace it with client-side filtering.
  v_directory := albukhr_security.get_financial_custody_project_directory();

  IF coalesce((v_directory->>'success')::boolean, false) IS NOT TRUE
     OR coalesce((v_directory->>'authorized')::boolean, false) IS NOT TRUE
     OR coalesce(v_directory->>'network', '') <> 'mainnet'
  THEN
    RETURN pg_catalog.jsonb_build_object(
      'success', false,
      'authorized', false,
      'read_only', true,
      'network', 'mainnet',
      'message', coalesce(v_directory->>'message', 'Mainnet financial-control authorization failed.')
    );
  END IF;

  FOR v_item IN
    SELECT entry.value
    FROM pg_catalog.jsonb_array_elements(coalesce(v_directory->'projects', '[]'::jsonb)) AS entry(value)
  LOOP
    v_project_id := nullif(v_item->>'project_id', '')::uuid;
    v_project_type := lower(coalesce(v_item->>'project_type', ''));

    IF v_project_id IS NULL OR v_project_type NOT IN ('core', 'internal', 'external') THEN
      CONTINUE;
    END IF;

    -- Reuse the existing project-scoped AAL2 workspace. It returns only the
    -- selected authorized Mainnet project's custody accounts and review data.
    v_custody := albukhr_security.get_financial_custody_project_workspace(v_project_id);

    IF coalesce((v_custody->>'success')::boolean, false) IS NOT TRUE
       OR coalesce((v_custody->>'authorized')::boolean, false) IS NOT TRUE
       OR coalesce(v_custody->>'network', '') <> 'mainnet'
    THEN
      CONTINUE;
    END IF;

    v_accounts := coalesce(v_custody->'accounts', '[]'::jsonb);

    SELECT
      count(*)::integer,
      count(*) FILTER (WHERE coalesce((account.value->>'verified')::boolean, false))::integer,
      count(*) FILTER (
        WHERE account.value->>'fund_class' = 'reward_reserve'
          AND coalesce((account.value->>'verified')::boolean, false)
      )::integer,
      count(*) FILTER (
        WHERE account.value->>'fund_class' = 'withdrawal_liquidity_reserve'
          AND coalesce((account.value->>'verified')::boolean, false)
      )::integer
    INTO
      v_custody_count,
      v_custody_verified_count,
      v_reward_reserve_verified_count,
      v_wlr_verified_count
    FROM pg_catalog.jsonb_array_elements(v_accounts) AS account(value);

    SELECT coalesce(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'account_id', account.value->'account_id',
          'fund_class', account.value->'fund_class',
          'account_type', account.value->'account_type',
          'custody_model', account.value->'custody_model',
          'custody_provider', account.value->'custody_provider',
          'account_reference', account.value->'account_reference',
          'public_account_address', account.value->'public_account_address',
          'version_number', account.value->'version_number',
          'verified', account.value->'verified',
          'latest_snapshot', account.value->'latest_snapshot'
        )
        ORDER BY account.value->>'fund_class', account.value->>'account_reference'
      ),
      '[]'::jsonb
    )
    INTO v_custody_accounts
    FROM pg_catalog.jsonb_array_elements(v_accounts) AS account(value);

    -- Adapter summaries deliberately retain each legacy subsystem as a
    -- separate project ledger. No balances are summed across projects.
    IF v_project_type = 'core' THEN
      SELECT pg_catalog.jsonb_build_object(
        'adapter_code', 'CORE_PROJECT_TREASURY_V1',
        'configuration_exists', t.project_id IS NOT NULL,
        'treasury_wallet', t.treasury_wallet,
        'required_liquidity_pi', t.required_liquidity,
        'verified_liquidity_pi', t.verified_liquidity,
        'treasury_status', t.status,
        'ledger_transaction_count', (
          SELECT count(*)
          FROM public.project_treasury_transactions tx
          WHERE tx.project_id = v_project_id AND tx.network = 'mainnet'
        ),
        'latest_legacy_ledger_balance_after_pi', (
          SELECT tx.balance_after
          FROM public.project_treasury_transactions tx
          WHERE tx.project_id = v_project_id AND tx.network = 'mainnet'
          ORDER BY tx.created_at DESC, tx.id DESC
          LIMIT 1
        ),
        'latest_ledger_entry_at', (
          SELECT tx.created_at
          FROM public.project_treasury_transactions tx
          WHERE tx.project_id = v_project_id AND tx.network = 'mainnet'
          ORDER BY tx.created_at DESC, tx.id DESC
          LIMIT 1
        ),
        'liquidity_payment_count', (
          SELECT count(*)
          FROM public.project_liquidity_payments pay
          WHERE pay.project_id = v_project_id AND pay.network = 'mainnet'
        ),
        'verified_liquidity_payment_count', (
          SELECT count(*)
          FROM public.project_liquidity_payments pay
          WHERE pay.project_id = v_project_id
            AND pay.network = 'mainnet'
            AND pay.verification_status = 'verified'
        ),
        'latest_liquidity_payment_at', (
          SELECT max(pay.created_at)
          FROM public.project_liquidity_payments pay
          WHERE pay.project_id = v_project_id AND pay.network = 'mainnet'
        ),
        'balance_semantics', 'Legacy adapter balance only; not a verified custody balance or global available balance.'
      )
      INTO v_ledger
      FROM (SELECT 1) AS seed
      LEFT JOIN public.project_treasury t
        ON t.project_id = v_project_id
       AND t.network = 'mainnet';

      v_core_count := v_core_count + 1;

    ELSIF v_project_type = 'internal' THEN
      SELECT pg_catalog.jsonb_build_object(
        'adapter_code', 'CONTRIBUTOR_INTERNAL_TREASURY_V1',
        'configuration_exists', t.project_id IS NOT NULL,
        'treasury_wallet', t.treasury_wallet,
        'required_liquidity_pi', t.required_liquidity,
        'verified_liquidity_pi', t.verified_liquidity,
        'treasury_status', t.status,
        'ledger_transaction_count', (
          SELECT count(*)
          FROM public.internal_project_treasury_transactions tx
          WHERE tx.project_id = v_project_id AND tx.network = 'mainnet'
        ),
        'latest_legacy_ledger_balance_after_pi', (
          SELECT tx.balance_after
          FROM public.internal_project_treasury_transactions tx
          WHERE tx.project_id = v_project_id AND tx.network = 'mainnet'
          ORDER BY tx.created_at DESC, tx.id DESC
          LIMIT 1
        ),
        'latest_ledger_entry_at', (
          SELECT tx.created_at
          FROM public.internal_project_treasury_transactions tx
          WHERE tx.project_id = v_project_id AND tx.network = 'mainnet'
          ORDER BY tx.created_at DESC, tx.id DESC
          LIMIT 1
        ),
        'liquidity_payment_count', (
          SELECT count(*)
          FROM public.internal_project_liquidity_payments pay
          WHERE pay.project_id = v_project_id AND pay.network = 'mainnet'
        ),
        'verified_liquidity_payment_count', (
          SELECT count(*)
          FROM public.internal_project_liquidity_payments pay
          WHERE pay.project_id = v_project_id
            AND pay.network = 'mainnet'
            AND pay.verification_status = 'verified'
        ),
        'latest_liquidity_payment_at', (
          SELECT max(pay.created_at)
          FROM public.internal_project_liquidity_payments pay
          WHERE pay.project_id = v_project_id AND pay.network = 'mainnet'
        ),
        'balance_semantics', 'Legacy adapter balance only; not a verified custody balance or global available balance.'
      )
      INTO v_ledger
      FROM (SELECT 1) AS seed
      LEFT JOIN public.internal_project_treasury t
        ON t.project_id = v_project_id
       AND t.network = 'mainnet';

      v_internal_count := v_internal_count + 1;

    ELSE
      SELECT pg_catalog.jsonb_build_object(
        'adapter_code', 'EXTERNAL_FUNDING_AND_CUSTODY_V1',
        'funding_plan_count', count(*),
        'approved_funding_plan_count', count(*) FILTER (WHERE fp.status = 'approved'),
        'latest_funding_plans', coalesce((
          SELECT pg_catalog.jsonb_agg(
            pg_catalog.jsonb_build_object(
              'plan_id', latest.id,
              'version_number', latest.version_number,
              'funding_model', latest.funding_model,
              'funding_purpose', latest.funding_purpose,
              'approved_capital_requirement', latest.approved_capital_requirement,
              'required_reserve', latest.required_reserve,
              'status', latest.status,
              'approved_at', latest.approved_at,
              'updated_at', latest.updated_at
            )
            ORDER BY latest.updated_at DESC, latest.id DESC
          )
          FROM (
            SELECT pfp.*
            FROM public.external_project_funding_plans pfp
            WHERE pfp.project_id = v_project_id
              AND pfp.network = 'mainnet'
            ORDER BY pfp.updated_at DESC, pfp.id DESC
            LIMIT 5
          ) latest
        ), '[]'::jsonb),
        'balance_semantics', 'Funding-plan declarations are not proof of settled custody or available funds.'
      )
      INTO v_ledger
      FROM public.external_project_funding_plans fp
      WHERE fp.project_id = v_project_id
        AND fp.network = 'mainnet';

      v_external_count := v_external_count + 1;
    END IF;

    IF coalesce((v_ledger->>'configuration_exists')::boolean, false) THEN
      v_ledger_configured_count := v_ledger_configured_count + 1;
    END IF;

    v_ledger_transaction_count := v_ledger_transaction_count
      + coalesce((v_ledger->>'ledger_transaction_count')::bigint, 0);
    v_payment_count := v_payment_count
      + coalesce((v_ledger->>'liquidity_payment_count')::bigint, 0);
    v_all_custody_account_count := v_all_custody_account_count + v_custody_count;

    v_external_context := CASE
      WHEN v_project_type = 'external' THEN v_custody->'external_custody'
      ELSE NULL
    END;

    v_project_payload := pg_catalog.jsonb_build_object(
      'project', pg_catalog.jsonb_build_object(
        'project_id', v_project_id,
        'project_name', v_item->'project_name',
        'project_code', v_item->'project_code',
        'project_type', v_project_type,
        'status', v_item->'status',
        'network', 'mainnet'
      ),
      'roles', coalesce(v_item->'roles', '{}'::jsonb),
      'adapter', coalesce(v_ledger, '{}'::jsonb),
      'custody', pg_catalog.jsonb_build_object(
        'account_count', v_custody_count,
        'verified_account_count', v_custody_verified_count,
        'verified_reward_reserve_account_count', v_reward_reserve_verified_count,
        'verified_wlr_account_count', v_wlr_verified_count,
        'accounts', coalesce(v_custody_accounts, '[]'::jsonb)
      ),
      'external_custody', v_external_context
    );

    v_projects := v_projects || pg_catalog.jsonb_build_array(v_project_payload);
  END LOOP;

  RETURN pg_catalog.jsonb_build_object(
    'success', true,
    'authorized', true,
    'read_only', true,
    'network', 'mainnet',
    'workspace_version', '1.0.0',
    'generated_at', pg_catalog.statement_timestamp(),
    'viewer_user_id', v_actor,
    'is_super_admin', coalesce((v_directory->>'is_super_admin')::boolean, false),
    'global_receiving_wallet', pg_catalog.jsonb_build_object(
      'state', 'not_verified_in_stage_1a',
      'wallet_address', NULL,
      'registry', 'not_yet_implemented',
      'message', 'Stage 1A does not select, register, or activate a receiving wallet. Existing gateway configuration must be reconciled in a later controlled stage.'
    ),
    'ledger_isolation', pg_catalog.jsonb_build_object(
      'enabled_in_view', true,
      'cross_project_netting', false,
      'balance_rollup', false,
      'description', 'Each project is reported through its own Core, Internal, or External adapter. Amounts are not added together across projects.'
    ),
    'summary', pg_catalog.jsonb_build_object(
      'project_count', v_core_count + v_internal_count + v_external_count,
      'core_project_count', v_core_count,
      'internal_project_count', v_internal_count,
      'external_project_count', v_external_count,
      'legacy_treasury_configuration_count', v_ledger_configured_count,
      'legacy_ledger_transaction_count', v_ledger_transaction_count,
      'legacy_liquidity_payment_count', v_payment_count,
      'global_custody_account_count', v_all_custody_account_count
    ),
    'projects', v_projects,
    'warnings', pg_catalog.jsonb_build_array(
      'A single Global Receiving Wallet is a target architecture only; it is not configured or verified by this read-only release.',
      'Legacy adapter balances are not verified custody balances.',
      'Only independently verified, designated custody accounts can support Reward Reserve or WLR eligibility.',
      'This workspace is informational and does not authorize settlement, transfer, activation, staking, withdrawal, or payout.'
    )
  );
END;
$function$;

COMMENT ON FUNCTION albukhr_security.get_global_treasury_workspace_v1() IS
  'Read-only Mainnet Global Treasury overview. Reuses existing AAL2 Admin/project-scope financial-custody authorization; preserves project ledger isolation; never moves funds or mutates project state.';

REVOKE ALL ON FUNCTION albukhr_security.get_global_treasury_workspace_v1() FROM PUBLIC;
REVOKE ALL ON FUNCTION albukhr_security.get_global_treasury_workspace_v1() FROM anon;
GRANT EXECUTE ON FUNCTION albukhr_security.get_global_treasury_workspace_v1() TO authenticated;

