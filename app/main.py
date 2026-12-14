import os
import json
import logging
import asyncio
import base64
from fastapi import FastAPI, Request, HTTPException
from google.cloud import bigquery
from google.cloud import secretmanager
from google import genai
from google.genai import types
import vertexai
from vertexai.generative_models import GenerativeModel
from collections import defaultdict
import time
import threading
from typing import Optional, Union

# Import local refactored modules
import email_alert
import smtp_dispatcher # [ISOLATED SERVICE DISPATCHER COMPONENT]
import slack_notify    # Slack owner DMs (bot token) and FinOps channel webhook

# --- Environment Variables (Configured dynamically via Terraform env blocks) ---
# All hardcoded environment strings scrubbed out to generic placeholders to fulfill strict abstraction rules.
PROJECT_ID_ENV     = os.getenv('PROJECT_ID', 'change-me-gcp-project')
DATASET_ID_ENV     = os.getenv('DATASET_ID', 'anomaly_detection')
CC_EMAILS_ENV      = os.getenv('CC_EMAILS', '') 
GEMINI_MODEL_ENV   = os.getenv('GEMINI_MODEL_NAME', 'gemini-3.8-flash') 
# Gemini 3.x "thinking" tokens count against max_output_tokens. Without a cap, thinking can consume
# almost the entire output budget and truncate the alert text mid-sentence. 128 leaves ample room
# for the ~150-word response. Set to -1 to let the model decide (dynamic thinking).
GEMINI_THINKING_BUDGET_ENV = int(os.getenv('GEMINI_THINKING_BUDGET', '128'))
GEMINI_MAX_OUTPUT_TOKENS_ENV = int(os.getenv('GEMINI_MAX_OUTPUT_TOKENS', '1000'))
SMTP_SECRET_ID_ENV = os.getenv('SMTP_SECRET_ID') # Full secret manager path
# Alert channels for daily anomalies (Terraform daily_alert_channels): any of email, slack_dm, slack_channel.
#   email         -> owner (+ CC_EMAILS) via Pub/Sub -> SMTP, one email per anomaly (unchanged)
#   slack_dm      -> owner direct message from the Slack app (bot token), combined per owner per run
#   slack_channel -> FinOps channel via incoming webhook, one combined post per run
ALERT_CHANNELS = slack_notify.parse_channels(os.getenv('ALERT_CHANNELS', 'email'))
SLACK_WEBHOOK_SECRET_ENV   = os.getenv('SLACK_WEBHOOK_SECRET', '')    # secret with the FinOps channel webhook URL
SLACK_BOT_TOKEN_SECRET_ENV = os.getenv('SLACK_BOT_TOKEN_SECRET', '')  # secret with the Slack app bot token (xoxb-...)
# Daily CUD utilization alerts (Terraform cud_utilization_daily_alerts): FinOps channel only. Uses its own webhook
# secret when set, otherwise the daily FinOps channel webhook.
CUD_SLACK_WEBHOOK_SECRET_ENV = os.getenv('CUD_SLACK_WEBHOOK_SECRET', '') or SLACK_WEBHOOK_SECRET_ENV

# --- Client & AI SDK Initializations ---
bq_client     = bigquery.Client()
secret_client = secretmanager.SecretManagerServiceClient()

# Initialize Google GenAI SDK (supports global endpoint for Gemini 3.x models) and Vertex AI SDK
genai_client = genai.Client(vertexai=True, project=PROJECT_ID_ENV, location="global")
vertexai.init(project=PROJECT_ID_ENV, location="us-central1")
ai_model = GenerativeModel(GEMINI_MODEL_ENV)
app      = FastAPI()

# Global in-memory cache to trap and suppress BigQuery Speculative Execution duplicate requests.
# Locked to single container instance via scaling parameters.
active_processing_cache = {}

# Configure Logging
logging.basicConfig(level=logging.INFO)

# Core helper to access secret strings at runtime from Secret Manager SDK
def access_secret_version(secret_version_id: str) -> str:
    try:
        response = secret_client.access_secret_version(name=secret_version_id)
        return response.payload.data.decode("UTF-8")
    except Exception as e:
        logging.error(f"SecretManager SDK failed to access version string {secret_version_id}: {e}")
        raise

