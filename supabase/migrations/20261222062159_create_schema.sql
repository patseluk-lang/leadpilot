-- Schema: tables, constraints and updated_at triggers.
-- RLS, functions and matching indexes are added in later migrations.

create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

-- Client workspaces

create table public.clients (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  created_at timestamptz not null default now()
);

create table public.client_members (
  user_id    uuid not null references auth.users (id) on delete cascade,
  client_id  uuid not null references public.clients (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, client_id)
);

create index client_members_client_id_idx on public.client_members (client_id);

create table public.client_settings (
  client_id     uuid primary key references public.clients (id) on delete cascade,
  industries    text[] not null default '{}',
  countries     text[] not null default '{}',
  company_sizes text[] not null default '{}',
  keywords      text[] not null default '{}',
  updated_at    timestamptz not null default now(),
  constraint client_settings_company_sizes_check
    check (company_sizes <@ array['1-10', '11-50', '51-200', '201-1000', '1000+'])
);

create trigger client_settings_set_updated_at
  before update on public.client_settings
  for each row execute function public.set_updated_at();

-- Shared catalog

create table public.companies (
  id                uuid primary key default gen_random_uuid(),
  name              text not null,
  domain            text unique,
  country           text not null,
  industry          text not null,
  employee_count    integer not null,
  size_bucket       text generated always as (
    case
      when employee_count <= 10   then '1-10'
      when employee_count <= 50   then '11-50'
      when employee_count <= 200  then '51-200'
      when employee_count <= 1000 then '201-1000'
      else '1000+'
    end
  ) stored,
  description       text,
  search_vector     tsvector generated always as (
    to_tsvector('english', coalesce(name, '') || ' ' || coalesce(description, ''))
  ) stored,
  enrichment_status text not null default 'not_requested',
  updated_at        timestamptz not null default now(),
  constraint companies_domain_lower_check check (domain = lower(domain)),
  constraint companies_country_check check (country ~ '^[A-Z]{2}$'),
  constraint companies_employee_count_check check (employee_count > 0),
  constraint companies_enrichment_status_check
    check (enrichment_status in ('not_requested', 'pending', 'processing', 'succeeded', 'failed'))
);

create trigger companies_set_updated_at
  before update on public.companies
  for each row execute function public.set_updated_at();

create table public.contacts (
  id         uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies (id) on delete cascade,
  full_name  text not null,
  title      text,
  email      text,
  source     text not null,
  updated_at timestamptz not null default now(),
  constraint contacts_email_lower_check check (email = lower(email))
);

create unique index contacts_email_unique_idx
  on public.contacts (email)
  where email is not null;

create index contacts_company_id_idx on public.contacts (company_id);

create trigger contacts_set_updated_at
  before update on public.contacts
  for each row execute function public.set_updated_at();

-- Private lead lists

create table public.client_leads (
  client_id  uuid not null references public.clients (id) on delete cascade,
  company_id uuid not null references public.companies (id) on delete cascade,
  status     text not null default 'new',
  notes      text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint client_leads_client_company_key unique (client_id, company_id),
  constraint client_leads_status_check
    check (status in ('new', 'contacted', 'qualified', 'rejected'))
);

create index client_leads_company_id_idx on public.client_leads (company_id);

create trigger client_leads_set_updated_at
  before update on public.client_leads
  for each row execute function public.set_updated_at();

-- Enrichment queue

create table public.enrichment_queue (
  id              uuid primary key default gen_random_uuid(),
  company_id      uuid not null references public.companies (id) on delete cascade,
  status          text not null default 'pending',
  attempts        integer not null default 0,
  available_at    timestamptz not null default now(),
  locked_at       timestamptz,
  idempotency_key text not null unique,
  last_error      text,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  constraint enrichment_queue_status_check
    check (status in ('pending', 'processing', 'succeeded', 'failed')),
  constraint enrichment_queue_attempts_check check (attempts >= 0)
);

create unique index enrichment_queue_one_active_per_company_idx
  on public.enrichment_queue (company_id)
  where status in ('pending', 'processing');

create trigger enrichment_queue_set_updated_at
  before update on public.enrichment_queue
  for each row execute function public.set_updated_at();