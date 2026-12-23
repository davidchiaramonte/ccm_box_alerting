#!/usr/bin/env python3
"""Read-only health check for a deployed CCM anomaly alerting toolkit (ccm-alerting-verify skill).

Checks the anomaly_detection dataset (tables, owner mapping, ARIMA model, daily
procedure), the Cloud Run alert service, Pub/Sub, the BigQuery connection, the
scheduled queries and their last runs, the daily trigger (CCM post-pipeline hook or
fixed schedule), recent alert delivery status, channel secrets, and, when enabled,
the real-time cost and utilization collectors.

Nothing is created, changed or deleted. BigQuery jobs are small SELECTs.

Example (from the repository root):
  python3 .agents/skills/ccm-alerting-verify/scripts/verify.py \
      --var-file terraform/environments/prod.tfvars --json-out terraform/environments/prod.verify.json
"""

import argparse
import datetime
import os
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "tools"))

import agent_gcp as g  # noqa: E402  pylint: disable=wrong-import-position

ANOMALY_OBJECTS = ["cost_anomaly_alert_log", "project_owner_mapping", "anomaly_threshold_settings",
                   "vw_project_input_data_net_cost", "vw_project_detect_anomalies_net_cost", "vw_unalerted_anomalies",
                   "arima_evaluate_project_net_cost_forecast", "vw_cud_utilization_daily"]
TRANSFERS = {
    "arima": "CCM Core - ARIMA Model Monthly Training",
    "daily": "CCM Core - Daily Anomaly Alerting Function Trigger",
    "rt_ref": "CCM Real-time Cost - Hourly reference refresh",
    "rt_arima": "CCM Real-time Cost - Daily hourly-ARIMA training",
    "util": "CCM Utilization - Daily rollup and per-resource cost",
}


def parse_args():
  p = argparse.ArgumentParser(description="Read-only health check for the CCM anomaly alerting toolkit.")
  p.add_argument("--var-file", required=True, help="terraform/environments/<env>.tfvars")
  p.add_argument("--account", help="gcloud account to use")
  p.add_argument("--json-out", help="write the results as JSON to this path")
  return p.parse_args()


def settings(path):
  v = g.load_tfvars(path)
  s = dict(v)
  for k, d in {"region": "us-central1", "location": "US", "daily_alert_channels": ["email"],
               "realtime_alert_channels": ["slack_channel"], "daily_alert_schedule": "every day 12:00",
               "enable_realtime_cost": False, "enable_realtime_alerts": False, "enable_utilization": False,
               "cud_utilization_daily_alerts": False, "cud_slack_webhook_secret_id": "",
               "realtime_dataset_id": "realtime_cost", "utilization_dataset_id": "utilization"}.items():
    s.setdefault(k, d)
  inst = s.get("instance_id") or ""
  s["ccm_dataset"] = "ccm_toolkit" + (f"_{inst}" if inst else "")
  return s


