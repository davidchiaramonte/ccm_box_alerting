#!/usr/bin/env python3
"""Read-only preflight checks for deploying the CCM anomaly alerting toolkit (ccm-alerting-deploy skill).

Checks local tools, the gcloud identity, the target project (permissions, APIs,
billing, org policies, the default compute service account Cloud Build uses), the
CCM toolkit prerequisite (dataset, tables, last run, history, pipeline service
account), the billing exports (standard, and detailed for utilization), metrics
projects, alert channels and existing resources. Prints a table and writes JSON
for the deployment summary.

Nothing is created, changed or deleted. BigQuery jobs are small SELECTs on the CCM
tables (a few KB to MB).

Example (from the repository root):
  python3 .agents/skills/ccm-alerting-deploy/scripts/preflight.py \
      --var-file terraform/environments/prod.tfvars \
      --json-out terraform/environments/prod.preflight.json
"""

import argparse
import datetime
import os
import re
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "tools"))

import agent_gcp as g  # noqa: E402  pylint: disable=wrong-import-position

TERRAFORM_MIN = (1, 3, 0)
BASE_APIS = ["aiplatform.googleapis.com", "artifactregistry.googleapis.com", "bigqueryconnection.googleapis.com",
             "bigquerydatatransfer.googleapis.com", "bigquery.googleapis.com", "cloudbuild.googleapis.com",
             "cloudresourcemanager.googleapis.com", "iam.googleapis.com", "pubsub.googleapis.com", "run.googleapis.com",
             "secretmanager.googleapis.com", "serviceusage.googleapis.com", "storage.googleapis.com"]
COLLECTOR_APIS = ["cloudscheduler.googleapis.com", "monitoring.googleapis.com"]
DEPLOYER_PERMISSIONS = [
    "resourcemanager.projects.get", "resourcemanager.projects.getIamPolicy", "resourcemanager.projects.setIamPolicy",
    "serviceusage.services.enable", "iam.serviceAccounts.create", "iam.serviceAccounts.setIamPolicy",
    "iam.serviceAccounts.actAs", "bigquery.datasets.create", "bigquery.jobs.create", "bigquery.connections.create",
    "bigquery.transfers.update", "run.services.create", "artifactregistry.repositories.create",
    "cloudbuild.builds.create", "pubsub.topics.create", "secretmanager.secrets.create",
]
COLLECTOR_PERMISSIONS = ["run.jobs.create", "cloudscheduler.jobs.create"]
ORG_POLICIES = {
    "constraints/gcp.resourceLocations": "can block the BigQuery location or the region",
    "constraints/run.allowedIngress": "the alert service uses ingress 'all' (Pub/Sub push and the BigQuery remote function call it)",
    "constraints/iam.allowedPolicyMemberDomains": "can block IAM grants to principals outside your domain",
    "constraints/iam.automaticIamGrantsForDefaultServiceAccounts": "when enforced, the default compute service account has no roles; Terraform grants the ones Cloud Build needs",
}
CHANNELS = {"email", "slack_dm", "slack_channel"}


def parse_args():
  p = argparse.ArgumentParser(description="Read-only preflight checks for the CCM anomaly alerting deployment.")
  p.add_argument("--var-file", help="terraform/environments/<env>.tfvars")
  p.add_argument("--project", help="overrides project_id")
  p.add_argument("--environment", help="overrides environment")
  p.add_argument("--instance-id", help="overrides instance_id (must match the CCM toolkit)")
  p.add_argument("--account", help="gcloud account to use (default: the active account)")
  p.add_argument("--json-out", help="write the results as JSON to this path")
  p.add_argument("--no-org-policy", action="store_true", help="skip org policy checks")
  return p.parse_args()


