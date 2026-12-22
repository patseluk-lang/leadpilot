-- RLS isolation between two clients that share the catalog.

begin;

create extension if not exists pgtap with schema extensions;

-- Isolate the test from generated or demo data; rollback restores it.
truncate public.clients, public.companies cascade;

select plan(16);

-- Fixtures (as postgres)

insert into auth.users (id, email) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'user-a@example.com'),
  ('aaaaaaaa-0000-0000-0000-000000000002', 'user-b@example.com');

insert into public.clients (id, name) values
  ('c0000000-0000-0000-0000-00000000000a', 'Client A'),
  ('c0000000-0000-0000-0000-00000000000b', 'Client B');

insert into public.client_members (user_id, client_id) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-00000000000a'),
  ('aaaaaaaa-0000-0000-0000-000000000002', 'c0000000-0000-0000-0000-00000000000b');

insert into public.client_settings (client_id, industries, countries, company_sizes) values
  ('c0000000-0000-0000-0000-00000000000a', '{saas}', '{US}', '{11-50}'),
  ('c0000000-0000-0000-0000-00000000000b', '{saas}', '{US}', '{11-50}');

insert into public.companies (id, name, domain, country, industry, employee_count) values
  ('d0000000-0000-0000-0000-000000000001', 'Acme Analytics', 'acme.example.com', 'US', 'saas', 30);

insert into public.client_leads (client_id, company_id) values
  ('c0000000-0000-0000-0000-00000000000a', 'd0000000-0000-0000-0000-000000000001'),
  ('c0000000-0000-0000-0000-00000000000b', 'd0000000-0000-0000-0000-000000000001');

-- Act as user A

set local role authenticated;
select set_config(
  'request.jwt.claims',
  '{"sub": "aaaaaaaa-0000-0000-0000-000000000001", "role": "authenticated"}',
  true
);

select is(
  (select count(*)::int from public.client_settings), 1,
  'user A sees only own client settings'
);

select is(
  (select count(*)::int from public.client_settings
   where client_id = 'c0000000-0000-0000-0000-00000000000b'), 0,
  'user A cannot read client B settings'
);

select is(
  (select count(*)::int from public.client_leads), 1,
  'user A sees only own leads'
);

select is(
  (select count(*)::int from public.clients), 1,
  'user A sees only own workspace'
);

select is(
  (select count(*)::int from public.companies), 1,
  'shared catalog is readable'
);

select throws_ok(
  $$insert into public.client_leads (client_id, company_id)
    values ('c0000000-0000-0000-0000-00000000000b', 'd0000000-0000-0000-0000-000000000001')$$,
  '42501', null,
  'user A cannot add a lead to client B'
);

select throws_ok(
  $$select * from public.enrichment_queue$$,
  '42501', null,
  'user A cannot read the queue'
);

select throws_ok(
  $$insert into public.enrichment_queue (company_id, idempotency_key)
    values ('d0000000-0000-0000-0000-000000000001', 'manual')$$,
  '42501', null,
  'user A cannot create queue tasks directly'
);

select throws_ok(
  $$insert into public.companies (name, country, industry, employee_count)
    values ('Injected', 'US', 'saas', 5)$$,
  '42501', null,
  'user A cannot write to the catalog'
);

select throws_ok(
  $$update public.client_leads
    set company_id = 'd0000000-0000-0000-0000-000000000001'
    where client_id = 'c0000000-0000-0000-0000-00000000000a'$$,
  '42501', null,
  'user A cannot change company_id of own lead'
);

select throws_ok(
  $$select * from public.match_leads('c0000000-0000-0000-0000-00000000000b')$$,
  '42501', 'not_a_member',
  'match_leads rejects a foreign client_id'
);

-- Attempts on client B that RLS must silently filter out
update public.client_settings set keywords = '{hacked}'
  where client_id = 'c0000000-0000-0000-0000-00000000000b';
update public.client_leads set status = 'rejected'
  where client_id = 'c0000000-0000-0000-0000-00000000000b';
delete from public.client_leads
  where client_id = 'c0000000-0000-0000-0000-00000000000b';

-- Allowed change on own lead
update public.client_leads set status = 'contacted'
  where client_id = 'c0000000-0000-0000-0000-00000000000a';

-- Act as anonymous

set local role anon;
select set_config('request.jwt.claims', '{"role": "anon"}', true);

select is(
  (select count(*)::int from public.client_leads), 0,
  'anonymous user sees no leads'
);

-- Verify state (as postgres)

reset role;

select is(
  (select keywords from public.client_settings
   where client_id = 'c0000000-0000-0000-0000-00000000000b'), '{}'::text[],
  'client B settings were not modified by user A'
);

select is(
  (select count(*)::int from public.client_leads
   where client_id = 'c0000000-0000-0000-0000-00000000000b'), 1,
  'client B lead was not deleted by user A'
);

select is(
  (select status from public.client_leads
   where client_id = 'c0000000-0000-0000-0000-00000000000b'), 'new',
  'client B lead status was not changed by user A'
);

select is(
  (select status from public.client_leads
   where client_id = 'c0000000-0000-0000-0000-00000000000a'), 'contacted',
  'user A can change status of own lead'
);

select * from finish();

rollback;