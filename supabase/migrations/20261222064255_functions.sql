-- Client-facing and worker functions, plus the n8n database role.

-- Role used by n8n. Created without login; the password is set manually
-- (see README), so no secret is stored in the repository.

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'n8n_worker') then
    create role n8n_worker nologin;
  end if;
end;
$$;

grant usage on schema public to n8n_worker;

-- ---------------------------------------------------------------------------
-- Client-facing functions
-- ---------------------------------------------------------------------------

-- Returns a page of companies that match the client's settings and are not
-- yet in the client's lead list. Keyset pagination on (name, id).
create function public.match_leads(
  p_client_id  uuid,
  p_limit      integer default 50,
  p_after_name text    default null,
  p_after_id   uuid    default null
)
returns table (
  id                uuid,
  name              text,
  domain            text,
  country           text,
  industry          text,
  employee_count    integer,
  size_bucket       text,
  description       text,
  enrichment_status text
)
language plpgsql
stable
security invoker
set search_path = ''
as $$
declare
  v_settings public.client_settings;
  v_query    tsquery;
begin
  if not exists (
    select 1
    from public.client_members m
    where m.client_id = p_client_id
      and m.user_id = auth.uid()
  ) then
    raise exception 'not_a_member' using errcode = '42501';
  end if;

  if p_limit is null or p_limit < 1 or p_limit > 100 then
    raise exception 'invalid_limit' using errcode = '22023';
  end if;

  if (p_after_name is null) <> (p_after_id is null) then
    raise exception 'invalid_cursor' using errcode = '22023';
  end if;

  select s.* into v_settings
  from public.client_settings s
  where s.client_id = p_client_id;

  if not found then
    return;
  end if;

  if cardinality(v_settings.keywords) > 0 then
    v_query := websearch_to_tsquery('english', array_to_string(v_settings.keywords, ' or '));
  end if;

  return query execute $q$
    select c.id, c.name, c.domain, c.country, c.industry,
           c.employee_count, c.size_bucket, c.description, c.enrichment_status
    from public.companies c
    where c.industry = any ($1)
      and c.country = any ($2)
      and c.size_bucket = any ($3)
      and ($4::tsquery is null or c.search_vector @@ $4)
      and ($5::text is null or (c.name, c.id) > ($5, $6))
      and not exists (
        select 1
        from public.client_leads l
        where l.client_id = $7
          and l.company_id = c.id
      )
    order by c.name, c.id
    limit $8
  $q$
  using v_settings.industries, v_settings.countries, v_settings.company_sizes,
        v_query, p_after_name, p_after_id, p_client_id, p_limit;
end;
$$;

-- Creates an enrichment task for a company in one of the caller's lead lists.
-- If an active task already exists, returns it instead of creating another.
create function public.request_enrichment(p_company_id uuid)
returns table (task_id uuid, status text)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := gen_random_uuid();
begin
  if not exists (
    select 1
    from public.client_leads l
    join public.client_members m on m.client_id = l.client_id
    where l.company_id = p_company_id
      and m.user_id = auth.uid()
  ) then
    raise exception 'not_in_lead_list' using errcode = '42501';
  end if;

  insert into public.enrichment_queue (id, company_id, idempotency_key)
  values (v_id, p_company_id, 'enrich:' || p_company_id || ':' || v_id)
  on conflict (company_id) where status in ('pending', 'processing') do nothing;

  if found then
    update public.companies c
    set enrichment_status = 'pending'
    where c.id = p_company_id;
  end if;

  return query
  select q.id, q.status
  from public.enrichment_queue q
  where q.company_id = p_company_id
    and q.status in ('pending', 'processing');
end;
$$;

-- Returns the state of the latest enrichment task of a company.
create function public.get_enrichment_status(p_company_id uuid)
returns table (status text, attempts integer, last_error text, updated_at timestamptz)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;

  if not exists (select 1 from public.companies c where c.id = p_company_id) then
    raise exception 'company_not_found' using errcode = 'P0002';
  end if;

  return query
  select q.status, q.attempts, q.last_error, q.updated_at
  from public.enrichment_queue q
  where q.company_id = p_company_id
  order by q.created_at desc
  limit 1;

  if not found then
    return query
    select c.enrichment_status, 0, null::text, c.updated_at
    from public.companies c
    where c.id = p_company_id;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Worker functions (n8n only)
-- ---------------------------------------------------------------------------