def settings(args, report):
  v = {}
  if args.var_file:
    try:
      v = g.load_tfvars(args.var_file)
      report.add("Inputs", "tfvars", g.PASS, f"read {len(v)} values from {args.var_file}")
    except (OSError, ValueError) as e:
      report.add("Inputs", "tfvars", g.FAIL, f"could not read {args.var_file}: {e}")
  s = dict(v)
  s["project_id"] = args.project or v.get("project_id")
  s["environment"] = args.environment or v.get("environment")
  s["instance_id"] = args.instance_id if args.instance_id is not None else v.get("instance_id")
  if s["instance_id"] is None:
    report.add("Inputs", "instance_id", g.FAIL, "not set" + (f" in {args.var_file}" if args.var_file else ""),
               "Terraform requires it: the CCM toolkit's instance_id (\"\" when blank), in the tfvars or --instance-id.")
  s["instance_id"] = s["instance_id"] or ""
  defaults = {
      "region": "us-central1", "location": "US", "time_zone": "America/Los_Angeles",
      "daily_alert_channels": ["email"], "realtime_alert_channels": ["slack_channel"],
      "daily_alert_schedule": "every day 12:00", "enable_recommendations_in_alerts": False,
      "smtp_user": "change-me-smtp-user-email@yourdomain.com", "cc_emails": "",
      "enable_realtime_cost": False, "enable_realtime_alerts": False, "realtime_metrics_projects": [],
      "enable_utilization": False, "utilization_services": [], "utilization_include_recommendations": False,
      "utilization_recommendations_view": "", "utilization_metrics_projects": [], "raw_billing_detailed_table_name": "",
      "cud_utilization_daily_alerts": False, "cud_unused_realtime_alerts": False, "cud_slack_webhook_secret_id": "",
      "manage_external_iam": True, "deletion_protection": True,
  }
  for k, d in defaults.items():
    s.setdefault(k, d)
  inst = s["instance_id"]
  env = s["environment"] or "<env>"
  s["ccm_dataset"] = "ccm_toolkit" + (f"_{inst}" if inst else "")
  s["ccm_sa"] = "gsvc-ccm-toolkit" + (f"-{inst.replace('_', '-')}" if inst else "") + f"@{s['project_id']}.iam.gserviceaccount.com"
  s["sa"] = {name: f"gsvc-ccm-{name}-{env}@{s['project_id']}.iam.gserviceaccount.com"
             for name in ("cloudrun", "scheduler", "pubsub-sub", "datastudio", "rt-collector")}
  s["collector"] = bool(s["enable_realtime_cost"] or s["enable_utilization"])
  channels = set(s["daily_alert_channels"] or []) | (set(s["realtime_alert_channels"] or []) if s["enable_realtime_alerts"] else set())
  s["channels"] = sorted(channels)
  return s


def check_local(report):
  area = "Local tools"
  report.add(area, "python", g.PASS, sys.version.split()[0])
  ok, ver = g.tool_version("gcloud")
  report.add(area, "gcloud", g.PASS if ok else g.FAIL, ver or "not found",
             "Install the Google Cloud CLI. Terraform calls `gcloud builds submit` to build the container images.")
  ok, ver = g.tool_version("terraform")
  if not ok:
    report.add(area, "terraform", g.WARN, "not found (needed in apply mode)", "Install Terraform >= 1.3, or use prepare-only mode.")
  elif g.version_tuple(ver) < TERRAFORM_MIN:
    report.add(area, "terraform", g.FAIL, f"{ver} is older than 1.3.0", "Upgrade Terraform.")
  else:
    report.add(area, "terraform", g.PASS, ver)


def check_identity(report, gcp):
  area = "Identity"
  account = gcp.active_account()
  report.add(area, "gcloud account", g.INFO, account or "unknown", "Confirm with the user that this is the account to deploy with.")
  report.fact("gcloud_account", account)
  if os.environ.get("GOOGLE_OAUTH_ACCESS_TOKEN"):
    report.add(area, "Terraform credentials", g.INFO, "GOOGLE_OAUTH_ACCESS_TOKEN is set (expires after about an hour; the first apply builds images and can take 15-20 minutes)")
    return
  code, out, _ = g.run(["gcloud", "auth", "application-default", "print-access-token"], timeout=60)
  if code != 0 or not out:
    report.add(area, "Terraform credentials", g.WARN, "no Application Default Credentials",
               "Run `gcloud auth application-default login`, or export GOOGLE_OAUTH_ACCESS_TOKEN=$(gcloud auth print-access-token).")
  else:
    report.add(area, "Terraform credentials", g.PASS, "Application Default Credentials available")


