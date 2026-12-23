##############################################################################
# REAL-TIME COST (LATENCY TRACK) - OPTIONAL, OFF BY DEFAULT                 #
# enable_realtime_cost = true provisions:                                    #
#   - BigQuery dataset (realtime_dataset_id) with rt_metric_samples,         #
#     driver->SKU rules, fallback prices, hourly reference tables, views     #
#   - Cloud Run job "ccm-rt-cost-collector-<env>" (Cloud Monitoring ->       #
#     BigQuery every 5 minutes, triggered by Cloud Scheduler)                #
#   - Hourly scheduled query refreshing prices / ratios / run rates          #
# See realtime_cost/README.md.                                               #
##############################################################################

locals {
  rt_enabled          = var.enable_realtime_cost ? 1 : 0
  rt_dataset_fqn      = "${local.project_id}.${var.realtime_dataset_id}"
  rt_billing_export   = "${var.raw_billing_project_id}.${var.raw_billing_dataset_name}.${var.raw_billing_table_name}"
  rt_metrics_projects = length(var.realtime_metrics_projects) > 0 ? var.realtime_metrics_projects : [local.project_id]
  rt_sql_vars         = {
    rt_dataset             = local.rt_dataset_fqn
    billing_export         = local.rt_billing_export
    cud_legacy_discount_1y = var.cud_legacy_discount_1y
    cud_legacy_discount_3y = var.cud_legacy_discount_3y
    matured_hours          = var.realtime_matured_hours
    settled_hours          = var.realtime_settled_hours
  }
  rt_image            = "${var.region}-docker.pkg.dev/${local.project_id}/${var.gar_repository_name}/${var.realtime_collector_image_name}:latest"
  rt_labels           = { environment = var.environment, component = "realtime-cost" }
}

resource "google_project_service" "realtime_services" {
  for_each           = var.enable_realtime_cost || var.enable_utilization ? toset(["monitoring.googleapis.com", "cloudscheduler.googleapis.com"]) : toset([])
  project            = local.project_id
  service            = each.value
  disable_on_destroy = false
}

# --- BigQuery ------------------------------------------------------------------------------

resource "google_bigquery_dataset" "realtime" {
  count       = local.rt_enabled
  project     = local.project_id
  dataset_id  = var.realtime_dataset_id
  location    = var.location
  description = "Real-time (5-minute) cost estimates: Cloud Monitoring usage x billing-derived prices"
  labels      = local.rt_labels
  delete_contents_on_destroy = !var.deletion_protection
}

resource "google_bigquery_table" "rt_metric_samples" {
  count               = local.rt_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.realtime[0].dataset_id
  table_id            = "rt_metric_samples"
  description         = "Cloud Monitoring samples per 5-minute window, appended by the real-time collector"
  deletion_protection = var.deletion_protection
  labels              = local.rt_labels
  time_partitioning {
    type          = "DAY"
    field         = "window_start"
    expiration_ms = var.realtime_sample_ttl_days * 86400000
  }
  clustering = ["driver", "project_id"]
  schema = jsonencode([
    { name = "window_start", type = "TIMESTAMP", mode = "REQUIRED", description = "Start of the aligned window" },
    { name = "window_seconds", type = "INT64", mode = "REQUIRED" },
    { name = "driver", type = "STRING", mode = "REQUIRED", description = "Collector driver, e.g. gce_reserved_cores" },
    { name = "project_id", type = "STRING" },
    { name = "location", type = "STRING", description = "Zone or region, as reported by the metric" },
    { name = "machine_type", type = "STRING" },
    { name = "cluster_name", type = "STRING" },
    { name = "namespace", type = "STRING" },
    { name = "resource_id", type = "STRING", description = "Topic / subscription / Bigtable instance / NAT gateway" },
    { name = "dim_1", type = "STRING", description = "Driver-specific (egress: remote_location_type; Bigtable: storage_type)" },
    { name = "dim_2", type = "STRING", description = "Driver-specific (egress: remote_zone)" },
    { name = "value", type = "FLOAT64", description = "Gauge drivers: mean level in the window; delta drivers: total in the window" },
    { name = "collected_at", type = "TIMESTAMP", mode = "REQUIRED" },
    { name = "run_id", type = "STRING" },
  ])
}