async def get_anomaly_enrichment(project_id: str, target_date: str) -> Optional[dict]:
    # Queries the direct Dataform output aggregate daily summary table for service grains
    query = f"""
        SELECT
            anomaly_id,
            anomaly_already_alerted,
            most_likely_service_description AS service_description,
            top_service_increase_list
        FROM `{PROJECT_ID_ENV}.{DATASET_ID_ENV}.sp_assign_anomaly_id`('{project_id}', DATE('{target_date}'))
        LIMIT 1
    """
    try:
        query_job = bq_client.query(query)
        rows = await asyncio.to_thread(query_job.result)
        for row in rows:
            return dict(row)
        return None
    except Exception as e:
        logging.error(f"Error in get_anomaly_enrichment for {project_id} on {target_date}: {e}", exc_info=True)
        raise

async def get_ai_recommendation(
    project_id: str, 
    target_date: str, 
    service_description: str, 
    project_name: str, 
    distance_from_threshold: float, 
    top_service_list: str
    ) -> str:

    top_service_list_sql = f"'{top_service_list}'" if top_service_list else "''"
    query = f"""
        SELECT prompt FROM `{PROJECT_ID_ENV}.{DATASET_ID_ENV}.sp_generate_ai_recommendation_prompt` (
            '{project_id}', DATE('{target_date}'), '{service_description}', '{project_name}',
            CAST({distance_from_threshold} AS NUMERIC), {top_service_list_sql}
        ) LIMIT 1
    """
    try:
        query_job = bq_client.query(query)
        rows = await asyncio.to_thread(query_job.result)
        prompt = None
        for row in rows:
            prompt = row.get('prompt')
            break
            
        if not prompt:
            return "No recommendation generated."
        
        # Call the parameterized Gemini AI Model asynchronously via Google GenAI SDK (with Vertex AI fallback)
        try:
            response = await genai_client.aio.models.generate_content(
                model=GEMINI_MODEL_ENV,
                contents=prompt,
                config=types.GenerateContentConfig(
                    max_output_tokens=GEMINI_MAX_OUTPUT_TOKENS_ENV,
                    temperature=0.2,
                    top_p=0.8,
                    thinking_config=types.ThinkingConfig(thinking_budget=GEMINI_THINKING_BUDGET_ENV),
                ),
            )
            if response.candidates and str(response.candidates[0].finish_reason).endswith("MAX_TOKENS"):
                logging.warning(
                    "Gemini response hit MAX_TOKENS (thinking_budget=%s, max_output_tokens=%s); alert text may be truncated.",
                    GEMINI_THINKING_BUDGET_ENV, GEMINI_MAX_OUTPUT_TOKENS_ENV)
            return response.text
        except Exception:
            # Legacy Vertex AI SDK fallback: no thinking-budget control, so allow a larger output
            # budget to leave room for thinking tokens plus the response.
            response = await ai_model.generate_content_async(
                [prompt],
                generation_config={"max_output_tokens": max(GEMINI_MAX_OUTPUT_TOKENS_ENV, 4000), "temperature": 0.2, "top_p": 0.8},
            )
            return response.text
    except Exception as e:
        logging.error(f"Vertex AI / Gemini SDK failure in get_ai_recommendation: {e}")
        raise

