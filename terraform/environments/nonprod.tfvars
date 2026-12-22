###################################
# NON-PRODUCTION ENVIRONMENT VARS #
###################################

project_id               = "dsc-sandbox-474521"
environment              = "np"
instance_id              = "box_demo"
region                   = "us-central1"
location                 = "US"
deletion_protection      = false
enable_dataform_repo     = false
gemini_model_name        = "gemini-3.8-flash"
gemini_thinking_budget   = 128   # Caps Gemini 3.x thinking tokens so alert text is not truncated (-1 = dynamic)
enable_recommendations_in_alerts = false # true = add active Recommender recommendations to the alert prompt (needs CCM enable_recommendations)

# Email / SMTP routing configurations
cc_emails                = ""
smtp_server              = "smtp.gmail.com"
smtp_port                = 587
smtp_user                = "admin@dchiaramonte.altostrat.com"

# Raw Billing Data Sources
raw_billing_project_id   = "dsc-sandbox-474521"
raw_billing_dataset_name = "billing_exports"
raw_billing_table_name   = "gcp_billing_export_v1_018F4B_B3B47C_3ECC2B"

# Real-time cost (latency track) - sandbox test of the Cost Nowcast POC (validated Dec 1-3, then torn down)
enable_realtime_cost      = false  # set true to redeploy the sandbox test
realtime_metrics_projects = ["dsc-sandbox-474521"]
enable_realtime_alerts    = false  # Slack webhook: add a version to secret ccm-rt-slack-webhook-np

# Utilization + right-sizing (utilization/README.md). Sandbox test of phases 1-3.
enable_utilization   = true
utilization_services = ["bigtable", "spanner", "pubsub", "storage", "logging", "networking", "compute", "gke", "dataflow"]
# Recommender rows: the sandbox runs CCM with enable_recommendations = false (its org has no recommendations),
# so the test reads sample rows built with the CCM SQL. A real deployment leaves the override empty.
utilization_include_recommendations = true
utilization_recommendations_view    = "dsc-sandbox-474521.scratch.util_vw_active_recommendations"

# Daily anomaly alert timing (UTC). It must run after the CCM pipeline (default 03:00 local = 10:00-11:00 UTC for
# Pacific time). Preferred: have the CCM pipeline call it as soon as it finishes by setting, in the CCM tfvars,
#   post_pipeline_procedures = ["<project>.anomaly_detection.sp_run_daily_alerting"]
# and then set daily_alert_schedule = null here.
daily_alert_schedule = null  # Box setup: the CCM pipeline calls sp_run_daily_alerting (post_pipeline_procedures)

# Alert channels: any of "email" (owner + cc_emails via SMTP), "slack_dm" (owner direct message from the Slack app,
# bot token in secret ccm-slack-bot-token-<env>), "slack_channel" (FinOps channel via incoming webhook: daily uses
# ccm-daily-slack-webhook-<env>, real-time uses ccm-rt-slack-webhook-<env>, so they can be different channels).
daily_alert_channels    = ["email", "slack_dm", "slack_channel"]  # sandbox: all channels enabled for testing
# realtime_alert_channels          = ["slack_dm", "slack_channel"]
# realtime_notify_interval_minutes = 60   # combined real-time notifications at most once an hour

# CUD under-utilization alerts (FinOps channel only; owners are not notified). Fires when usage stays below a
# commitment (resource CUDs and spend-based / flex CUDs) so FinOps can move workloads onto it, right-size, or
# lower flex CUD amounts. Two options, enable either or both:
#   cud_unused_realtime_alerts   = real-time early warning, rule UNUSED_COMMITMENT (needs enable_realtime_alerts
#                                  and "slack_channel" in realtime_alert_channels)
#   cud_utilization_daily_alerts = daily check on settled billing (exact), after each daily alert run
cud_unused_realtime_alerts   = true   # sandbox demo (takes effect only while real-time alerts are deployed)
cud_utilization_daily_alerts = true   # sandbox demo
# cud_unused_min_pct        = 0.10  # alert when 10% or more of a commitment is unused (utilization below 90%)
# cud_unused_min_hourly     = 0     # minimum idle commitment fee, $/h (daily uses 24 x this per day)
# cud_unused_min_hours      = 6     # real-time: sustained hours before the first alert
# cud_unused_followup_hours = 24    # real-time: follow-up alert (UNUSED_COMMITMENT_PERSISTING_24H)
# cud_unused_cooldown_hours = 24    # real-time: repeat suppression per commitment pool and rule
# cud_daily_settle_days     = 2     # daily: evaluate the day that is 2 days old (credits arrive late)
# cud_daily_trend_days      = 7     # daily: days of utilization trend in the message
# cud_daily_cooldown_days   = 7     # daily: at most a weekly reminder per commitment pool
# cud_slack_webhook_secret_id = ""  # daily: separate FinOps webhook secret for CUD alerts ("" = ccm-daily-slack-webhook-<env>)
