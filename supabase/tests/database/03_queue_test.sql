-- Enrichment queue: task creation, atomic claiming, success, repeated
-- delivery, temporary errors, 429, exhausted attempts, permanent errors,
-- manual restart and function privileges.

begin;

create extension if not exists pgtap with schema extensions;

-- Isolate the test from generated or demo data; rollback restores it.
truncate public.clients, public.companies cascade;

select plan(31);

-- Fixtures (as postgres)

insert into auth.users (id, email) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'user-a@example.com');

insert into public.clients (id, name) values
  ('c0000000-0000-0000-0000-00000000000a', 'Client A');

insert into public.client_members (user_id, client_id) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-00000000000a');

insert into public.companies (id, name, domain, country, industry, employee_count) values
  ('f0000000-0000-0000-0000-000000000001', 'Queue One',   'one.example.com',   'US', 'saas', 30),
  ('f0000000-0000-0000-0000-000000000002', 'Queue Two',   'two.example.com',   'US', 'saas', 30),
  ('f0000000-0000-0000-0000-000000000003', 'Queue Three', 'three.example.com', 'US', 'saas', 30);

insert into public.client_leads (client_id, company_id) values
  ('c0000000-0000-0000-0000-00000000000a', 'f0000000-0000-0000-0000-000000000001');

-- Latest task id of a company
create function pg_temp.task(p_company_id uuid)
returns uuid
language sql
as $$
  select id from public.enrichment_queue
  where company_id = p_company_id
  order by created_at desc, id
  limit 1
$$;

-- Client side: request and status (as user A)

set local role authenticated;
select set_config(
  'request.jwt.claims',
  '{"sub": "aaaaaaaa-0000-0000-0000-000000000001", "role": "authenticated"}',
  true
);

select is(
  (select status from public.request_enrichment('f0000000-0000-0000-0000-000000000001')), 'pending',
  'request_enrichment creates a pending task'
);

select is(
  (select status from public.request_enrichment('f0000000-0000-0000-0000-000000000001')), 'pending',
  'repeated request returns the active task'
);

select is(
  (select enrichment_status from public.companies where id = 'f0000000-0000-0000-0000-000000000001'), 'pending',
  'company enrichment_status becomes pending'
);

select results_eq(
  $$select status, attempts from public.get_enrichment_status('f0000000-0000-0000-0000-000000000001')$$,
  $$values ('pending'::text, 0)$$,
  'get_enrichment_status shows the pending task'
);

select throws_ok(
  $$select * from public.request_enrichment('f0000000-0000-0000-0000-000000000002')$$,
  '42501', 'not_in_lead_list',
  'enrichment cannot be requested for a company outside own lead lists'
);

select throws_ok(
  $$select * from public.claim_enrichment_task(gen_random_uuid())$$,
  '42501', null,
  'clients cannot call worker functions'
);

-- Worker side (as postgres, which owns the functions)

reset role;

select is(
  (select count(*)::int from public.enrichment_queue
   where company_id = 'f0000000-0000-0000-0000-000000000001'), 1,
  'repeated requests created only one task'
);

select is(
  (select attempts from public.claim_enrichment_task(pg_temp.task('f0000000-0000-0000-0000-000000000001'))), 1,
  'claim sets processing and increments attempts'
);

select is(
  (select count(*)::int from public.claim_enrichment_task(pg_temp.task('f0000000-0000-0000-0000-000000000001'))), 0,
  'a task in processing cannot be claimed again'
);

select results_eq(
  $$select status, retry_in_seconds
    from public.fail_enrichment_task(pg_temp.task('f0000000-0000-0000-0000-000000000001'), 'HTTP 500')$$,
  $$values ('pending'::text, 30)$$,
  'a temporary error returns the task to pending with backoff'
);

select is(
  (select count(*)::int from public.claim_enrichment_task(pg_temp.task('f0000000-0000-0000-0000-000000000001'))), 0,
  'a task cannot be claimed before available_at'
);

-- Simulate the end of the n8n Wait node
update public.enrichment_queue set available_at = now() - interval '1 second'
  where company_id = 'f0000000-0000-0000-0000-000000000001';

select is(
  (select attempts from public.claim_enrichment_task(pg_temp.task('f0000000-0000-0000-0000-000000000001'))), 2,
  'the task is claimed again after the wait'
);

select results_eq(
  $$select status, retry_in_seconds
    from public.fail_enrichment_task(pg_temp.task('f0000000-0000-0000-0000-000000000001'), 'HTTP 429', false, 120)$$,
  $$values ('pending'::text, 120)$$,
  '429 defers the task by Retry-After'
);