async def log_anomaly_bq_async(
        project_id: str, 
        project_name: str, 
        anomaly_date: str, 
        raw_owner: Union[str, list], 
        email_alert_success: bool, 
        alert_suppressed: bool, 
        upper_bound: float, 
        total_net_cost: float, 
        absolute_distance_from_threshold: float, 
        absolute_percent_from_threshold: float, 
        anomaly_id: str, 
        most_likely_service: str, 
        ai_recommendation: str
    ) -> bool:
    
    table_id = f"{PROJECT_ID_ENV}.{DATASET_ID_ENV}.cost_anomaly_alert_log"
    query = f"""
        INSERT INTO `{table_id}` (
            alert_log_timestamp, project_id, project_name, usage_start_date, owner,
            email_alert_success, alert_suppressed, expected_spend,
            actual_cost, absolute_distance_from_threshold,
            absolute_percent_from_threshold, anomaly_id,
            most_likely_service, ai_recommendation
        ) VALUES (
            CURRENT_TIMESTAMP(), @project_id, @project_name, CAST(@usage_start_date AS DATE), @owner,
            @email_alert_success, @alert_suppressed, @expected_spend,
            @actual_cost, @absolute_distance_from_threshold,
            @absolute_percent_from_threshold, @anomaly_id,
            @most_likely_service, @ai_recommendation
        )
    """
    
    expected_spend = round(upper_bound, 4) if upper_bound is not None else None
    actual_cost    = round(total_net_cost, 4) if total_net_cost is not None else None
    abs_dist       = round(absolute_distance_from_threshold, 4) if absolute_distance_from_threshold is not None else None
    abs_pct        = round(absolute_percent_from_threshold, 4) if absolute_percent_from_threshold is not None else None
    owner_str      = ",".join(raw_owner) if isinstance(raw_owner, list) else raw_owner

    job_config = bigquery.QueryJobConfig(
        query_parameters=[
            bigquery.ScalarQueryParameter("project_id", "STRING", project_id),
            bigquery.ScalarQueryParameter("project_name", "STRING", project_name),
            bigquery.ScalarQueryParameter("usage_start_date", "STRING", anomaly_date),
            bigquery.ScalarQueryParameter("owner", "STRING", owner_str),
            bigquery.ScalarQueryParameter("email_alert_success", "BOOL", email_alert_success),
            bigquery.ScalarQueryParameter("alert_suppressed", "BOOL", alert_suppressed),
            bigquery.ScalarQueryParameter("expected_spend", "NUMERIC", expected_spend),
            bigquery.ScalarQueryParameter("actual_cost", "NUMERIC", actual_cost),
            bigquery.ScalarQueryParameter("absolute_distance_from_threshold", "NUMERIC", abs_dist),
            bigquery.ScalarQueryParameter("absolute_percent_from_threshold", "NUMERIC", abs_pct),
            bigquery.ScalarQueryParameter("anomaly_id", "STRING", anomaly_id),
            bigquery.ScalarQueryParameter("most_likely_service", "STRING", most_likely_service),
            bigquery.ScalarQueryParameter("ai_recommendation", "STRING", ai_recommendation),
        ]
    )
    try:
        query_job = await asyncio.to_thread(bq_client.query, query, job_config=job_config)
        await asyncio.to_thread(query_job.result) 
        return True
    except Exception as e:
        logging.error(f"Failed to execute BQ DML Log insertion: {e}")
        return False
   
