-- Database webhook: notifies n8n about new enrichment tasks.
-- The URL and the secret header value are read from Supabase Vault
-- (names: enrichment_webhook_url, enrichment_webhook_secret), so no secret
-- is stored in the repository. See README for the setup commands.

create extension if not exists pg_net with schema extensions;
create extension if not exists supabase_vault with schema vault;

-- Sends the webhook for one task. Also used by the manual recovery script.
-- Returns the pg_net request id, or null if the webhook is not configured
-- or the task does not exist.
create function public.send_enrichment_webhook(p_task_id uuid)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_url    text;
  v_secret text;
  v_record jsonb;
begin
  select s.decrypted_secret into v_url
  from vault.decrypted_secrets s
  where s.name = 'enrichment_webhook_url';

  select s.decrypted_secret into v_secret
  from vault.decrypted_secrets s
  where s.name = 'enrichment_webhook_secret';

  if v_url is null or v_secret is null then
    raise warning 'enrichment webhook is not configured, task % was not sent', p_task_id;
    return null;
  end if;

  select to_jsonb(q) into v_record
  from public.enrichment_queue q
  where q.id = p_task_id;

  if v_record is null then
    return null;
  end if;

  return net.http_post(
    url := v_url,
    body := jsonb_build_object(
      'type', 'INSERT',
      'table', 'enrichment_queue',
      'schema', 'public',
      'record', v_record,
      'old_record', null
    ),
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'X-Webhook-Secret', v_secret
    ),
    timeout_milliseconds := 5000
  );
end;
$$;

create function public.notify_enrichment_task()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform public.send_enrichment_webhook(new.id);
  return new;
end;
$$;

create trigger enrichment_queue_notify
  after insert on public.enrichment_queue
  for each row
  when (new.status = 'pending')
  execute function public.notify_enrichment_task();

revoke execute on function public.send_enrichment_webhook(uuid) from public, anon, authenticated;
revoke execute on function public.notify_enrichment_task()      from public, anon, authenticated;