#!/usr/bin/env python3
"""Start a scheduled query (BigQuery Data Transfer) now, for example the first ARIMA training (ccm-alerting-deploy, Stage 7).

THIS SCRIPT CHANGES THINGS when run with --execute: it starts a transfer run, which
runs BigQuery jobs (ARIMA training reads project_daily_spend and trains a model).
Ask the user before running it with --execute. Without --execute it only shows the
transfer config and its last runs.

Examples (from the repository root):
  python3 .agents/skills/ccm-alerting-deploy/scripts/run_transfer.py --var-file terraform/environments/prod.tfvars --name arima
  python3 .agents/skills/ccm-alerting-deploy/scripts/run_transfer.py --var-file terraform/environments/prod.tfvars --name arima --execute
"""

import argparse
import datetime
import os
import sys
import time

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "tools"))

import agent_gcp as g  # noqa: E402  pylint: disable=wrong-import-position

NAMES = {
    "arima": "CCM Core - ARIMA Model Monthly Training",
    "daily": "CCM Core - Daily Anomaly Alerting Function Trigger",
    "rt_ref": "CCM Real-time Cost - Hourly reference refresh",
    "rt_arima": "CCM Real-time Cost - Daily hourly-ARIMA training",
    "util": "CCM Utilization - Daily rollup and per-resource cost",
}


def main():
  p = argparse.ArgumentParser(description="Show or start (--execute) a CCM scheduled query.")
  p.add_argument("--var-file", required=True)
  p.add_argument("--name", required=True, help="one of: " + ", ".join(NAMES) + ", or the exact display name")
  p.add_argument("--execute", action="store_true", help="start a run now")
  p.add_argument("--account")
  args = p.parse_args()

  v = g.load_tfvars(args.var_file)
  project, location = v["project_id"], v.get("location", "US")
  display = NAMES.get(args.name, args.name)
  gcp = g.Gcp(args.account)
  configs = [c for c in gcp.transfer_configs(project, location) if c.get("displayName") == display]
  if not configs:
    print(f"No scheduled query named {display!r} in {project} ({location}). Has terraform apply run?")
    return 1
  cfg = configs[0]
  print(f"{display}\n  {cfg['name']}\n  schedule: {cfg.get('schedule')}  service account: {cfg.get('serviceAccountName', 'n/a')}")
  for run in gcp.transfer_runs(cfg["name"], limit=3):
    print(f"  run {run.get('runTime', '')[:19]}: {run.get('state')} {run.get('errorStatus', {}).get('message', '')[:200]}")
  if not args.execute:
    print("\nNothing started. Rerun with --execute (after the user approves) to start a run now.")
    return 0

  now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
  started = gcp.post(f"https://bigquerydatatransfer.googleapis.com/v1/{cfg['name']}:startManualRuns",
                     {"requestedRunTime": now})
  runs = started.get("runs", [])
  if not runs:
    print("The API returned no run:", started)
    return 1
  run_name = runs[0]["name"]
  print(f"\nStarted {run_name}")
  state = runs[0].get("state", "PENDING")
  for _ in range(120):
    if state in ("SUCCEEDED", "FAILED", "CANCELLED"):
      break
    time.sleep(15)
    run = gcp.get(f"https://bigquerydatatransfer.googleapis.com/v1/{run_name}")
    state = run.get("state", state)
    print(f"  [{time.strftime('%H:%M:%S')}] {state}")
  if state != "SUCCEEDED":
    msg = gcp.get(f"https://bigquerydatatransfer.googleapis.com/v1/{run_name}").get("errorStatus", {}).get("message", "")
    print(f"Run ended {state}: {msg}")
    return 1
  print("Run succeeded.")
  return 0


if __name__ == "__main__":
  sys.exit(main())