async def process_anomaly(anomaly_details: dict) -> dict:
    project_id  = anomaly_details.get('project_id', 'unknown')
    target_date = anomaly_details.get('anomaly_date')
    
    # --- DEDUPLICATION CACHE LOCK ---
    cache_key    = f"{project_id}_{target_date}"
    current_time = time.time()

    # Evict records older than 10 mins to prevent leaks
    keys_to_delete = [k for k, timestamp in active_processing_cache.items() if (current_time - timestamp) > 600]
    for k in keys_to_delete:
        del active_processing_cache[k]
    
    if cache_key in active_processing_cache:
        logging.info(f"Trapped BQ Speculative duplicate request for {cache_key} via memory cache. Suppressing.")
        return {"anomaly_id": "duplicate_suppressed", "alert_suppressed": True}
        
    active_processing_cache[cache_key] = current_time
    # --------------------------------
    
    enrichment_data = await get_anomaly_enrichment(project_id, target_date)
    if not enrichment_data:
        return {"error": f"No enrichment data returned from procedures for project {project_id}"}

    anomaly_id          = enrichment_data.get('anomaly_id')
    already_alerted     = enrichment_data.get('anomaly_already_alerted') == 'Yes'
    most_likely_service = enrichment_data.get('service_description')
    project_name        = anomaly_details.get('project_name', 'N/A')
    department_name     = anomaly_details.get('department_name', 'N/A') # Simplified 3-column field

    if already_alerted:
        # Log suppression to BQ immediately
        await log_anomaly_bq_async(project_id, project_name, target_date, anomaly_details.get('owner'), False, True, anomaly_details.get('forecast_upper_bound'), anomaly_details.get('total_net_cost'), anomaly_details.get('absolute_distance_from_threshold'), anomaly_details.get('absolute_percent_from_threshold'), anomaly_id, most_likely_service, "N/A (Suppressed - Already Handled)")
        return {"anomaly_id": anomaly_id, "project_id": project_id, "alert_suppressed": True}

    ai_rec_raw = await get_ai_recommendation(project_id, target_date, most_likely_service, anomaly_details.get('project_name'), anomaly_details.get('absolute_distance_from_threshold', 0), enrichment_data.get('top_service_increase_list'))

    if ai_rec_raw:
        ai_rec_cleaned = ai_rec_raw.replace('\n\n•', '\n•').replace('\n\n-', '\n-').replace('\n\n*', '\n*')
        ai_rec = ai_rec_cleaned.replace('\n', '<br>')
    else:
        ai_rec = "No recommendation generated."

    # Pre-format layout data strings for payload envelope
    total_cost_str                       = f"${anomaly_details.get('total_net_cost', 0):,.2f}"
    upper_bound_str                      = f"${anomaly_details.get('forecast_upper_bound', 0):,.2f}"
    absolute_distance_from_threshold_str = f"${anomaly_details.get('absolute_distance_from_threshold', 0):,.2f}"
    absolute_percent_from_threshold_str  = f"{anomaly_details.get('absolute_percent_from_threshold', 0):.1%}"
    
    raw_owner  = anomaly_details.get('owner')
    owner_list = raw_owner if isinstance(raw_owner, list) else ([raw_owner] if raw_owner else [])
    if CC_EMAILS_ENV:
        owner_list.extend(CC_EMAILS_ENV.split(','))
    final_email_string = ",".join(owner_list)

    # Triggers Function 1 in email_alert.py: Packages the email envelope and pushes to local topic queue
    # (only when 'email' is one of the configured alert channels).
    email_enabled = 'email' in ALERT_CHANNELS
    slack_enabled = 'slack_dm' in ALERT_CHANNELS or 'slack_channel' in ALERT_CHANNELS
    pubsub_success = False
    if email_enabled:
      pubsub_success = await asyncio.to_thread(
        email_alert.send_email_alert,
        email_recipient_list=final_email_string,
        project_name=project_name,
        project_id=project_id,
        usage_start_date=target_date,
        usage_start_date_str_pretty=target_date,
        upper_bound_str=upper_bound_str,
        total_cost_str=total_cost_str,
        absolute_distance_from_threshold_str=absolute_distance_from_threshold_str,
        absolute_percent_from_threshold_str=absolute_percent_from_threshold_str,
        department_name=department_name,
        ai_rec=ai_rec
      )

    # email_alert_success marks the anomaly as alerted, so vw_unalerted_anomalies won't pick it up again.
    # With email off, the Slack digest at the end of the run delivers it (status in slack_notify_status).
    alert_dispatched = pubsub_success or (not email_enabled and slack_enabled)

    # Log to BQ, tracking topic queue publish success
    await log_anomaly_bq_async(project_id, project_name, target_date, raw_owner, alert_dispatched, False, anomaly_details.get('forecast_upper_bound'), anomaly_details.get('total_net_cost'), anomaly_details.get('absolute_distance_from_threshold'), anomaly_details.get('absolute_percent_from_threshold'), anomaly_id, most_likely_service, ai_rec)

    return {"anomaly_id": anomaly_id, "pubsub_publish_success": pubsub_success, "alert_suppressed": False,
            "channels": ALERT_CHANNELS}


# ============================================================================
# SLACK DIGEST (called once per daily run by the remote function sp_anomaly_alert_digest)
# Combines every newly logged, non-suppressed anomaly into ONE FinOps channel post and ONE direct
# message per owner, then records the outcome in cost_anomaly_alert_log.slack_notify_status.
# ============================================================================
def _read_secret(secret: str) -> Optional[str]:
    if not secret:
        return None
    name = secret if "/versions/" in secret else f"{secret}/versions/latest"
    if not name.startswith("projects/"):
        name = f"projects/{PROJECT_ID_ENV}/secrets/{name}"
    try:
        value = access_secret_version(name).strip()
        return value or None
    except Exception:
        return None  # no version yet / no access: alerts are recorded with NO_WEBHOOK / NO_TOKEN


def _money(v) -> str:
    try:
        return f"${float(v):,.2f}"
    except (TypeError, ValueError):
        return "n/a"


def _pct(v) -> str:
    try:
        return f"{float(v):+.0%}"
    except (TypeError, ValueError):
        return "n/a"


