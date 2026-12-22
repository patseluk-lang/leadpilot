-- request_enrichment: the output column "status" clashed with the
-- enrichment_queue.status column in the ON CONFLICT predicate.
-- CREATE OR REPLACE keeps the existing owner and grants.

create or replace function public.request_enrichment(p_company_id uuid)
returns table (task_id uuid, status text)
language plpgsql
security definer
set search_path = ''
as $$
#variable_conflict use_column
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