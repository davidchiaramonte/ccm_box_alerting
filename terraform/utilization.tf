##############################################################################
# UTILIZATION + RIGHT-SIZING - OPTIONAL, OFF BY DEFAULT                     #
# enable_utilization = true provisions:                                      #
#   - BigQuery dataset (utilization_dataset_id): hourly + daily utilization, #
#     per-resource daily cost (detailed billing export), settings, views     #
#   - Cloud Run job "ccm-util-collector-<env>" (same image and service       #
#     account as the real-time collector, MODE=utilization), run hourly by   #
#     Cloud Scheduler; the first run backfills utilization_backfill_days     #
#   - Daily scheduled query: daily rollup + per-resource cost                #
# Services: utilization_services - bigtable, spanner, pubsub, storage, logging, gke, dataflow (Cloud    #
# Monitoring + billing), compute and networking (billing only), plus Recommender rows (optional).    #
# See utilization/README.md.                                                 #
##############################################################################

locals {
  util_enabled          = var.enable_utilization ? 1 : 0
  util_dataset_fqn      = "${local.project_id}.${var.utilization_dataset_id}"
  util_metrics_projects = length(var.utilization_metrics_projects) > 0 ? var.utilization_metrics_projects : local.rt_metrics_projects
  util_detailed_table   = var.raw_billing_detailed_table_name != "" ? var.raw_billing_detailed_table_name : replace(var.raw_billing_table_name, "gcp_billing_export_v1_", "gcp_billing_export_resource_v1_")
  util_detailed_export  = "${var.raw_billing_project_id}.${var.raw_billing_dataset_name}.${local.util_detailed_table}"
  # Billing export service.description values per utilization service (networking, gke: see below)
  util_billing_services = {
    bigtable = ["Cloud Bigtable"]
    spanner  = ["Cloud Spanner", "Spanner"]
    pubsub   = ["Cloud Pub/Sub"]
    storage  = ["Cloud Storage"]
    logging  = ["Cloud Logging"]
    compute  = ["Compute Engine"]
    dataflow = ["Dataflow", "Cloud Dataflow"]
  }
  util_billing_descriptions = distinct(flatten([for s in var.utilization_services : lookup(local.util_billing_services, s, [])]))
  # networking = the Networking service plus the network SKUs of Compute Engine and Cloud Storage (data
  # transfer, egress, load balancing, NAT, IP addresses, ...). Checked first, so those SKUs are not
  # counted under storage or compute.
  util_network_enabled   = contains(var.utilization_services, "networking")
  util_network_sku_regex = "network|data transfer|egress|download|load balanc|cloud nat|interconnect|vpn|cdn|external ip|static ip|ip charge|ip address"
  util_network_condition = "(service.description = 'Networking' OR (service.description IN ('Compute Engine', 'Cloud Storage') AND REGEXP_CONTAINS(LOWER(sku.description), r'${local.util_network_sku_regex}')))"
  # gke = Kubernetes Engine fees plus the Compute Engine VMs and disks of GKE nodes (label goog-k8s-cluster-name).
  # Checked after networking and before compute.
  util_gke_enabled   = contains(var.utilization_services, "gke")
  util_gke_condition = "(service.description = 'Kubernetes Engine' OR (service.description = 'Compute Engine' AND EXISTS (SELECT 1 FROM UNNEST(labels) AS gl WHERE gl.key = 'goog-k8s-cluster-name')))"
  util_billing_service_expr = join(" ", concat(
    ["CASE"],
    local.util_network_enabled ? ["WHEN ${local.util_network_condition} THEN 'networking'"] : [],
    local.util_gke_enabled ? ["WHEN ${local.util_gke_condition} THEN 'gke'"] : [],
    flatten([for s in var.utilization_services : [for d in lookup(local.util_billing_services, s, []) : "WHEN service.description = '${d}' THEN '${s}'"]]),
    ["END"]
  ))
  util_billing_filter = join(" OR ", concat(
    length(local.util_billing_descriptions) > 0 ? ["service.description IN (${join(", ", formatlist("'%s'", local.util_billing_descriptions))})"] : [],
    local.util_network_enabled ? [local.util_network_condition] : [],
    local.util_gke_enabled ? [local.util_gke_condition] : []
  ))
  # Recommender rows (vw_util_recommender): the CCM toolkit's vw_active_recommendations, or an override
  util_recommendations_view = var.utilization_include_recommendations ? (
    var.utilization_recommendations_view != "" ? var.utilization_recommendations_view : "${local.project_id}.${local.gcp_billing_dataset_id}.vw_active_recommendations"
  ) : ""
  util_sql_vars = {
    dataset              = local.util_dataset_fqn
    detailed_export      = local.util_detailed_export
    time_zone            = var.time_zone
    owner_mapping        = local.rt_owner_mapping
    env_label_key        = var.utilization_environment_label_key
    env_pattern_cases    = join(" ", [for k, v in var.utilization_environment_patterns : "WHEN REGEXP_CONTAINS(p.project_id, r'${v}') THEN '${k}'"])
    billing_service_expr = local.util_billing_service_expr
    billing_filter       = local.util_billing_filter
    hourly_ttl_days      = var.utilization_hourly_ttl_days
    cost_backfill_days   = var.utilization_window_days + 5
    cost_rebuild_days    = 5
    window_days          = var.utilization_window_days
    services             = var.utilization_services
    services_list        = join(", ", formatlist("'%s'", var.utilization_services))
    recommendations_view = local.util_recommendations_view
  }
  util_labels = { environment = var.environment, component = "utilization" }
  # The collector image and service account are shared by real-time cost and utilization
  collector_enabled = var.enable_realtime_cost || var.enable_utilization ? 1 : 0
}