def run_slack_digest() -> dict:
    want_dm, want_channel = 'slack_dm' in ALERT_CHANNELS, 'slack_channel' in ALERT_CHANNELS
    if not (want_dm or want_channel):
        return {"status": "SKIPPED", "reason": "no Slack channel configured"}
    log_table = f"{PROJECT_ID_ENV}.{DATASET_ID_ENV}.cost_anomaly_alert_log"
    owners_table = f"{PROJECT_ID_ENV}.{DATASET_ID_ENV}.project_owner_mapping"
    rows = list(bq_client.query(f"""
        SELECT l.anomaly_id, l.project_id, l.project_name, CAST(l.usage_start_date AS STRING) AS usage_date,
               l.owner, l.actual_cost, l.expected_spend, l.absolute_distance_from_threshold,
               l.absolute_percent_from_threshold, l.most_likely_service, l.ai_recommendation, m.department_name
        FROM `{log_table}` AS l
        LEFT JOIN (SELECT project_id, ANY_VALUE(department_name) AS department_name
                   FROM `{owners_table}` GROUP BY project_id) AS m USING (project_id)
        WHERE l.usage_start_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 60 DAY)
          AND l.alert_log_timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 2 DAY)
          AND l.alert_suppressed = FALSE AND l.slack_notified_at IS NULL
        ORDER BY l.absolute_distance_from_threshold DESC""").result())
    if not rows:
        return {"status": "NOTHING_TO_SEND"}

    def summary(r) -> str:
        owner = r["owner"] or "no owner mapped"
        dept = f" ({r['department_name']})" if r["department_name"] else ""
        return (f":rotating_light: *{r['project_name']}* (`{r['project_id']}`) on {r['usage_date']}: "
                f"{_money(r['actual_cost'])} net vs. expected up to {_money(r['expected_spend'])} "
                f"({_pct(r['absolute_percent_from_threshold'])}, +{_money(r['absolute_distance_from_threshold'])}). "
                f"Likely driver: {r['most_likely_service'] or 'n/a'}. Owner: {owner}{dept}")

    status = defaultdict(list)
    not_on_slack = []
    if want_dm:
        token = _read_secret(SLACK_BOT_TOKEN_SECRET_ENV)
        bot = slack_notify.SlackBot(token) if token else None
        by_owner = defaultdict(list)
        for r in rows:
            owners = [o.strip() for o in (r["owner"] or "").split(",") if "@" in o]
            if not owners:
                status[r["anomaly_id"]].append("slack_dm:NO_OWNER")
            for o in owners:
                by_owner[o.lower()].append(r)
        for owner, items in by_owner.items():
            n = len(items)
            header = f":rotating_light: *{n} daily cost anomal{'ies' if n > 1 else 'y'} on projects you own*"
            blocks = []
            for r in items:
                rec = slack_notify.html_to_mrkdwn(r["ai_recommendation"] or "")
                rec = (rec[:1200] + "...") if len(rec) > 1200 else rec
                blocks.append(summary(r) + ("\n>*Suggested next steps:* " + rec.replace("\n", "\n>") if rec else ""))
            if not bot:
                result = "NO_TOKEN"
            else:
                results = [bot.dm(owner, text) for text in slack_notify.chunk_messages(header, blocks)]
                result = next((x for x in results if x != "SENT"), "SENT")
            if result == "NO_SLACK_USER":
                not_on_slack.append(owner)
            for r in items:
                status[r["anomaly_id"]].append(f"slack_dm:{result}")
    if want_channel:
        url = _read_secret(SLACK_WEBHOOK_SECRET_ENV)
        n = len(rows)
        header = f":bell: *{n} daily cost anomal{'ies' if n > 1 else 'y'}* (FinOps awareness; owners are notified separately)"
        items = [summary(r) for r in rows]
        if not_on_slack:
            items.append(":warning: Owner not found in Slack (no direct message sent): " + ", ".join(sorted(set(not_on_slack))))
        if url:
            results = [slack_notify.post_webhook(url, text) for text in slack_notify.chunk_messages(header, items)]
            result = next((x for x in results if x != "SENT"), "SENT")
        else:
            result = "NO_WEBHOOK"
        for r in rows:
            status[r["anomaly_id"]].append(f"slack_channel:{result}")

    keys = [f"{r['anomaly_id']}|{r['usage_date']}" for r in rows]
    vals = ["; ".join(status[r["anomaly_id"]])[:500] for r in rows]
    bq_client.query(f"""
        UPDATE `{log_table}` AS t
        SET slack_notified_at = CURRENT_TIMESTAMP(), slack_notify_status = s.v
        FROM (SELECT k, v FROM UNNEST(@keys) AS k WITH OFFSET i JOIN UNNEST(@vals) AS v WITH OFFSET j ON i = j) AS s
        WHERE CONCAT(t.anomaly_id, '|', CAST(t.usage_start_date AS STRING)) = s.k
          AND t.usage_start_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 60 DAY)
          AND t.alert_suppressed = FALSE AND t.slack_notified_at IS NULL""",
        job_config=bigquery.QueryJobConfig(query_parameters=[
            bigquery.ArrayQueryParameter("keys", "STRING", keys),
            bigquery.ArrayQueryParameter("vals", "STRING", vals)])).result()
    return {"status": "DONE", "anomalies": len(rows), "statuses": sorted(set(vals))}