resource "google_bigquery_table" "rt_driver_sku_rules" {
  count               = local.rt_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.realtime[0].dataset_id
  table_id            = "rt_driver_sku_rules"
  description         = "Which billing SKUs each metric driver prices (regexes are case-insensitive). Edit freely."
  deletion_protection = var.deletion_protection
  labels              = local.rt_labels
  schema = jsonencode([
    { name = "price_driver", type = "STRING", mode = "REQUIRED" },
    { name = "service_regex", type = "STRING", mode = "REQUIRED" },
    { name = "sku_description_regex", type = "STRING", mode = "REQUIRED" },
    { name = "notes", type = "STRING" },
  ])
}

resource "google_bigquery_table" "rt_fallback_prices" {
  count               = local.rt_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.realtime[0].dataset_id
  table_id            = "rt_fallback_prices"
  description         = "Approximate list prices used only when the billing export has no price for a driver yet"
  deletion_protection = var.deletion_protection
  labels              = local.rt_labels
  schema = jsonencode([
    { name = "price_driver", type = "STRING", mode = "REQUIRED" },
    { name = "pricing_unit", type = "STRING", mode = "REQUIRED" },
    { name = "unit_price", type = "FLOAT64", mode = "REQUIRED" },
    { name = "notes", type = "STRING" },
  ])
}

# Seeds rules + fallback prices (inserts missing rows only), then builds the rt_ref_* tables once
# so the views can be created. Job IDs change with the SQL, so edits re-run them.
resource "google_bigquery_job" "rt_seed_reference_data" {
  count    = local.rt_enabled
  project  = local.project_id
  location = var.location
  job_id   = "rt_seed_${substr(md5(templatefile("${path.module}/sql/realtime_cost/bqjob_rt_seed_reference_data.sql", local.rt_sql_vars)), 0, 16)}"
  query {
    query              = templatefile("${path.module}/sql/realtime_cost/bqjob_rt_seed_reference_data.sql", local.rt_sql_vars)
    use_legacy_sql     = false
    create_disposition = ""
    write_disposition  = ""
  }
  depends_on = [google_bigquery_table.rt_driver_sku_rules, google_bigquery_table.rt_fallback_prices]
}

resource "google_bigquery_job" "rt_reference_bootstrap" {
  count    = local.rt_enabled
  project  = local.project_id
  location = var.location
  job_id   = "rt_ref_bootstrap_${substr(md5(templatefile("${path.module}/sql/realtime_cost/bqdt_rt_reference_refresh.sql", local.rt_sql_vars)), 0, 16)}"
  query {
    query              = templatefile("${path.module}/sql/realtime_cost/bqdt_rt_reference_refresh.sql", local.rt_sql_vars)
    use_legacy_sql     = false
    create_disposition = ""
    write_disposition  = ""
  }
  depends_on = [google_bigquery_job.rt_seed_reference_data]
}

# google_bigquery_job can return before a multi-statement script finishes; give it time to
# create the rt_ref_* tables the views reference.
resource "time_sleep" "rt_wait_for_bootstrap" {
  count           = local.rt_enabled
  create_duration = "90s"
  triggers        = { job_id = google_bigquery_job.rt_reference_bootstrap[0].job_id }
}

resource "google_bigquery_data_transfer_config" "rt_reference_refresh" {
  count                = local.rt_enabled
  project              = local.project_id
  location             = var.location
  display_name         = "CCM Real-time Cost - Hourly reference refresh"
  data_source_id       = "scheduled_query"
  schedule             = "every 1 hours"
  service_account_name = google_service_account.scheduler.email
  params = {
    query = templatefile("${path.module}/sql/realtime_cost/bqdt_rt_reference_refresh.sql", local.rt_sql_vars)
  }
  depends_on = [
    google_bigquery_job.rt_reference_bootstrap,
    google_service_account_iam_member.bq_dts_agent_impersonation,
    google_project_iam_member.scheduler_roles,
    time_sleep.wait_for_iam
  ]
}

# Views (created in dependency order)
resource "google_bigquery_table" "vw_rt_samples" {
  count               = local.rt_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.realtime[0].dataset_id
  table_id            = "vw_rt_samples"
  description         = "rt_metric_samples, newest copy of each window x driver x dimensions (last 8 days)"
  deletion_protection = var.deletion_protection
  labels              = local.rt_labels
  view {
    query          = templatefile("${path.module}/sql/realtime_cost/bqvw_rt_samples.sql", local.rt_sql_vars)
    use_legacy_sql = false
  }
  depends_on = [google_bigquery_table.rt_metric_samples]
}

