#!/usr/bin/env python3
"""Find the billing and Recommender exports this toolkit reads (read-only discovery).

Looks for:
  * Cloud Billing exports in BigQuery: standard (gcp_billing_export_v1_<account>) and
    detailed (gcp_billing_export_resource_v1_<account>). For each one: billing account,
    location, data range, and whether it's live (updated within --max-age-days).
    Stale leftovers are reported but never suggested.
  * the Recommender export: the recommendations_export / insights_export tables and the
    BigQuery Data Transfer Service transfers that write them (data source
    6063d10f-0000-2c12-a706-f403045e6250), with their latest runs. Duplicate transfers
    into one dataset are flagged.
  * in the CCM toolkit repository, whether this account can grant the organization-level
    role a new Recommender export needs (and the billing account roles for negotiated prices).

Where it looks: the whole organization, through Cloud Asset Inventory, when this account
has Cloud Asset Viewer there. Otherwise (or with --no-org-search) the deployment project,
the projects named in the tfvars and any --projects.

Nothing is created, changed or deleted. BigQuery jobs: one metadata query on
INFORMATION_SCHEMA.PARTITIONS per dataset holding an export (billed at the 10 MB minimum).

Examples (from the repository root):
  python3 .agents/skills/ccm-core-deploy/scripts/check_exports.py --project my-ccm-project
  python3 .agents/skills/ccm-core-deploy/scripts/check_exports.py --project my-ccm-project --projects billing-proj,finops-proj
  python3 .agents/skills/ccm-core-deploy/scripts/check_exports.py \\
      --var-file terraform/environments/<env>.tfvars --json-out terraform/environments/<env>.exports.json
(In the alerting repository the script is under .agents/skills/ccm-alerting-deploy/scripts/.)
"""

import argparse
import datetime
import os
import re
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "tools"))

import agent_gcp as g  # noqa: E402  pylint: disable=wrong-import-position

RECOMMENDER_SOURCE = "6063d10f-0000-2c12-a706-f403045e6250"  # Data Transfer Service: Recommender export
BILLING_TABLE = re.compile(r"^gcp_billing_export_(resource_)?v1_([0-9A-Fa-f]{6})_([0-9A-Fa-f]{6})_([0-9A-Fa-f]{6})$")
REC_TABLES = ("recommendations_export", "insights_export")
BILLING_WRITER = "billing-export-bigquery@system.gserviceaccount.com"
ASSET_TABLE_QUERY = ("displayName:(gcp_billing_export_v1_* OR gcp_billing_export_resource_v1_* "
                     "OR recommendations_export OR insights_export)")
ASSET_TABLE_NAME = re.compile(r"^//bigquery\.googleapis\.com/projects/([^/]+)/datasets/([^/]+)/tables/([^/]+)$")
MAX_DATASETS_PER_PROJECT = 300
# The CCM toolkit repository can create the Recommender export (terraform/recommender_export.tf);
# the alerting repository only reads what the CCM toolkit builds from it.
CAN_CREATE = os.path.exists(os.path.join(ROOT, "terraform", "recommender_export.tf"))
BILLING_CONSOLE_STEPS = (
    "Turn on the standard usage cost export (a billing account admin or costs manager, in the console: "
    "Billing > Billing export > BigQuery export > Standard usage cost > Edit settings). Pick the project and a "
    "dataset in a multi-region location (US or EU), so the previous month is backfilled; a regional dataset "
    "only gets data from today. There's no API or Terraform for this step. Full steps: the deploy skill's "
    "references/manual-steps.md. Then rerun this check until the export shows as live (first data within "
    "hours; the backfill can take up to 5 days).")


def parse_args():
  p = argparse.ArgumentParser(description="Find the billing and Recommender exports (read-only).")
  p.add_argument("--var-file", help="terraform/environments/<env>.tfvars to read values from")
  p.add_argument("--project", help="deployment project (overrides project_id); BigQuery metadata queries run here")
  p.add_argument("--projects", help="more projects to search, comma-separated")
  p.add_argument("--org", help="organization ID (default: organization_id in the tfvars, or the project's ancestry)")
  p.add_argument("--no-org-search", action="store_true", help="don't search the organization with Cloud Asset Inventory")
  p.add_argument("--location", help="BigQuery location of this deployment (overrides location)")
  p.add_argument("--max-age-days", type=float, default=2.0, help="an export updated longer ago than this is stale")
  p.add_argument("--account", help="gcloud account to use (default: the active account)")
  p.add_argument("--json-out", help="write the results as JSON to this path")
  return p.parse_args()


