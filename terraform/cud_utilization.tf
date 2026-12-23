#################################################################
# DAILY CUD UTILIZATION ALERTS (cud_utilization_daily_alerts)   #
#################################################################
# Settled (exact) committed use discount utilization from the raw billing export, per day x commitment pool:
#   vw_cud_utilization_daily       view: resource CUDs (vCPU / RAM per series x region) and spend-based CUDs
#   cud_utilization_alert_log      every CUD alert raised + its Slack delivery status
#   sp_cud_utilization_alerts      procedure: thresholds -> new rows in the log
#   sp_cud_utilization_digest      remote function: runs the procedure and posts the new rows to the FinOps
#                                  channel (Cloud Run, mode cud_digest). sp_run_daily_alerting calls it at the
#                                  end of each daily run; a failure there never affects the anomaly alerts.
# The view is always created (it is free until queried and useful for dashboards); the alerting pieces only
# when cud_utilization_daily_alerts = true. The real-time rule (cud_unused_realtime_alerts) is in
# realtime_cost.tf / sql/realtime_cost/.

locals {
  cud_daily_enabled = var.cud_utilization_daily_alerts ? 1 : 0
  cud_dataset_fqn   = "${local.project_id}.${local.dataset_configs.anomaly_detection.dataset_id}"
  cud_view_vars = {
    billing_export         = "${var.raw_billing_project_id}.${var.raw_billing_dataset_name}.${var.raw_billing_table_name}"
    time_zone              = var.time_zone
    lookback_days          = max(var.cud_daily_trend_days + var.cud_daily_settle_days + 2, 14)
    settle_days            = var.cud_daily_settle_days
    cud_legacy_discount_1y = var.cud_legacy_discount_1y
    cud_legacy_discount_3y = var.cud_legacy_discount_3y
  }
  # Webhook for the daily CUD post: a dedicated secret if given, else the daily FinOps channel webhook
  cud_webhook_secret = var.cud_slack_webhook_secret_id != "" ? "projects/${local.project_id}/secrets/${var.cud_slack_webhook_secret_id}" : ""
}

resource "google_bigquery_table" "vw_cud_utilization_daily" {
  project             = local.project_id
  dataset_id          = module.bigquery_infra["anomaly_detection"].dataset_id
  table_id            = "vw_cud_utilization_daily"
  description         = "Committed use discount utilization per day x commitment pool (resource and spend-based CUDs), from the raw billing export"
  deletion_protection = var.deletion_protection
  labels              = { environment = var.environment, component = "bigquery" }
  view {
    query          = templatefile("${path.module}/sql/anomaly_detection/bqvw_cud_utilization_daily.sql", local.cud_view_vars)
    use_legacy_sql = false
  }
  depends_on = [module.bigquery_infra]
}

resource "google_bigquery_table" "cud_utilization_alert_log" {
  count               = local.cud_daily_enabled
  project             = local.project_id
  dataset_id          = module.bigquery_infra["anomaly_detection"].dataset_id
  table_id            = "cud_utilization_alert_log"
  description         = "Daily CUD under-utilization alerts (FinOps channel) and their Slack delivery status"
  deletion_protection = var.deletion_protection
  labels              = { environment = var.environment, component = "bigquery" }
  schema = jsonencode([
    { name = "alert_id", type = "STRING", mode = "REQUIRED" },
    { name = "detected_at", type = "TIMESTAMP", mode = "REQUIRED" },
    { name = "usage_date", type = "DATE", description = "Settled day the alert is based on" },
    { name = "pool_key", type = "STRING", description = "Commitment pool: RESOURCE|<series>|<Core/Ram>|<region> or SPEND|<pool name>" },
    { name = "commitment_type", type = "STRING", description = "RESOURCE or SPEND" },
    { name = "pricing_model", type = "STRING", description = "RESOURCE, SPEND_NEW or SPEND_LEGACY" },
    { name = "commitment_label", type = "STRING" },
    { name = "region", type = "STRING" },
    { name = "unit", type = "STRING", description = "vCPU, GiB or $/h" },
    { name = "committed_avg", type = "FLOAT64", description = "Average committed vCPUs / GiB / fee $/h that day" },
    { name = "idle_avg", type = "FLOAT64", description = "Average unused vCPUs / GiB / fee $/h that day" },
    { name = "committed_cost", type = "FLOAT64", description = "Commitment fees that day ($)" },
    { name = "idle_cost", type = "FLOAT64", description = "Commitment fees paid for unused commitment that day ($)" },
    { name = "utilization_pct", type = "FLOAT64" },
    { name = "idle_days", type = "INT64", description = "Days below target in the trend window" },
    { name = "trend_days", type = "INT64" },
    { name = "streak_days", type = "INT64", description = "Consecutive days below target, ending on usage_date" },
    { name = "message", type = "STRING", description = "Slack mrkdwn text" },
    { name = "slack_notified_at", type = "TIMESTAMP" },
    { name = "slack_notify_status", type = "STRING", description = "slack_channel:SENT, NO_WEBHOOK, ERROR: ..." },
  ])
  depends_on = [module.bigquery_infra]
}