def check_project(report, gcp, s, args):
  area = "Target project"
  p = s["project_id"]
  if not p or g.looks_like_placeholder(p):
    report.add(area, "project_id", g.FAIL, f"{p!r} is not set or is a placeholder",
               "Set project_id to the project where the CCM toolkit is deployed.")
    return False
  try:
    info = gcp.project(p)
    report.add(area, "project", g.PASS if info.get("lifecycleState") == "ACTIVE" else g.FAIL,
               f"{p} (number {info.get('projectNumber')}, {info.get('lifecycleState')})")
    s["project_number"] = info.get("projectNumber")
    report.fact("project_number", s["project_number"])
  except g.ApiError as e:
    report.add(area, "project", g.FAIL, g.describe_error(e))
    return False
  try:
    enabled = gcp.billing_info(p).get("billingEnabled", False)
    report.add(area, "billing", g.PASS if enabled else g.FAIL, "enabled" if enabled else "not enabled",
               "Link the project to a billing account.")
  except g.ApiError as e:
    report.add(area, "billing", g.WARN, "could not read billing status: " + g.describe_error(e))
  perms = DEPLOYER_PERMISSIONS + (COLLECTOR_PERMISSIONS if s["collector"] else [])
  try:
    missing = sorted(set(perms) - gcp.granted_permissions(p, perms))
    report.add(area, "deployer permissions", g.PASS if not missing else g.FAIL,
               "all present" if not missing else "missing: " + ", ".join(missing),
               "Use an account with roles/owner on the project, or the roles in references/iam-and-apis.md.")
  except g.ApiError as e:
    report.add(area, "deployer permissions", g.WARN, "could not test: " + g.describe_error(e))
  try:
    enabled = gcp.enabled_services(p)
    report.fact("enabled_apis", sorted(enabled))
    wanted = BASE_APIS + ["compute.googleapis.com"] + (COLLECTOR_APIS if s["collector"] else [])
    missing = [a for a in wanted if a not in enabled]
    report.add(area, "APIs", g.PASS if not missing else g.INFO,
               "all enabled" if not missing else "missing: " + ", ".join(missing)
               + " (turned on by scripts/enable_apis.py at Stage 4, and managed by Terraform)")
    if "cloudresourcemanager.googleapis.com" not in enabled:
      report.add(area, "Cloud Resource Manager API", g.WARN, "off: Terraform reads the project through it",
                 "Turn it on with the other missing APIs: scripts/enable_apis.py (lists them; --yes after the user approves).")
  except g.ApiError as e:
    report.add(area, "APIs", g.WARN, "could not list enabled APIs: " + g.describe_error(e))
  # Cloud Build runs as the default compute service account; Terraform grants it storage and logging roles.
  compute_sa = f"{s['project_number']}-compute@developer.gserviceaccount.com"
  try:
    gcp.service_account(p, compute_sa)
    report.add(area, "default compute service account", g.PASS, f"{compute_sa} exists (Cloud Build uses it)")
  except g.ApiError as e:
    if e.status == 404:
      report.add(area, "default compute service account", g.WARN, f"{compute_sa} doesn't exist",
                 "It appears when the Compute Engine API is turned on. Terraform grants it roles for Cloud Build, so it "
                 "must exist before apply: scripts/enable_apis.py turns Compute Engine on and waits for the account.")
    else:
      report.add(area, "default compute service account", g.WARN, g.describe_error(e))
  if not args.no_org_policy:
    for constraint, why in ORG_POLICIES.items():
      try:
        pol = gcp.effective_policy(p, constraint)
        rules = pol.get("spec", {}).get("rules", []) or []
        desc = []
        for r in rules:
          if "values" in r:
            vals = r["values"]
            desc.append("allowed: " + ", ".join(vals.get("allowedValues", [])[:6]) if vals.get("allowedValues")
                        else "denied: " + ", ".join(vals.get("deniedValues", [])[:6]))
          elif r.get("enforce") is not None:
            desc.append("enforced" if r["enforce"] else "not enforced")
          elif r.get("denyAll"):
            desc.append("deny all")
          elif r.get("allowAll"):
            desc.append("allow all")
        text = "; ".join(desc) or "not set"
        restrictive = any(d.startswith(("allowed", "denied", "deny all")) for d in desc)
        status = g.INFO if constraint.endswith("DefaultServiceAccounts") else (g.WARN if restrictive else g.PASS)
        report.add("Org policies", constraint, status, text, why if restrictive or status == g.INFO else "")
      except g.ApiError as e:
        report.add("Org policies", constraint, g.SKIP, g.describe_error(e))
  return True