update public.enrichment_queue set available_at = now() - interval '1 second'
  where company_id = 'f0000000-0000-0000-0000-000000000001';

select is(
  (select attempts from public.claim_enrichment_task(pg_temp.task('f0000000-0000-0000-0000-000000000001'))), 3,
  'the task is claimed again after Retry-After'
);

select is(
  public.complete_enrichment_task(
    pg_temp.task('f0000000-0000-0000-0000-000000000001'),
    'Data platform for small teams',
    '[{"full_name": "Jane Roe", "title": "CTO", "email": "Jane@Example.com"},
      {"full_name": "Jane Roe", "title": "CTO", "email": "jane@example.com"},
      {"full_name": "John Doe", "title": "CEO"}]'::jsonb
  ),
  true,
  'complete stores the result'
);

select is(
  (select status from public.enrichment_queue
   where id = pg_temp.task('f0000000-0000-0000-0000-000000000001')), 'succeeded',
  'the task is succeeded'
);

select results_eq(
  $$select enrichment_status, description from public.companies
    where id = 'f0000000-0000-0000-0000-000000000001'$$,
  $$values ('succeeded'::text, 'Data platform for small teams'::text)$$,
  'the company is updated with the result'
);

select is(
  (select count(*)::int from public.contacts
   where company_id = 'f0000000-0000-0000-0000-000000000001'), 2,
  'contacts are stored without duplicate emails'
);

select is(
  public.complete_enrichment_task(
    pg_temp.task('f0000000-0000-0000-0000-000000000001'),
    'Overwritten',
    '[{"full_name": "Jane Roe", "email": "jane@example.com"}]'::jsonb
  ),
  false,
  'a repeated delivery is ignored'
);

select is(
  (select count(*)::int from public.contacts
   where company_id = 'f0000000-0000-0000-0000-000000000001'), 2,
  'a repeated delivery creates no duplicate contacts'
);

select is(
  (select count(*)::int from public.claim_enrichment_task(pg_temp.task('f0000000-0000-0000-0000-000000000001'))), 0,
  'a succeeded task cannot be claimed'
);

-- Exhausted attempts

insert into public.enrichment_queue (company_id, idempotency_key, attempts)
values ('f0000000-0000-0000-0000-000000000002', 'test:two', 4);

select is(
  (select attempts from public.claim_enrichment_task(pg_temp.task('f0000000-0000-0000-0000-000000000002'))), 5,
  'the last allowed attempt is claimed'
);

select is(
  (select status from public.fail_enrichment_task(pg_temp.task('f0000000-0000-0000-0000-000000000002'), 'HTTP 500')),
  'failed',
  'a temporary error after the attempt limit moves the task to failed'
);

select results_eq(
  $$select q.status, q.last_error, c.enrichment_status
    from public.enrichment_queue q
    join public.companies c on c.id = q.company_id
    where q.id = pg_temp.task('f0000000-0000-0000-0000-000000000002')$$,
  $$values ('failed'::text, 'HTTP 500'::text, 'failed'::text)$$,
  'the final status and reason are visible'
);

-- Permanent error (422)

insert into public.enrichment_queue (company_id, idempotency_key)
values ('f0000000-0000-0000-0000-000000000003', 'test:three');

select is(
  (select attempts from public.claim_enrichment_task(pg_temp.task('f0000000-0000-0000-0000-000000000003'))), 1,
  'the task is claimed once'
);

select is(
  (select status from public.fail_enrichment_task(
     pg_temp.task('f0000000-0000-0000-0000-000000000003'), 'HTTP 422', true)),
  'failed',
  'a permanent error is not retried'
);

-- Manual restart and one active task per company

select lives_ok(
  $$insert into public.enrichment_queue (company_id, idempotency_key)
    values ('f0000000-0000-0000-0000-000000000003', 'test:three:restart')$$,
  'a failed task can be restarted with a new task'
);

select throws_ok(
  $$insert into public.enrichment_queue (company_id, idempotency_key)
    values ('f0000000-0000-0000-0000-000000000003', 'test:three:second')$$,
  '23505', null,
  'only one active task per company'
);

-- Privileges

select ok(
  has_function_privilege('n8n_worker', 'public.claim_enrichment_task(uuid)', 'execute'),
  'n8n_worker can execute worker functions'
);

select ok(
  not has_function_privilege('authenticated', 'public.complete_enrichment_task(uuid, text, jsonb)', 'execute'),
  'authenticated cannot execute worker functions'
);

select ok(
  not has_table_privilege('n8n_worker', 'public.companies', 'select'),
  'n8n_worker has no direct table access'
);

select * from finish();

rollback;