# --- BigQuery ------------------------------------------------------------------------------

resource "google_bigquery_dataset" "utilization" {
  count                      = local.util_enabled
  project                    = local.project_id
  dataset_id                 = var.utilization_dataset_id
  location                   = var.location
  description                = "Utilization and right-sizing: hourly Cloud Monitoring utilization, per-resource cost, recommendations"
  labels                     = local.util_labels
  delete_contents_on_destroy = !var.deletion_protection
}

resource "google_bigquery_table" "util_metrics_hourly" {
  count               = local.util_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.utilization[0].dataset_id
  table_id            = "util_metrics_hourly"
  description         = "Hourly mean / max utilization per resource and metric, written by the utilization collector"
  deletion_protection = var.deletion_protection
  labels              = local.util_labels
  time_partitioning {
    type          = "DAY"
    field         = "hour"
    expiration_ms = var.utilization_hourly_ttl_days * 86400000
  }
  clustering = ["service", "metric", "project_id"]
  schema = jsonencode([
    { name = "hour", type = "TIMESTAMP", mode = "REQUIRED", description = "Start of the UTC hour" },
    { name = "service", type = "STRING", mode = "REQUIRED", description = "bigtable, spanner, pubsub, storage, logging" },
    { name = "metric", type = "STRING", mode = "REQUIRED", description = "Short metric name, e.g. cpu_load, node_count" },
    { name = "project_id", type = "STRING" },
    { name = "location", type = "STRING", description = "Zone or region" },
    { name = "resource_type", type = "STRING", description = "Monitored resource type, e.g. bigtable_cluster" },
    { name = "parent_id", type = "STRING", description = "Parent resource, e.g. Bigtable instance" },
    { name = "resource_id", type = "STRING", description = "Resource, e.g. Bigtable cluster" },
    { name = "sub_id", type = "STRING", description = "Sub-resource, e.g. Bigtable table (table-level metrics only)" },
    { name = "attrs", type = "STRING", description = "Metric labels as JSON, e.g. {\"storage_type\": \"ssd\"}" },
    { name = "value_mean", type = "FLOAT64", description = "Hourly mean" },
    { name = "value_max", type = "FLOAT64", description = "Hourly maximum (selected metrics)" },
    { name = "collected_at", type = "TIMESTAMP", mode = "REQUIRED" },
    { name = "run_id", type = "STRING" },
    { name = "value_sum", type = "FLOAT64", description = "Hourly total of count / byte metrics (requests, messages, log bytes)" },
  ])
}

