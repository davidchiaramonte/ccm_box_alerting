"""Read-only Google Cloud helpers for the agent skills' scripts (preflight, verify).

Standard library only (Python 3.8+). Calls the Google Cloud REST APIs with the
access token of the active gcloud account (or --account), so the scripts behave
the same on macOS, Linux, Cloud Shell and Windows. Nothing here changes any
resource: the only POST calls are BigQuery queries (dry runs and SELECTs on
metadata or small date ranges), testIamPermissions and getAncestry (both reads).
Scripts that change things (enable_apis.py, run_pipeline.py, ...) make their own
calls, and only with --yes or --execute.
"""

import datetime
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

PASS, WARN, FAIL, INFO, SKIP = "PASS", "WARN", "FAIL", "INFO", "SKIP"
_ICONS = {PASS: "✅", WARN: "⚠️ ", FAIL: "❌", INFO: "ℹ️ ", SKIP: "⏭️ "}
_PLACEHOLDER = re.compile(r"(?i:^your[-_]|change[-_]?me|yourdomain|your-org)|<[^>]*>|\bTODO\b|XXXXXX|YYYYYY")


def looks_like_placeholder(value):
  """True for template values such as 'your-project-id', 'change-me-…', '<project>' or 'TODO'."""
  return isinstance(value, str) and bool(_PLACEHOLDER.search(value))


# ---------------------------------------------------------------------------
# Results
# ---------------------------------------------------------------------------


class Report:
  """Collects check results and prints them as a table and JSON."""

  def __init__(self, title):
    self.title = title
    self.checks = []
    self.facts = {}

  def add(self, area, name, status, detail="", fix=""):
    self.checks.append({"area": area, "check": name, "status": status, "detail": detail, "fix": fix})
    return status

  def fact(self, key, value):
    self.facts[key] = value

  def counts(self):
    out = {}
    for c in self.checks:
      out[c["status"]] = out.get(c["status"], 0) + 1
    return out

  def print_table(self, stream=None):
    stream = stream or sys.stdout
    print(f"\n{self.title}\n{'=' * len(self.title)}", file=stream)
    area = None
    for c in self.checks:
      if c["area"] != area:
        area = c["area"]
        print(f"\n[{area}]", file=stream)
      line = f"  {_ICONS.get(c['status'], '')} {c['status']:<4} {c['check']}"
      if c["detail"]:
        line += f": {c['detail']}"
      print(line, file=stream)
      if c["fix"] and c["status"] in (FAIL, WARN):
        print(f"         fix: {c['fix']}", file=stream)
    summary = ", ".join(f"{n} {s}" for s, n in sorted(self.counts().items()))
    print(f"\nSummary: {summary}", file=stream)

  def write_json(self, path, inputs):
    if not path:
      return
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
      json.dump({
          "title": self.title,
          "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
          "inputs": inputs,
          "counts": self.counts(),
          "facts": self.facts,
          "checks": self.checks,
      }, f, indent=2, default=str)
    print(f"\nWrote {path}")

  def exit_code(self):
    return 1 if any(c["status"] == FAIL for c in self.checks) else 0


# ---------------------------------------------------------------------------
# Local commands
# ---------------------------------------------------------------------------


def which(cmd):
  return shutil.which(cmd)


def run(args, timeout=60):
  """Runs a local command; returns (exit_code, stdout, stderr). Never raises for a missing binary."""
  exe = which(args[0])
  if not exe:
    return 127, "", f"{args[0]} not found on PATH"
  try:
    p = subprocess.run([exe] + list(args[1:]), capture_output=True, text=True, timeout=timeout)
    return p.returncode, p.stdout.strip(), p.stderr.strip()
  except subprocess.TimeoutExpired:
    return 124, "", f"{args[0]} timed out after {timeout}s"
  except OSError as e:
    return 126, "", str(e)


def tool_version(cmd):
  """Returns (installed, version_string)."""
  if not which(cmd):
    return False, ""
  flag = {"terraform": ["version", "-json"], "gcloud": ["version", "--format=json"]}.get(cmd, ["--version"])
  code, out, err = run([cmd] + flag, timeout=60)
  if code != 0:
    return True, (err or out).splitlines()[0] if (err or out) else "unknown"
  try:
    data = json.loads(out)
    if cmd == "terraform":
      return True, data.get("terraform_version", "unknown")
    if cmd == "gcloud":
      return True, data.get("Google Cloud SDK", "unknown")
  except ValueError:
    pass
  return True, out.splitlines()[0] if out else "unknown"