def check_ccm(report, gcp, s):
  area = "CCM toolkit (prerequisite)"
  p, d = s["project_id"], s["ccm_dataset"]
  try:
    ds = gcp.dataset(p, d)
  except g.ApiError as e:
    report.add(area, f"dataset {d}", g.FAIL, g.describe_error(e),
               "Deploy the CCM toolkit first, in this project (its ccm-core-deploy skill), and make sure instance_id matches.")
    return
  loc = ds.get("location", "")
  report.add(area, f"dataset {d}", g.PASS if g.same_location(loc, s["location"]) else g.FAIL, f"location {loc}",
             "" if g.same_location(loc, s["location"]) else f"Set location = \"{loc}\" to match the CCM dataset.")
  try:
    tables = {t["tableReference"]["tableId"] for t in gcp.tables(p, d)}
  except g.ApiError as e:
    report.add(area, "tables", g.FAIL, g.describe_error(e))
    return
  needed = ["project_daily_spend", "vw_gcp_billing_export_daily_summary", "billing_process"]
  missing = [t for t in needed if t not in tables]
  report.add(area, "tables", g.PASS if not missing else g.FAIL, "present" if not missing else "missing: " + ", ".join(missing),
             "Run the CCM pipeline once (ccm-core-deploy, Stage 7)." if missing else "")
  needs_recs = s["enable_recommendations_in_alerts"] or (s["enable_utilization"] and s["utilization_include_recommendations"]
                                                          and not s["utilization_recommendations_view"])
  if needs_recs:
    ok = "vw_active_recommendations" in tables
    report.add(area, "vw_active_recommendations", g.PASS if ok else g.FAIL, "present" if ok else "missing",
               "" if ok else "Set enable_recommendations = true (and the Recommender export) in the CCM toolkit and run it, "
               "or turn off enable_recommendations_in_alerts / utilization_include_recommendations.")
  if "billing_process" in tables:
    try:
      rows, _ = gcp.query(p, f"""SELECT process_id, process_status, process_end_time, SUBSTR(process_msg, 1, 400) AS msg
                               FROM `{p}.{d}.billing_process` ORDER BY process_id DESC LIMIT 1""", location=loc)
      if rows:
        r = rows[0]
        status = r.get("process_status") or ("SUCCEEDED?" if r.get("process_end_time") else "RUNNING")
        report.add(area, "last CCM run", g.PASS if status.startswith("SUCCEEDED") else g.WARN, f"run {r['process_id']}: {status}",
                   "" if status.startswith("SUCCEEDED") else "Fix the CCM pipeline first (ccm-core-troubleshoot).")
        if "sp_run_daily_alerting" in (r.get("msg") or ""):
          report.add(area, "post-pipeline hook", g.INFO, "the CCM pipeline already calls sp_run_daily_alerting")
          s["hook_seen"] = True
    except g.ApiError as e:
      if "Unrecognized name: process_status" in e.message:
        report.add(area, "last CCM run", g.WARN, "billing_process has no process_status column (older CCM version)",
                   "Upgrade the CCM toolkit to the current version first.")
      else:
        report.add(area, "last CCM run", g.WARN, g.describe_error(e))
  if "project_daily_spend" in tables:
    try:
      rows, _ = gcp.query(p, f"""SELECT MIN(usage_start_date) AS first_d, MAX(usage_start_date) AS last_d,
                                        COUNT(DISTINCT project_id) AS projects
                                 FROM `{p}.{d}.project_daily_spend` WHERE usage_start_date >= '2000-01-01'""", location=loc)
      r = rows[0] if rows else {}
      if r.get("first_d"):
        days = (datetime.date.fromisoformat(r["last_d"]) - datetime.date.fromisoformat(r["first_d"])).days + 1
        if days < 90:
          fix = ("Under about 90 days the daily anomaly model is unreliable: deploy, but keep the daily alert trigger off "
                 "(daily_alert_schedule = null, and sp_run_daily_alerting not yet in the CCM toolkit's "
                 f"post_pipeline_procedures) until around "
                 f"{datetime.date.fromisoformat(r['first_d']) + datetime.timedelta(days=90)}. A new billing export "
                 "holds at most about 2 months.")
        elif days < 395:
          fix = "The model trains on the trailing 400 days; with less, yearly seasonality is weaker."
        else:
          fix = ""
        report.add(area, "history for ARIMA", g.PASS if days >= 395 else g.WARN,
                   f"{r['first_d']} → {r['last_d']} ({days} days, {r['projects']} projects)", fix)
        report.fact("ccm_history_days", days)
      else:
        report.add(area, "history for ARIMA", g.FAIL, "project_daily_spend is empty", "Run the CCM pipeline first.")
    except g.ApiError as e:
      report.add(area, "history for ARIMA", g.WARN, g.describe_error(e))
  try:
    gcp.service_account(p, s["ccm_sa"])
    report.add(area, "CCM pipeline service account", g.PASS, f"{s['ccm_sa']} (gets read access to anomaly_detection for the hook)")
  except g.ApiError as e:
    report.add(area, "CCM pipeline service account", g.FAIL if e.status == 404 else g.WARN,
               f"{s['ccm_sa']}: " + g.describe_error(e), "instance_id must match the CCM deployment.")


