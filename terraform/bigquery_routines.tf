###########################################
# RAW BIGQUERY ROUTINE PROVISIONING       #
###########################################

# [CRITICAL ENVIRONMENT WORKAROUND]: We use raw, explicit resource blocks here
# instead of child module loops. This completely bypasses a second `go-cty` binary
# panic crash caused by mixed routine shapes inside lists (Scalar Remote functions vs standard TVFs).

# 1. Anomaly ID Assignment & Service Attribution TVF
resource "google_bigquery_routine" "sp_assign_anomaly_id" {
  project    = local.project_id
  dataset_id = local.dataset_configs.anomaly_detection.dataset_id
  routine_id = "sp_assign_anomaly_id"

  routine_type = "TABLE_VALUED_FUNCTION"
  language     = "SQL"

  definition_body = templatefile("${path.module}/sql/anomaly_detection/bqrt_assign_anomaly_id.sql", {
    cost_anomaly_alert_log  = "${local.project_id}.${local.dataset_configs.anomaly_detection.dataset_id}.cost_anomaly_alert_log"
    # CCM reporting view: daily summary plus total_net_cost, the single net cost definition
    union_gcp_billing_daily = "${local.project_id}.${local.gcp_billing_dataset_id}.vw_gcp_billing_export_daily_summary"
  })

  description = "Table valued function that assigns an anomaly ID and detects the most likely service responsible"

  arguments {
    name      = "p_project_id"
    data_type = jsonencode({ "typeKind" : "STRING" })
  }
  arguments {
    name      = "p_target_date"
    data_type = jsonencode({ "typeKind" : "DATE" })
  }

  # Use jsonencode to safely construct the complex return table schema string
  return_table_type = jsonencode({
    "columns" : [
      {
        "name" : "anomaly_id",
        "type" : { "typeKind" : "STRING" }
      },
      {
        "name" : "anomaly_already_alerted",
        "type" : { "typeKind" : "STRING" }
      },
      {
        "name" : "most_likely_service_description",
        "type" : { "typeKind" : "STRING" }
      },
      {
        "name" : "top_service_increase_list",
        "type" : { "typeKind" : "STRING" }
      }
    ]
  })

  depends_on = [
    module.bigquery_infra,
    google_bigquery_table.cost_anomaly_alert_log
  ]
}

# 2. Master Anomaly Alert Remote Function Hook (Calls Cloud Run)
resource "google_bigquery_routine" "sp_anomaly_alert_function" {
  project    = local.project_id
  dataset_id = local.dataset_configs.anomaly_detection.dataset_id
  routine_id = "sp_anomaly_alert_function"

  routine_type = "SCALAR_FUNCTION"
  description  = "BigQuery Remote Function that invokes the Cloud Run anomaly_alert app endpoint (/)"

  # Remote functions require a single space or empty body definition string
  definition_body = " " 

  arguments {
    name          = "anomaly_details_json"
    data_type     = jsonencode({ "typeKind" : "JSON" })
    argument_kind = "FIXED_TYPE"
  }

  return_type = jsonencode({ "typeKind" : "JSON" })

  # Remote options linking to our unblocked GCP resources
  remote_function_options {
    endpoint   = google_cloud_run_v2_service.anomaly_alert.uri
    connection = google_bigquery_connection.bigquery_cloudrun_connection.id # Full connection ID path
  }

  depends_on = [
    module.bigquery_infra,
    google_bigquery_connection.bigquery_cloudrun_connection,
    google_cloud_run_v2_service.anomaly_alert
  ]
}

# 3. Vertex AI LLM Prompt Builder TVF
resource "google_bigquery_routine" "sp_generate_ai_recommendation_prompt" {
  project    = local.project_id
  dataset_id = local.dataset_configs.anomaly_detection.dataset_id
  routine_id = "sp_generate_ai_recommendation_prompt"

  routine_type = "TABLE_VALUED_FUNCTION"
  language     = "SQL"

  definition_body = templatefile("${path.module}/sql/anomaly_detection/bqrt_generate_ai_recommendation_prompt.sql", {
    # CCM reporting view: daily summary plus total_net_cost, the single net cost definition
    union_gcp_billing_daily     = "${local.project_id}.${local.gcp_billing_dataset_id}.vw_gcp_billing_export_daily_summary"
    enable_recommendations      = var.enable_recommendations_in_alerts
    active_recommendations_view = "${local.project_id}.${local.gcp_billing_dataset_id}.vw_active_recommendations"
  })

  description = "Table valued function that builds the engineering prompt for Vertex AI Gemini"

  arguments {
    name      = "p_project_id"
    data_type = jsonencode({ "typeKind" : "STRING" })
  }
  arguments {
    name      = "p_target_date"
    data_type = jsonencode({ "typeKind" : "DATE" })
  }
  arguments {
    name      = "p_service_description"
    data_type = jsonencode({ "typeKind" : "STRING" })
  }
  arguments {
    name      = "p_project_name"
    data_type = jsonencode({ "typeKind" : "STRING" })
  }
  arguments {
    name      = "p_distance_from_threshold"
    data_type = jsonencode({ "typeKind" : "NUMERIC" })
  }
  arguments {
    name      = "p_top_service_increase_list"
    data_type = jsonencode({ "typeKind" : "STRING" })
  }

  return_table_type = jsonencode({
    "columns" : [
      {
        "name" : "prompt",
        "type" : { "typeKind" : "STRING" }
      }
    ]
  })

  depends_on = [module.bigquery_infra]
}