resource "google_bigquery_table" "vw_rt_driver_usage" {
  count               = local.rt_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.realtime[0].dataset_id
  table_id            = "vw_rt_driver_usage"
  description         = "Metric samples converted to billable quantities per 5-minute window and price driver"
  deletion_protection = var.deletion_protection
  labels              = local.rt_labels
  view {
    query          = templatefile("${path.module}/sql/realtime_cost/bqvw_rt_driver_usage.sql", local.rt_sql_vars)
    use_legacy_sql = false
  }
  depends_on = [google_bigquery_table.vw_rt_samples, time_sleep.rt_wait_for_bootstrap]
}

resource "google_bigquery_table" "rt_cost_5min_project_sku" {
  count               = local.rt_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.realtime[0].dataset_id
  table_id            = "rt_cost_5min_project_sku"
  description         = "Estimated cost per 5-minute window x project x SKU x region (metrics x billing-derived prices + run rate)"
  deletion_protection = var.deletion_protection
  labels              = local.rt_labels
  view {
    query          = templatefile("${path.module}/sql/realtime_cost/bqvw_rt_cost_5min_project_sku.sql", local.rt_sql_vars)
    use_legacy_sql = false
  }
  depends_on = [google_bigquery_table.vw_rt_driver_usage]
}

resource "google_bigquery_table" "rt_cost_5min_namespace" {
  count               = local.rt_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.realtime[0].dataset_id
  table_id            = "rt_cost_5min_namespace"
  description         = "Estimated cost per 5-minute window x GKE cluster x namespace (requests-based split of node cost)"
  deletion_protection = var.deletion_protection
  labels              = local.rt_labels
  view {
    query          = templatefile("${path.module}/sql/realtime_cost/bqvw_rt_cost_5min_namespace.sql", local.rt_sql_vars)
    use_legacy_sql = false
  }
  depends_on = [google_bigquery_table.rt_cost_5min_project_sku]
}

# Snapshot table + procedure (freezes each completed hour's estimate; called by the collector)
resource "google_bigquery_job" "rt_snapshot" {
  count    = local.rt_enabled
  project  = local.project_id
  location = var.location
  job_id   = "rt_snapshot_${substr(md5(templatefile("${path.module}/sql/realtime_cost/bqjob_rt_snapshot.sql", local.rt_sql_vars)), 0, 16)}"
  query {
    query              = templatefile("${path.module}/sql/realtime_cost/bqjob_rt_snapshot.sql", local.rt_sql_vars)
    use_legacy_sql     = false
    create_disposition = ""
    write_disposition  = ""
  }
  depends_on = [google_bigquery_table.rt_cost_5min_project_sku]
}

resource "time_sleep" "rt_wait_for_snapshot" {
  count           = local.rt_enabled
  create_duration = "30s"
  triggers        = { job_id = google_bigquery_job.rt_snapshot[0].job_id }
}

resource "google_bigquery_table" "vw_rt_cost_hourly" {
  count               = local.rt_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.realtime[0].dataset_id
  table_id            = "vw_rt_cost_hourly"
  description         = "Real-time estimates rolled up to hour x project x service x method (complete hours only)"
  deletion_protection = var.deletion_protection
  labels              = local.rt_labels
  view {
    query          = templatefile("${path.module}/sql/realtime_cost/bqvw_rt_cost_hourly.sql", local.rt_sql_vars)
    use_legacy_sql = false
  }
  depends_on = [google_bigquery_table.rt_cost_5min_project_sku, time_sleep.rt_wait_for_snapshot]
}

resource "google_bigquery_table" "vw_rt_validation_hourly" {
  count               = local.rt_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.realtime[0].dataset_id
  table_id            = "vw_rt_validation_hourly"
  description         = "Real-time hourly estimates vs. the billing export for matured hours, by service"
  deletion_protection = var.deletion_protection
  labels              = local.rt_labels
  view {
    query          = templatefile("${path.module}/sql/realtime_cost/bqvw_rt_validation_hourly.sql", local.rt_sql_vars)
    use_legacy_sql = false
  }
  depends_on = [google_bigquery_table.vw_rt_cost_hourly]
}