# ============================================================================
# CUD UTILIZATION DIGEST (called once per daily run by the remote function sp_cud_utilization_digest)
# Runs sp_cud_utilization_alerts (settled CUD utilization -> cud_utilization_alert_log), then posts every
# not-yet-notified row as ONE FinOps channel message. FinOps only: commitments have no project owner.
# ============================================================================
_cud_digest_lock = threading.Lock()  # BigQuery can retry / duplicate remote calls: serialize them


def run_cud_digest() -> dict:
    with _cud_digest_lock:
        bq_client.query(f"CALL `{PROJECT_ID_ENV}.{DATASET_ID_ENV}.sp_cud_utilization_alerts`()").result()
        log_table = f"{PROJECT_ID_ENV}.{DATASET_ID_ENV}.cud_utilization_alert_log"
        rows = list(bq_client.query(f"""
            SELECT alert_id, message, CAST(usage_date AS STRING) AS usage_date
            FROM `{log_table}`
            WHERE slack_notified_at IS NULL AND detected_at >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY)
            ORDER BY idle_cost DESC""").result())
        if not rows:
            return {"status": "NOTHING_TO_SEND"}
        n = len(rows)
        latest = max(r["usage_date"] for r in rows)
        header = (f":chart_with_downwards_trend: *{n} under-utilized commitment{'s' if n > 1 else ''}* "
                  f"(settled billing through {latest}; FinOps only, owners are not notified)")
        url = _read_secret(CUD_SLACK_WEBHOOK_SECRET_ENV)
        if url and url.startswith("https://"):
            results = [slack_notify.post_webhook(url, text)
                       for text in slack_notify.chunk_messages(header, [r["message"] for r in rows])]
            result = next((x for x in results if x != "SENT"), "SENT")
        else:
            result = "NO_WEBHOOK"
        status = f"slack_channel:{result}"[:500]
        bq_client.query(f"""
            UPDATE `{log_table}` SET slack_notified_at = CURRENT_TIMESTAMP(), slack_notify_status = @status
            WHERE alert_id IN UNNEST(@ids) AND slack_notified_at IS NULL""",
            job_config=bigquery.QueryJobConfig(query_parameters=[
                bigquery.ScalarQueryParameter("status", "STRING", status),
                bigquery.ArrayQueryParameter("ids", "STRING", [r["alert_id"] for r in rows])])).result()
        return {"status": "DONE", "alerts": n, "slack": status}

# ============================================================================
# ROUTE 1: PATH FOR BIGQUERY REMOTE FUNCTION CALLS
# Endpoint: '/' (FastAPI POST)
# ============================================================================
@app.post("/")
async def handle_bq_remote_function(request: Request) -> dict:
    request_json = await request.json()
    if 'calls' not in request_json:
        raise HTTPException(status_code=400, detail="Invalid BigQuery remote function invocation envelope")

    # sp_anomaly_alert_digest (user_defined_context mode = slack_digest): one combined Slack digest per run
    if (request_json.get('userDefinedContext') or {}).get('mode') == 'slack_digest':
        try:
            result = await asyncio.to_thread(run_slack_digest)
        except Exception as e:
            logging.error(f"Slack digest failed: {e}", exc_info=True)
            result = {"status": "ERROR", "error": str(e)[:300]}
        return {"replies": [result for _ in request_json['calls']]}

    # sp_cud_utilization_digest (user_defined_context mode = cud_digest): daily CUD utilization, FinOps channel
    if (request_json.get('userDefinedContext') or {}).get('mode') == 'cud_digest':
        try:
            result = await asyncio.to_thread(run_cud_digest)
        except Exception as e:
            logging.error(f"CUD utilization digest failed: {e}", exc_info=True)
            result = {"status": "ERROR", "error": str(e)[:300]}
        return {"replies": [result for _ in request_json['calls']]}

    anomalies_by_project = defaultdict(list)
    for call in request_json['calls']:
        raw_payload = call[0]
        details = json.loads(raw_payload) if isinstance(raw_payload, str) else raw_payload
        project_id = details.get('project_id', 'unknown')
        anomalies_by_project[project_id].append(details)
        
    tasks = []
    for project_id, anomalies in anomalies_by_project.items():
        # Serial processing within individual project groups to preserve chronological order
        async def process_group(group: list) -> list:
            sorted_group = sorted(group, key=lambda x: x.get('anomaly_date', ''))
            res = []
            for a in sorted_group:
                res.append(await process_anomaly(a))
            return res
        tasks.append(process_group(anomalies))

    results_lists = await asyncio.gather(*tasks, return_exceptions=True)
    flat_replies  = []
    for sublist in results_lists:
        if isinstance(sublist, Exception):
            logging.error(f"A BQ Remote Function call group failed critical async gather: {sublist}")
            flat_replies.append({"error": "Task failed group execution, will be retried by BQ scheduler next cron cycle"})
        else:
            flat_replies.extend(sublist)
    return {"replies": flat_replies}

