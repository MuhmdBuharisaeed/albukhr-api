
DO $migration$
DECLARE
  v_definition text;
  v_old_global text := $old_global$  IF NOT EXISTS (
    SELECT 1 FROM public.testnet_global_treasury_policy g
    WHERE g.singleton_id = 1 AND g.network = 'testnet'
      AND g.staking_policy_active IS TRUE
  ) THEN
    RAISE EXCEPTION USING errcode = '55000', message = 'GLOBAL_STAKING_POLICY_INACTIVE';
  END IF;$old_global$;
  v_old_project_toggle text := $old_project_toggle$AND r.staking_enabled IS TRUE AND r.approval_status = 'approved'$old_project_toggle$;
  v_old_project_message text := $old_project_message$STAKING_NOT_ENABLED_OR_NOT_APPROVED$old_project_message$;
  v_old_coverage text := $old_coverage$  IF coalesce(v_coverage.staking_eligible, false) IS NOT TRUE
     OR coalesce(v_coverage.total_tracked_assets, 0) < coalesce(v_coverage.total_liability, 0)
     OR coalesce(v_coverage.reward_reserve_balance, 0) < coalesce(v_coverage.outstanding_rewards, 0) THEN
    RAISE EXCEPTION USING errcode = '22003', message = 'POST_STAKE_COVERAGE_CHECK_FAILED';
  END IF;$old_coverage$;
  v_new_coverage text := $new_coverage$  IF coalesce(v_coverage.total_tracked_assets, 0) < coalesce(v_coverage.total_liability, 0)
     OR coalesce(v_coverage.reward_reserve_balance, 0) <
        coalesce(v_coverage.outstanding_rewards, 0) * coalesce((
          SELECT g.staking_reward_reserve_coverage_percent
          FROM public.testnet_global_treasury_policy g
          WHERE g.singleton_id = 1 AND g.network = 'testnet' AND g.active IS TRUE
        ), 100) / 100
     OR coalesce(v_coverage.liquidity_buffer, 0) < coalesce((
          SELECT g.minimum_project_liquidity
          FROM public.testnet_global_treasury_policy g
          WHERE g.singleton_id = 1 AND g.network = 'testnet' AND g.active IS TRUE
        ), 0)
     OR coalesce(v_coverage.verified_liquidity_contributed, 0) < coalesce((
          SELECT t.required_liquidity
          FROM public.project_treasury t
          WHERE t.project_id = v_intent.project_id AND t.network = 'testnet' AND t.status = 'active'
        ), 0) THEN
    RAISE EXCEPTION USING errcode = '22003', message = 'POST_STAKE_FINANCIAL_COVERAGE_CHECK_FAILED';
  END IF;$new_coverage$;
BEGIN
  SELECT pg_catalog.pg_get_functiondef(
    'public.finalize_testnet_stake_intent(uuid,text,text)'::regprocedure
  )
  INTO v_definition;

  IF v_definition IS NULL THEN
    RAISE EXCEPTION 'Required Testnet finalizer not found';
  END IF;

  IF (length(v_definition) - length(replace(v_definition, v_old_global, ''))) / length(v_old_global) <> 1 THEN
    RAISE EXCEPTION 'Precondition failed: expected exactly one global staking switch block';
  END IF;

  IF (length(v_definition) - length(replace(v_definition, v_old_project_toggle, ''))) / length(v_old_project_toggle) <> 1 THEN
    RAISE EXCEPTION 'Precondition failed: expected exactly one project staking toggle condition';
  END IF;

  IF (length(v_definition) - length(replace(v_definition, v_old_project_message, ''))) / length(v_old_project_message) <> 1 THEN
    RAISE EXCEPTION 'Precondition failed: expected exactly one legacy project-toggle error message';
  END IF;

  IF (length(v_definition) - length(replace(v_definition, v_old_coverage, ''))) / length(v_old_coverage) <> 1 THEN
    RAISE EXCEPTION 'Precondition failed: expected exactly one original post-finalization coverage block';
  END IF;

  v_definition := replace(v_definition, v_old_global, '');
  v_definition := replace(v_definition, v_old_project_toggle, 'AND r.approval_status = ''approved''');
  v_definition := replace(v_definition, v_old_project_message, 'STAKING_RISK_CONTROL_APPROVAL_NOT_APPROVED');
  v_definition := replace(v_definition, v_old_coverage, v_new_coverage);

  IF position('staking_policy_active IS TRUE' IN v_definition) > 0
     OR position('r.staking_enabled IS TRUE' IN v_definition) > 0
     OR position('POST_STAKE_FINANCIAL_COVERAGE_CHECK_FAILED' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'Postcondition failed: finalizer transformation is incomplete';
  END IF;

  EXECUTE v_definition;
END
$migration$;