-- Atomically claims a pending task that is due. Returns no rows if the task
-- is not pending, not due yet, or locked by a concurrent execution.
create function public.claim_enrichment_task(p_task_id uuid)
returns table (
  task_id         uuid,
  company_id      uuid,
  company_name    text,
  domain          text,
  attempts        integer,
  idempotency_key text
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_company_id uuid;
  v_attempts   integer;
  v_key        text;
begin
  with candidate as (
    select q.id
    from public.enrichment_queue q
    where q.id = p_task_id
      and q.status = 'pending'
      and q.available_at <= now()
    for update skip locked
  )
  update public.enrichment_queue q
  set status = 'processing',
      locked_at = now(),
      attempts = q.attempts + 1
  from candidate
  where q.id = candidate.id
  returning q.company_id, q.attempts, q.idempotency_key
  into v_company_id, v_attempts, v_key;

  if not found then
    return;
  end if;

  update public.companies c
  set enrichment_status = 'processing'
  where c.id = v_company_id;

  return query
  select p_task_id, c.id, c.name, c.domain, v_attempts, v_key
  from public.companies c
  where c.id = v_company_id;
end;
$$;

-- Stores the enrichment result and marks the task succeeded.
-- Returns false if the task is not in processing (for example, a repeated
-- delivery after success), so a successful result is never overwritten.
create function public.complete_enrichment_task(
  p_task_id     uuid,
  p_description text,
  p_contacts    jsonb
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_company_id uuid;
begin
  if p_contacts is null or jsonb_typeof(p_contacts) <> 'array' then
    raise exception 'invalid_payload' using errcode = '22023';
  end if;

  select q.company_id into v_company_id
  from public.enrichment_queue q
  where q.id = p_task_id
    and q.status = 'processing'
  for update;

  if not found then
    return false;
  end if;

  update public.companies c
  set description = p_description,
      enrichment_status = 'succeeded'
  where c.id = v_company_id;

  insert into public.contacts (company_id, full_name, title, email, source)
  select distinct on (coalesce(x.email, gen_random_uuid()::text))
         v_company_id, x.full_name, x.title, x.email, 'enrichment'
  from (
    select r.full_name, r.title, nullif(lower(trim(r.email)), '') as email
    from jsonb_to_recordset(p_contacts) as r (full_name text, title text, email text)
    where r.full_name is not null
  ) x
  on conflict (email) where email is not null do update
  set company_id = excluded.company_id,
      full_name  = excluded.full_name,
      title      = excluded.title,
      source     = excluded.source;

  update public.enrichment_queue q
  set status = 'succeeded',
      locked_at = null,
      last_error = null
  where q.id = p_task_id;

  return true;
end;
$$;

-- Records an error. Permanent errors and exhausted attempts move the task to
-- failed; otherwise it returns to pending with available_at set to the retry
-- time. The returned retry_in_seconds is used by the n8n Wait node.
create function public.fail_enrichment_task(
  p_task_id             uuid,
  p_error               text,
  p_permanent           boolean default false,
  p_retry_after_seconds integer default null
)
returns table (status text, available_at timestamptz, retry_in_seconds integer)
language plpgsql
security definer
set search_path = ''
as $$
declare
  c_max_attempts constant integer := 5;
  v_company_id   uuid;
  v_attempts     integer;
  v_delay        integer;
begin
  select q.company_id, q.attempts into v_company_id, v_attempts
  from public.enrichment_queue q
  where q.id = p_task_id
    and q.status = 'processing'
  for update;

  if not found then
    return;
  end if;

  if p_permanent or v_attempts >= c_max_attempts then
    update public.enrichment_queue q
    set status = 'failed',
        locked_at = null,
        last_error = p_error
    where q.id = p_task_id;

    update public.companies c
    set enrichment_status = 'failed'
    where c.id = v_company_id;

    return query select 'failed'::text, null::timestamptz, null::integer;
    return;
  end if;

  v_delay := coalesce(p_retry_after_seconds, (30 * power(2, v_attempts - 1))::integer);

  update public.enrichment_queue q
  set status = 'pending',
      locked_at = null,
      last_error = p_error,
      available_at = now() + make_interval(secs => v_delay)
  where q.id = p_task_id;

  update public.companies c
  set enrichment_status = 'pending'
  where c.id = v_company_id;

  return query
  select 'pending'::text, q.available_at, v_delay
  from public.enrichment_queue q
  where q.id = p_task_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges
-- ---------------------------------------------------------------------------

revoke execute on function public.match_leads(uuid, integer, text, uuid)  from public, anon;
revoke execute on function public.request_enrichment(uuid)                from public, anon;
revoke execute on function public.get_enrichment_status(uuid)             from public, anon;

grant execute on function public.match_leads(uuid, integer, text, uuid)   to authenticated;
grant execute on function public.request_enrichment(uuid)                 to authenticated;
grant execute on function public.get_enrichment_status(uuid)              to authenticated;

revoke execute on function public.claim_enrichment_task(uuid)                         from public, anon, authenticated;
revoke execute on function public.complete_enrichment_task(uuid, text, jsonb)         from public, anon, authenticated;
revoke execute on function public.fail_enrichment_task(uuid, text, boolean, integer)  from public, anon, authenticated;

grant execute on function public.claim_enrichment_task(uuid)                          to n8n_worker;
grant execute on function public.complete_enrichment_task(uuid, text, jsonb)          to n8n_worker;
grant execute on function public.fail_enrichment_task(uuid, text, boolean, integer)   to n8n_worker;