def version_tuple(text):
  return tuple(int(x) for x in re.findall(r"\d+", text)[:3]) if text else ()


# ---------------------------------------------------------------------------
# Google Cloud REST
# ---------------------------------------------------------------------------


class ApiError(Exception):

  def __init__(self, status, message, reason=""):
    super().__init__(message)
    self.status = status
    self.message = message
    self.reason = reason


class Gcp:
  """Minimal REST client using a gcloud access token."""

  def __init__(self, account=None, quota_project=None):
    self.account = account
    # Project to bill API quota to when gcloud's shared client project is rate-limited (HTTP 429).
    self.quota_project = quota_project
    args = ["gcloud", "auth", "print-access-token"] + (["--account", account] if account else [])
    code, out, err = run(args, timeout=60)
    if code != 0 or not out:
      lines = [l.strip() for l in (err or "no output").splitlines() if l.strip()]
      first = next((l for l in lines if "ERROR" in l), lines[0] if lines else "no output")
      raise ApiError(401, "Could not get an access token from gcloud: " + first[:300])
    self.token = out.splitlines()[-1].strip()

  def active_account(self):
    if self.account:
      return self.account
    code, out, _ = run(["gcloud", "config", "get-value", "account"], timeout=30)
    return out if code == 0 else ""

  def call(self, method, url, body=None, params=None, timeout=60, headers=None):
    if params:
      url += ("&" if "?" in url else "?") + urllib.parse.urlencode(params, doseq=True)
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", "Bearer " + self.token)
    req.add_header("Content-Type", "application/json")
    for key, value in (headers or {}).items():
      req.add_header(key, value)
    for attempt in range(4):
      try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
          raw = resp.read().decode("utf-8")
          return json.loads(raw) if raw else {}
      except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", "replace")
        if e.code in (429, 503) and attempt < 3:
          time.sleep(2 ** (attempt + 1))  # rate limited or briefly unavailable: back off and retry
          quota = getattr(self, "quota_project", None)
          if e.code == 429 and attempt == 2 and quota and not req.has_header("X-goog-user-project"):
            req.add_header("X-Goog-User-Project", quota)
          continue
        message, reason = raw[:500], ""
        try:
          err = json.loads(raw).get("error", {})
          message = err.get("message", message)
          for d in err.get("details", []) or []:
            reason = d.get("reason", reason)
          reason = reason or err.get("status", "")
        except ValueError:
          pass
        raise ApiError(e.code, message, reason)
      except urllib.error.URLError as e:
        raise ApiError(0, f"Network error calling {url.split('?')[0]}: {e.reason}")
    raise ApiError(429, f"Still rate limited after retries: {url.split('?')[0]}")

  def get(self, url, params=None, headers=None):
    return self.call("GET", url, params=params, headers=headers)

  def post(self, url, body, params=None, headers=None):
    return self.call("POST", url, body=body, params=params, headers=headers)

  def list_all(self, url, key, params=None, limit=2000, headers=None):
    items, token = [], None
    params = dict(params or {})
    while True:
      if token:
        params["pageToken"] = token
      data = self.get(url, params, headers=headers)
      items.extend(data.get(key, []) or [])
      token = data.get("nextPageToken")
      if not token or len(items) >= limit:
        return items

  # --- Resource Manager / IAM / Service Usage / Billing / Org Policy ---

  def project(self, project_id):
    return self.get(f"https://cloudresourcemanager.googleapis.com/v1/projects/{project_id}")

  def billing_info(self, project_id):
    return self.get(f"https://cloudbilling.googleapis.com/v1/projects/{project_id}/billingInfo")

  def organization_of(self, project_id):
    """Numeric ID of the organization the project belongs to (through any folders), or '' if it has none."""
    data = self.post(f"https://cloudresourcemanager.googleapis.com/v1/projects/{project_id}:getAncestry", {})
    for a in data.get("ancestor", []) or []:
      rid = a.get("resourceId", {})
      if rid.get("type") == "organization":
        return rid.get("id", "")
    return ""

  def org_permissions(self, org_id, permissions):
    data = self.post(f"https://cloudresourcemanager.googleapis.com/v1/organizations/{org_id}:testIamPermissions",
                     {"permissions": sorted(set(permissions))})
    return set(data.get("permissions", []) or [])

  def billing_account_permissions(self, account_id, permissions):
    data = self.post(f"https://cloudbilling.googleapis.com/v1/billingAccounts/{account_id}:testIamPermissions",
                     {"permissions": sorted(set(permissions))})
    return set(data.get("permissions", []) or [])

  def granted_permissions(self, project_id, permissions):
    data = self.post(f"https://cloudresourcemanager.googleapis.com/v1/projects/{project_id}:testIamPermissions",
                     {"permissions": sorted(set(permissions))})
    return set(data.get("permissions", []) or [])

  def enabled_services(self, project_id):
    items = self.list_all(f"https://serviceusage.googleapis.com/v1/projects/{project_id}/services", "services",
                          {"filter": "state:ENABLED", "pageSize": 200})
    return {s.get("config", {}).get("name", s.get("name", "").split("/")[-1]) for s in items}

  def effective_policy(self, project_id, constraint):
    name = constraint.replace("constraints/", "")
    return self.get(f"https://orgpolicy.googleapis.com/v2/projects/{project_id}/policies/{name}:getEffectivePolicy")

  def service_account(self, project_id, email):
    return self.get(f"https://iam.googleapis.com/v1/projects/{project_id}/serviceAccounts/{email}")

  def secret_versions(self, project_id, secret_id):
    return self.list_all(f"https://secretmanager.googleapis.com/v1/projects/{project_id}/secrets/{secret_id}/versions",
                         "versions", {"filter": "state:ENABLED"})

  def secret(self, project_id, secret_id):
    return self.get(f"https://secretmanager.googleapis.com/v1/projects/{project_id}/secrets/{secret_id}")

  # --- Cloud Asset Inventory (Cloud Asset Viewer on the scope, e.g. organizations/123) ---

  def asset_search(self, scope, asset_types, query="", limit=5000, headers=None):
    params = {"assetTypes": asset_types, "pageSize": 500}
    if query:
      params["query"] = query
    return self.list_all(f"https://cloudasset.googleapis.com/v1/{scope}:searchAllResources", "results", params,
                         limit=limit, headers=headers)

  def asset_list(self, scope, asset_types, limit=5000, headers=None):
    """Current assets with their resource data (searchAllResources doesn't return every field)."""
    return self.list_all(f"https://cloudasset.googleapis.com/v1/{scope}/assets", "assets",
                         {"assetTypes": asset_types, "contentType": "RESOURCE", "pageSize": 1000},
                         limit=limit, headers=headers)

  # --- BigQuery ---

  def dataset(self, project_id, dataset_id):
    return self.get(f"https://bigquery.googleapis.com/bigquery/v2/projects/{project_id}/datasets/{dataset_id}")

  def datasets(self, project_id):
    return self.list_all(f"https://bigquery.googleapis.com/bigquery/v2/projects/{project_id}/datasets", "datasets",
                         {"maxResults": 1000})

  def tables(self, project_id, dataset_id):
    return self.list_all(f"https://bigquery.googleapis.com/bigquery/v2/projects/{project_id}/datasets/{dataset_id}/tables",
                         "tables", {"maxResults": 1000}, limit=10000)

  def table(self, project_id, dataset_id, table_id):
    return self.get(f"https://bigquery.googleapis.com/bigquery/v2/projects/{project_id}/datasets/{dataset_id}/tables/{table_id}")

  def query(self, job_project, sql, location=None, dry_run=False, timeout_ms=30000, max_rows=1000):
    """Runs a read-only standard SQL query (or a dry run). Returns (rows, bytes_processed).

    timeout_ms is BigQuery's wait per call. The HTTP timeout is two minutes longer, because planning a large
    query (or a dry run) can take a while. Queries that run longer are polled.
    """
    body = {"query": sql, "useLegacySql": False, "dryRun": dry_run, "timeoutMs": timeout_ms, "maxResults": max_rows}
    if location:
      body["location"] = location
    http_timeout = timeout_ms / 1000 + 120
    data = self.call("POST", f"https://bigquery.googleapis.com/bigquery/v2/projects/{job_project}/queries", body=body,
                     timeout=http_timeout)
    total = int(data.get("totalBytesProcessed", 0) or 0)
    if dry_run:
      return [], total
    if not data.get("jobComplete", False):
      ref = data.get("jobReference", {})
      job_id, loc = ref.get("jobId"), ref.get("location", location)
      for _ in range(10):
        data = self.call("GET", f"https://bigquery.googleapis.com/bigquery/v2/projects/{job_project}/queries/{job_id}",
                         params={"timeoutMs": timeout_ms, "location": loc, "maxResults": max_rows}, timeout=http_timeout)
        if data.get("jobComplete"):
          break
      else:
        raise ApiError(408, "BigQuery query did not finish in time")
      total = int(data.get("totalBytesProcessed", total) or total)
    fields = data.get("schema", {}).get("fields", [])
    rows = []
    for r in data.get("rows", []) or []:
      rows.append({f["name"]: _cell(cell.get("v"), f.get("type"), f.get("mode")) for f, cell in zip(fields, r.get("f", []))})
    return rows, total

  # --- Dataform / Cloud Run / Scheduler / Data Transfer / Artifact Registry ---

  def dataform(self, path):
    return self.get(f"https://dataform.googleapis.com/v1beta1/{path}")

  def run_service(self, project_id, region, name):
    return self.get(f"https://run.googleapis.com/v2/projects/{project_id}/locations/{region}/services/{name}")

  def run_job(self, project_id, region, name):
    return self.get(f"https://run.googleapis.com/v2/projects/{project_id}/locations/{region}/jobs/{name}")

  def run_executions(self, project_id, region, job, limit=5):
    data = self.get(f"https://run.googleapis.com/v2/projects/{project_id}/locations/{region}/jobs/{job}/executions",
                    {"pageSize": limit})
    return data.get("executions", []) or []

  def scheduler_job(self, project_id, region, name):
    return self.get(f"https://cloudscheduler.googleapis.com/v1/projects/{project_id}/locations/{region}/jobs/{name}")

  def transfer_configs(self, project_id, location, data_source=None):
    loc = location.lower()
    params = {"pageSize": 200}
    if data_source:
      params["dataSourceIds"] = data_source
    return self.list_all(f"https://bigquerydatatransfer.googleapis.com/v1/projects/{project_id}/locations/{loc}/transferConfigs",
                         "transferConfigs", params)

  def transfer_config(self, config_name):
    return self.get(f"https://bigquerydatatransfer.googleapis.com/v1/{config_name}")

  def transfer_runs(self, config_name, limit=3):
    data = self.get(f"https://bigquerydatatransfer.googleapis.com/v1/{config_name}/runs", {"pageSize": limit})
    return data.get("transferRuns", []) or []

  def transfer_errors(self, run_name, limit=20):
    """ERROR messages logged by a transfer run (a failed run's errorStatus is often empty)."""
    data = self.get(f"https://bigquerydatatransfer.googleapis.com/v1/{run_name}/transferLogs",
                    {"pageSize": limit, "messageTypes": "ERROR"})
    return [m.get("messageText", "") for m in data.get("transferMessages", []) or []]