def check_exports(report, gcp, s):
  area = "Billing exports"
  bp, bd, bt = s.get("raw_billing_project_id"), s.get("raw_billing_dataset_name"), s.get("raw_billing_table_name")
  if not (bp and bd and bt) or any(g.looks_like_placeholder(x) for x in (bp, bd, bt)):
    report.add(area, "raw_billing_*", g.FAIL, f"{bp}.{bd}.{bt} is not set or is a placeholder",
               "Use the same billing export as the CCM toolkit.")
    return
  try:
    t = gcp.table(bp, bd, bt)
    loc = t.get("location", "")
    report.add(area, f"{bp}.{bd}.{bt}", g.PASS if g.same_location(loc, s["location"]) else g.FAIL,
               f"standard export, location {loc}", "" if g.same_location(loc, s["location"]) else "Location must match.")
  except g.ApiError as e:
    report.add(area, f"{bp}.{bd}.{bt}", g.FAIL, g.describe_error(e))
  if s["enable_utilization"]:
    detailed = s["raw_billing_detailed_table_name"] or bt.replace("gcp_billing_export_v1_", "gcp_billing_export_resource_v1_")
    try:
      gcp.table(bp, bd, detailed)
      report.add(area, f"detailed export {detailed}", g.PASS, "found (per-resource cost for utilization)")
    except g.ApiError as e:
      report.add(area, f"detailed export {detailed}", g.WARN, g.describe_error(e),
                 "Without the detailed export, utilization collects metrics but cost and savings stay empty (caveat U-B). "
                 "Set raw_billing_detailed_table_name if it has another name.")
  needs_grant = s["enable_realtime_cost"] or s["enable_utilization"] or s["cud_utilization_daily_alerts"]
  if needs_grant and bp != s["project_id"]:
    try:
      can = "bigquery.datasets.update" in gcp.granted_permissions(bp, ["bigquery.datasets.update"])
    except g.ApiError:
      can = False
    who = []
    if s["enable_realtime_cost"] or s["enable_utilization"]:
      who.append(s["sa"]["scheduler"])
    if s["cud_utilization_daily_alerts"]:
      who.append(s["sa"]["cloudrun"])
    grant = f"roles/bigquery.dataViewer on dataset {bp}.{bd} for " + ", ".join(who)
    if s["manage_external_iam"] and not can:
      report.add(area, "IAM on the export dataset", g.WARN, f"this account may not be able to grant {grant}",
                 "Set manage_external_iam = false and ask the billing project's admin to make the grant.")
    else:
      report.add(area, "IAM on the export dataset", g.INFO,
                 ("Terraform will grant " if s["manage_external_iam"] else "An admin must grant ") + grant
                 + (" (an IAM change outside the project: needs the user's explicit yes)" if s["manage_external_iam"] else ""))