def settings_from(args, report):
  values = {}
  if args.var_file:
    try:
      values = g.load_tfvars(args.var_file)
      report.add("Inputs", "tfvars", g.PASS, f"read {len(values)} values from {args.var_file}")
    except (OSError, ValueError) as e:
      report.add("Inputs", "tfvars", g.FAIL, f"could not read {args.var_file}: {e}",
                 "Fix the file syntax (key = value per line) and rerun.")

  def text(key, default=""):
    v = values.get(key, default)
    v = "" if v is None else str(v)
    return "" if g.looks_like_placeholder(v) else v

  return {
      "loaded": bool(values),
      "project_id": args.project or text("project_id"),
      "location": args.location or text("location", "US"),
      "organization_id": args.org or text("organization_id"),
      "raw_billing_project_id": text("raw_billing_project_id"),
      "raw_billing_dataset_name": text("raw_billing_dataset_name"),
      "raw_billing_table_name": text("raw_billing_table_name"),
      "raw_billing_detailed_table_name": text("raw_billing_detailed_table_name"),
      "enable_recommendations": bool(values.get("enable_recommendations", False)),
      "recommendations_project_id": text("recommendations_project_id"),
      "recommendations_dataset_name": text("recommendations_dataset_name"),
      "create_recommender_export": bool(values.get("create_recommender_export", False)),
      "recommender_export_project_id": text("recommender_export_project_id"),
      "recommender_export_dataset": text("recommender_export_dataset", "recommender_export"),
  }


class Found:
  """Everything discovered, keyed for de-duplication."""

  def __init__(self):
    self.billing = {}    # project.dataset.table -> details
    self.rec = {}        # project.dataset -> details of a Recommender export dataset
    self.transfers = {}  # transfer config name -> details
    self.project_ids = {}  # project number -> project ID


def iso(ts):
  return datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).isoformat(timespec="seconds")


def pdate(partition_id):
  try:
    return datetime.datetime.strptime(str(partition_id)[:8], "%Y%m%d").date()
  except ValueError:
    return None


def add_billing(found, project, dataset, table, location, source, kind=None, account=None):
  fqn = f"{project}.{dataset}.{table}"
  m = BILLING_TABLE.match(table)
  if not m and not kind:
    return None
  if fqn not in found.billing:
    found.billing[fqn] = {
        "table": fqn, "project": project, "dataset": dataset, "name": table,
        "kind": kind or ("detailed" if m.group(1) else "standard"),
        "billing_account": account or ("-".join(x.upper() for x in m.groups()[1:]) if m else "unknown"),
        "location": location, "found_by": source,
    }
  return found.billing[fqn]


def new_rec(project, dataset, location):
  return {"dataset": f"{project}.{dataset}", "project": project, "name": dataset, "location": location,
          "tables": {}, "transfers": []}


def add_table(found, project, dataset, table, location, source):
  if BILLING_TABLE.match(table):
    add_billing(found, project, dataset, table, location, source)
  elif table in REC_TABLES:
    entry = found.rec.setdefault(f"{project}.{dataset}", new_rec(project, dataset, location))
    entry["tables"].setdefault(table, {})


def add_transfer(found, data, project, source):
  name = data.get("name", "")
  if not name:
    return
  t = found.transfers.setdefault(name, {"name": name, "project": project, "found_by": source})
  parts = name.split("/")
  t["display_name"] = data.get("displayName", t.get("display_name", ""))
  t["dataset"] = data.get("destinationDatasetId", t.get("dataset", ""))
  t["location"] = data.get("datasetRegion") or t.get("location") or (parts[3] if len(parts) > 3 else "")
  t["state"] = data.get("state", t.get("state", ""))
  t["schedule"] = data.get("schedule", t.get("schedule", ""))
  t["disabled"] = bool(data.get("disabled", t.get("disabled", False)))
  if data.get("params"):
    t["organization_id"] = str(data["params"].get("organization_id", ""))
  if data.get("ownerInfo"):
    t["runs_as"] = data["ownerInfo"].get("email", "")
  key = f"{project}.{t['dataset']}"
  entry = found.rec.setdefault(key, new_rec(project, t["dataset"], t["location"]))
  if name not in entry["transfers"]:
    entry["transfers"].append(name)


def with_quota_project(fn, project):
  """Calls fn(headers). Some credentials need a quota project for Cloud Asset Inventory: retry with this one."""
  try:
    return fn(None)
  except g.ApiError as e:
    text = (e.message or "").lower()
    if project and ("quota project" in text or e.reason in ("SERVICE_DISABLED", "USER_PROJECT_DENIED")):
      return fn({"X-Goog-User-Project": project})
    raise


def project_id_of(gcp, found, number):
  if number not in found.project_ids:
    try:
      found.project_ids[number] = gcp.project(number).get("projectId", number)
    except g.ApiError:
      found.project_ids[number] = number
  return found.project_ids[number]


def partition_ranges(gcp, job_projects, project, dataset, tables, location):
  """{table: {first, last, partitions}} from INFORMATION_SCHEMA.PARTITIONS; {} when it can't be read."""
  if not tables:
    return {}
  names = ", ".join(f"'{t}'" for t in sorted(set(tables)))
  sql = f"""
      SELECT table_name, MIN(partition_id) AS first_p, MAX(partition_id) AS last_p, COUNT(*) AS n
      FROM `{project}.{dataset}.INFORMATION_SCHEMA.PARTITIONS`
      WHERE table_name IN ({names}) AND partition_id NOT IN ('__NULL__', '__UNPARTITIONED__') AND total_rows > 0
      GROUP BY table_name"""
  for job_project in [p for p in job_projects if p]:
    try:
      rows, _ = gcp.query(job_project, sql, location=location or None)
    except g.ApiError:
      continue
    out = {}
    for r in rows:
      first, last = pdate(r["first_p"]), pdate(r["last_p"])
      if first and last:
        out[r["table_name"]] = {"first_partition": str(first), "last_partition": str(last),
                                "partitions": int(r["n"]), "history_days": (last - first).days + 1}
    return out
  return {}


