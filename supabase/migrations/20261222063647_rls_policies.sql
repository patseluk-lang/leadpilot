-- Row Level Security for every table exposed through the Supabase API.
-- Catalog writes, queue access and client onboarding are server-side only.

alter table public.clients          enable row level security;
alter table public.client_members   enable row level security;
alter table public.client_settings  enable row level security;
alter table public.companies        enable row level security;
alter table public.contacts         enable row level security;
alter table public.client_leads     enable row level security;
alter table public.enrichment_queue enable row level security;

-- Workspaces and membership: read-only for members

create policy clients_select_member
  on public.clients
  for select
  to authenticated
  using (
    exists (
      select 1
      from public.client_members m
      where m.client_id = clients.id
        and m.user_id = (select auth.uid())
    )
  );

create policy client_members_select_own
  on public.client_members
  for select
  to authenticated
  using (user_id = (select auth.uid()));

-- Client settings: members read and update, onboarding is server-side

create policy client_settings_select_member
  on public.client_settings
  for select
  to authenticated
  using (
    exists (
      select 1
      from public.client_members m
      where m.client_id = client_settings.client_id
        and m.user_id = (select auth.uid())
    )
  );

create policy client_settings_update_member
  on public.client_settings
  for update
  to authenticated
  using (
    exists (
      select 1
      from public.client_members m
      where m.client_id = client_settings.client_id
        and m.user_id = (select auth.uid())
    )
  )
  with check (
    exists (
      select 1
      from public.client_members m
      where m.client_id = client_settings.client_id
        and m.user_id = (select auth.uid())
    )
  );

revoke update on public.client_settings from anon, authenticated;
grant update (industries, countries, company_sizes, keywords)
  on public.client_settings to authenticated;

-- Shared catalog: readable by any authenticated user, no client writes

create policy companies_select_authenticated
  on public.companies
  for select
  to authenticated
  using (true);

create policy contacts_select_authenticated
  on public.contacts
  for select
  to authenticated
  using (true);

-- Lead lists: full access to own workspaces only

create policy client_leads_select_member
  on public.client_leads
  for select
  to authenticated
  using (
    exists (
      select 1
      from public.client_members m
      where m.client_id = client_leads.client_id
        and m.user_id = (select auth.uid())
    )
  );

create policy client_leads_insert_member
  on public.client_leads
  for insert
  to authenticated
  with check (
    exists (
      select 1
      from public.client_members m
      where m.client_id = client_leads.client_id
        and m.user_id = (select auth.uid())
    )
  );

create policy client_leads_update_member
  on public.client_leads
  for update
  to authenticated
  using (
    exists (
      select 1
      from public.client_members m
      where m.client_id = client_leads.client_id
        and m.user_id = (select auth.uid())
    )
  )
  with check (
    exists (
      select 1
      from public.client_members m
      where m.client_id = client_leads.client_id
        and m.user_id = (select auth.uid())
    )
  );

create policy client_leads_delete_member
  on public.client_leads
  for delete
  to authenticated
  using (
    exists (
      select 1
      from public.client_members m
      where m.client_id = client_leads.client_id
        and m.user_id = (select auth.uid())
    )
  );

revoke update on public.client_leads from anon, authenticated;
grant update (status, notes) on public.client_leads to authenticated;

-- Enrichment queue: no policies, no client privileges

revoke all on public.enrichment_queue from anon, authenticated;