def check_metrics_projects(report, gcp, s):
  if not s["collector"]:
    return
  area = "Metrics projects (Cloud Monitoring)"
  projects = []
  if s["enable_realtime_cost"]:
    projects += s["realtime_metrics_projects"] or [s["project_id"]]
  if s["enable_utilization"]:
    projects += s["utilization_metrics_projects"] or [s["project_id"]]
  for mp in sorted(set(projects)):
    if g.looks_like_placeholder(mp):
      report.add(area, mp, g.FAIL, "placeholder", "Set the metrics-scope project (or the list of projects) to read metrics from.")
      continue
    try:
      can = "resourcemanager.projects.setIamPolicy" in gcp.granted_permissions(mp, ["resourcemanager.projects.setIamPolicy"])
    except g.ApiError as e:
      report.add(area, mp, g.WARN, g.describe_error(e))
      continue
    grant = f"roles/monitoring.viewer for {s['sa']['rt-collector']}"
    if mp == s["project_id"]:
      report.add(area, mp, g.INFO, f"Terraform grants {grant} (same project)")
    elif s["manage_external_iam"] and not can:
      report.add(area, mp, g.WARN, f"this account can't grant {grant}",
                 "Set manage_external_iam = false and have an admin of that project make the grant.")
    else:
      report.add(area, mp, g.INFO, ("Terraform will grant " if s["manage_external_iam"] else "An admin must grant ") + grant
                 + (" (IAM outside the project: needs an explicit yes)" if s["manage_external_iam"] else ""))


def check_channels(report, s):
  area = "Alert channels"
  bad = [c for c in s["channels"] if c not in CHANNELS]
  if bad:
    report.add(area, "channel names", g.FAIL, ", ".join(bad), "Use email, slack_dm and/or slack_channel.")
  report.add(area, "daily", g.INFO, ", ".join(s["daily_alert_channels"] or []) or "none")
  if s["enable_realtime_alerts"]:
    report.add(area, "real-time", g.INFO, ", ".join(s["realtime_alert_channels"] or []) or "none")
  env = s["environment"] or "<env>"
  if "email" in s["channels"]:
    if g.looks_like_placeholder(s["smtp_user"]):
      report.add(area, "smtp_user", g.FAIL, f"{s['smtp_user']!r} is a placeholder", "Set the mailbox that sends alerts.")
    else:
      report.add(area, "smtp_user", g.PASS, f"{s['smtp_user']} via {s.get('smtp_server', 'smtp.gmail.com')}:{s.get('smtp_port', 587)}")
    if g.looks_like_placeholder(s["cc_emails"]):
      report.add(area, "cc_emails", g.WARN, f"{s['cc_emails']!r} looks like a placeholder")
    report.add(area, "secret to fill after apply", g.INFO, f"ccm-alert-smtp-credentials-{env} (SMTP app password)")
  if "slack_dm" in s["channels"]:
    report.add(area, "secret to fill after apply", g.INFO, f"ccm-slack-bot-token-{env} (Slack bot token, xoxb-…)")
  if "slack_channel" in (s["daily_alert_channels"] or []) or (s["cud_utilization_daily_alerts"] and not s["cud_slack_webhook_secret_id"]):
    report.add(area, "secret to fill after apply", g.INFO, f"ccm-daily-slack-webhook-{env} (incoming webhook URL)")
  if s["enable_realtime_alerts"]:
    report.add(area, "secret to fill after apply", g.INFO, f"ccm-rt-slack-webhook-{env} (incoming webhook URL)")
  if s["enable_realtime_alerts"] and not s["enable_realtime_cost"]:
    report.add(area, "enable_realtime_alerts", g.FAIL, "needs enable_realtime_cost = true")
  if s["cud_unused_realtime_alerts"] and not (s["enable_realtime_alerts"] and "slack_channel" in (s["realtime_alert_channels"] or [])):
    report.add(area, "cud_unused_realtime_alerts", g.WARN, "needs enable_realtime_alerts and slack_channel in realtime_alert_channels")
  if s["daily_alert_schedule"] is None:
    report.add(area, "daily trigger", g.INFO if s.get("hook_seen") else g.WARN,
               "daily_alert_schedule = null: the CCM pipeline must call anomaly_detection.sp_run_daily_alerting",
               "" if s.get("hook_seen") else f"After this apply, add \"{s['project_id']}.anomaly_detection.sp_run_daily_alerting\" "
               "to post_pipeline_procedures in the CCM tfvars, apply there, and push workflow_settings.yaml.")
  else:
    report.add(area, "daily trigger", g.INFO, f"fixed schedule {s['daily_alert_schedule']!r} (UTC); it must run after the CCM pipeline")