def _cell(value, field_type=None, mode=None):
  """Converts a BigQuery REST cell. TIMESTAMP values (epoch seconds) become ISO 8601 UTC strings."""
  if value is None:
    return None
  if mode == "REPEATED" and isinstance(value, list):
    return [_cell(v.get("v") if isinstance(v, dict) else v, field_type) for v in value]
  if isinstance(value, list):
    return [_cell(v.get("v") if isinstance(v, dict) else v) for v in value]
  if isinstance(value, dict) and "f" in value:
    return [_cell(c.get("v")) for c in value["f"]]
  if field_type == "TIMESTAMP":
    try:
      return datetime.datetime.fromtimestamp(float(value), datetime.timezone.utc).isoformat(timespec="seconds")
    except (TypeError, ValueError):
      return value
  return value


def api_disabled(e):
  """True when the call failed because the service's API is off in the project (so its resources can't exist)."""
  return isinstance(e, ApiError) and (e.reason == "SERVICE_DISABLED" or "has not been used in project" in e.message
                                      or "is disabled" in e.message)


def describe_error(e):
  """Short, human-readable description of an ApiError."""
  if isinstance(e, ApiError):
    hint = ""
    if e.reason == "SERVICE_DISABLED" or "has not been used in project" in e.message or "is disabled" in e.message:
      hint = " (API not enabled)"
    elif e.status == 403:
      hint = " (permission denied)"
    elif e.status == 404:
      hint = " (not found)"
    return f"HTTP {e.status}{hint}: {e.message.splitlines()[0][:220]}"
  return str(e)