resource "google_bigquery_table" "util_metrics_daily" {
  count               = local.util_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.utilization[0].dataset_id
  table_id            = "util_metrics_daily"
  description         = "Daily rollup of util_metrics_hourly (kept after the hourly rows expire)"
  deletion_protection = var.deletion_protection
  labels              = local.util_labels
  time_partitioning {
    type  = "DAY"
    field = "usage_date"
  }
  clustering = ["service", "metric", "project_id"]
  schema = jsonencode([
    { name = "usage_date", type = "DATE", mode = "REQUIRED", description = "Day in var.time_zone" },
    { name = "service", type = "STRING", mode = "REQUIRED" },
    { name = "metric", type = "STRING", mode = "REQUIRED" },
    { name = "project_id", type = "STRING" },
    { name = "location", type = "STRING" },
    { name = "resource_type", type = "STRING" },
    { name = "parent_id", type = "STRING" },
    { name = "resource_id", type = "STRING" },
    { name = "sub_id", type = "STRING" },
    { name = "attrs", type = "STRING" },
    { name = "value_mean", type = "FLOAT64", description = "Average of the hourly means" },
    { name = "value_p95", type = "FLOAT64", description = "95th percentile of the hourly means" },
    { name = "value_max", type = "FLOAT64", description = "Highest hourly maximum" },
    { name = "hours", type = "INT64", description = "Hours with data (24 = complete day)" },
    { name = "refreshed_at", type = "TIMESTAMP" },
    { name = "value_sum", type = "FLOAT64", description = "Daily total of count / byte metrics" },
  ])
}

resource "google_bigquery_table" "util_resource_cost_daily" {
  count               = local.util_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.utilization[0].dataset_id
  table_id            = "util_resource_cost_daily"
  description         = "Daily cost per resource and SKU for the utilization services, from the detailed billing export"
  deletion_protection = var.deletion_protection
  labels              = local.util_labels
  time_partitioning {
    type  = "DAY"
    field = "usage_date"
  }
  clustering = ["service", "project_id"]
  schema = jsonencode([
    { name = "usage_date", type = "DATE", mode = "REQUIRED" },
    { name = "service", type = "STRING", description = "Utilization service key, e.g. bigtable, networking" },
    { name = "service_description", type = "STRING" },
    { name = "project_id", type = "STRING" },
    { name = "project_name", type = "STRING" },
    { name = "env_label", type = "STRING", description = "Value of the project label var.utilization_environment_label_key" },
    { name = "region", type = "STRING" },
    { name = "zone", type = "STRING" },
    { name = "resource_global_name", type = "STRING", description = "Detailed export resource.global_name" },
    { name = "resource_name", type = "STRING" },
    { name = "sku_id", type = "STRING" },
    { name = "sku_description", type = "STRING" },
    { name = "pricing_unit", type = "STRING" },
    { name = "cost_class", type = "STRING", description = "CAPACITY (hourly SKUs: nodes, ...), STORAGE (per-month SKUs), OTHER" },
    { name = "usage_amount", type = "FLOAT64", description = "In pricing units" },
    { name = "gross_cost", type = "FLOAT64" },
    { name = "net_cost", type = "FLOAT64", description = "Cost + all credits except promotions" },
    { name = "cud_credits", type = "FLOAT64", description = "Resource / spend-based CUD credits and fee offsets" },
    { name = "spend_cud_usage", type = "BOOL", description = "Usage billed under a spend-based CUD consumption model" },
    { name = "refreshed_at", type = "TIMESTAMP" },
    { name = "k8s_cluster", type = "STRING", description = "GKE cluster (label goog-k8s-cluster-name)" },
    { name = "k8s_node_pool", type = "STRING", description = "GKE node pool (label goog-k8s-node-pool-name)" },
    { name = "dataflow_job_id", type = "STRING", description = "Dataflow job (label goog-dataflow-job-id)" },
  ])
}

resource "google_bigquery_table" "util_collector_state" {
  count               = local.util_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.utilization[0].dataset_id
  table_id            = "util_collector_state"
  description         = "Utilization collector: per-service end of the last completed collection (so services with no resources aren't re-read); cost:<service> rows = services whose per-resource cost is backfilled"
  deletion_protection = var.deletion_protection
  labels              = local.util_labels
  schema = jsonencode([
    { name = "service", type = "STRING", mode = "REQUIRED" },
    { name = "collected_through", type = "TIMESTAMP", description = "Exclusive end of the last completed collection" },
    { name = "updated_at", type = "TIMESTAMP" },
    { name = "run_id", type = "STRING" },
  ])
}

resource "google_bigquery_table" "util_settings" {
  count               = local.util_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.utilization[0].dataset_id
  table_id            = "util_settings"
  description         = "Right-sizing thresholds (edit with UPDATE; Terraform only inserts missing rows)"
  deletion_protection = var.deletion_protection
  labels              = local.util_labels
  schema = jsonencode([
    { name = "service", type = "STRING", mode = "REQUIRED", description = "all or a service key" },
    { name = "setting", type = "STRING", mode = "REQUIRED" },
    { name = "value", type = "FLOAT64" },
    { name = "description", type = "STRING" },
    { name = "updated_at", type = "TIMESTAMP" },
  ])
}