# ============================================================================
# ROUTE 2: RECEIVER FOR PUBSUB PUSH SUBSCRIPTION
# Endpoint: '/pubsub-email-alerts' (FastAPI POST)
# [ISOLATED PATTERN]: Calls the independent smtp_dispatcher component for proxy delivery
# ============================================================================
@app.post("/pubsub-email-alerts")
async def handle_pubsub_push_subscriber(request: Request) -> dict:
    request_json = await request.json()
    
    # Validate push envelope
    if 'message' not in request_json or 'data' not in request_json['message']:
        raise HTTPException(status_code=400, detail="Invalid Pub/Sub Push subscription event envelope")

    base64_data = request_json['message']['data']
    try:
        json_str = base64.b64decode(base64_data).decode('utf-8')
        payload  = json.loads(json_str)
    except Exception as e:
        logging.error(f"Failed to base64 decode or parse Pub/Sub payload JSON: {e}")
        raise HTTPException(status_code=400, detail="Message data field does not contain valid base64 JSON string")

    logging.info(f"Pub/Sub Push endpoint invoked for messageId: {request_json['message'].get('messageId')}")

    # Extract headers and HTML content from data envelope
    headers      = payload.get('headers', {})
    to_emails    = headers.get('to', [])
    subject      = headers.get('subject', 'GCP FinOps Cost Anomaly Alert')
    html_content = payload.get('content', {}).get('html')

    if not html_content:
        raise HTTPException(status_code=400, detail="Pub/Sub payload missing 'content.html' body block")

    if not SMTP_SECRET_ID_ENV:
        logging.error("SMTP_SECRET_ID environment variable is missing from container context.")
        raise HTTPException(status_code=500, detail="Internal Config Error: Missing secret manager path reference")

    # Resolve full version resource path for Secret Manager SDK
    if not SMTP_SECRET_ID_ENV.startswith("projects/"):
        secret_version_path = f"projects/{PROJECT_ID_ENV}/secrets/{SMTP_SECRET_ID_ENV}/versions/latest"
    else:
        secret_version_path = f"{SMTP_SECRET_ID_ENV}/versions/latest"

    try:
        # Resolve the raw App Password from Secret Manager at runtime using SDK
        smtp_password = access_secret_version(secret_version_path)
    except Exception as e:
        raise HTTPException(status_code=500, detail="Internal Compute Failure: Could not resolve SMTP credentials from Secret Manager")

    # [ISOLATED ROUTING]: Invokes the completely decoupled smtp_dispatcher module.
    # If you swap SMTP for SendGrid later, main.py and this endpoint logic are 100% UNCHANGED.
    email_success = smtp_dispatcher.send_email_via_smtp(
        to_emails=to_emails,
        subject=subject,
        html_content=html_content,
        smtp_password=smtp_password
    )

    if not email_success:
        # Return 500 to Pub/Sub to trigger automatic backoff retry delivery loops
        raise HTTPException(status_code=500, detail="Isolated email proxy component failed to dispatch mail, forcing retry loop")

    return {"status": "success", "message": "Email alert successfully dispatched via isolated service proxy"}

# Readiness health probe endpoint
@app.get("/health")
async def health() -> dict:
    return {"status": "ok"}