def check_dataset(report, gcp, s):
  area = "anomaly_detection"
  p, loc = s["project_id"], s["location"]
  try:
    gcp.dataset(p, "anomaly_detection")
    present = {t["tableReference"]["tableId"] for t in gcp.tables(p, "anomaly_detection")}
  except g.ApiError as e:
    report.add(area, "dataset", g.FAIL, g.describe_error(e), "Run the deploy skill (terraform apply).")
    return False
  missing = [t for t in ANOMALY_OBJECTS if t not in present]
  report.add(area, "tables and views", g.PASS if not missing else g.FAIL,
             "all present" if not missing else "missing: " + ", ".join(missing))
  try:
    model = gcp.get(f"https://bigquery.googleapis.com/bigquery/v2/projects/{p}/datasets/anomaly_detection/models/project_net_cost_forecast")
    trained = datetime.datetime.fromtimestamp(int(model.get("lastModifiedTime", 0)) / 1000, datetime.timezone.utc)
    age = (datetime.datetime.now(datetime.timezone.utc) - trained).days
    report.add(area, "ARIMA model project_net_cost_forecast", g.PASS if age <= 40 else g.WARN,
               f"last trained {trained:%Y-%m-%d} ({age} days ago)",
               "" if age <= 40 else "The monthly training transfer may be failing; check Scheduled queries below.")
  except g.ApiError as e:
    report.add(area, "ARIMA model project_net_cost_forecast", g.FAIL if e.status == 404 else g.WARN,
               "not trained yet" if e.status == 404 else g.describe_error(e),
               "terraform apply trains it (google_bigquery_job.arima_bootstrap); check the apply output, or retrain with run_transfer.py --name arima --execute (after approval)."
               if e.status == 404 else "")
  try:
    gcp.get(f"https://bigquery.googleapis.com/bigquery/v2/projects/{p}/datasets/anomaly_detection/routines/sp_run_daily_alerting")
    report.add(area, "procedure sp_run_daily_alerting", g.PASS, "exists")
  except g.ApiError as e:
    report.add(area, "procedure sp_run_daily_alerting", g.FAIL, g.describe_error(e))
  try:
    rows, _ = gcp.query(p, f"SELECT COUNT(*) AS n, COUNTIF(owner_email IS NULL OR owner_email = '') AS no_email "
                           f"FROM `{p}.anomaly_detection.project_owner_mapping`", location=loc)
    n, no_email = int(rows[0]["n"]), int(rows[0]["no_email"])
    rows2, _ = gcp.query(p, f"""SELECT COUNT(DISTINCT project_id) AS n FROM `{p}.{s['ccm_dataset']}.project_daily_spend`
                               WHERE usage_start_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 30 DAY)""", location=loc)
    active = int(rows2[0]["n"]) if rows2 else 0
    status = g.PASS if n and not no_email else g.WARN
    report.add(area, "project_owner_mapping", status, f"{n} projects mapped ({no_email} without an email); {active} projects had spend in the last 30 days",
               "" if status == g.PASS else "Load owners (deploy skill, Stage 6). Alerts for unmapped projects go only to cc_emails / the FinOps channel (NO_OWNER).")
  except g.ApiError as e:
    report.add(area, "project_owner_mapping", g.WARN, g.describe_error(e))
  try:
    rows, _ = gcp.query(p, f"""SELECT MAX(alert_log_timestamp) AS last_alert, COUNT(*) AS n_30d,
                                      STRING_AGG(DISTINCT slack_notify_status, ' | ' LIMIT 5) AS slack
                               FROM `{p}.anomaly_detection.cost_anomaly_alert_log`
                               WHERE usage_start_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 30 DAY)""", location=loc)
    r = rows[0] if rows else {}
    slack = r.get("slack") or ""
    bad = any(x in slack for x in ("NO_TOKEN", "NO_WEBHOOK", "ERROR"))
    report.add(area, "alerts in the last 30 days", g.WARN if bad else g.INFO,
               f"{r.get('n_30d', 0)} alerts; last {r.get('last_alert') or 'none'}" + (f"; Slack status: {slack}" if slack else ""),
               "Add the missing secret versions (deploy skill, Stage 6)." if bad else "")
  except g.ApiError as e:
    report.add(area, "alerts in the last 30 days", g.WARN, g.describe_error(e))
  return True


def check_service(report, gcp, s):
  area = "Alert service"
  p, env, region = s["project_id"], s["environment"], s["region"]
  try:
    svc = gcp.run_service(p, region, f"ccm-anomaly-alert-{env}")
    ready = next((c for c in svc.get("conditions", []) or [] if c.get("type") == "Ready"), {})
    ok = ready.get("state") == "CONDITION_SUCCEEDED" or svc.get("terminalCondition", {}).get("state") == "CONDITION_SUCCEEDED"
    report.add(area, f"Cloud Run ccm-anomaly-alert-{env}", g.PASS if ok else g.FAIL,
               f"revision {svc.get('latestReadyRevision', '').split('/')[-1] or 'none'}",
               "" if ok else "Check the revision's logs; the image build (Cloud Build) may have failed.")
  except g.ApiError as e:
    report.add(area, f"Cloud Run ccm-anomaly-alert-{env}", g.FAIL, g.describe_error(e))
  for kind, name in (("topics", f"ccm-cost-anomalies-{env}"), ("subscriptions", f"ccm-cost-anomalies-push-{env}")):
    try:
      gcp.get(f"https://pubsub.googleapis.com/v1/projects/{p}/{kind}/{name}")
      report.add(area, f"Pub/Sub {kind[:-1]} {name}", g.PASS, "exists")
    except g.ApiError as e:
      report.add(area, f"Pub/Sub {kind[:-1]} {name}", g.FAIL, g.describe_error(e))
  try:
    gcp.get(f"https://bigqueryconnection.googleapis.com/v1/projects/{p}/locations/{s['location'].lower()}"
            f"/connections/ccm-bigquery-cloudrun-connection-{env}")
    report.add(area, "BigQuery connection (remote function)", g.PASS, f"ccm-bigquery-cloudrun-connection-{env}")
  except g.ApiError as e:
    report.add(area, "BigQuery connection (remote function)", g.FAIL, g.describe_error(e))