# ---------------------------------------------------------------------------
# Where to look
# ---------------------------------------------------------------------------


def resolve_scope(gcp, s, report):
  area = "Scope"
  scope = {"org": "", "billing_account": ""}
  try:
    info = gcp.project(s["project_id"])
    report.add(area, "deployment project", g.PASS, f"{s['project_id']} (number {info.get('projectNumber')})")
  except g.ApiError as e:
    report.add(area, "deployment project", g.FAIL, f"{s['project_id']}: {g.describe_error(e)}",
               "Check the project ID and that this account can see it.")
    return None
  org = s["organization_id"]
  source = "organization_id / --org"
  if not org:
    source = "the project's ancestry"
    try:
      org = gcp.organization_of(s["project_id"])
    except g.ApiError as e:
      report.add(area, "organization", g.WARN, "could not read the project's ancestry: " + g.describe_error(e),
                 "Pass --org <organization ID>.")
  scope["org"] = org
  if org:
    report.add(area, "organization", g.INFO, f"{org} (from {source})")
  elif not any(c["check"] == "organization" for c in report.checks):
    report.add(area, "organization", g.WARN, f"{s['project_id']} isn't in an organization",
               "The Recommender export covers an organization: without one it can't be created here.")
  try:
    acct = (gcp.billing_info(s["project_id"]).get("billingAccountName") or "").split("/")[-1]
    scope["billing_account"] = acct
    report.add(area, "billing account paying for the project", g.INFO, acct or "none")
  except g.ApiError as e:
    report.add(area, "billing account paying for the project", g.SKIP, g.describe_error(e))
  return scope


def search_org(gcp, s, scope, report, found):
  """Organization-wide search with Cloud Asset Inventory. Returns False when it isn't available."""
  area = "Scope"
  org = scope["org"]
  try:
    perms = gcp.org_permissions(org, ["cloudasset.assets.searchAllResources", "cloudasset.assets.listResource"])
  except g.ApiError:
    perms = set()
  if "cloudasset.assets.searchAllResources" not in perms:
    report.add(area, "organization-wide search", g.INFO,
               "not available: this account doesn't have Cloud Asset Viewer on the organization",
               f"Optional. For a search of every project, ask for roles/cloudasset.viewer on organization {org}; "
               "otherwise name more projects with --projects.")
    return False
  try:
    tables = with_quota_project(lambda h: gcp.asset_search(f"organizations/{org}", "bigquery.googleapis.com/Table",
                                                           ASSET_TABLE_QUERY, headers=h), s["project_id"])
  except g.ApiError as e:
    fix = ("Turn on cloudasset.googleapis.com in the deployment project (scripts/enable_apis.py lists it) "
           "for an organization-wide search." if g.api_disabled(e) else "")
    report.add(area, "organization-wide search", g.INFO, "Cloud Asset Inventory search failed: " + g.describe_error(e), fix)
    return False
  for r in tables:
    m = ASSET_TABLE_NAME.match(r.get("name", ""))
    if m:
      add_table(found, m.group(1), m.group(2), m.group(3), r.get("location", ""), "Asset Inventory")
  transfers = 0
  note = ""
  if "cloudasset.assets.listResource" in perms:
    try:
      assets = with_quota_project(lambda h: gcp.asset_list(
          f"organizations/{org}", "bigquerydatatransfer.googleapis.com/TransferConfig", headers=h), s["project_id"])
      for a in assets:
        data = a.get("resource", {}).get("data", {}) or {}
        if data.get("dataSourceId") != RECOMMENDER_SOURCE:
          continue
        number = data.get("name", "").split("/")[1] if data.get("name", "").count("/") >= 1 else ""
        add_transfer(found, data, project_id_of(gcp, found, number), "Asset Inventory")
        transfers += 1
    except g.ApiError as e:
      note = f"; transfers not listed: {g.describe_error(e)}"
  else:
    note = "; transfers not listed (needs cloudasset.assets.listResource)"
  billing = sum(1 for b in found.billing.values() if b["found_by"] == "Asset Inventory")
  report.add(area, "organization-wide search", g.PASS,
             f"Cloud Asset Inventory, organization {org}: {billing} billing export tables, "
             f"{len(found.rec)} datasets with Recommender export tables, {transfers} Recommender export transfers{note}")
  return True


def configured_projects(s):
  out = []
  for p in (s["project_id"], s["raw_billing_project_id"], s["recommendations_project_id"],
            s["recommender_export_project_id"]):
    if p and p not in out:
      out.append(p)
  return out


def list_configured_transfers(gcp, s, report, found):
  """Asset Inventory can lag by hours for new transfers, so list the configured projects' transfers directly."""
  for project in configured_projects(s):
    try:
      for c in gcp.transfer_configs(project, s["location"], RECOMMENDER_SOURCE):
        add_transfer(found, c, project, f"Data Transfer API ({project})")
    except g.ApiError as e:
      if not g.api_disabled(e) and e.status != 404:
        report.add("Scope", f"transfers in {project}", g.INFO, "could not list: " + g.describe_error(e))