# --- Collector: service account, image, Cloud Run job, scheduler ----------------------------

# Shared by the real-time collector and the utilization collector (utilization.tf)
resource "google_service_account" "rt_collector" {
  count        = local.collector_enabled
  project      = local.project_id
  account_id   = "gsvc-ccm-rt-collector-${var.environment}"
  display_name = "CCM Real-time Cost Collector (${var.environment})"
}

# Monitoring Viewer on every project (or metrics-scope project) the collector reads.
# [REVIEW] Granting on other projects needs IAM admin there; grant manually if this fails.
resource "google_project_iam_member" "rt_collector_monitoring" {
  for_each = var.manage_external_iam ? toset(distinct(concat(var.enable_realtime_cost ? local.rt_metrics_projects : [],
                                    var.enable_utilization ? local.util_metrics_projects : []))) : toset([])
  project  = each.value
  role     = "roles/monitoring.viewer"
  member   = google_service_account.rt_collector[0].member
}

resource "google_project_iam_member" "rt_collector_job_user" {
  count   = local.collector_enabled
  project = local.project_id
  role    = "roles/bigquery.jobUser"
  member  = google_service_account.rt_collector[0].member
}

resource "google_bigquery_dataset_iam_member" "rt_collector_editor" {
  count      = local.rt_enabled
  project    = local.project_id
  dataset_id = google_bigquery_dataset.realtime[0].dataset_id
  role       = "roles/bigquery.dataEditor"
  member     = google_service_account.rt_collector[0].member
}

# The hourly reference refresh and the utilization daily refresh (run as the scheduler SA) read the raw
# billing exports (standard and detailed, same dataset).
# A dataset access entry (not google_bigquery_dataset_iam_member): the IAM-member resources rewrite the
# dataset's access list and can drop authorized views, routines and datasets on a shared billing dataset.
# READER is the dataset-level form of roles/bigquery.dataViewer (the API stores it that way).
resource "google_bigquery_dataset_access" "rt_scheduler_billing_reader" {
  count         = var.manage_external_iam && (local.rt_enabled == 1 || local.util_enabled == 1) ? 1 : 0
  project       = var.raw_billing_project_id
  dataset_id    = var.raw_billing_dataset_name
  role          = "READER"
  user_by_email = google_service_account.scheduler.email
}

resource "null_resource" "rt_collector_image" {
  count = local.collector_enabled
  triggers = {
    main_md5       = filemd5("${path.module}/../realtime_cost/collector/main.py")
    dockerfile_md5 = filemd5("${path.module}/../realtime_cost/collector/Dockerfile")
    image          = local.rt_image
  }
  provisioner "local-exec" {
    command = "gcloud builds submit --project=${local.project_id} --tag=${local.rt_image} ${path.module}/../realtime_cost/collector"
  }
  # Runs after the alert service image: on a project's first build, gcloud creates the <project>_cloudbuild
  # staging bucket, and two builds starting together race to create it (one fails with "bucket ... not found").
  depends_on = [
    google_artifact_registry_repository.ccm_repo,
    google_artifact_registry_repository_iam_member.compute_sa_writer,
    null_resource.cloud_build_image,
  ]
}

