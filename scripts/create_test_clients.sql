-- Creates two test client workspaces and links them to existing Auth users.
-- Create client-a@example.com and client-b@example.com in Studio first
-- (Authentication > Users > Add user > Create new user).
-- Usage (from the project root, Windows cmd):
--   docker exec -i supabase_db_LeadPilot psql -U postgres -d postgres < scripts\create_test_clients.sql
-- Safe to run repeatedly.

\set ON_ERROR_STOP on

begin;

do $$
begin
  if (select count(*) from auth.users
      where email in ('client-a@example.com', 'client-b@example.com')) <> 2 then
    raise exception 'Create client-a@example.com and client-b@example.com in Studio first';
  end if;
end;
$$;

insert into public.clients (id, name) values
  ('c0000000-0000-0000-0000-00000000000a', 'Client A'),
  ('c0000000-0000-0000-0000-00000000000b', 'Client B')
on conflict (id) do nothing;

insert into public.client_members (user_id, client_id)
select u.id, 'c0000000-0000-0000-0000-00000000000a'
from auth.users u
where u.email = 'client-a@example.com'
on conflict do nothing;

insert into public.client_members (user_id, client_id)
select u.id, 'c0000000-0000-0000-0000-00000000000b'
from auth.users u
where u.email = 'client-b@example.com'
on conflict do nothing;

insert into public.client_settings (client_id, industries, countries, company_sizes, keywords) values
  ('c0000000-0000-0000-0000-00000000000a', '{saas,fintech}', '{US,GB}', '{11-50,51-200}', '{}'),
  ('c0000000-0000-0000-0000-00000000000b', '{healthcare}', '{DE,PL}', '{201-1000,1000+}', '{cloud}')
on conflict (client_id) do update
set industries    = excluded.industries,
    countries     = excluded.countries,
    company_sizes = excluded.company_sizes,
    keywords      = excluded.keywords;

commit;

select c.name, u.email, s.industries, s.countries, s.company_sizes, s.keywords
from public.clients c
join public.client_members m on m.client_id = c.id
join auth.users u on u.id = m.user_id
join public.client_settings s on s.client_id = c.id
order by c.name;