def check_existing(report, gcp, s):
  area = "Existing resources"
  p = s["project_id"]
  try:
    gcp.dataset(p, "anomaly_detection")
    report.add(area, "dataset anomaly_detection", g.INFO, "already exists (existing deployment, or a clash: check the Terraform state)")
  except g.ApiError as e:
    report.add(area, "dataset anomaly_detection", g.PASS if e.status == 404 else g.WARN,
               "doesn't exist yet" if e.status == 404 else g.describe_error(e))
  try:
    gcp.run_service(p, s["region"], f"ccm-anomaly-alert-{s['environment']}")
    report.add(area, "Cloud Run service", g.INFO, f"ccm-anomaly-alert-{s['environment']} already exists")
  except g.ApiError as e:
    if e.status == 404 or g.api_disabled(e):
      report.add(area, "Cloud Run service", g.PASS, "doesn't exist yet" + (" (the Cloud Run API is off)" if g.api_disabled(e) else ""))
    else:
      report.add(area, "Cloud Run service", g.SKIP, g.describe_error(e))
  tf_dir = os.path.join(ROOT, "terraform")
  backend = any(re.search(r'^\s*backend\s+"gcs"', open(os.path.join(tf_dir, f), encoding="utf-8").read(), re.M)
                for f in os.listdir(tf_dir) if f.endswith(".tf"))
  local_state = os.path.exists(os.path.join(tf_dir, "terraform.tfstate"))
  if backend:
    report.add(area, "Terraform state", g.PASS, "a GCS backend is configured")
  else:
    report.add(area, "Terraform state", g.WARN if s["environment"] == "pd" else g.INFO,
               "local terraform.tfstate exists" if local_state else "no GCS backend: state would be local",
               "For production, keep state in a GCS bucket (deploy skill, Stage 4).")


def main():
  args = parse_args()
  report = g.Report("CCM anomaly alerting preflight (read-only)")
  s = settings(args, report)
  check_local(report)
  try:
    gcp = g.Gcp(args.account)
  except g.ApiError as e:
    report.add("Identity", "gcloud token", g.FAIL, e.message, "Run `gcloud auth login`.")
    report.print_table()
    report.write_json(args.json_out, {k: v for k, v in s.items() if k != "sa"})
    return report.exit_code()
  check_identity(report, gcp)
  if check_project(report, gcp, s, args):
    check_ccm(report, gcp, s)
    check_exports(report, gcp, s)
    check_metrics_projects(report, gcp, s)
    check_existing(report, gcp, s)
  check_channels(report, s)
  report.fact("modules", {k: bool(s[k]) for k in ("enable_realtime_cost", "enable_realtime_alerts", "enable_utilization",
                                                  "cud_utilization_daily_alerts", "cud_unused_realtime_alerts",
                                                  "enable_recommendations_in_alerts")})
  report.fact("service_accounts", s["sa"])
  report.print_table()
  report.write_json(args.json_out, {k: v for k, v in s.items()})
  return report.exit_code()


if __name__ == "__main__":
  sys.exit(main())