resource "google_cloud_run_v2_job" "rt_collector" {
  count               = local.rt_enabled
  project             = local.project_id
  name                = "ccm-rt-cost-collector-${var.environment}"
  location            = var.region
  deletion_protection = false
  labels              = local.rt_labels
  template {
    task_count = 1
    template {
      service_account = google_service_account.rt_collector[0].email
      timeout         = "240s"
      max_retries     = 1
      containers {
        image = local.rt_image
        env {
          name  = "BQ_PROJECT_ID"
          value = local.project_id
        }
        env {
          name  = "BQ_DATASET_ID"
          value = var.realtime_dataset_id
        }
        env {
          name  = "BQ_LOCATION"
          value = var.location
        }
        env {
          name  = "METRICS_PROJECTS"
          value = join(",", local.rt_metrics_projects)
        }
        env {
          name  = "SAMPLE_TTL_DAYS"
          value = tostring(var.realtime_sample_ttl_days)
        }
        env {
          name  = "ALERTS_ENABLED"
          value = local.rt_alerts_enabled == 1 ? "true" : "false"
        }
        env {
          name  = "SLACK_WEBHOOK_SECRET"
          value = local.rt_alerts_enabled == 1 && contains(var.realtime_alert_channels, "slack_channel") ? google_secret_manager_secret.rt_slack_webhook[0].id : ""
        }
        env {
          name  = "ALERT_CHANNELS"
          value = join(",", var.realtime_alert_channels)
        }
        env {
          name  = "NOTIFY_INTERVAL_MINUTES"
          value = tostring(var.realtime_notify_interval_minutes)
        }
        env {
          name  = "SLACK_BOT_TOKEN_SECRET"
          value = local.rt_slack_dm ? google_secret_manager_secret.slack_bot_token[0].id : ""
        }
        env {
          name  = "EMAIL_PUBSUB_TOPIC"
          value = local.rt_email ? google_pubsub_topic.anomalies.id : ""
        }
        env {
          name  = "SMTP_USER"
          value = var.smtp_user
        }
        env {
          name  = "CC_EMAILS"
          value = var.cc_emails
        }
        env {
          # Forces a new job revision when the image is rebuilt under the same tag
          name  = "IMAGE_BUILD_ID"
          value = null_resource.rt_collector_image[0].id
        }
        resources {
          limits = { cpu = "1", memory = "512Mi" }
        }
      }
    }
  }
  depends_on = [null_resource.rt_collector_image, google_bigquery_table.rt_metric_samples, google_project_service.realtime_services,
                google_bigquery_job.rt_alert_procedure, google_bigquery_job.rt_snapshot]
}

resource "google_cloud_run_v2_job_iam_member" "rt_scheduler_invoker" {
  count    = local.rt_enabled
  project  = local.project_id
  location = var.region
  name     = google_cloud_run_v2_job.rt_collector[0].name
  role     = "roles/run.invoker"
  member   = google_service_account.scheduler.member
}

resource "google_cloud_scheduler_job" "rt_collector" {
  count       = local.rt_enabled
  project     = local.project_id
  region      = var.region
  name        = "ccm-rt-cost-collector-${var.environment}"
  description = "Runs the real-time cost collector (Cloud Monitoring -> BigQuery)"
  schedule    = var.realtime_collector_schedule
  time_zone   = "Etc/UTC"
  attempt_deadline = "180s"
  http_target {
    http_method = "POST"
    uri         = "https://run.googleapis.com/v2/projects/${local.project_id}/locations/${var.region}/jobs/${google_cloud_run_v2_job.rt_collector[0].name}:run"
    oauth_token {
      service_account_email = google_service_account.scheduler.email
      scope                 = "https://www.googleapis.com/auth/cloud-platform"
    }
  }
  depends_on = [google_cloud_run_v2_job_iam_member.rt_scheduler_invoker, google_project_service.realtime_services]
}

# --- Alerting on the real-time estimates (enable_realtime_alerts) ---------------------------
# The collector job calls sp_rt_evaluate_alerts after each load and posts new rt_alert_events
# rows to Slack (incoming-webhook URL stored as the latest version of the secret below).

locals {
  rt_alerts_enabled   = var.enable_realtime_cost && var.enable_realtime_alerts ? 1 : 0
  rt_owner_mapping    = var.realtime_owner_mapping_table != "" ? var.realtime_owner_mapping_table : "${local.project_id}.${local.dataset_configs.anomaly_detection.dataset_id}.project_owner_mapping"
  rt_alert_sql_vars   = merge(local.rt_sql_vars, {
    owner_mapping_table = local.rt_owner_mapping
    # UNUSED_COMMITMENT thresholds (written to rt_alert_settings by the rt_alert_tables job)
    cud_unused_enabled          = var.cud_unused_realtime_alerts ? "TRUE" : "FALSE"
    cud_unused_min_pct          = var.cud_unused_min_pct
    cud_unused_min_hourly       = var.cud_unused_min_hourly
    cud_unused_min_minutes      = floor(var.cud_unused_min_hours * 60)
    cud_unused_followup_minutes = floor(var.cud_unused_followup_hours * 60)
    cud_unused_cooldown_hours   = floor(var.cud_unused_cooldown_hours)
  })
}