resource "google_bigquery_routine" "sp_cud_utilization_alerts" {
  count        = local.cud_daily_enabled
  project      = local.project_id
  dataset_id   = module.bigquery_infra["anomaly_detection"].dataset_id
  routine_id   = "sp_cud_utilization_alerts"
  routine_type = "PROCEDURE"
  language     = "SQL"
  description  = "Daily CUD under-utilization check on settled billing: appends new alerts to cud_utilization_alert_log"
  definition_body = templatefile("${path.module}/sql/anomaly_detection/bqrt_cud_utilization_alerts.sql", {
    vw_cud_utilization_daily  = "${local.cud_dataset_fqn}.vw_cud_utilization_daily"
    cud_utilization_alert_log = "${local.cud_dataset_fqn}.cud_utilization_alert_log"
    time_zone                 = var.time_zone
    settle_days               = var.cud_daily_settle_days
    trend_days                = var.cud_daily_trend_days
    min_pct                   = var.cud_unused_min_pct
    min_daily_idle            = var.cud_unused_min_hourly * 24
    cooldown_days             = var.cud_daily_cooldown_days
  })
  depends_on = [google_bigquery_table.vw_cud_utilization_daily, google_bigquery_table.cud_utilization_alert_log]
}

resource "google_bigquery_routine" "sp_cud_utilization_digest" {
  count           = local.cud_daily_enabled
  project         = local.project_id
  dataset_id      = module.bigquery_infra["anomaly_detection"].dataset_id
  routine_id      = "sp_cud_utilization_digest"
  routine_type    = "SCALAR_FUNCTION"
  description     = "BigQuery Remote Function: runs sp_cud_utilization_alerts and posts new CUD alerts to the FinOps Slack channel"
  definition_body = " "
  arguments {
    name          = "run_marker"
    data_type     = jsonencode({ "typeKind" : "STRING" })
    argument_kind = "FIXED_TYPE"
  }
  return_type = jsonencode({ "typeKind" : "JSON" })
  remote_function_options {
    endpoint             = google_cloud_run_v2_service.anomaly_alert.uri
    connection           = local.bq_connection_path
    user_defined_context = { "mode" : "cud_digest" }
  }
  depends_on = [
    module.bigquery_infra,
    google_bigquery_connection.bigquery_cloudrun_connection,
    google_cloud_run_v2_service.anomaly_alert,
    google_bigquery_routine.sp_cud_utilization_alerts,
  ]
}

# The Cloud Run service account runs sp_cud_utilization_alerts, which reads the raw billing export (often in
# another project). Project-level dataEditor (iam.tf) covers the anomaly_detection tables.
# Dataset access entry, not an IAM member: keeps authorized views on the shared billing dataset (see realtime_cost.tf).
resource "google_bigquery_dataset_access" "cloudrun_billing_reader" {
  count         = var.manage_external_iam ? local.cud_daily_enabled : 0
  project       = var.raw_billing_project_id
  dataset_id    = var.raw_billing_dataset_name
  role          = "READER"
  user_by_email = google_service_account.cloudrun.email
}

resource "google_secret_manager_secret_iam_member" "cloudrun_cud_webhook" {
  count     = local.cud_daily_enabled == 1 && var.cud_slack_webhook_secret_id != "" ? 1 : 0
  project   = local.project_id
  secret_id = var.cud_slack_webhook_secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.cloudrun.member
}