def check_transfers(report, gcp, s):
  area = "Scheduled queries"
  try:
    configs = {c.get("displayName"): c for c in gcp.transfer_configs(s["project_id"], s["location"])}
  except g.ApiError as e:
    report.add(area, "list", g.WARN, g.describe_error(e))
    return
  wanted = ["arima"]
  if s["daily_alert_schedule"] is not None:
    wanted.append("daily")
  if s["enable_realtime_cost"]:
    wanted.append("rt_ref")
  if s["enable_realtime_alerts"]:
    wanted.append("rt_arima")
  if s["enable_utilization"]:
    wanted.append("util")
  for key in wanted:
    name = TRANSFERS[key]
    cfg = configs.get(name)
    if not cfg:
      report.add(area, name, g.FAIL, "not found", "Run terraform apply.")
      continue
    sched = cfg.get("schedule", "")
    try:
      runs = gcp.transfer_runs(cfg["name"], limit=1)
    except g.ApiError as e:
      report.add(area, name, g.WARN, f"{sched}; runs: " + g.describe_error(e))
      continue
    if not runs:
      report.add(area, name, g.INFO, f"{sched}; no runs yet",
                 "Normal until the 2nd of the month; the first apply already trained the model." if key == "arima" else "")
      continue
    run = runs[0]
    state = run.get("state", "")
    msg = run.get("errorStatus", {}).get("message", "")
    report.add(area, name, g.PASS if state == "SUCCEEDED" else (g.INFO if state in ("RUNNING", "PENDING") else g.FAIL),
               f"{sched}; last run {run.get('runTime', '')[:16]} {state}" + (f": {msg[:200]}" if msg else ""),
               "See ccm-alerting-troubleshoot (scheduled queries)." if state == "FAILED" else "")
  if s["daily_alert_schedule"] is None and TRANSFERS["daily"] in configs:
    report.add(area, TRANSFERS["daily"], g.WARN, "exists although daily_alert_schedule = null (alerts may run twice)",
               "Run terraform apply to remove it.")


def check_daily_trigger(report, gcp, s):
  area = "Daily trigger"
  if s["daily_alert_schedule"] is not None:
    report.add(area, "mode", g.INFO, f"fixed schedule {s['daily_alert_schedule']!r} (UTC)")
    return
  try:
    rows, _ = gcp.query(s["project_id"], f"""SELECT process_id, process_start_time, SUBSTR(process_msg, 1, 1000) AS msg
        FROM `{s['project_id']}.{s['ccm_dataset']}.billing_process` ORDER BY process_id DESC LIMIT 1""", location=s["location"])
  except g.ApiError as e:
    report.add(area, "CCM post-pipeline hook", g.WARN, g.describe_error(e))
    return
  msg = (rows[0].get("msg") or "") if rows else ""
  # A CCM run that started before sp_run_daily_alerting existed can't have called it.
  stale = False
  try:
    routine = gcp.get(f"https://bigquery.googleapis.com/bigquery/v2/projects/{s['project_id']}/datasets/anomaly_detection/routines/sp_run_daily_alerting")
    created = datetime.datetime.fromtimestamp(int(routine.get("creationTime", 0)) / 1000, datetime.timezone.utc)
    started = datetime.datetime.fromisoformat(rows[0]["process_start_time"]) if rows and rows[0].get("process_start_time") else None
    stale = bool(started and started < created)
  except (g.ApiError, ValueError, TypeError):
    pass
  if stale and "sp_run_daily_alerting: OK" not in msg:
    report.add(area, "CCM post-pipeline hook", g.INFO,
               f"the last CCM run ({rows[0]['process_start_time'][:16]}) started before sp_run_daily_alerting existed; the next CCM run should log OK",
               "To check now, start a CCM run from the CCM repository (ccm-core-deploy run_pipeline.py --execute, after approval).")
    report.fact("hook_status", "not yet run since deploy")
    return
  if "sp_run_daily_alerting: OK" in msg:
    report.add(area, "CCM post-pipeline hook", g.PASS, f"last CCM run ({rows[0]['process_start_time'][:16]}) called sp_run_daily_alerting: OK")
  elif "sp_run_daily_alerting: FAIL" in msg:
    report.add(area, "CCM post-pipeline hook", g.FAIL, "last CCM run: sp_run_daily_alerting FAILED",
               "See ccm-alerting-troubleshoot (daily trigger).")
  else:
    report.add(area, "CCM post-pipeline hook", g.WARN, "the last CCM run didn't call sp_run_daily_alerting",
               f"Add \"{s['project_id']}.anomaly_detection.sp_run_daily_alerting\" to post_pipeline_procedures in the CCM "
               "tfvars, apply, and push workflow_settings.yaml (or wait for the next CCM run if you just did).")