def projects_to_scan(gcp, s, args, scope, searched_org):
  named = [p.strip() for p in (args.projects or "").split(",") if p.strip()]
  configured = configured_projects(s)
  out = []
  for p in named + configured:
    if p in out:
      continue
    if searched_org and p not in named:
      # The organization search already covered projects in the organization.
      try:
        if gcp.organization_of(p) == scope["org"]:
          continue
      except g.ApiError:
        pass
    out.append(p)
  return out


def scan_project(gcp, project, report, found):
  area = "Scope"
  try:
    datasets = gcp.datasets(project)
  except g.ApiError as e:
    report.add(area, f"search {project}", g.WARN, "could not list datasets: " + g.describe_error(e),
               "Ask for BigQuery Metadata Viewer on the project, or leave it out.")
    return
  locations, scanned, unreadable = set(), 0, 0
  for d in datasets[:MAX_DATASETS_PER_PROJECT]:
    ds, loc = d["datasetReference"]["datasetId"], d.get("location", "")
    if loc:
      locations.add(loc.lower())
    try:
      for t in gcp.tables(project, ds):
        add_table(found, project, ds, t["tableReference"]["tableId"], loc, f"search of {project}")
      scanned += 1
    except g.ApiError:
      unreadable += 1
  transfers, note = 0, ""
  for loc in sorted(locations):
    try:
      for c in gcp.transfer_configs(project, loc, RECOMMENDER_SOURCE):
        add_transfer(found, c, project, f"search of {project}")
        transfers += 1
    except g.ApiError as e:
      if g.api_disabled(e):
        note = " (the Data Transfer API is off there, so it has none)"
        break
      note = f" (could not list transfers in {loc}: {g.describe_error(e)})"
  detail = f"{scanned} datasets searched"
  if unreadable:
    detail += f", {unreadable} unreadable"
  if len(datasets) > MAX_DATASETS_PER_PROJECT:
    detail += f" (the first {MAX_DATASETS_PER_PROJECT} of {len(datasets)})"
  report.add(area, f"search {project}", g.INFO, f"{detail}; {transfers} Recommender export transfers{note}")


# ---------------------------------------------------------------------------
# Billing exports
# ---------------------------------------------------------------------------


