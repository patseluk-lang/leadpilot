-- Lead matching: filters, exclusion of added leads, keyset pagination,
-- keyword search and uniqueness of (client_id, company_id).

begin;

create extension if not exists pgtap with schema extensions;

-- Isolate the test from generated or demo data; rollback restores it.
truncate public.clients, public.companies cascade;

select plan(11);

-- Fixtures (as postgres)

insert into auth.users (id, email) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'user-a@example.com');

insert into public.clients (id, name) values
  ('c0000000-0000-0000-0000-00000000000a', 'Client A');

insert into public.client_members (user_id, client_id) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-00000000000a');

insert into public.client_settings (client_id, industries, countries, company_sizes) values
  ('c0000000-0000-0000-0000-00000000000a', '{saas}', '{US}', '{11-50}');

insert into public.companies (id, name, domain, country, industry, employee_count, description) values
  ('e0000000-0000-0000-0000-000000000001', 'Alpha Data',    'alpha.example.com',   'US', 'saas',   30,  'Analytics platform'),
  ('e0000000-0000-0000-0000-000000000002', 'Beta Soft',     'beta.example.com',    'US', 'saas',   30,  'CRM tool'),
  ('e0000000-0000-0000-0000-000000000003', 'Gamma Retail',  'gamma.example.com',   'US', 'retail', 30,  'Analytics for shops'),
  ('e0000000-0000-0000-0000-000000000004', 'Delta Berlin',  'delta.example.com',   'DE', 'saas',   30,  'Analytics platform'),
  ('e0000000-0000-0000-0000-000000000005', 'Epsilon Large', 'epsilon.example.com', 'US', 'saas',   500, 'Analytics platform'),
  ('e0000000-0000-0000-0000-000000000006', 'Zeta Added',    'zeta.example.com',    'US', 'saas',   30,  'Analytics platform');

insert into public.client_leads (client_id, company_id) values
  ('c0000000-0000-0000-0000-00000000000a', 'e0000000-0000-0000-0000-000000000006');

-- Act as user A

set local role authenticated;
select set_config(
  'request.jwt.claims',
  '{"sub": "aaaaaaaa-0000-0000-0000-000000000001", "role": "authenticated"}',
  true
);

select is(
  (select count(*)::int from public.match_leads('c0000000-0000-0000-0000-00000000000a')), 2,
  'filters by industry, country and size, and excludes added leads'
);

select results_eq(
  $$select name from public.match_leads('c0000000-0000-0000-0000-00000000000a')$$,
  array['Alpha Data', 'Beta Soft'],
  'results are ordered by name'
);

select is(
  (select size_bucket from public.companies where id = 'e0000000-0000-0000-0000-000000000005'), '201-1000',
  'size_bucket is derived from employee_count'
);

select results_eq(
  $$select name from public.match_leads('c0000000-0000-0000-0000-00000000000a', 1)$$,
  array['Alpha Data'],
  'first page with limit 1'
);

select results_eq(
  $$select name from public.match_leads(
      'c0000000-0000-0000-0000-00000000000a', 1,
      'Alpha Data', 'e0000000-0000-0000-0000-000000000001')$$,
  array['Beta Soft'],
  'second page continues after the keyset cursor'
);

update public.client_settings set keywords = '{analytics}'
  where client_id = 'c0000000-0000-0000-0000-00000000000a';

select results_eq(
  $$select name from public.match_leads('c0000000-0000-0000-0000-00000000000a')$$,
  array['Alpha Data'],
  'keywords are matched against name and description'
);

select throws_ok(
  $$select * from public.match_leads('c0000000-0000-0000-0000-00000000000a', 0)$$,
  '22023', 'invalid_limit',
  'limit outside 1..100 is rejected'
);

select throws_ok(
  $$select * from public.match_leads('c0000000-0000-0000-0000-00000000000a', 10, 'Alpha Data')$$,
  '22023', 'invalid_cursor',
  'cursor with name but without id is rejected'
);

select lives_ok(
  $$insert into public.client_leads (client_id, company_id)
    values ('c0000000-0000-0000-0000-00000000000a', 'e0000000-0000-0000-0000-000000000001')$$,
  'user A can add a matched company to own list'
);

select throws_ok(
  $$insert into public.client_leads (client_id, company_id)
    values ('c0000000-0000-0000-0000-00000000000a', 'e0000000-0000-0000-0000-000000000001')$$,
  '23505', null,
  'the same company cannot be added twice'
);

select is(
  (select count(*)::int from public.match_leads('c0000000-0000-0000-0000-00000000000a')), 0,
  'an added company disappears from matching results'
);

select * from finish();

rollback;