# ---------------------------------------------------------------------------
# tfvars parsing (the HCL literal subset used in .tfvars files)
# ---------------------------------------------------------------------------

_TOKEN = re.compile(r"""
    (?P<ws>\s+)
  | (?P<comment>\#[^\n]*|//[^\n]*|/\*.*?\*/)
  | (?P<heredoc><<-?\s*(?P<tag>[A-Za-z_][A-Za-z0-9_]*)[^\n]*\n(?P<body>.*?)\n\s*(?P=tag)\b)
  | (?P<string>"(?:[^"\\]|\\.)*")
  | (?P<number>-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)
  | (?P<ident>[A-Za-z_][A-Za-z0-9_.-]*)
  | (?P<punct>[\[\]{}=,:])
""", re.S | re.X)


def _tokens(text):
  pos = 0
  while pos < len(text):
    m = _TOKEN.match(text, pos)
    if not m:
      raise ValueError(f"Unexpected character {text[pos]!r} at offset {pos}")
    pos = m.end()
    kind = m.lastgroup
    if kind in ("ws", "comment"):
      continue
    if kind == "heredoc" or m.group("heredoc"):
      yield ("string", m.group("body"))
    elif kind == "string":
      yield ("string", json.loads(m.group("string").replace("\\$", "$")) if "\\" in m.group("string") else m.group("string")[1:-1])
    elif kind == "number":
      num = m.group("number")
      yield ("value", float(num) if any(c in num for c in ".eE") else int(num))
    elif kind == "ident":
      word = m.group("ident")
      yield ("value", {"true": True, "false": False, "null": None}[word]) if word in ("true", "false", "null") else ("ident", word)
    else:
      yield ("punct", m.group("punct"))