def inspect_billing(gcp, s, args, scope, report, found):
  area = "Billing exports"
  configured = configured_detailed = ""
  if s["raw_billing_project_id"] and s["raw_billing_dataset_name"] and s["raw_billing_table_name"]:
    bp, bd, bt = s["raw_billing_project_id"], s["raw_billing_dataset_name"], s["raw_billing_table_name"]
    configured = f"{bp}.{bd}.{bt}"
    # A name that doesn't follow the export pattern (a copy or view) is still checked.
    add_billing(found, bp, bd, bt, "", "tfvars", kind=None if BILLING_TABLE.match(bt) else "standard")
    detailed = s["raw_billing_detailed_table_name"]
    if detailed:
      configured_detailed = f"{bp}.{bd}.{detailed}"
      add_billing(found, bp, bd, detailed, "", "tfvars", kind=None if BILLING_TABLE.match(detailed) else "detailed")
  now = datetime.datetime.now(datetime.timezone.utc).timestamp()
  by_dataset = {}
  for b in found.billing.values():
    try:
      t = gcp.table(b["project"], b["dataset"], b["name"])
    except g.ApiError as e:
      b.update(readable=False, live=False, error=g.describe_error(e))
      continue
    modified = int(t.get("lastModifiedTime", 0) or 0) / 1000.0
    b.update(readable=True, location=t.get("location", b["location"]), bytes=int(t.get("numBytes", 0) or 0),
             last_modified=iso(modified), age_days=round((now - modified) / 86400, 1))
    b["live"] = b["age_days"] <= args.max_age_days
    by_dataset.setdefault((b["project"], b["dataset"], b["location"]), []).append(b)
  for (project, dataset, location), items in by_dataset.items():
    try:
      acl = gcp.dataset(project, dataset).get("access", []) or []
      writer = any(BILLING_WRITER in (a.get("userByEmail", "") + a.get("iamMember", "")) for a in acl)
    except g.ApiError:
      writer = None
    ranges = partition_ranges(gcp, [s["project_id"], project], project, dataset, [b["name"] for b in items], location)
    for b in items:
      b["cloud_billing_writer_on_dataset"] = writer
      b.update(ranges.get(b["name"], {}))

  if not found.billing:
    report.add(area, "billing export tables", g.INFO, "none found")
  for fqn, b in sorted(found.billing.items(), key=lambda kv: (not kv[1].get("live"), kv[1]["kind"], kv[0])):
    label = fqn + (" (in the tfvars)" if fqn in (configured, configured_detailed) else "")
    if not b.get("readable") and "(not found)" in b.get("error", "") and b["found_by"] == "Asset Inventory":
      report.add(area, label, g.INFO, "listed by Asset Inventory but no longer exists (its index lags); ignored")
      continue
    if not b.get("readable"):
      report.add(area, label, g.WARN, f"{b['kind']} export, billing account {b['billing_account']} "
                 f"(found by {b['found_by']}); can't read it: {b['error']}",
                 "To use it, ask for BigQuery Data Viewer on its dataset.")
      continue
    parts = [f"{b['kind']} export, billing account {b['billing_account']}", f"location {b['location']}"]
    if b.get("first_partition"):
      parts.append(f"data {b['first_partition']} → {b['last_partition']} ({b['history_days']} days)")
    parts.append(f"last updated {b['age_days']:.1f} days ago")
    if b.get("cloud_billing_writer_on_dataset") is False:
      parts.append("Cloud Billing's export account isn't on the dataset any more")
    if not b["live"]:
      status, fix = g.WARN, ("Stale, so not suggested. If you expected it to be live, check Billing > Billing export: "
                             "the export may be off or now write to another dataset.")
    elif s["location"] and not g.same_location(b["location"], s["location"]):
      status, fix = g.WARN, (f"Live, but in {b['location']} while location = {s['location']}. To use it, deploy with "
                             f"location = \"{b['location']}\" (BigQuery can't query across locations).")
    else:
      status, fix = g.PASS, ""
    report.add(area, label, status, "; ".join(parts), fix)

  def pick(kind, preferred):
    cands = [b for b in found.billing.values() if b.get("live") and b["kind"] == kind]
    if not cands:
      return None, ""
    same = [b for b in cands if g.same_location(b["location"], s["location"])] or cands
    for b in same:
      if b["table"] == preferred:
        return b, "the one in the tfvars"
    for b in same:
      if scope.get("billing_account") and b["billing_account"] == scope["billing_account"]:
        return b, "it's for the billing account that pays for the deployment project"
    best = max(same, key=lambda b: b.get("history_days", 0))
    return best, "the live one with the most history" if len(same) > 1 else "the only live one"

  std, why = pick("standard", configured)
  if not std:
    report.add(area, "standard export", g.FAIL, "no live standard billing export found", BILLING_CONSOLE_STEPS)
  else:
    report.add(area, "suggested standard export", g.INFO, f"{std['table']} ({why})")
    hist = std.get("history_days")
    if hist is not None:
      first = datetime.date.fromisoformat(std["first_partition"])
      if hist < 90:
        report.add(area, "history", g.WARN, f"{hist} days of data in the suggested export",
                   "Deploy anyway: set default_start_date to the export's first day "
                   f"({std['first_partition']}, or the earlier usage date the preflight reports), and keep daily "
                   "anomaly alerts off until about 90 days of history "
                   f"(around {first + datetime.timedelta(days=90)}). Forecasts need 13 months for yearly seasonality.")
      elif hist < 396:
        report.add(area, "history", g.INFO, f"{hist} days of data: enough for anomaly alerts; forecasts lack yearly "
                   f"seasonality until 13 months (around {first + datetime.timedelta(days=396)})")
      else:
        report.add(area, "history", g.PASS, f"{hist} days of data")
  det, why_d = pick("detailed", configured_detailed)
  if det:
    report.add(area, "suggested detailed export", g.INFO, f"{det['table']} ({why_d})")
  else:
    report.add(area, "detailed export", g.INFO, "no live detailed (resource-level) export",
               "Optional here. The alerting toolkit's utilization module needs it for per-resource cost; it's "
               "turned on in the same console page (Detailed usage cost).")
  return {"standard": std, "detailed": det}


# ---------------------------------------------------------------------------
# Recommender export
# ---------------------------------------------------------------------------


def stopped_exports(found, s):
  """Exports in this deployment's location whose transfer is disabled or failing: fix those, don't add another."""
  out = []
  for r in found.rec.values():
    if r.get("live") or not r.get("exists") or not g.same_location(r["location"], s["location"]):
      continue
    ts = [found.transfers[n] for n in r["transfers"]]
    if any(t.get("disabled") or t.get("last_run", {}).get("state") == "FAILED" for t in ts):
      out.append(r)
  return sorted(out, key=lambda r: (not any(found.transfers[n].get("disabled") for n in r["transfers"]),
                                    r.get("newest_age_days") or 1e9))


def configured_rec(s):
  """The dataset the pipeline reads the Recommender export from (mirrors terraform/main.tf)."""
  if not (CAN_CREATE and s["loaded"]):
    return ""
  export_project = s["recommender_export_project_id"] or s["project_id"]
  project = s["recommendations_project_id"] or (export_project if s["create_recommender_export"]
                                                else s["raw_billing_project_id"])
  dataset = s["recommendations_dataset_name"] or (s["recommender_export_dataset"] if s["create_recommender_export"]
                                                  else s["raw_billing_dataset_name"])
  return f"{project}.{dataset}" if project and dataset else ""


