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
raw_billing_project_id = "your-production-billing-export-project-id"
raw_billing_dataset_name = "your_production_raw_billing_dataset"
raw_billing_table_name   = "gcp_billing_export_v1_YYYYYY_YYYYYY_YYYYYY"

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

# Real-time cost (latency track, optional). See realtime_cost/README.md.
# enable_realtime_cost      = true
# realtime_metrics_projects = ["<metrics-scope-project>"]   # or a list of projects
# enable_realtime_alerts    = true   # then add the Slack webhook URL to secret ccm-rt-slack-webhook-<env>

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
