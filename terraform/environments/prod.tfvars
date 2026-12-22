###################################
# PRODUCTION ENVIRONMENT VARIABLES#
###################################

environment            = "pd"  # pd for Production
deletion_protection    = true  # CRITICAL: Always enabled in Prod to prevent accidental BigQuery data loss
enable_dataform_repo   = true  # Provisions the production Dataform environment

# Core email routing configurations for Production
cc_emails              = "finops-production-alerts@yourdomain.com"  # Production Distribution List Group
smtp_user              = "noreply-finops@yourdomain.com"            # Dedicated production sender mailbox

# Cross-Project Data Sources (Production Raw Billing Export)
# Box-specific values: keep them out of any open-source copy of this toolkit (use placeholders there).
raw_billing_project_id = "box-prod-pcloud-dwh-global"
raw_billing_dataset_name = "gcp_billing"
raw_billing_table_name   = "gcp_billing_export_v1_00CAC5_15E646_D9FCCE" # Box standard export (calibration workbook 2026-12-16): fewer bytes than the detailed export, same CUD fields

# ============================================================================
# [PLAN B]: PRODUCTION GIT REMOTE MIRROR CONFIGURATIONS (SSH)
# ============================================================================
# The production repo should point to your main/production branch mirror
dataform_git_remote_url      = "git@github.com:your-org/ccm-toolkit.git"
dataform_git_default_branch  = "main"

# Public host key of your Git provider (e.g., github.com)
dataform_git_host_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"

# Gemini / recommendations
gemini_thinking_budget   = 128   # Caps Gemini 3.x thinking tokens so alert text is not truncated (-1 = dynamic)
enable_recommendations_in_alerts = false # true = add active Recommender recommendations to the alert prompt (needs CCM enable_recommendations)

# Utilization + right-sizing views (utilization/README.md): hourly Cloud Monitoring utilization, per-resource cost
# from the detailed export, recommendations in BigQuery views for Tableau. Box-specific values below.
# Needs (see the architecture guide): Monitoring Viewer for gsvc-ccm-rt-collector-pd on the metrics-scope project,
# and BigQuery Data Viewer on the billing export dataset for gsvc-ccm-scheduler-pd (detailed export).
enable_utilization              = true
utilization_services            = ["bigtable", "spanner", "pubsub", "storage", "logging", "networking", "compute", "gke", "dataflow"]
utilization_include_recommendations = true  # Recommender rows for Compute Engine, GKE, Cloud Storage, Dataflow (needs CCM enable_recommendations = true, B2)
utilization_metrics_projects    = ["your-metrics-scope-project"]  # TODO Box: metrics-scope project covering all projects with these services
raw_billing_detailed_table_name = "gcp_billing_export_resource_v1_00CAC5_15E646_D9FCCE"  # Box detailed export (same dataset)
# Environment: project label "env" if set, else box-prod- / box-stg- / box-dev- patterns (defaults)

# Real-time cost (latency track, optional). See realtime_cost/README.md.
# enable_realtime_cost      = true
# realtime_metrics_projects = ["<metrics-scope-project>"]   # or a list of projects
# enable_realtime_alerts    = true   # then add the Slack webhook URL to secret ccm-rt-slack-webhook-<env>
realtime_matured_hours = 24  # Box calibration (P0-2): gross 78% visible at 12 h, 97.6% at 24 h
realtime_settled_hours = 36  # Box calibration (P0-2/P0-3): net 99.7% final at 36 h; resource-CUD credits 99.9% at 24 h

# Daily anomaly alert timing (UTC). It must run after the CCM pipeline (default 03:00 local = 10:00-11:00 UTC for
# Pacific time). Preferred: have the CCM pipeline call it as soon as it finishes by setting, in the CCM tfvars,
#   post_pipeline_procedures = ["<project>.anomaly_detection.sp_run_daily_alerting"]
# and then set daily_alert_schedule = null here.
daily_alert_schedule = null  # Box setup: set post_pipeline_procedures in the CCM tfvars (see above); use "every day 12:00" only if the CCM pipeline can't call it

# Alert channels: any of "email" (owner + cc_emails via SMTP), "slack_dm" (owner direct message from the Slack app,
# bot token in secret ccm-slack-bot-token-<env>), "slack_channel" (FinOps channel via incoming webhook: daily uses
# ccm-daily-slack-webhook-<env>, real-time uses ccm-rt-slack-webhook-<env>, so they can be different channels).
daily_alert_channels             = ["email", "slack_dm", "slack_channel"]  # Box: owner email + owner DM + FinOps channel
realtime_alert_channels          = ["slack_dm", "slack_channel"]           # used only if enable_realtime_alerts = true
realtime_notify_interval_minutes = 60                                      # one combined notification per hour at most

# CUD under-utilization alerts (FinOps channel only; owners are not notified). Fires when usage stays below a
# commitment (resource CUDs and spend-based / flex CUDs) so FinOps can move workloads onto it, right-size, or
# lower flex CUD amounts. Two options, enable either or both:
#   cud_unused_realtime_alerts   = real-time early warning, rule UNUSED_COMMITMENT (needs enable_realtime_alerts
#                                  and "slack_channel" in realtime_alert_channels)
#   cud_utilization_daily_alerts = daily check on settled billing (exact), after each daily alert run
cud_unused_realtime_alerts   = false  # Box demo: set true with enable_realtime_alerts to get the real-time rule
cud_utilization_daily_alerts = false  # Box demo: set true for the daily settled check
# cud_unused_min_pct        = 0.10  # alert when 10% or more of a commitment is unused (utilization below 90%)
# cud_unused_min_hourly     = 0     # minimum idle commitment fee, $/h (daily uses 24 x this per day)
# cud_unused_min_hours      = 6     # real-time: sustained hours before the first alert
# cud_unused_followup_hours = 24    # real-time: follow-up alert (UNUSED_COMMITMENT_PERSISTING_24H)
# cud_unused_cooldown_hours = 24    # real-time: repeat suppression per commitment pool and rule
# cud_daily_settle_days     = 2     # daily: evaluate the day that is 2 days old (credits arrive late)
# cud_daily_trend_days      = 7     # daily: days of utilization trend in the message
# cud_daily_cooldown_days   = 7     # daily: at most a weekly reminder per commitment pool
# cud_slack_webhook_secret_id = ""  # daily: separate FinOps webhook secret for CUD alerts ("" = ccm-daily-slack-webhook-<env>)