def inspect_recommender(gcp, s, args, report, found):
  area = "Recommender export"
  configured = configured_rec(s)
  if configured and configured not in found.rec:
    project, dataset = configured.split(".", 1)
    try:
      names = {t["tableReference"]["tableId"] for t in gcp.tables(project, dataset)}
      if names & set(REC_TABLES):
        entry = found.rec.setdefault(configured, new_rec(project, dataset, ""))
        for name in names & set(REC_TABLES):
          entry["tables"].setdefault(name, {})
    except g.ApiError:
      pass
  now = datetime.datetime.now(datetime.timezone.utc).timestamp()
  for key, r in found.rec.items():
    try:
      r["location"] = gcp.dataset(r["project"], r["name"]).get("location", r["location"])
      r["exists"] = True
    except g.ApiError as e:
      r["exists"] = e.status != 404
      r["error"] = g.describe_error(e)
    if r["exists"] and not r["tables"]:
      try:
        for t in gcp.tables(r["project"], r["name"]):
          if t["tableReference"]["tableId"] in REC_TABLES:
            r["tables"][t["tableReference"]["tableId"]] = {}
      except g.ApiError:
        pass
    for name, tv in r["tables"].items():
      try:
        modified = int(gcp.table(r["project"], r["name"], name).get("lastModifiedTime", 0) or 0) / 1000.0
        tv.update(last_modified=iso(modified), age_days=round((now - modified) / 86400, 1))
      except g.ApiError as e:
        tv["error"] = g.describe_error(e)
    for name, rng in partition_ranges(gcp, [s["project_id"], r["project"]], r["project"], r["name"],
                                      list(r["tables"]), r["location"]).items():
      r["tables"][name].update(rng)
    for name in r["transfers"]:
      t = found.transfers[name]
      try:
        add_transfer(found, gcp.transfer_config(name), t["project"], t["found_by"])
      except g.ApiError as e:
        t["read_error"] = g.describe_error(e)
      try:
        runs = gcp.transfer_runs(name, limit=10)
        done = [x for x in runs if x.get("state") in ("SUCCEEDED", "FAILED", "CANCELLED")]
        if done:
          last = max(done, key=lambda x: x.get("endTime") or x.get("updateTime") or x.get("runTime") or "")
          error = (last.get("errorStatus") or {}).get("message", "")
          if last.get("state") == "FAILED" and not error:
            try:
              error = next(iter(gcp.transfer_errors(last["name"])[::-1]), "")
            except g.ApiError:
              pass
          t["last_run"] = {"state": last.get("state", ""), "run_time": last.get("runTime", ""), "error": error}
        t["run_in_progress"] = any(x.get("state") in ("PENDING", "RUNNING") for x in runs)
      except g.ApiError:
        pass
    ages = [tv["age_days"] for tv in r["tables"].values() if tv.get("age_days") is not None]
    r["newest_age_days"] = min(ages) if ages else None
    r["live"] = bool(ages) and min(ages) <= args.max_age_days + 1  # daily export
    rt = r["tables"].get("recommendations_export", {})
    r["has_recommendations"] = bool(rt.get("last_partition"))
    r["usable"] = r["live"] and r["exists"] and g.same_location(r["location"], s["location"])

  if not found.rec:
    report.add(area, "export tables and transfers", g.INFO, "none found")
  for key, r in sorted(found.rec.items(), key=lambda kv: (not kv[1].get("live"), kv[0])):
    label = key + (" (the pipeline reads this)" if key == configured else "")
    if not r["exists"] and not r["transfers"]:
      report.add(area, label, g.INFO, "listed by Asset Inventory but the dataset no longer exists (its index lags); ignored")
      continue
    bits = []
    for name in REC_TABLES:
      tv = r["tables"].get(name)
      if tv is None:
        continue
      if tv.get("last_partition"):
        bits.append(f"{name} {tv['first_partition']} → {tv['last_partition']}")
      else:
        bits.append(f"{name} (no data yet)")
    if not r["exists"]:
      bits.append("the dataset doesn't exist")
    elif not r["tables"]:
      bits.append("no export tables yet")
    for name in r["transfers"]:
      t = found.transfers[name]
      desc = f"transfer \"{t.get('display_name') or name.split('/')[-1]}\" ({t.get('state') or 'state unknown'}"
      if t.get("organization_id"):
        desc += f", organization {t['organization_id']}"
      if t.get("runs_as"):
        desc += f", runs as {t['runs_as']}"
      if t.get("last_run"):
        desc += f", last finished run {t['last_run']['state']} (for {t['last_run']['run_time'][:10]})"
        if t["last_run"]["error"]:
          desc += f": {t['last_run']['error'][:160]}"
      if t.get("run_in_progress"):
        desc += ", a run is pending"
      if t.get("disabled"):
        desc += ", disabled"
      bits.append(desc + ")")
    bits.append(f"location {r['location'] or 'unknown'}")
    fix = ""
    if len(r["transfers"]) > 1:
      status = g.WARN
      fix = ("More than one transfer writes to these tables, and they overwrite each other's data. Keep one; delete "
             "the others (BigQuery > Data transfers).")
    elif r["live"] and not g.same_location(r["location"], s["location"]):
      status = g.WARN
      fix = (f"In {r['location']}, but this deployment's location is {s['location']}; BigQuery can't join across "
             "locations, so it can't be used here.")
    elif r["live"]:
      status = g.PASS
    elif any(found.transfers[n].get("disabled") for n in r["transfers"]):
      status = g.WARN
      age = r.get("newest_age_days")
      if age is not None:
        bits.append(f"newest data {age:.0f} days old")
      stopped = next(n for n in r["transfers"] if found.transfers[n].get("disabled"))
      fix = ("Its transfer is disabled, so the export has stopped. Re-enable it instead of creating another export "
             "(BigQuery > Data transfers > the transfer > Enable transfer). A transfer that stops by itself has usually "
             "lost its owner's credentials, so move it to a service account first: bq update --transfer_config "
             f"--update_credentials --service_account_name=<name>@{r['project']}.iam.gserviceaccount.com {stopped}. "
             "The service account must be in that project, with Recommender Exporter on the organization and write "
             "access to the dataset.")
    elif any(found.transfers[n].get("last_run", {}).get("state") == "FAILED" for n in r["transfers"]):
      status = g.WARN
      fix = ("The last run failed. \"recommender.resources.export\" in the error means the identity it runs as lacks "
             "Recommender Exporter on the organization; after the grant, the next daily run succeeds (the CCM "
             "toolkit's recommender_export.py run --date re-runs a failed day).")
    elif r["transfers"] and not any(tv.get("last_partition") for tv in r["tables"].values()):
      status = g.INFO
      fix = "Waiting for the first data: it arrives about 2 days after the transfer is created, with no earlier history."
    else:
      status = g.WARN
      age = r.get("newest_age_days")
      bits.append(f"newest data {age:.0f} days old" if age is not None else "no data")
      fix = ("Stale, so not suggested. Check the transfer's runs (BigQuery > Data transfers): the usual cause is the "
             "identity it runs as losing Recommender Exporter (roles/recommender.exporter) on the organization.")
    report.add(area, label, status, "; ".join(bits), fix)
    if r["live"] and not r["has_recommendations"]:
      report.add(area, f"{key}: recommendations_export", g.INFO,
                 "not there yet: the export runs, but the organization had no recommendations at its last run "
                 "(insights_export alone isn't used). The pipeline's recommendation tables need it.")

  # What to do next.
  duplicates = [k for k, r in found.rec.items() if len(r["transfers"]) > 1]
  usable = [r for r in found.rec.values() if r.get("usable") and r["dataset"] not in duplicates]
  conf = found.rec.get(configured)
  suggested = ""
  if conf and conf.get("usable"):
    choice, suggested = "configured", configured
    msg = f"The pipeline already points at a live export, {configured}."
    if not conf["has_recommendations"]:
      msg += " It has no recommendations_export yet: keep enable_recommendations = false for now."
    elif not s["enable_recommendations"]:
      msg += (" enable_recommendations is false: switching it on builds the recommendation tables "
              "(a change; ask the user).")
  elif usable:
    best = max(usable, key=lambda r: (r["has_recommendations"], -(r.get("newest_age_days") or 0)))
    choice, suggested = "use_existing", best["dataset"]
    if CAN_CREATE:
      msg = (f"Use the existing export: recommendations_project_id = \"{best['project']}\" and "
             f"recommendations_dataset_name = \"{best['name']}\". Don't create another one.")
    else:
      msg = (f"Live export: {best['dataset']}. The CCM toolkit reads it (recommendations_project_id / "
             "recommendations_dataset_name in its tfvars) and builds the views this toolkit uses.")
  elif stopped_exports(found, s):
    stopped = stopped_exports(found, s)
    best = next((r for r in stopped if r["dataset"] == configured), stopped[0])
    choice, suggested = "fix_existing", best["dataset"]
    names = ", ".join(f"\"{found.transfers[n].get('display_name') or n.split('/')[-1]}\"" for n in best["transfers"])
    disabled = any(found.transfers[n].get("disabled") for n in best["transfers"])
    msg = (f"The organization's export {best['dataset']} has stopped: its transfer {names} is "
           + ("disabled" if disabled else "failing") + ". Don't create another one; "
           + ("re-enable it" if disabled else "fix its runs")
           + (" (the fix above; ccm-core-troubleshoot, Exports)." if CAN_CREATE else " (the fix above)."))
    if CAN_CREATE:
      msg += (" Then point recommendations_project_id / recommendations_dataset_name at it (leave them blank when it's "
              "in the billing export's dataset), and switch on enable_recommendations once it's live again.")
    else:
      msg += " The CCM toolkit reads it again once it's live."
  else:
    choice = "create_or_skip"
    if CAN_CREATE:
      msg = ("No usable Recommender export. Ask the user to pick one: (1) use an export they know (project.dataset, "
             f"location {s['location']}); (2) create one with this repository (create_recommender_export = true: "
             "see the deploy skill, Stage 2); or (3) skip it (the recommendation features stay off).")
    else:
      msg = ("No usable Recommender export. It's created from the CCM toolkit repository (ccm-core-deploy skill, "
             "create_recommender_export). Until the CCM toolkit builds its recommendation views, keep "
             "enable_recommendations_in_alerts and utilization_include_recommendations off.")
  if s["create_recommender_export"]:
    target = f"{s['recommender_export_project_id'] or s['project_id']}.{s['recommender_export_dataset']}"
    entry = found.rec.get(target)
    if entry and entry["transfers"]:
      msg += (f" create_recommender_export = true and {target} already has a transfer: fine if this deployment's "
              "Terraform created it, otherwise pick another dataset (or use that export).")
  return {"choice": choice, "suggested": suggested, "duplicates": duplicates, "configured": configured, "message": msg}