resource "google_bigquery_job" "util_seed_settings" {
  count    = local.util_enabled
  project  = local.project_id
  location = var.location
  job_id   = "util_seed_settings_${substr(md5(templatefile("${path.module}/sql/utilization/bqjob_util_seed_settings.sql", local.util_sql_vars)), 0, 16)}"
  query {
    query              = templatefile("${path.module}/sql/utilization/bqjob_util_seed_settings.sql", local.util_sql_vars)
    use_legacy_sql     = false
    create_disposition = ""
    write_disposition  = ""
  }
  depends_on = [google_bigquery_table.util_settings]
}

# First refresh at deploy (per-resource cost for the last window); the daily schedule continues it
resource "google_bigquery_job" "util_refresh_bootstrap" {
  count    = local.util_enabled
  project  = local.project_id
  location = var.location
  job_id   = "util_refresh_bootstrap_${substr(md5(templatefile("${path.module}/sql/utilization/bqdt_util_daily_refresh.sql", local.util_sql_vars)), 0, 16)}"
  query {
    query              = templatefile("${path.module}/sql/utilization/bqdt_util_daily_refresh.sql", local.util_sql_vars)
    use_legacy_sql     = false
    create_disposition = ""
    write_disposition  = ""
  }
  depends_on = [google_bigquery_table.util_metrics_daily, google_bigquery_table.util_resource_cost_daily,
                google_bigquery_table.util_metrics_hourly, google_bigquery_table.util_collector_state]
}

resource "google_bigquery_data_transfer_config" "util_daily_refresh" {
  count                = local.util_enabled
  project              = local.project_id
  location             = var.location
  display_name         = "CCM Utilization - Daily rollup and per-resource cost"
  data_source_id       = "scheduled_query"
  schedule             = var.utilization_refresh_schedule
  service_account_name = google_service_account.scheduler.email
  params = {
    query = templatefile("${path.module}/sql/utilization/bqdt_util_daily_refresh.sql", local.util_sql_vars)
  }
  depends_on = [
    google_bigquery_job.util_refresh_bootstrap,
    google_service_account_iam_member.bq_dts_agent_impersonation,
    google_project_iam_member.scheduler_roles,
    google_bigquery_dataset_iam_member.rt_scheduler_billing_reader,
    time_sleep.wait_for_iam
  ]
}

# Views (dependency order)
resource "google_bigquery_table" "vw_util_projects" {
  count               = local.util_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.utilization[0].dataset_id
  table_id            = "vw_util_projects"
  description         = "Projects with environment (label or ID pattern) and owner"
  deletion_protection = false
  labels              = local.util_labels
  view {
    query          = templatefile("${path.module}/sql/utilization/bqvw_util_projects.sql", local.util_sql_vars)
    use_legacy_sql = false
  }
  depends_on = [google_bigquery_table.util_metrics_hourly, google_bigquery_table.util_resource_cost_daily]
}

resource "google_bigquery_table" "vw_util_bigtable_hourly" {
  count               = contains(var.utilization_services, "bigtable") ? local.util_enabled : 0
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.utilization[0].dataset_id
  table_id            = "vw_util_bigtable_hourly"
  description         = "Bigtable cluster utilization per hour"
  deletion_protection = false
  labels              = local.util_labels
  view {
    query          = templatefile("${path.module}/sql/utilization/bqvw_util_bigtable_hourly.sql", local.util_sql_vars)
    use_legacy_sql = false
  }
  depends_on = [google_bigquery_table.util_metrics_hourly]
}

resource "google_bigquery_table" "vw_util_bigtable_daily" {
  count               = contains(var.utilization_services, "bigtable") ? local.util_enabled : 0
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.utilization[0].dataset_id
  table_id            = "vw_util_bigtable_daily"
  description         = "Bigtable cluster utilization and cost per day (dashboard view)"
  deletion_protection = false
  labels              = local.util_labels
  view {
    query          = templatefile("${path.module}/sql/utilization/bqvw_util_bigtable_daily.sql", local.util_sql_vars)
    use_legacy_sql = false
  }
  depends_on = [google_bigquery_table.util_metrics_daily, google_bigquery_table.vw_util_projects]
}