def check_secrets(report, gcp, s):
  area = "Channel secrets"
  env = s["environment"]
  daily = set(s["daily_alert_channels"] or [])
  rt = set(s["realtime_alert_channels"] or []) if s["enable_realtime_alerts"] else set()
  wanted = []
  if "email" in daily | rt:
    wanted.append(f"ccm-alert-smtp-credentials-{env}")
  if "slack_dm" in daily | rt:
    wanted.append(f"ccm-slack-bot-token-{env}")
  if "slack_channel" in daily or (s["cud_utilization_daily_alerts"] and not s["cud_slack_webhook_secret_id"]):
    wanted.append(f"ccm-daily-slack-webhook-{env}")
  if s["cud_slack_webhook_secret_id"]:
    wanted.append(s["cud_slack_webhook_secret_id"])
  if s["enable_realtime_alerts"]:
    wanted.append(f"ccm-rt-slack-webhook-{env}")
  for secret in wanted:
    try:
      versions = gcp.secret_versions(s["project_id"], secret)
      report.add(area, secret, g.PASS if versions else g.WARN, f"{len(versions)} enabled version(s)" if versions else "no version yet",
                 "" if versions else "The user adds it in their own terminal (deploy skill, Stage 6). Never paste the value into chat.")
    except g.ApiError as e:
      report.add(area, secret, g.FAIL if e.status == 404 else g.WARN, g.describe_error(e))