def check_org_access(gcp, scope, report):
  area = "Organization access (to create the Recommender export)"
  org = scope.get("org")
  if not org:
    report.add(area, "organization", g.WARN, "unknown", "Pass --org <organization ID>.")
    report.fact("deployer_can_grant_org_iam", None)
    return
  try:
    perms = gcp.org_permissions(org, ["resourcemanager.organizations.setIamPolicy", "iam.roles.create"])
  except g.ApiError as e:
    perms = None
    report.add(area, "grant roles at the organization", g.INFO, "could not test (" + g.describe_error(e)
               + "): plan on an organization admin making the grant")
  if perms is not None:
    can = "resourcemanager.organizations.setIamPolicy" in perms
    report.add(area, "grant roles at the organization", g.INFO,
               "yes: Terraform can grant Recommender Exporter to the export's service account (manage_org_iam = true; "
               "an organization-level IAM change that needs the user's explicit yes)" if can else
               "no: an organization admin grants Recommender Exporter to the export's service account "
               "(manage_org_iam = false; Terraform prints the command)")
    report.fact("deployer_can_grant_org_iam", can)
    report.fact("deployer_can_create_org_roles", "iam.roles.create" in perms)
  else:
    report.fact("deployer_can_grant_org_iam", None)
  acct = scope.get("billing_account")
  if acct:
    try:
      can_b = "billing.accounts.setIamPolicy" in gcp.billing_account_permissions(acct, ["billing.accounts.setIamPolicy"])
    except g.ApiError:
      can_b = None
    report.add(area, f"grant roles on billing account {acct}", g.INFO,
               {True: "yes", False: "no", None: "could not test"}[can_b]
               + " (only for savings at negotiated prices: recommender_export_negotiated_prices)")
    report.fact("deployer_can_grant_billing_iam", can_b)


