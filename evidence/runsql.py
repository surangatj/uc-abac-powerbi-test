#!/usr/bin/env python3
"""Run one SQL statement on a Databricks SQL warehouse as a given CLI profile.

Prints the result (or the exact error) and appends a JSON line to evidence/run-log.jsonl.
Usage: runsql.py <profile> <label> "<sql>"     (or pipe SQL on stdin)
Env:   WH = warehouse id (required)
"""
import datetime
import json
import os
import subprocess
import sys
import time

prof, label = sys.argv[1], sys.argv[2]
sql = sys.argv[3] if len(sys.argv) > 3 else sys.stdin.read()
wh = os.environ["WH"]
env = dict(os.environ, AZURE_CONFIG_DIR=os.path.expanduser("<azure-config-dir>"))
LOG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "run-log.jsonl")
IDENTITY = {
    "<privileged-profile>": "privileged (workspace admin user, member of pii_readers)",
    "<restricted-profile>": "restricted (service principal, not in pii_readers)",
}


def api(method, path, body=None):
    cmd = ["databricks", "api", method, path, "-p", prof, "-o", "json"]
    if body is not None:
        cmd += ["--json", json.dumps(body)]
    r = subprocess.run(cmd, capture_output=True, text=True, env=env)
    if r.returncode != 0:
        return {"cli_error": (r.stderr or r.stdout).strip()}
    return json.loads(r.stdout) if r.stdout.strip() else {}


resp = api("post", "/api/2.0/sql/statements", {
    "warehouse_id": wh, "statement": sql, "wait_timeout": "50s",
    "on_wait_timeout": "CONTINUE", "format": "JSON_ARRAY", "disposition": "INLINE",
})
while resp.get("status", {}).get("state") in ("PENDING", "RUNNING"):
    time.sleep(3)
    resp = api("get", f"/api/2.0/sql/statements/{resp['statement_id']}")

state = resp.get("status", {}).get("state", "CLI_ERROR" if "cli_error" in resp else "?")
err = resp.get("status", {}).get("error") or ({"message": resp["cli_error"]} if "cli_error" in resp else None)
cols = [c["name"] for c in resp.get("manifest", {}).get("schema", {}).get("columns", [])]
rows = (resp.get("result") or {}).get("data_array") or []
total = resp.get("manifest", {}).get("total_row_count", len(rows))

print(f"-- [{label}] as {prof} -> {state}")
if err:
    print("ERROR:", err.get("error_code", ""), "|", err.get("message", ""))
if cols:
    print(" | ".join(cols))
    for r in rows[:30]:
        print(" | ".join("NULL" if v is None else str(v) for v in r))
    if total and total > 30:
        print(f"... ({total} rows total)")

with open(LOG, "a") as f:
    f.write(json.dumps({
        "ts": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
        "label": label, "identity": IDENTITY.get(prof, prof), "sql": sql.strip(),
        "state": state, "error": err, "columns": cols, "rows": rows[:60], "total_rows": total,
    }, ensure_ascii=False) + "\n")
