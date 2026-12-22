-- Lead matching benchmark: EXPLAIN ANALYZE of the query that match_leads
-- runs, plus end-to-end timings of the function itself.
-- Run after generate_data.sql and create_test_clients.sql:
--   docker exec -i supabase_db_LeadPilot psql -U postgres -d postgres < scripts\benchmark_matching.sql
--
-- match_leads builds its query dynamically, and EXPLAIN on a function call
-- shows only a Function Scan. The queries below repeat the function's SQL
-- with each client's settings substituted, and run as the client's user,
-- so RLS applies exactly as in a real call.
-- Method: one warm-up call, then one EXPLAIN (ANALYZE, BUFFERS) per query,
-- then five timed calls of match_leads.

\set ON_ERROR_STOP on

begin;

select set_config(
  'request.jwt.claims',
  json_build_object('sub', u.id, 'role', 'authenticated')::text,
  true
)
from auth.users u
where u.email = 'client-a@example.com';

set local role authenticated;

-- Warm-up
select count(*) as warmup_rows
from public.match_leads('c0000000-0000-0000-0000-00000000000a', 50);

\echo '== Q1: client A, first page (industry, country, size filters) =='

explain (analyze, buffers)
select c.id, c.name, c.domain, c.country, c.industry,
       c.employee_count, c.size_bucket, c.description, c.enrichment_status
from public.companies c
where c.industry = any ('{saas,fintech}')
  and c.country = any ('{US,GB}')
  and c.size_bucket = any ('{11-50,51-200}')
  and not exists (
    select 1
    from public.client_leads l
    where l.client_id = 'c0000000-0000-0000-0000-00000000000a'
      and l.company_id = c.id
  )
order by c.name, c.id
limit 50;

-- Cursor for the second page: last row of the first page
select t.name as after_name, t.id as after_id
from public.match_leads('c0000000-0000-0000-0000-00000000000a', 50) t
order by t.name desc, t.id desc
limit 1
\gset

\echo '== Q2: client A, second page (keyset cursor) =='

explain (analyze, buffers)
select c.id, c.name, c.domain, c.country, c.industry,
       c.employee_count, c.size_bucket, c.description, c.enrichment_status
from public.companies c
where c.industry = any ('{saas,fintech}')
  and c.country = any ('{US,GB}')
  and c.size_bucket = any ('{11-50,51-200}')
  and (c.name, c.id) > (:'after_name', :'after_id'::uuid)
  and not exists (
    select 1
    from public.client_leads l
    where l.client_id = 'c0000000-0000-0000-0000-00000000000a'
      and l.company_id = c.id
  )
order by c.name, c.id
limit 50;

\echo '== End-to-end: match_leads for client A, 5 calls =='

\timing on
select count(*) from public.match_leads('c0000000-0000-0000-0000-00000000000a', 50);
select count(*) from public.match_leads('c0000000-0000-0000-0000-00000000000a', 50);
select count(*) from public.match_leads('c0000000-0000-0000-0000-00000000000a', 50);
select count(*) from public.match_leads('c0000000-0000-0000-0000-00000000000a', 50);
select count(*) from public.match_leads('c0000000-0000-0000-0000-00000000000a', 50);
\timing off

rollback;

begin;

select set_config(
  'request.jwt.claims',
  json_build_object('sub', u.id, 'role', 'authenticated')::text,
  true
)
from auth.users u
where u.email = 'client-b@example.com';

set local role authenticated;

select count(*) as warmup_rows
from public.match_leads('c0000000-0000-0000-0000-00000000000b', 50);

\echo '== Q3: client B, first page with keyword full-text match =='

explain (analyze, buffers)
select c.id, c.name, c.domain, c.country, c.industry,
       c.employee_count, c.size_bucket, c.description, c.enrichment_status
from public.companies c
where c.industry = any ('{healthcare}')
  and c.country = any ('{DE,PL}')
  and c.size_bucket = any ('{201-1000,1000+}')
  and c.search_vector @@ websearch_to_tsquery('english', 'cloud')
  and not exists (
    select 1
    from public.client_leads l
    where l.client_id = 'c0000000-0000-0000-0000-00000000000b'
      and l.company_id = c.id
  )
order by c.name, c.id
limit 50;

\echo '== End-to-end: match_leads for client B, 5 calls =='

\timing on
select count(*) from public.match_leads('c0000000-0000-0000-0000-00000000000b', 50);
select count(*) from public.match_leads('c0000000-0000-0000-0000-00000000000b', 50);
select count(*) from public.match_leads('c0000000-0000-0000-0000-00000000000b', 50);
select count(*) from public.match_leads('c0000000-0000-0000-0000-00000000000b', 50);
select count(*) from public.match_leads('c0000000-0000-0000-0000-00000000000b', 50);
\timing off

rollback;