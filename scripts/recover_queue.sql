-- Manual recovery of the enrichment queue. Run it after n8n was unavailable:
-- database webhooks are not retried, so their events may have been lost.
-- Usage (from the project root, Windows cmd):
--   docker exec -i supabase_db_LeadPilot psql -U postgres -d postgres < scripts\recover_queue.sql
-- Optional: -v stale_minutes=30 (default 15).
--
-- 1. Returns stale processing tasks to pending. A task that was on its last
--    allowed attempt (5, as in fail_enrichment_task) is moved to failed.
-- 2. Sends the webhook again for every pending task that is already due.
-- Safe to run repeatedly: a task is claimed atomically, so an extra event
-- does not cause a second enrichment.

\set ON_ERROR_STOP on
\if :{?stale_minutes}
\else
  \set stale_minutes 15
\endif

with stale as (
  update public.enrichment_queue q
  set status       = case when q.attempts >= 5 then 'failed' else 'pending' end,
      available_at = now(),
      locked_at    = null,
      last_error   = 'stale processing lock'
  where q.status = 'processing'
    and q.locked_at < now() - make_interval(mins => :stale_minutes)
  returning q.company_id, q.status
), synced as (
  update public.companies c
  set enrichment_status = s.status
  from stale s
  where c.id = s.company_id
)
select count(*) filter (where status = 'pending') as returned_to_pending,
       count(*) filter (where status = 'failed')  as moved_to_failed
from stale;

select q.id as task_id, q.attempts, public.send_enrichment_webhook(q.id) as request_id
from public.enrichment_queue q
where q.status = 'pending'
  and q.available_at <= now()
order by q.created_at;