def check_collector(report, gcp, s, key):
  p, env, region, loc = s["project_id"], s["environment"], s["region"], s["location"]
  if key == "rt":
    area, job, ds = "Real-time cost", f"ccm-rt-cost-collector-{env}", s["realtime_dataset_id"]
    sql = f"""SELECT MAX(window_start) AS newest, TIMESTAMP_DIFF(CURRENT_TIMESTAMP(), MAX(window_start), MINUTE) AS lag_min
              FROM `{p}.{ds}.rt_metric_samples` WHERE window_start >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 1 DAY)"""
    max_lag = 30
  else:
    area, job, ds = "Utilization", f"ccm-util-collector-{env}", s["utilization_dataset_id"]
    sql = f"""SELECT MAX(hour) AS newest, TIMESTAMP_DIFF(CURRENT_TIMESTAMP(), MAX(hour), MINUTE) AS lag_min
              FROM `{p}.{ds}.util_metrics_hourly` WHERE hour >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 3 DAY)"""
    max_lag = 180
  job_ok = False
  try:
    execs = gcp.run_executions(p, region, job, limit=3)
    if execs:
      e = execs[0]
      done = e.get("completionTime")
      failed = int(e.get("failedCount", 0) or 0)
      ok = done and not failed
      job_ok = bool(ok)
      report.add(area, f"job {job}", g.PASS if ok else (g.INFO if not done else g.FAIL),
                 f"last execution {e.get('createTime', '')[:16]}: " + ("succeeded" if ok else ("running" if not done else f"{failed} task(s) failed")),
                 "" if ok or not done else "Read the execution's logs (Cloud Run > Jobs).")
    else:
      report.add(area, f"job {job}", g.WARN, "no executions yet", "Wait for the scheduler, or check the Cloud Scheduler job.")
  except g.ApiError as e:
    report.add(area, f"job {job}", g.FAIL, g.describe_error(e))
  try:
    sched = gcp.scheduler_job(p, region, job)
    report.add(area, f"scheduler {job}", g.PASS if sched.get("state") == "ENABLED" else g.WARN,
               f"{sched.get('schedule')} ({sched.get('state')})")
  except g.ApiError as e:
    report.add(area, f"scheduler {job}", g.WARN, g.describe_error(e))
  try:
    rows, _ = gcp.query(p, sql, location=loc)
    r = rows[0] if rows else {}
    if not r.get("newest"):
      if job_ok:
        report.add(area, "freshness", g.INFO,
                   "the job runs, but no rows yet: the metrics projects may have no resources it measures "
                   + ("(GCE, GKE, Bigtable, Pub/Sub, VM egress, Cloud NAT)" if key == "rt" else "for the selected services")
                   + ", or Monitoring access is missing (look for PERMISSION_DENIED in the job's logs)")
      else:
        report.add(area, "freshness", g.WARN, "no recent rows", "Check the job's last execution and its Monitoring permissions.")
    else:
      lag = int(r["lag_min"])
      report.add(area, "freshness", g.PASS if lag <= max_lag else g.WARN, f"newest {r['newest'][:16]} ({lag} min ago)")
  except g.ApiError as e:
    report.add(area, "freshness", g.WARN, g.describe_error(e))
  if key == "util":
    try:
      rows, _ = gcp.query(p, f"""SELECT MAX(usage_date) AS newest_cost FROM `{p}.{ds}.util_resource_cost_daily`
                                 WHERE usage_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 10 DAY)""", location=loc)
      newest = rows[0].get("newest_cost") if rows else None
      report.add(area, "per-resource cost (detailed export)", g.PASS if newest else g.WARN,
                 f"newest cost date {newest}" if newest else "no cost rows in the last 10 days",
                 "" if newest else "Check the detailed export and the scheduler service account's read access (caveat U-B).")
      rows, _ = gcp.query(p, f"SELECT service, COUNT(*) AS n FROM `{p}.{ds}.vw_util_recommendations` GROUP BY service ORDER BY n DESC",
                          location=loc)
      report.add(area, "recommendations", g.INFO, ", ".join(f"{r['service']}: {r['n']}" for r in rows) or "none yet (normal in the first days)")
    except g.ApiError as e:
      report.add(area, "per-resource cost / recommendations", g.WARN, g.describe_error(e))


def main():
  args = parse_args()
  report = g.Report("CCM anomaly alerting health check (read-only)")
  try:
    s = settings(args.var_file)
  except (OSError, ValueError) as e:
    report.add("Inputs", "tfvars", g.FAIL, str(e))
    report.print_table()
    return 1
  if g.looks_like_placeholder(s.get("project_id", "")):
    report.add("Inputs", "project_id", g.FAIL, f"{s.get('project_id')!r} is a placeholder")
    report.print_table()
    return 1
  if s.get("instance_id") is None:
    report.add("Inputs", "instance_id", g.FAIL, f"not set in {args.var_file}",
               "Terraform requires it: the CCM toolkit's instance_id (\"\" when blank).")
    report.print_table()
    return 1
  try:
    gcp = g.Gcp(args.account)
  except g.ApiError as e:
    report.add("Identity", "gcloud token", g.FAIL, e.message, "Run `gcloud auth login`.")
    report.print_table()
    return 1
  report.add("Identity", "gcloud account", g.INFO, gcp.active_account() or "unknown")
  if check_dataset(report, gcp, s):
    check_service(report, gcp, s)
    check_transfers(report, gcp, s)
    check_daily_trigger(report, gcp, s)
    check_secrets(report, gcp, s)
    if s["enable_realtime_cost"]:
      check_collector(report, gcp, s, "rt")
    if s["enable_utilization"]:
      check_collector(report, gcp, s, "util")
  report.print_table()
  report.write_json(args.json_out, {k: v for k, v in s.items()})
  return report.exit_code()


if __name__ == "__main__":
  sys.exit(main())