def main():
  args = parse_args()
  report = g.Report("Export discovery (read-only)")
  s = settings_from(args, report)
  inputs = {k: v for k, v in s.items() if k != "loaded"}
  if not s["project_id"]:
    report.add("Inputs", "project", g.FAIL, "not set", "Pass --project (the deployment project) or --var-file.")
    report.print_table()
    report.write_json(args.json_out, inputs)
    return report.exit_code()
  try:
    gcp = g.Gcp(args.account, quota_project=s["project_id"])
  except g.ApiError as e:
    report.add("Inputs", "gcloud token", g.FAIL, e.message, "Run `gcloud auth login`.")
    report.print_table()
    report.write_json(args.json_out, inputs)
    return report.exit_code()
  found = Found()
  scope = resolve_scope(gcp, s, report)
  if scope is None:
    report.print_table()
    report.write_json(args.json_out, inputs)
    return report.exit_code()
  searched_org = bool(scope["org"]) and not args.no_org_search and search_org(gcp, s, scope, report, found)
  if searched_org:
    list_configured_transfers(gcp, s, report, found)
  projects = projects_to_scan(gcp, s, args, scope, searched_org)
  for project in projects:
    scan_project(gcp, project, report, found)
  billing = inspect_billing(gcp, s, args, scope, report, found)
  rec = inspect_recommender(gcp, s, args, report, found)
  if CAN_CREATE:
    check_org_access(gcp, scope, report)
  std, det = billing["standard"], billing["detailed"]
  if std:
    report.add("Next step", "Billing export", g.INFO, f"Use {std['table']}" + (
        f" (and {det['table']} where the detailed export is needed)." if det else "."))
  else:
    report.add("Next step", "Billing export", g.INFO, "Stop: no live standard billing export. Give the user the "
               "console steps (above), wait for them, then rerun this check.")
  report.add("Next step", "Recommender export", g.INFO, rec["message"])

  report.fact("organization_id", scope["org"])
  report.fact("discovery_scope", "organization" if searched_org else "projects")
  report.fact("searched_projects", projects)
  report.fact("project_billing_account", scope["billing_account"])
  report.fact("billing_exports", sorted(found.billing.values(), key=lambda b: b["table"]))
  report.fact("billing_exports_live", sorted(b["table"] for b in found.billing.values() if b.get("live")))
  report.fact("suggested_billing_export", std["table"] if std else None)
  report.fact("suggested_detailed_export", det["table"] if det else None)
  report.fact("billing_export_missing", std is None)
  report.fact("billing_history_days", std.get("history_days") if std else None)
  report.fact("billing_first_partition", std.get("first_partition") if std else None)
  report.fact("recommender_exports", sorted(found.rec.values(), key=lambda r: r["dataset"]))
  report.fact("recommender_transfers", sorted(found.transfers.values(), key=lambda t: t["name"]))
  report.fact("duplicate_transfer_datasets", rec["duplicates"])
  report.fact("recommender_choice", rec["choice"])
  report.fact("suggested_recommender_dataset", rec["suggested"] or None)
  report.fact("recommender_dataset_in_tfvars", rec["configured"] or None)
  report.print_table()
  report.write_json(args.json_out, inputs)
  return report.exit_code()


if __name__ == "__main__":
  sys.exit(main())
