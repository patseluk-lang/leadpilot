# Changelog

## 1.0.0 - 2026-12-26

- Added the n8n workflow "Enrich company" with retries, `Retry-After` support and permanent failures.
- Added a database webhook on new queue tasks. The address and the secret header are read from Supabase Vault.
- Added a manual recovery script for lost events and stale tasks.
- Added a concurrent claiming test and included it in CI.
- Added the README and this changelog.

## 0.2.0 - 2026-12-22

- Added indexes for lead matching and measurements before and after on 20,000 and 200,000 companies.
- Added the mock enrichment API and Docker Compose for n8n.
- Moved local Supabase ports to 44320-44329 to avoid ranges reserved by Windows.
- Database tests no longer depend on existing local data.

## 0.1.0 - 2026-12-22

- Added the schema, constraints, RLS policies and column-level grants.
- Added functions for lead matching, enrichment requests and the queue worker.
- Fixed an ambiguous column reference in `request_enrichment`.
- Added pgTAP tests and a GitHub Actions workflow.
- Added the synthetic data generator and a script for two test clients.