def parse_tfvars(text):
  """Parses a .tfvars file into a dict. Raises ValueError on syntax it doesn't understand."""
  toks = list(_tokens(text))
  pos = [0]

  def peek():
    return toks[pos[0]] if pos[0] < len(toks) else (None, None)

  def take():
    tok = peek()
    pos[0] += 1
    return tok

  def value():
    kind, val = take()
    if kind in ("string", "value"):
      return val
    if kind == "ident":
      return val  # bare reference; keep as text
    if (kind, val) == ("punct", "["):
      items = []
      while peek() != ("punct", "]"):
        items.append(value())
        if peek() == ("punct", ","):
          take()
      take()
      return items
    if (kind, val) == ("punct", "{"):
      obj = {}
      while peek() != ("punct", "}"):
        k_kind, key = take()
        if k_kind not in ("ident", "string"):
          raise ValueError(f"Bad map key {key!r}")
        sep = take()
        if sep not in (("punct", "="), ("punct", ":")):
          raise ValueError(f"Expected = or : after {key!r}")
        obj[key] = value()
        if peek() == ("punct", ","):
          take()
      take()
      return obj
    raise ValueError(f"Unexpected token {val!r}")

  result = {}
  while pos[0] < len(toks):
    kind, name = take()
    if kind != "ident" or take() != ("punct", "="):
      raise ValueError(f"Expected `name = value` near {name!r}")
    result[name] = value()
  return result


def load_tfvars(path):
  with open(path, encoding="utf-8") as f:
    return parse_tfvars(f.read())


# ---------------------------------------------------------------------------
# Small utilities
# ---------------------------------------------------------------------------


def human_bytes(n):
  n = float(n or 0)
  for unit in ("B", "KiB", "MiB", "GiB", "TiB", "PiB"):
    if n < 1024 or unit == "PiB":
      return f"{n:,.1f} {unit}" if unit != "B" else f"{int(n)} B"
    n /= 1024
  return f"{n:,.1f} PiB"


def on_demand_cost(nbytes, usd_per_tib=6.25):
  """Rough on-demand query cost (US multi-region list price); reservations and other regions differ."""
  return (nbytes or 0) / (1024 ** 4) * usd_per_tib


def today_utc():
  return datetime.datetime.now(datetime.timezone.utc).date()


def split_table(fqn):
  """'project.dataset.table' (or with ':' after the project) -> (project, dataset, table)."""
  parts = fqn.replace(":", ".").split(".")
  if len(parts) != 3 or not all(parts):
    raise ValueError(f"Expected project.dataset.table, got {fqn!r}")
  return parts[0], parts[1], parts[2]


def same_location(a, b):
  return (a or "").lower() == (b or "").lower()