resource "google_bigquery_table" "vw_util_bigtable_recommendations" {
  count               = contains(var.utilization_services, "bigtable") ? local.util_enabled : 0
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.utilization[0].dataset_id
  table_id            = "vw_util_bigtable_recommendations"
  description         = "Bigtable right-sizing recommendations"
  deletion_protection = false
  labels              = local.util_labels
  view {
    query          = templatefile("${path.module}/sql/utilization/bqvw_util_bigtable_recommendations.sql", local.util_sql_vars)
    use_legacy_sql = false
  }
  depends_on = [google_bigquery_table.vw_util_bigtable_hourly, google_bigquery_table.vw_util_projects,
                google_bigquery_table.util_settings]
}

# Recommender rows for compute, gke, storage and dataflow (empty unless utilization_include_recommendations)
resource "google_bigquery_table" "vw_util_recommender" {
  count               = local.util_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.utilization[0].dataset_id
  table_id            = "vw_util_recommender"
  description         = "Google Cloud Recommender recommendations (from the CCM toolkit's vw_active_recommendations) in the common recommendations shape"
  deletion_protection = false
  labels              = local.util_labels
  view {
    query          = templatefile("${path.module}/sql/utilization/bqvw_util_recommender.sql", local.util_sql_vars)
    use_legacy_sql = false
  }
  depends_on = [google_bigquery_table.util_resource_cost_daily, google_bigquery_table.util_settings,
                google_bigquery_table.vw_util_projects]
}

# Phase 2-3 services: one daily (dashboard) view and one recommendations view each
locals {
  util_phase2_views = {
    spanner_daily              = { service = "spanner", description = "Spanner instance utilization (processing units, CPU, storage) and cost per day (dashboard view)" }
    spanner_recommendations    = { service = "spanner", description = "Spanner right-sizing recommendations (processing units, autoscaler limits)" }
    pubsub_daily               = { service = "pubsub", description = "Pub/Sub subscription and topic activity, backlog and cost per day (dashboard view)" }
    pubsub_recommendations     = { service = "pubsub", description = "Pub/Sub recommendations (unused subscriptions / topics, backlog, retained messages)" }
    storage_daily              = { service = "storage", description = "Cloud Storage bucket bytes per class, reads and cost per day (dashboard view)" }
    storage_recommendations    = { service = "storage", description = "Cloud Storage recommendations (colder storage class; Recommender soft delete, Anywhere Cache)" }
    logging_daily              = { service = "logging", description = "Cloud Logging volume per log, GKE namespace and log bucket, and bucket cost per day (dashboard view)" }
    logging_recommendations    = { service = "logging", description = "Cloud Logging recommendations (exclusion candidates, long retention)" }
    networking_daily           = { service = "networking", description = "Network cost per day by traffic class (billing export; dashboard view)" }
    networking_recommendations = { service = "networking", description = "Networking review items (inter-zone traffic)" }
    compute_daily              = { service = "compute", description = "Compute Engine cost per day by VM, disk and SKU type outside GKE (billing export; dashboard view)" }
    compute_recommendations    = { service = "compute", description = "Compute Engine recommendations (Recommender: machine type, idle resources, MIGs, commitments)" }
    gke_daily                  = { service = "gke", description = "GKE node pool capacity, requests, usage and cost per day (dashboard view)" }
    gke_recommendations        = { service = "gke", description = "GKE recommendations (over-provisioned node pools; Recommender)" }
    dataflow_daily             = { service = "dataflow", description = "Dataflow job workers, vCPUs, worker utilization and cost per day (dashboard view)" }
    dataflow_recommendations   = { service = "dataflow", description = "Dataflow recommendations (under-utilized workers; Recommender)" }
  }
}

resource "google_bigquery_table" "vw_util_daily" {
  for_each            = { for k, v in local.util_phase2_views : k => v if endswith(k, "_daily") && var.enable_utilization && contains(var.utilization_services, v.service) }
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.utilization[0].dataset_id
  table_id            = "vw_util_${each.key}"
  description         = each.value.description
  deletion_protection = false
  labels              = local.util_labels
  view {
    query          = templatefile("${path.module}/sql/utilization/bqvw_util_${each.key}.sql", local.util_sql_vars)
    use_legacy_sql = false
  }
  depends_on = [google_bigquery_table.util_metrics_daily, google_bigquery_table.util_resource_cost_daily,
                google_bigquery_table.vw_util_projects]
}

