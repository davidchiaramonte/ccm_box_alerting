#################################################################
# SLACK NOTIFICATIONS (daily and real-time alerts)              #
#################################################################
# Two independent integrations, chosen per pipeline with daily_alert_channels / realtime_alert_channels:
#   slack_dm      -> direct message to the project owner from a Slack app (bot token, shared by both pipelines)
#   slack_channel -> FinOps channel post through an incoming webhook (one webhook secret per pipeline, so the
#                    two pipelines can post to different channels, or to the same one)
# Terraform creates the secrets but not their values. Add them as secret versions (never commit them):
#   printf '%s' 'xoxb-...' | gcloud secrets versions add ccm-slack-bot-token-<env> --data-file=-
#   printf '%s' 'https://hooks.slack.com/services/...' | gcloud secrets versions add ccm-daily-slack-webhook-<env> --data-file=-
# Without a version, alerts are still recorded, with NO_TOKEN / NO_WEBHOOK as the delivery status.

locals {
  daily_slack_dm      = contains(var.daily_alert_channels, "slack_dm")
  daily_slack_channel = contains(var.daily_alert_channels, "slack_channel")
  # The daily FinOps webhook is also used by the daily CUD utilization alerts (unless cud_slack_webhook_secret_id)
  daily_webhook_needed = local.daily_slack_channel || (var.cud_utilization_daily_alerts && var.cud_slack_webhook_secret_id == "")
  rt_slack_dm         = local.rt_alerts_enabled == 1 && contains(var.realtime_alert_channels, "slack_dm")
  rt_email            = local.rt_alerts_enabled == 1 && contains(var.realtime_alert_channels, "email")
  slack_bot_needed    = local.daily_slack_dm || local.rt_slack_dm
}

resource "google_secret_manager_secret" "slack_bot_token" {
  count     = local.slack_bot_needed ? 1 : 0
  project   = local.project_id
  secret_id = "ccm-slack-bot-token-${var.environment}"
  labels    = { environment = var.environment, component = "alerting" }
  replication {
    auto {}
  }
}

resource "google_secret_manager_secret" "daily_slack_webhook" {
  count     = local.daily_webhook_needed ? 1 : 0
  project   = local.project_id
  secret_id = "ccm-daily-slack-webhook-${var.environment}"
  labels    = { environment = var.environment, component = "alerting" }
  replication {
    auto {}
  }
}

# The alerting Cloud Run service sends the daily Slack digest.
resource "google_secret_manager_secret_iam_member" "cloudrun_slack_bot" {
  count     = local.daily_slack_dm ? 1 : 0
  project   = local.project_id
  secret_id = google_secret_manager_secret.slack_bot_token[0].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.cloudrun.member
}

resource "google_secret_manager_secret_iam_member" "cloudrun_daily_webhook" {
  count     = local.daily_webhook_needed ? 1 : 0
  project   = local.project_id
  secret_id = google_secret_manager_secret.daily_slack_webhook[0].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.cloudrun.member
}

# The real-time collector sends owner DMs and queues owner emails on the alerting service's topic.
resource "google_secret_manager_secret_iam_member" "rt_collector_slack_bot" {
  count     = local.rt_slack_dm ? 1 : 0
  project   = local.project_id
  secret_id = google_secret_manager_secret.slack_bot_token[0].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.rt_collector[0].member
}

resource "google_pubsub_topic_iam_member" "rt_collector_email_publisher" {
  count   = local.rt_email ? 1 : 0
  project = local.project_id
  topic   = google_pubsub_topic.anomalies.name
  role    = "roles/pubsub.publisher"
  member  = google_service_account.rt_collector[0].member
}