# Wrapper procedure for the daily alert: the same SQL as the daily scheduled query, callable by the CCM
# pipeline right after it finishes (CCM setting post_pipeline_procedures = ["<project>.anomaly_detection.sp_run_daily_alerting"]).
# Then set daily_alert_schedule = null so alerts are not also sent on a fixed schedule.
resource "google_bigquery_routine" "sp_run_daily_alerting" {
  project      = local.project_id
  dataset_id   = local.dataset_configs.anomaly_detection.dataset_id
  routine_id   = "sp_run_daily_alerting"
  routine_type = "PROCEDURE"
  language     = "SQL"
  description  = "Runs the daily anomaly alerting (unalerted anomalies -> remote function -> Cloud Run). Called by the CCM pipeline's post_pipeline_procedures hook or by the daily scheduled query."
  definition_body = templatefile("${path.module}/sql/anomaly_detection/bqdt_call_anomaly_alerting_function.sql", {
    vw_unalerted_anomalies    = "${local.project_id}.${module.bigquery_infra["anomaly_detection"].dataset_id}.vw_unalerted_anomalies"
    sp_anomaly_alert_function = "${local.project_id}.${module.bigquery_infra["anomaly_detection"].dataset_id}.sp_anomaly_alert_function"
    project_owner_mapping     = "${local.project_id}.${module.bigquery_infra["anomaly_detection"].dataset_id}.project_owner_mapping"
    sp_anomaly_alert_digest   = "${local.project_id}.${module.bigquery_infra["anomaly_detection"].dataset_id}.sp_anomaly_alert_digest"
    sp_cud_utilization_digest = "${local.project_id}.${module.bigquery_infra["anomaly_detection"].dataset_id}.sp_cud_utilization_digest"
    cud_daily_enabled         = var.cud_utilization_daily_alerts
  })

  depends_on = [
    google_bigquery_table.vw_unalerted_anomalies,
    google_bigquery_routine.sp_anomaly_alert_function,
    google_bigquery_routine.sp_anomaly_alert_digest,
    google_bigquery_routine.sp_cud_utilization_digest,
    google_bigquery_table.project_owner_mapping,
  ]
}

# The CCM Dataform service account runs sp_run_daily_alerting when it is called from the CCM pipeline:
# it needs to read anomaly_detection (views, model, alert log, owner mapping). Connection use is granted in
# bigquery_connection.tf.
resource "google_bigquery_dataset_iam_member" "dataform_reads_anomaly_detection" {
  project    = local.project_id
  dataset_id = local.dataset_configs.anomaly_detection.dataset_id
  role       = "roles/bigquery.dataViewer"
  member     = "serviceAccount:${local.dataform_sa_email}"

  depends_on = [module.bigquery_infra]
}

# Remote function for the combined daily Slack digest (owner DMs + FinOps channel). Called ONCE at the end of
# each daily alert run; the Cloud Run service sees user_defined_context mode = slack_digest. It returns
# SKIPPED when daily_alert_channels has no Slack channel.
resource "google_bigquery_routine" "sp_anomaly_alert_digest" {
  project      = local.project_id
  dataset_id   = local.dataset_configs.anomaly_detection.dataset_id
  routine_id   = "sp_anomaly_alert_digest"
  routine_type = "SCALAR_FUNCTION"
  description  = "BigQuery Remote Function: sends the combined daily Slack digest (owner DMs and FinOps channel) for newly logged anomalies"

  definition_body = " "

  arguments {
    name          = "run_marker"
    data_type     = jsonencode({ "typeKind" : "STRING" })
    argument_kind = "FIXED_TYPE"
  }

  return_type = jsonencode({ "typeKind" : "JSON" })

  remote_function_options {
    endpoint             = google_cloud_run_v2_service.anomaly_alert.uri
    connection           = google_bigquery_connection.bigquery_cloudrun_connection.id
    user_defined_context = { "mode" : "slack_digest" }
  }

  depends_on = [
    module.bigquery_infra,
    google_bigquery_connection.bigquery_cloudrun_connection,
    google_cloud_run_v2_service.anomaly_alert
  ]
}