# Recommendation views read the hourly table, the settings and (networking) the networking daily view
resource "google_bigquery_table" "vw_util_service_recommendations" {
  for_each            = { for k, v in local.util_phase2_views : k => v if endswith(k, "_recommendations") && var.enable_utilization && contains(var.utilization_services, v.service) }
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.utilization[0].dataset_id
  table_id            = "vw_util_${each.key}"
  description         = each.value.description
  deletion_protection = false
  labels              = local.util_labels
  view {
    query          = templatefile("${path.module}/sql/utilization/bqvw_util_${each.key}.sql", local.util_sql_vars)
    use_legacy_sql = false
  }
  depends_on = [google_bigquery_table.util_metrics_hourly, google_bigquery_table.util_resource_cost_daily,
                google_bigquery_table.util_settings, google_bigquery_table.vw_util_projects, google_bigquery_table.vw_util_daily,
                google_bigquery_table.vw_util_recommender]
}

resource "google_bigquery_table" "vw_util_recommendations" {
  count               = local.util_enabled
  project             = local.project_id
  dataset_id          = google_bigquery_dataset.utilization[0].dataset_id
  table_id            = "vw_util_recommendations"
  description         = "Right-sizing recommendations for all enabled services (dashboard view)"
  deletion_protection = false
  labels              = local.util_labels
  view {
    query          = templatefile("${path.module}/sql/utilization/bqvw_util_recommendations.sql", local.util_sql_vars)
    use_legacy_sql = false
  }
  depends_on = [google_bigquery_table.vw_util_bigtable_recommendations, google_bigquery_table.vw_util_service_recommendations]
}

# --- Collector job (shared image and service account, MODE=utilization) ---------------------

resource "google_bigquery_dataset_iam_member" "util_collector_editor" {
  count      = local.util_enabled
  project    = local.project_id
  dataset_id = google_bigquery_dataset.utilization[0].dataset_id
  role       = "roles/bigquery.dataEditor"
  member     = google_service_account.rt_collector[0].member
}

resource "google_cloud_run_v2_job" "util_collector" {
  count               = local.util_enabled
  project             = local.project_id
  name                = "ccm-util-collector-${var.environment}"
  location            = var.region
  deletion_protection = false
  labels              = local.util_labels
  template {
    task_count = 1
    template {
      service_account = google_service_account.rt_collector[0].email
      timeout         = "1800s"
      max_retries     = 1
      containers {
        image = local.rt_image
        env {
          name  = "MODE"
          value = "utilization"
        }
        env {
          name  = "BQ_PROJECT_ID"
          value = local.project_id
        }
        env {
          name  = "BQ_DATASET_ID"
          value = var.utilization_dataset_id
        }
        env {
          name  = "BQ_LOCATION"
          value = var.location
        }
        env {
          name  = "METRICS_PROJECTS"
          value = join(",", local.util_metrics_projects)
        }
        env {
          name  = "UTIL_SERVICES"
          value = join(",", var.utilization_services)
        }
        env {
          name  = "UTIL_BACKFILL_DAYS"
          value = tostring(var.utilization_backfill_days)
        }
        env {
          # Forces a new job revision when the image is rebuilt under the same tag
          name  = "IMAGE_BUILD_ID"
          value = null_resource.rt_collector_image[0].id
        }
        resources {
          limits = { cpu = "1", memory = "2Gi" }
        }
      }
    }
  }
  depends_on = [null_resource.rt_collector_image, google_bigquery_table.util_metrics_hourly, google_bigquery_table.util_collector_state,
                google_project_service.realtime_services]
}

resource "google_cloud_run_v2_job_iam_member" "util_scheduler_invoker" {
  count    = local.util_enabled
  project  = local.project_id
  location = var.region
  name     = google_cloud_run_v2_job.util_collector[0].name
  role     = "roles/run.invoker"
  member   = google_service_account.scheduler.member
}

resource "google_cloud_scheduler_job" "util_collector" {
  count            = local.util_enabled
  project          = local.project_id
  region           = var.region
  name             = "ccm-util-collector-${var.environment}"
  description      = "Runs the utilization collector (Cloud Monitoring -> BigQuery, hourly)"
  schedule         = var.utilization_collector_schedule
  time_zone        = "Etc/UTC"
  attempt_deadline = "180s"
  http_target {
    http_method = "POST"
    uri         = "https://run.googleapis.com/v2/projects/${local.project_id}/locations/${var.region}/jobs/${google_cloud_run_v2_job.util_collector[0].name}:run"
    oauth_token {
      service_account_email = google_service_account.scheduler.email
      scope                 = "https://www.googleapis.com/auth/cloud-platform"
    }
  }
  depends_on = [google_cloud_run_v2_job_iam_member.util_scheduler_invoker, google_project_service.realtime_services]
}
