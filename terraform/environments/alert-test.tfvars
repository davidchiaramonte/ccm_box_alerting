###################################################################
# EXAMPLE ENVIRONMENT VARS (template) - copy and fill in your values
###################################################################

project_id             = "<your-alerting-project-id>"
environment            = "at"
deletion_protection    = false # false = allows terraform destroy (development)
enable_dataform_repo   = true  # true = bootstrap the Dataform repository from Terraform

# Email routing
cc_emails              = "<finops-alerts-group@your-domain.com>" # Distribution list CC'd on all alerts
smtp_user              = "<alerts-sender@your-domain.com>"       # Dedicated alert sender mailbox

# Cross-project billing export
raw_billing_project_id   = "<billing-export-project-id>"
raw_billing_dataset_name = "<billing_export_dataset>"
raw_billing_table_name   = "gcp_billing_export_v1_XXXXXX_XXXXXX_XXXXXX"

# ============================================================================
# Dataform Git remote (SSH)
# ============================================================================
dataform_git_remote_url      = "git@github.com:<org>/<ccm-dataform-repo>.git"
dataform_git_default_branch  = "main"

# github.com public host key (used for strict host verification)
dataform_git_host_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"

dataform_workspace_name      = "ccm-toolkit-alert"

# Gemini / recommendations
gemini_thinking_budget           = 128   # Caps Gemini 3.x thinking tokens so alert text is not truncated (-1 = dynamic)
enable_recommendations_in_alerts = false # true = add active Recommender recommendations to the alert prompt (needs CCM enable_recommendations)

# Utilization + right-sizing (optional, utilization/README.md)
# enable_utilization              = true
# utilization_services            = ["bigtable", "spanner", "pubsub", "storage", "logging", "networking", "compute", "gke", "dataflow"]
# utilization_include_recommendations = true  # needs CCM enable_recommendations = true
# utilization_metrics_projects    = ["<metrics-scope-project>"]
# raw_billing_detailed_table_name = ""   # empty = derived from raw_billing_table_name

# Real-time cost + alerts (optional, see realtime_cost/README.md)
# enable_realtime_cost      = true
# realtime_metrics_projects = ["<metrics-scope-project>"]
# enable_realtime_alerts    = true

# Daily anomaly alert timing (UTC). It must run after the CCM pipeline (default 03:00 local = 10:00-11:00 UTC for
# Pacific time). Preferred: have the CCM pipeline call it as soon as it finishes by setting, in the CCM tfvars,
#   post_pipeline_procedures = ["<project>.anomaly_detection.sp_run_daily_alerting"]
# and then set daily_alert_schedule = null here.
# daily_alert_schedule = "every day 12:00"

# Alert channels: any of "email" (owner + cc_emails via SMTP), "slack_dm" (owner direct message from the Slack app,
# bot token in secret ccm-slack-bot-token-<env>), "slack_channel" (FinOps channel via incoming webhook: daily uses
# ccm-daily-slack-webhook-<env>, real-time uses ccm-rt-slack-webhook-<env>, so they can be different channels).
# daily_alert_channels             = ["email"]
# realtime_alert_channels          = ["slack_channel"]
# realtime_notify_interval_minutes = 60

# CUD under-utilization alerts (FinOps channel only; owners are not notified). Fires when usage stays below a
# commitment (resource CUDs and spend-based / flex CUDs) so FinOps can move workloads onto it, right-size, or
# lower flex CUD amounts. Two options, enable either or both:
#   cud_unused_realtime_alerts   = real-time early warning, rule UNUSED_COMMITMENT (needs enable_realtime_alerts
#                                  and "slack_channel" in realtime_alert_channels)
#   cud_utilization_daily_alerts = daily check on settled billing (exact), after each daily alert run
# cud_unused_realtime_alerts   = false
# cud_utilization_daily_alerts = false
# cud_unused_min_pct           = 0.10
# cud_unused_min_hourly        = 0
# cud_unused_min_hours         = 6
# cud_unused_followup_hours    = 24
