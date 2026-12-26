"""Concurrent claiming test for the enrichment queue.

Opens several database connections at once and lets all of them claim the
same task. Exactly one must succeed. pgTAP cannot cover this case because
it runs in a single session.

Usage (local Supabase must be running):
    python scripts/test_concurrent_claim.py
"""

import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

CONTAINER = "supabase_db_LeadPilot"
DOMAIN = "concurrent-claim.example.com"
WORKERS = 10
HOLD_SECONDS = 3


def psql(*statements):
    command = [
        "docker", "exec", CONTAINER,
        "psql", "-U", "postgres", "-d", "postgres",
        "-v", "ON_ERROR_STOP=1", "-qAt",
    ]
    for statement in statements:
        command += ["-c", statement]
    result = subprocess.run(command, capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(result.stderr.strip())
    return result.stdout.splitlines()


def delete_fixture():
    psql(f"delete from public.companies where domain = '{DOMAIN}'")


def create_task():
    company_id = psql(
        "insert into public.companies (name, domain, country, industry, employee_count) "
        f"values ('Concurrent Claim', '{DOMAIN}', 'US', 'saas', 30) returning id"
    )[0]
    # Inserted as processing and then moved to pending, so that the insert
    # trigger does not send the webhook and n8n does not join the race.
    task_id = psql(
        "insert into public.enrichment_queue (company_id, idempotency_key, status) "
        f"values ('{company_id}', 'concurrent-claim:{company_id}', 'processing') returning id"
    )[0]
    psql(
        "update public.enrichment_queue set status = 'pending', available_at = now() "
        f"where id = '{task_id}'"
    )
    return task_id


def claim(task_id):
    # The transaction stays open for a while, so all connections overlap.
    output = psql(
        "begin",
        f"select count(*) from public.claim_enrichment_task('{task_id}')",
        f"select pg_sleep({HOLD_SECONDS})",
        "commit",
    )
    return int(output[0])


def main():
    delete_fixture()
    try:
        task_id = create_task()
        with ThreadPoolExecutor(max_workers=WORKERS) as pool:
            results = list(pool.map(claim, [task_id] * WORKERS))
        attempts = int(psql(
            f"select attempts from public.enrichment_queue where id = '{task_id}'"
        )[0])
    finally:
        delete_fixture()

    print(f"connections: {WORKERS}, successful claims: {sum(results)}, attempts: {attempts}")
    if sum(results) == 1 and attempts == 1:
        print("PASS")
        return 0
    print("FAIL")
    return 1


if __name__ == "__main__":
    sys.exit(main())