resource "google_bigquery_job" "rt_alert_tables" {
  count    = local.rt_alerts_enabled
  project  = local.project_id
  location = var.location
  job_id   = "rt_alert_tables_${substr(md5(templatefile("${path.module}/sql/realtime_cost/bqjob_rt_alert_tables.sql", local.rt_alert_sql_vars)), 0, 16)}"
  query {
    query              = templatefile("${path.module}/sql/realtime_cost/bqjob_rt_alert_tables.sql", local.rt_alert_sql_vars)
    use_legacy_sql     = false
    create_disposition = ""
    write_disposition  = ""
  }
  depends_on = [google_bigquery_dataset.realtime]
}

resource "google_bigquery_job" "rt_alert_procedure" {
  count    = local.rt_alerts_enabled
  project  = local.project_id
  location = var.location
  job_id   = "rt_alert_proc_${substr(md5(templatefile("${path.module}/sql/realtime_cost/bqjob_rt_alert_procedure.sql", local.rt_alert_sql_vars)), 0, 16)}"
  query {
    query              = templatefile("${path.module}/sql/realtime_cost/bqjob_rt_alert_procedure.sql", local.rt_alert_sql_vars)
    use_legacy_sql     = false
    create_disposition = ""
    write_disposition  = ""
  }
  depends_on = [google_bigquery_job.rt_alert_tables, google_bigquery_table.rt_cost_5min_namespace]
}

resource "google_secret_manager_secret" "rt_slack_webhook" {
  count     = local.rt_alerts_enabled
  project   = local.project_id
  secret_id = "ccm-rt-slack-webhook-${var.environment}"
  labels    = local.rt_labels
  replication {
    auto {}
  }
  # Add the webhook URL as a version, e.g.:
  #   printf '%s' 'https://hooks.slack.com/services/...' | gcloud secrets versions add ccm-rt-slack-webhook-<env> --data-file=-
  # Without a version, alerts are still recorded in rt_alert_events (notify_status = NO_WEBHOOK).
}

resource "google_secret_manager_secret_iam_member" "rt_collector_slack" {
  count     = local.rt_alerts_enabled
  project   = local.project_id
  secret_id = google_secret_manager_secret.rt_slack_webhook[0].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.rt_collector[0].member
}

# The procedure reads project_owner_mapping (anomaly_detection dataset) as the collector SA.
resource "google_bigquery_dataset_iam_member" "rt_collector_owner_mapping_reader" {
  count      = local.rt_alerts_enabled
  project    = local.project_id
  dataset_id = local.dataset_configs.anomaly_detection.dataset_id
  role       = "roles/bigquery.dataViewer"
  member     = google_service_account.rt_collector[0].member
}

# Hourly ARIMA_PLUS model per project x service (rule ARIMA_ANOMALY), retrained daily.
# The procedure skips the rule until the first training has finished.
resource "google_bigquery_job" "rt_arima_bootstrap" {
  count    = local.rt_alerts_enabled
  project  = local.project_id
  location = var.location
  job_id   = "rt_arima_bootstrap_${substr(md5(templatefile("${path.module}/sql/realtime_cost/bqdt_rt_arima_training.sql", local.rt_alert_sql_vars)), 0, 16)}"
  query {
    query              = templatefile("${path.module}/sql/realtime_cost/bqdt_rt_arima_training.sql", local.rt_alert_sql_vars)
    use_legacy_sql     = false
    create_disposition = ""
    write_disposition  = ""
  }
  depends_on = [google_bigquery_dataset.realtime]
}

resource "google_bigquery_data_transfer_config" "rt_arima_training" {
  count                = local.rt_alerts_enabled
  project              = local.project_id
  location             = var.location
  display_name         = "CCM Real-time Cost - Daily hourly-ARIMA training"
  data_source_id       = "scheduled_query"
  schedule             = "every day 03:00"
  service_account_name = google_service_account.scheduler.email
  params = {
    query = templatefile("${path.module}/sql/realtime_cost/bqdt_rt_arima_training.sql", local.rt_alert_sql_vars)
  }
  depends_on = [
    google_bigquery_job.rt_arima_bootstrap,
    google_service_account_iam_member.bq_dts_agent_impersonation,
    google_project_iam_member.scheduler_roles,
    time_sleep.wait_for_iam
  ]
}
