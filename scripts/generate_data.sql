-- Synthetic data generator for the shared catalog.
-- Usage (from the project root, Windows cmd):
--   docker exec -i supabase_db_LeadPilot psql -U postgres -d postgres -v company_count=20000 < scripts\generate_data.sql
--
-- The output is deterministic for a given company_count: setseed() fixes
-- random() and contact data is derived from the company domain.
-- All emails use the reserved example.com domain.
-- WARNING: truncates companies, which cascades to contacts, client_leads
-- and enrichment_queue.

\set ON_ERROR_STOP on

begin;

select setseed(0.42);

truncate public.companies cascade;

insert into public.companies (name, domain, country, industry, employee_count)
select
  initcap(w.first_word) || ' ' || initcap(w.second_word) || ' ' || w.suffix,
  w.first_word || w.second_word || '-' || lpad(w.n::text, 6, '0') || '.example.com',
  w.country,
  w.industry,
  w.employee_count
from (
  select
    g as n,
    (array['north', 'blue', 'bright', 'core', 'swift', 'prime', 'clear', 'open', 'solid', 'smart',
           'green', 'iron', 'silver', 'rapid', 'urban', 'delta', 'nova', 'peak', 'true', 'next'])
      [1 + floor(random() * 20)::int] as first_word,
    (array['data', 'labs', 'systems', 'works', 'cloud', 'logic', 'soft', 'metrics', 'flow', 'grid',
           'stack', 'bridge', 'point', 'scale', 'sense', 'wave', 'forge', 'link', 'base', 'path'])
      [1 + floor(random() * 20)::int] as second_word,
    (array['Inc', 'LLC', 'Group', 'Ltd', 'Co'])
      [1 + floor(random() * 5)::int] as suffix,
    (array['US', 'GB', 'DE', 'PL', 'UA', 'FR', 'NL', 'CA', 'ES', 'SE'])
      [1 + floor(random() * 10)::int] as country,
    (array['saas', 'fintech', 'ecommerce', 'healthcare', 'logistics',
           'manufacturing', 'education', 'marketing', 'retail', 'cybersecurity'])
      [1 + floor(random() * 10)::int] as industry,
    greatest(1, floor(exp(random() * ln(5000))))::int as employee_count
  from generate_series(1, :company_count) as g
) w;

insert into public.contacts (company_id, full_name, title, email, source)
select
  c.id,
  f.first_name || ' ' || f.last_name,
  (array['CEO', 'CTO', 'Head of Sales', 'Marketing Manager'])[s.n],
  lower(f.first_name) || '.' || lower(f.last_name) || s.n || '@' || c.domain,
  'generator'
from public.companies c
cross join lateral generate_series(1, abs(hashtext(c.domain)) % 4) as s (n)
cross join lateral (
  select
    (array['Anna', 'Ben', 'Clara', 'David', 'Emma', 'Frank', 'Grace', 'Henry', 'Iris', 'Jack'])
      [1 + abs(hashtext(c.domain || 'f' || s.n)) % 10] as first_name,
    (array['Smith', 'Brown', 'Wilson', 'Taylor', 'Clark', 'Lewis', 'Walker', 'Hall', 'Young', 'King'])
      [1 + abs(hashtext(c.domain || 'l' || s.n)) % 10] as last_name
) f;

commit;

analyze public.companies;
analyze public.contacts;

select
  (select count(*) from public.companies) as companies,
  (select count(*) from public.contacts)  as contacts;