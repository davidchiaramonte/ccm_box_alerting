###################################################
# RAW BIGQUERY DATA TRANSFER SERVICE PROVISIONING #
###################################################

# [CRITICAL ENVIRONMENT WORKAROUND]: We convert this to raw resource blocks to
# bypass an API credential panic in child modules. We explicitly inject 
# `service_account_name = local.dataform_sa_email` so that the scheduled jobs 
# execute as a Service Account, bypassing manual user web consent roadblocks.

locals {
  arima_training_sql = templatefile("${path.module}/sql/anomaly_detection/bqdt_train_arima_model.sql", {
    project_net_cost_forecast         = "${local.project_id}.${module.bigquery_infra["anomaly_detection"].dataset_id}.project_net_cost_forecast"
    vw_project_input_data_net_cost    = "${local.project_id}.${module.bigquery_infra["anomaly_detection"].dataset_id}.vw_project_input_data_net_cost"
    project_create_model_net_cost     = "${local.project_id}.${module.bigquery_infra["anomaly_detection"].dataset_id}.project_create_model_net_cost"
    anomaly_detection_bqml_model_info = "${local.project_id}.${module.bigquery_infra["anomaly_detection"].dataset_id}.anomaly_detection_bqml_model_info"
    dataset_id                        = "${local.project_id}.${module.bigquery_infra["anomaly_detection"].dataset_id}"
  })
}

# First training during apply. The forecast views read the model and BigQuery checks that when it creates them,
# so the model must exist first; the monthly scheduled query below retrains it. Needs the CCM toolkit to have run
# (project_daily_spend has data). The job ID changes with the SQL, so a changed training query trains again.
resource "google_bigquery_job" "arima_bootstrap" {
  project  = local.project_id
  location = var.location
  job_id   = "arima_bootstrap_${substr(md5(local.arima_training_sql), 0, 16)}"
  query {
    query              = local.arima_training_sql
    use_legacy_sql     = false
    create_disposition = ""
    write_disposition  = ""
  }
  depends_on = [
    google_bigquery_table.vw_project_input_data_net_cost,
    google_bigquery_table.anomaly_detection_bqml_model_info,
    google_bigquery_table.arima_evaluate_project_net_cost_forecast,
    google_bigquery_table.project_create_model_net_cost,
  ]
}

# Same safeguard as the real-time bootstrap jobs: google_bigquery_job can return before a multi-statement
# script has finished, and the forecast views need the model to exist.
resource "time_sleep" "wait_for_arima_bootstrap" {
  create_duration = "60s"
  triggers        = { job_id = google_bigquery_job.arima_bootstrap.job_id }
  depends_on      = [google_bigquery_job.arima_bootstrap]
}

# 1. Scheduled Query: Retrains the ARIMA ML model monthly
resource "google_bigquery_data_transfer_config" "train_arima_model" {
  project                = local.project_id
  display_name           = "CCM Core - ARIMA Model Monthly Training"
  location               = var.location # must be the dataset's location; the provider's default is US
  data_source_id         = "scheduled_query"
  schedule               = "2 of month 10:00" # Monthly rollout

  # Pass the Scheduler Service Account (has jobUser + dataEditor privileges) to execute the query
  service_account_name = google_service_account.scheduler.email

  params = {
    query = local.arima_training_sql
  }

  depends_on = [
    google_bigquery_table.vw_project_input_data_net_cost,
    google_service_account_iam_member.bq_dts_agent_impersonation,
    google_project_iam_member.scheduler_roles,
    time_sleep.wait_for_iam # Ensure SAs are fully propagated in IAM before binding
  ]
}

# Daily alert trigger on a fixed schedule (UTC). Optional: set daily_alert_schedule = null when the CCM
# pipeline calls anomaly_detection.sp_run_daily_alerting through its post_pipeline_procedures setting,
# so alerts run right after fresh data lands instead of at a fixed time.
resource "google_bigquery_data_transfer_config" "call_anomaly_alerting_function" {
  count                  = var.daily_alert_schedule == null ? 0 : 1
  project                = local.project_id
  display_name           = "CCM Core - Daily Anomaly Alerting Function Trigger"
  location               = var.location # must be the dataset's location; the provider's default is US
  data_source_id         = "scheduled_query"
  schedule               = var.daily_alert_schedule

  service_account_name = google_service_account.scheduler.email

  params = {
    query = templatefile("${path.module}/sql/anomaly_detection/bqdt_call_anomaly_alerting_function.sql", {
      vw_unalerted_anomalies    = "${local.project_id}.${module.bigquery_infra["anomaly_detection"].dataset_id}.vw_unalerted_anomalies"
      sp_anomaly_alert_function = "${local.project_id}.${module.bigquery_infra["anomaly_detection"].dataset_id}.sp_anomaly_alert_function"
      project_owner_mapping     = "${local.project_id}.${module.bigquery_infra["anomaly_detection"].dataset_id}.project_owner_mapping"
      sp_anomaly_alert_digest   = "${local.project_id}.${module.bigquery_infra["anomaly_detection"].dataset_id}.sp_anomaly_alert_digest"
      sp_cud_utilization_digest = "${local.project_id}.${module.bigquery_infra["anomaly_detection"].dataset_id}.sp_cud_utilization_digest"
      cud_daily_enabled         = var.cud_utilization_daily_alerts
    })
  }

  depends_on = [
    google_bigquery_table.vw_unalerted_anomalies,
    google_bigquery_routine.sp_anomaly_alert_function,
    google_bigquery_routine.sp_anomaly_alert_digest,
    google_bigquery_routine.sp_cud_utilization_digest,
    google_bigquery_table.project_owner_mapping,
    google_service_account_iam_member.bq_dts_agent_impersonation,
    google_project_iam_member.scheduler_roles,
    time_sleep.wait_for_iam
  ]
}

moved {
  from = google_bigquery_data_transfer_config.call_anomaly_alerting_function
  to   = google_bigquery_data_transfer_config.call_anomaly_alerting_function[0]
}
