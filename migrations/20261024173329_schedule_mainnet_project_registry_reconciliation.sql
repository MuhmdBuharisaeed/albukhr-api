DO $migration$
DECLARE
  v_job_id bigint;
BEGIN
  SELECT jobid INTO v_job_id
  FROM cron.job
  WHERE jobname = 'albukhr-testnet-project-registry-sync';

  IF v_job_id IS NOT NULL THEN
    PERFORM cron.unschedule(v_job_id);
  END IF;

  PERFORM cron.schedule(
    'albukhr-testnet-project-registry-sync',
    '*/5 * * * *',
    $job$
      SELECT net.http_post(
        url := 'https://vhvkwvngmrlgyzwemttt.supabase.co/functions/v1/testnet-project-registry-sync',
        body := jsonb_build_object('source', 'scheduled_reconciliation'),
        headers := jsonb_build_object(
          'Content-Type', 'application/json',
          'apikey', (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'albukhr_testnet_project_registry_sync_anon_key' ORDER BY created_at DESC LIMIT 1),
          'Authorization', 'Bearer ' || (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'albukhr_testnet_project_registry_sync_anon_key' ORDER BY created_at DESC LIMIT 1)
        ),
        timeout_milliseconds := 15000
      );
    $job$
  );
END;
$migration$;
