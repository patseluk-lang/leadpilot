# LeadPilot

[![Database tests](https://github.com/patseluk-lang/leadpilot/actions/workflows/db-tests.yml/badge.svg)](https://github.com/patseluk-lang/leadpilot/actions/workflows/db-tests.yml)

A compact service for finding potential B2B clients. All workspaces share one catalog of companies and contacts, while search settings and lead lists are private to each workspace. Companies are enriched asynchronously by an n8n workflow that is started by a database event.

What the project shows:

- multi-tenant access control with Postgres Row Level Security, covered by tests;
- lead matching in SQL with keyset pagination and measured indexes;
- a queue in Postgres with atomic claiming, retries, `Retry-After` support and manual recovery;
- n8n connected through a database role that can only execute worker functions.

## Architecture

```mermaid
flowchart LR
    U[Client app<br/>Supabase SDK] -->|JWT| API[Supabase API]
    API -->|RLS| DB[(Postgres)]
    DB -->|INSERT into enrichment_queue<br/>pg_net + secret header| F[Tailscale Funnel<br/>/webhook only]
    F --> N[n8n<br/>Enrich company]
    N -->|API key from n8n credentials| E[Enrichment API<br/>mock in this repo]
    N -->|role n8n_worker<br/>worker functions only| DB
```

1. A user adds a company to a lead list and calls `request_enrichment`.
2. The insert into `enrichment_queue` fires a trigger that sends a webhook to n8n.
3. n8n claims the task, calls the enrichment API and stores the result through SQL functions.
4. The user reads the state with `get_enrichment_status`.

No timer polls the queue.

## Repository layout

| Path | Content |
|---|---|
| `supabase/migrations` | schema, RLS, functions, indexes, webhook trigger |
| `supabase/tests/database` | pgTAP tests |
| `scripts` | data generator, test clients, benchmark, queue recovery, concurrency test |
| `benchmarks` | full `EXPLAIN (ANALYZE, BUFFERS)` output before and after indexing |
| `mock-api` | Flask mock of the enrichment API |
| `n8n` | the workflow as JSON, without secrets |
| `docker-compose.yml` | n8n and the mock API |

## Requirements

- Docker, Node.js 20 or later, Python 3.9 or later (standard library only, for the concurrency test)
- For the full enrichment flow: a Linux host with Docker Compose and Tailscale. It can be behind carrier-grade NAT, no port forwarding is needed.

The workflow was tested with n8n 3.7.4.

## Local setup

Commands are for the Windows command prompt and run from the project root. In a Unix shell, replace `\` in paths with `/`.

### 1. Database

```
npm ci
npx supabase start
```

The first start applies all migrations. `npx supabase db reset` rebuilds the database from the migrations at any time; it removes all data, so repeat steps 2, 3, 5 and 7 after it.

The local ports are 44320-44329 instead of the default 54320-54329, because Windows can reserve ranges above 49152 and block the default ones.

### 2. Test data

```
docker exec -i supabase_db_LeadPilot psql -U postgres -d postgres -v company_count=20000 < scripts\generate_data.sql
```

The script replaces the whole catalog. The output is the same on every run with the same `company_count`. All contact emails are under the reserved `example.com` domain.

### 3. Test clients

Open Studio at http://127.0.0.1:44323, go to Authentication > Users > Add user > Create new user and create `client-a@example.com` and `client-b@example.com`. Then run:

```
docker exec -i supabase_db_LeadPilot psql -U postgres -d postgres < scripts\create_test_clients.sql
```

A new client needs only rows: one in `clients`, one in `client_settings` and one in `client_members`. No code changes.

### 4. n8n and the mock API

On the server, copy `docker-compose.yml`, `.env.example` and `mock-api/` into one directory, create `.env` from `.env.example`, then run:

```
docker compose up -d --build
```

| Variable | Purpose |
|---|---|
| `N8N_ENCRYPTION_KEY` | encrypts credentials stored by n8n |
| `N8N_WEBHOOK_URL` | public Funnel URL of the server, with a trailing slash |
| `MOCK_API_KEY` | key expected by the mock API in `X-API-Key` |
| `WEBHOOK_SECRET` | value of the `X-Webhook-Secret` header sent by the database |

Both containers listen on 127.0.0.1 only. Publish the webhook path and nothing else:

```
sudo tailscale funnel --bg --https=443 --set-path=/webhook http://127.0.0.1:5678/webhook
```

The n8n editor stays private. Open it through an SSH tunnel at http://localhost:15678:

```
ssh -N -L 15678:127.0.0.1:5678 user@server
```

### 5. Database role for n8n

The migration creates `n8n_worker` without login, so there is no password in the repository. Open `psql`:

```
docker exec -it supabase_db_LeadPilot psql -U postgres -d postgres
```

and enable the role:

```
alter role n8n_worker login;
\password n8n_worker
```

n8n connects to port 44322 of the machine that runs Supabase, here over Tailscale. The firewall of that machine should accept the port only from the Tailscale range `100.64.0.0/10`.

### 6. Workflow

In n8n, create three credentials:

| Name | Type | Value |
|---|---|---|
| `LeadPilot DB (n8n_worker)` | Postgres | database host, port 44322, user `n8n_worker` |
| `Mock enrichment API key` | Header Auth | `X-API-Key` and `MOCK_API_KEY` |
| `LeadPilot webhook secret` | Header Auth | `X-Webhook-Secret` and `WEBHOOK_SECRET` |

Import `n8n/enrich-company.workflow.json`, check the credential selected in every node and publish the workflow. The two Header Auth credentials are easy to mix up: the Webhook node uses the webhook secret, the Call enrichment API node uses the API key.

### 7. Webhook address and secret

Both values are stored in Supabase Vault. In `psql`:

```sql
select vault.create_secret('https://your-server.your-tailnet.ts.net/webhook/enrich-company', 'enrichment_webhook_url');
select vault.create_secret('value of WEBHOOK_SECRET', 'enrichment_webhook_secret');
```

Without them tasks are still created, and the database only logs a warning.

## Data model

| Table | Content | Access for a signed-in user |
|---|---|---|
| `clients` | workspaces | read own |
| `client_members` | user to workspace links | read own |
| `client_settings` | one search configuration per client | read and update own |
| `companies` | shared catalog | read |
| `contacts` | shared contacts | read |
| `client_leads` | private lead lists | full access to own, update limited to `status` and `notes` |
| `enrichment_queue` | enrichment tasks | none |

Membership is checked in `client_members` by every policy. Catalog writes, queue writes and onboarding are server-side only. `n8n_worker` has no table privileges, only `EXECUTE` on the three worker functions.

## API

The examples use `supabase-js` with a user session:

```js
import { createClient } from '@supabase/supabase-js'

const supabase = createClient('http://127.0.0.1:44321', PUBLISHABLE_KEY)
await supabase.auth.signInWithPassword({ email: 'client-a@example.com', password })
```

### Settings

```js
await supabase.from('client_settings').select().eq('client_id', clientId).single()

await supabase.from('client_settings')
  .update({ industries: ['saas'], countries: ['US'], company_sizes: ['11-50'], keywords: ['cloud'] })
  .eq('client_id', clientId)
```

`company_sizes` accepts `1-10`, `11-50`, `51-200`, `201-1000` and `1000+`. An empty `industries`, `countries` or `company_sizes` matches nothing. Empty `keywords` turns the keyword filter off; several keywords match any of them.

### Matched leads

```js
const { data: page } = await supabase.rpc('match_leads', { p_client_id: clientId, p_limit: 50 })

const last = page.at(-1)
await supabase.rpc('match_leads', {
  p_client_id: clientId, p_limit: 50, p_after_name: last.name, p_after_id: last.id
})
```

### Lead list

```js
await supabase.from('client_leads').insert({ client_id: clientId, company_id: companyId })

await supabase.from('client_leads')
  .update({ status: 'contacted', notes: 'Call on Monday' })
  .eq('client_id', clientId).eq('company_id', companyId)

await supabase.from('client_leads').delete()
  .eq('client_id', clientId).eq('company_id', companyId)
```

Statuses: `new`, `contacted`, `qualified`, `rejected`.

### Enrichment

```js
await supabase.rpc('request_enrichment', { p_company_id: companyId })
await supabase.rpc('get_enrichment_status', { p_company_id: companyId })
```

### Function reference

| Function | Parameters | Returns | Errors |
|---|---|---|---|
| `match_leads` | `p_client_id`, `p_limit` (1-100, default 50), `p_after_name`, `p_after_id` | `id`, `name`, `domain`, `country`, `industry`, `employee_count`, `size_bucket`, `description`, `enrichment_status` | `not_a_member` (42501), `invalid_limit`, `invalid_cursor` (22023) |
| `request_enrichment` | `p_company_id` | `task_id`, `status` | `not_in_lead_list` (42501) |
| `get_enrichment_status` | `p_company_id` | `status`, `attempts`, `last_error`, `updated_at` | `not_authenticated` (42501), `company_not_found` (P0002) |

Adding the same company twice fails with a unique violation (23505). Adding a lead to another client's list fails with an RLS violation (42501).

`request_enrichment` returns the active task if there is one. After a failure, calling it again creates a new task, which is the manual restart.

## Queue behavior

| API response | Result |
|---|---|
| 200 with a valid body | company and contacts updated, task `succeeded` |
| 429 | retried after `Retry-After`, or after the default delay if the header is missing |
| 5xx, timeout, network error | retried with a delay of 30, 60, 120 and 240 seconds |
| other 4xx, invalid body | task `failed`, no retry |
| 5 attempts used | task `failed`, reason in `last_error` |

A task is claimed with `FOR UPDATE SKIP LOCKED` and only while it is `pending` and due, so concurrent or repeated deliveries do not call the API twice.

The mock API switches modes on request, which makes success, 429, 500 and 422 reproducible. On the server:

```
curl -X PUT localhost:8000/_mock/mode -H "X-API-Key: $MOCK_API_KEY" -H "Content-Type: application/json" -d '{"mode":"rate_limit_429","times":1,"retry_after":7}'
```

Modes: `success`, `error_500`, `rate_limit_429`, `invalid_422`. `GET /_mock/calls` returns the number of calls per domain.

Observed in full runs through Funnel and n8n on 2026-12-26:

| Scenario | Final status | Attempts | API calls | Time |
|---|---|---|---|---|
| success | succeeded | 1 | 1 | not recorded |
| one 429 with `Retry-After: 7` | succeeded | 2 | 2 | 7.8 s |
| 422 | failed | 1 | 1 | not recorded |
| 500 on every call | failed | 5 | 5 | 7 min 32 s |
| 3 repeated deliveries after success | succeeded | 1 | no new calls | |

### Recovery

If n8n was unavailable, run:

```
docker exec -i supabase_db_LeadPilot psql -U postgres -d postgres < scripts\recover_queue.sql
```

The script returns tasks stuck in `processing` for more than 15 minutes to `pending` and sends the webhook again for every pending task that is due. It is safe to run repeatedly.

## Index measurements

Environment: AMD Ryzen 5 7520U, 15.3 GB RAM, Windows 11 Home, Docker Desktop with 8 CPUs and 7.4 GiB of memory, PostgreSQL 17.12.

Method: `scripts/benchmark_matching.sql` makes one warm-up call, runs `EXPLAIN (ANALYZE, BUFFERS)` once per query, then calls `match_leads` five times. The queries run as the client's user with RLS active. The data set before and after indexing is identical. Data was in the Postgres cache, so disk reads are not measured.

Indexes: `companies_filter_idx` on `(industry, country, size_bucket)` and a GIN index `companies_search_vector_idx` on `search_vector`.

Query execution time from `EXPLAIN ANALYZE`, single run:

| Query | 20,000 before | 20,000 after | 200,000 before | 200,000 after |
|---|---|---|---|---|
| Client A, first page | 4.6 ms | 0.8 ms | 46.1 ms | 5.3 ms |
| Client A, second page | 10.0 ms | 0.9 ms | 45.6 ms | 4.9 ms |
| Client B, first page with a keyword | 4.1 ms | 0.5 ms | 39.0 ms | 1.9 ms |

Full `match_leads` call, median of 5:

| Client | 20,000 before | 20,000 after | 200,000 before | 200,000 after |
|---|---|---|---|---|
| A | 6.1 ms | 3.0 ms | 45.8 ms | 5.6 ms |
| B | 4.6 ms | 2.0 ms | 40.2 ms | 3.4 ms |

Before indexing, every query read the whole table with a sequential scan. After indexing, all of them use `companies_filter_idx`. The planner adds the GIN index only on 200,000 companies; on 20,000 the filter index leaves 130 rows and checking the keyword on them is cheaper.

## Tests

```
npx supabase test db
python scripts\test_concurrent_claim.py
```

- 58 pgTAP checks: RLS between two clients, matching filters, pagination, uniqueness of leads, the full task life cycle and function privileges. Each file runs in a transaction that is rolled back, so local data is kept.
- The concurrency test opens 10 connections that claim the same task at the same time and expects exactly one success.

Both run in GitHub Actions on every push and pull request. The n8n workflow is not part of CI; it was checked manually with the scenarios listed above.

## Limitations and trade-offs

- Database webhooks are not retried. A lost event waits for the recovery script.
- A Supabase Free project is paused after a week of low activity, so the local environment is the reference one.
- Only the mock enrichment API is connected. A real provider needs its own URL, credential and response mapping in the workflow.
- The rate limit is handled on response, after a 429. There is no request budget in front of the API.
- Any member who has a company in a lead list can enrich it again, even after a success.
- A contact email is unique across the catalog. If enrichment returns a known email for another company, the contact moves to that company.
- No user invitations, roles or billing.
