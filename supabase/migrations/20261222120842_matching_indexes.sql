-- Indexes for lead matching (match_leads).
-- Added in a separate migration so that query plans can be measured on the
-- same data before and after indexing (see benchmarks/ and README).

-- Settings filters: industry, country and size_bucket are checked together
-- in every call, so one composite index covers all three.
create index companies_filter_idx
  on public.companies (industry, country, size_bucket);

-- Keyword full-text match on name and description.
create index companies_search_vector_idx
  on public.companies using gin (search_vector);