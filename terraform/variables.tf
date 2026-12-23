################################
# CORE VARIABLES WITH DEFAULTS #
################################

variable "project_id" {
  description = "The target GCP Project ID where resources are provisioned. Must be the project where the CCM toolkit's dataset (ccm_toolkit[_<instance_id>]) lives."
  type        = string
  validation {
    condition     = can(regex("^([a-z0-9.-]+:)?[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id)) && !can(regex("(?i:^your[-_]|change[-_]?me)|TODO|<|>", var.project_id))
    error_message = "project_id must be a real project ID (6-30 lowercase letters, digits or hyphens); it looks like a placeholder or is malformed."
  }
}

variable "environment" {
  description = "The environment suffix (e.g., np for non-prod, pd for prod)"
  type        = string
  validation {
    condition     = can(regex("^[a-z][a-z0-9]{0,7}$", var.environment))
    error_message = "environment must be 1-8 lowercase letters or digits, starting with a letter (for example np or pd); it is part of service account names, which are limited to 30 characters."
  }
}

variable "region" {
  description = "The primary region for compute and regional resources (Compute, Pub/Sub, Artifacts)"
  type        = string
  default     = "us-central1"
  validation {
    condition     = can(regex("^[a-z]+-[a-z]+[0-9]+$", var.region))
    error_message = "region must be a Google Cloud region such as us-central1."
  }
}

variable "location" {
  description = "The location for multi-regional resources (BigQuery datasets, GCS buckets). Must match the CCM toolkit's dataset and the billing export."
  type        = string
  default     = "US"
  validation {
    condition     = can(regex("^(US|EU|[a-z]+-[a-z]+[0-9]+)$", var.location))
    error_message = "location must be US, EU or a region such as us-central1."
  }
}

variable "deletion_protection" {
  description = "Enable/Disable deletion protection for BigQuery datasets and tables"
  type        = bool
  default     = true
}

variable "enable_dataform_repo" {
  description = "Unused: the CCM toolkit repository provisions Dataform. Kept so older tfvars files still load."
  type        = bool
  default     = false
}

variable "gemini_model_name" {
  description = "The Vertex AI Gemini model name for cost recommendations (fully parameterized)"
  type        = string
  default     = "gemini-3.8-flash"
}

variable "gemini_thinking_budget" {
  description = "Max 'thinking' tokens for Gemini 3.x models. Thinking tokens count against gemini_max_output_tokens, so an uncapped budget can truncate alert text. Use -1 for dynamic thinking."
  type        = number
  default     = 128
}

variable "gemini_max_output_tokens" {
  description = "Max output tokens (thinking + response) for the Gemini alert explanation"
  type        = number
  default     = 1000
}

variable "daily_alert_channels" {
  description = "Where daily anomaly alerts go. Any of: \"email\" (owner + cc_emails via SMTP, one email per anomaly), \"slack_dm\" (direct message to the owner from the Slack app, combined per owner per run), \"slack_channel\" (FinOps channel via incoming webhook, one combined post per run)."
  type        = list(string)
  default     = ["email"]
  validation {
    condition     = alltrue([for c in var.daily_alert_channels : contains(["email", "slack_dm", "slack_channel"], c)])
    error_message = "daily_alert_channels values must be \"email\", \"slack_dm\" or \"slack_channel\"."
  }
}

variable "realtime_alert_channels" {
  description = "Where real-time alerts go (needs enable_realtime_alerts). Any of: \"slack_channel\" (FinOps channel via incoming webhook), \"slack_dm\" (direct message to the owner from the Slack app), \"email\" (owner + cc_emails via the alerting service's SMTP sender). Each notification is ONE combined message per destination."
  type        = list(string)
  default     = ["slack_channel"]
  validation {
    condition     = alltrue([for c in var.realtime_alert_channels : contains(["email", "slack_dm", "slack_channel"], c)])
    error_message = "realtime_alert_channels values must be \"email\", \"slack_dm\" or \"slack_channel\"."
  }
}

variable "realtime_notify_interval_minutes" {
  description = "Send real-time notifications at most once per this many minutes. Rules are still evaluated every collector run (realtime_collector_schedule); alerts accumulate and go out together as one combined message per destination. 0 = every run."
  type        = number
  default     = 60
  validation {
    condition     = var.realtime_notify_interval_minutes >= 0
    error_message = "realtime_notify_interval_minutes must be 0 or more."
  }
}

variable "daily_alert_schedule" {
  description = "BigQuery Data Transfer schedule (UTC) for the daily anomaly alert, e.g. \"every day 12:00\". It must run after the CCM pipeline (default 03:00 local; 10:00-11:00 UTC for Pacific time). Set to null when the CCM pipeline calls anomaly_detection.sp_run_daily_alerting via post_pipeline_procedures, so alerts run right after each pipeline run instead."
  type        = string
  default     = "every day 12:00"
  nullable    = true
}

variable "enable_recommendations_in_alerts" {
  description = "Include each project's active Google Cloud Recommender recommendations in the Gemini alert prompt. Requires the CCM toolkit to run with enable_recommendations = true (creates vw_active_recommendations in the billing dataset)."
  type        = bool
  default     = false
}

variable "cc_emails" {
  description = "Comma-separated list of default email recipients to be CC'd on all alerts"
  type        = string
  default     = ""
}

variable "time_zone" {
  description = "Time zone (IANA name) for local usage dates in the CUD utilization and utilization views. Use the same value as the CCM toolkit's time_zone."
  type        = string
  default     = "America/Los_Angeles"
  validation {
    condition     = can(regex("^(UTC|[A-Za-z]+(/[A-Za-z0-9_+-]+)+)$", var.time_zone))
    error_message = "time_zone must be an IANA time zone name such as America/Los_Angeles, or UTC."
  }
}

variable "raw_billing_project_id" {
  description = "The external GCP Project ID where the raw billing export table is hosted"
  type        = string
  validation {
    condition     = can(regex("^([a-z0-9.-]+:)?[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.raw_billing_project_id)) && !can(regex("(?i:^your[-_]|change[-_]?me)|TODO|<|>", var.raw_billing_project_id))
    error_message = "raw_billing_project_id must be a real project ID; it looks like a placeholder or is malformed."
  }
}

variable "raw_billing_dataset_name" {
  description = "The external BigQuery dataset name containing raw billing exports"
  type        = string
}

variable "raw_billing_table_name" {
  description = "The external BigQuery table name containing raw billing exports"
  type        = string
  validation {
    condition     = length(var.raw_billing_table_name) > 0 && !can(regex("(?i:^your[-_]|change[-_]?me)|TODO|XXXXXX|YYYYYY|<|>", var.raw_billing_table_name))
    error_message = "raw_billing_table_name must be the real export table name; it looks like a placeholder."
  }
}

variable "manage_external_iam" {
  description = "Grant the roles this toolkit needs outside project_id: BigQuery Data Viewer on the billing export dataset (scheduler service account with real-time cost or utilization; Cloud Run service account with daily CUD alerts) and Monitoring Viewer on the metrics projects (collector service account). Set to false when an administrator grants them instead."
  type        = bool
  default     = true
}

#############################################
# ARTIFACT REGISTRY & CLOUD RUN IMAGE VARS   #
#############################################

variable "gar_repository_name" {
  description = "The repository ID for the Google Artifact Registry Docker registry"
  type        = string
  default     = "ccm-gar-repository"
}

variable "cloud_run_image_name" {
  description = "The container image name for the anomaly alerting application"
  type        = string
  default     = "anomaly-alert"
}

variable "cloud_run_image_tag" {
  description = "The container image tag version for deployment"
  type        = string
  default     = "latest"
}

#############################################
# HARDENED SMTP CONFIGURATIONS VARIABLES    #
#############################################

# Best Practice: SMTP relay variables are fully abstracted.
# Defaults are explicitly documented as chosen due to standard unblocked port compliance in GCP.

variable "smtp_server" {
  description = "The SMTP server address. Default chosen as standard Gmail relay supported in GCP."
  type        = string
  default     = "smtp.gmail.com"
}

variable "smtp_port" {
  description = "The secure SMTP TLS port. Default 587 is fully open and standard for encrypted relays in GCP."
  type        = number
  default     = 587
}

variable "smtp_user" {
  description = "The authenticated email account username sending the alerts (e.g. alert-sender@company.com)"
  type        = string
  default     = "change-me-smtp-user-email@yourdomain.com" # Abstracted generic placeholder
}

#############################################
# PLAN B: DATAFORM GIT REMOTE MIRROR VARS   #
#############################################

variable "dataform_git_remote_url" {
  description = "Unused (see enable_dataform_repo). Kept so older tfvars files still load."
  type        = string
  default     = ""
}

variable "dataform_git_default_branch" {
  description = "Unused (see enable_dataform_repo). Kept so older tfvars files still load."
  type        = string
  default     = "main"
}

variable "dataform_git_host_public_key" {
  description = "Unused (see enable_dataform_repo). Kept so older tfvars files still load."
  type        = string
  default     = ""
}

variable "dataform_workspace_name" {
  description = "Unused (see enable_dataform_repo). Kept so older tfvars files still load."
  type        = string
  default     = "ccm-toolkit-oss-for-alert"
}

################################
# SENSITIVE/CREDENTIAL VARIABLES #
################################

variable "GIT_DATAFORM_SSH_PRIVATE_KEY" {
  description = "Unused (see enable_dataform_repo). Kept so older tfvars files still load; leave unset."
  type        = string
  default     = ""
  sensitive   = true
}

variable "REPO_PUBLIC_SSH_KEY" {
  description = "Unused (see enable_dataform_repo). Kept so older tfvars files still load; leave unset."
  type        = string
  default     = ""
  sensitive   = true
}

variable "instance_id" {
  description = "Required. The CCM toolkit deployment's instance_id: the dataset ccm_toolkit[_<instance_id>] must exist in project_id. Use \"\" when the CCM toolkit has a blank instance_id (one billing export)."
  type        = string
  validation {
    condition     = can(regex("^[a-z0-9_]{0,12}$", var.instance_id))
    error_message = "instance_id must be at most 12 lowercase letters, digits or underscores (blank is allowed), as in the CCM toolkit."
  }
}

#############################################
# REAL-TIME COST (LATENCY TRACK) - OPTIONAL #
#############################################

variable "enable_realtime_cost" {
  description = "Provision the real-time (5-minute) cost collector, dataset and views. See realtime_cost/README.md."
  type        = bool
  default     = false
}

variable "realtime_dataset_id" {
  description = "BigQuery dataset for the real-time cost objects"
  type        = string
  default     = "realtime_cost"
}

variable "realtime_metrics_projects" {
  description = "Projects the collector reads Cloud Monitoring metrics from. A metrics-scope (scoping) project returns all projects in its scope. Empty = project_id only."
  type        = list(string)
  default     = []
}

variable "realtime_collector_schedule" {
  description = "Cron schedule (UTC) for the real-time collector"
  type        = string
  default     = "*/5 * * * *"
  validation {
    condition     = can(regex("^\\S+( \\S+){4}$", var.realtime_collector_schedule))
    error_message = "realtime_collector_schedule must be a 5-field cron expression such as \"*/5 * * * *\"."
  }
}

variable "realtime_collector_image_name" {
  description = "Container image name for the real-time collector"
  type        = string
  default     = "ccm-rt-cost-collector"
}

variable "realtime_sample_ttl_days" {
  description = "Partition expiration (days) for rt_metric_samples"
  type        = number
  default     = 35
}

variable "realtime_matured_hours" {
  description = "Real-time path: billing hours at least this old count as complete (prices, run rates, alert baselines, CUD utilization). Set to the age at which ~97% of gross cost is in your export (measure with the CCM toolkit repository's SQL Queries/Example - Cost Nowcast/00 - Measure export latency and settlement (run first).sql: maturing_after_hours)."
  type        = number
  default     = 12
  validation {
    condition     = var.realtime_matured_hours >= 3 && var.realtime_matured_hours <= 72
    error_message = "realtime_matured_hours must be between 3 and 72."
  }
}

variable "realtime_settled_hours" {
  description = "Real-time path: billing hours at least this old have final credits (credit and net ratios, hourly ARIMA training). Set to the age at which net cost is ~99.5% final, and no lower than when resource-CUD credits are ~99% visible (same Cost Nowcast query: settled_after_hours)."
  type        = number
  default     = 48
  validation {
    condition     = var.realtime_settled_hours >= var.realtime_matured_hours && var.realtime_settled_hours <= 168
    error_message = "realtime_settled_hours must be at least realtime_matured_hours and at most 168."
  }
}

variable "enable_realtime_alerts" {
  description = "Evaluate real-time alert rules after each collector run and post new alerts to Slack (needs enable_realtime_cost)"
  type        = bool
  default     = false
}

variable "realtime_owner_mapping_table" {
  description = "project.dataset.table with project_id, owner_email, department_name used in alerts. Empty = anomaly_detection.project_owner_mapping"
  type        = string
  default     = ""
}

#############################################################
# UTILIZATION + RIGHT-SIZING - OPTIONAL, OFF BY DEFAULT      #
#############################################################
# Hourly utilization from Cloud Monitoring (shared collector image and service account), per-resource cost from
# the DETAILED billing export, and right-sizing recommendations as BigQuery views for dashboards. See
# utilization/README.md. Needs Monitoring Viewer on the metrics projects and BigQuery Data Viewer on the
# billing export dataset (same grants as real-time cost).

variable "enable_utilization" {
  description = "Collect hourly utilization (Cloud Monitoring) and build the right-sizing views in utilization_dataset_id"
  type        = bool
  default     = false
}

variable "utilization_services" {
  description = "Services to collect and size: bigtable, spanner, pubsub, storage, logging, gke, dataflow (Cloud Monitoring + billing export), compute and networking (billing export only; networking = Networking plus the network SKUs of Compute Engine and Cloud Storage). With utilization_include_recommendations = true, compute, gke, storage and dataflow also get Recommender rows."
  type        = list(string)
  default     = ["bigtable", "spanner", "pubsub", "storage", "logging", "networking", "compute", "gke", "dataflow"]
  validation {
    condition     = length(var.utilization_services) > 0 && alltrue([for s in var.utilization_services : contains(["bigtable", "spanner", "pubsub", "storage", "logging", "networking", "compute", "gke", "dataflow"], s)])
    error_message = "utilization_services: supported values are bigtable, spanner, pubsub, storage, logging, networking, compute, gke, dataflow."
  }
}

variable "utilization_include_recommendations" {
  description = "Blend Google Cloud Recommender recommendations for Compute Engine, GKE, Cloud Storage and Dataflow into vw_util_recommendations (source = RECOMMENDER). Requires the CCM toolkit with enable_recommendations = true (vw_active_recommendations in the billing dataset), as enable_recommendations_in_alerts does."
  type        = bool
  default     = false
}

variable "utilization_recommendations_view" {
  description = "Override for the active-recommendations view, as project.dataset.view (same columns as the CCM toolkit's vw_active_recommendations). Empty = vw_active_recommendations in the billing dataset."
  type        = string
  default     = ""
}

variable "utilization_dataset_id" {
  description = "BigQuery dataset for the utilization tables and views"
  type        = string
  default     = "utilization"
}

variable "utilization_metrics_projects" {
  description = "Projects the utilization collector reads (a metrics-scope project covers every project in its scope). Empty = realtime_metrics_projects, or else the alerting project."
  type        = list(string)
  default     = []
}

variable "utilization_collector_schedule" {
  description = "Cron (UTC) for the utilization collector. Hourly, a few minutes after the hour so the previous hour is complete."
  type        = string
  default     = "20 * * * *"
  validation {
    condition     = can(regex("^\\S+( \\S+){4}$", var.utilization_collector_schedule))
    error_message = "utilization_collector_schedule must be a 5-field cron expression such as \"20 * * * *\"."
  }
}

variable "utilization_refresh_schedule" {
  description = "BigQuery scheduled-query schedule (UTC) for the daily rollup and per-resource cost"
  type        = string
  default     = "every day 07:00"
}

variable "utilization_backfill_days" {
  description = "History the first collector run reads from Cloud Monitoring (full-resolution data is kept 6 weeks)"
  type        = number
  default     = 42
  validation {
    condition     = var.utilization_backfill_days >= 1 && var.utilization_backfill_days <= 42
    error_message = "utilization_backfill_days must be between 1 and 42."
  }
}

variable "utilization_hourly_ttl_days" {
  description = "Partition expiration for util_metrics_hourly; the daily rollup is kept indefinitely"
  type        = number
  default     = 400
}

variable "utilization_window_days" {
  description = "Initial value of the recommendation window (util_settings window_days; edit the table afterwards)"
  type        = number
  default     = 30
}

variable "raw_billing_detailed_table_name" {
  description = "Detailed (resource-level) billing export table, in raw_billing_dataset_name. Empty = derived from raw_billing_table_name (gcp_billing_export_v1_X -> gcp_billing_export_resource_v1_X)."
  type        = string
  default     = ""
}

variable "utilization_environment_label_key" {
  description = "Project label (from the billing export) that holds the environment, e.g. env=prod"
  type        = string
  default     = "env"
}

variable "utilization_environment_patterns" {
  description = "Fallback when a project has no environment label: environment => regex on the project ID (first match wins, in key order)"
  type        = map(string)
  default = {
    dev  = "(^|-)(dev|test|sandbox)(-|$)"
    prod = "(^|-)(prod|prd)(-|$)"
    stg  = "(^|-)(stg|staging)(-|$)"
  }
}

#############################################################
# CUD UNDER-UTILIZATION ALERTS - OPTIONAL, OFF BY DEFAULT    #
#############################################################
# Alerts when usage falls below committed use discounts (resource and spend-based / flex CUDs), so FinOps can
# move workloads onto the commitment, right-size, or lower flex CUD amounts. FinOps channel ONLY (owners are
# not notified). Two options, enable either or both:
#   cud_unused_realtime_alerts   -> real-time rule UNUSED_COMMITMENT (needs enable_realtime_alerts and
#                                   "slack_channel" in realtime_alert_channels; ccm-rt-slack-webhook-<env>)
#   cud_utilization_daily_alerts -> daily check on settled billing (exact), one combined FinOps post per run
#                                   (ccm-daily-slack-webhook-<env>, or cud_slack_webhook_secret_id)

variable "cud_unused_realtime_alerts" {
  description = "Real-time rule UNUSED_COMMITMENT: alert the FinOps channel when usage stays below a commitment (early warning, estimated). Needs enable_realtime_alerts."
  type        = bool
  default     = false
}

variable "cud_utilization_daily_alerts" {
  description = "Daily CUD utilization check on settled billing (exact). Runs at the end of each daily alert run (sp_run_daily_alerting) and posts one combined message to the FinOps channel."
  type        = bool
  default     = false
}

variable "cud_unused_min_pct" {
  description = "Both options: minimum unused share of a commitment to alert (0.10 = 10% of the commitment unused, i.e. utilization below 90%)."
  type        = number
  default     = 0.10
  validation {
    condition     = var.cud_unused_min_pct > 0 && var.cud_unused_min_pct <= 1
    error_message = "cud_unused_min_pct must be greater than 0 and at most 1."
  }
}

variable "cud_unused_min_hourly" {
  description = "Both options: minimum idle commitment fee in $/h to alert (cuts noise from small commitments). The daily check uses 24 x this per day. 0 = no minimum."
  type        = number
  default     = 0
  validation {
    condition     = var.cud_unused_min_hourly >= 0
    error_message = "cud_unused_min_hourly must be 0 or more."
  }
}

variable "cud_unused_min_hours" {
  description = "Real-time: hours the under-use must be sustained (in every 5-minute window) before the first alert."
  type        = number
  default     = 6
  validation {
    condition     = var.cud_unused_min_hours > 0
    error_message = "cud_unused_min_hours must be greater than 0."
  }
}

variable "cud_unused_followup_hours" {
  description = "Real-time: sustained hours for the follow-up alert (rule UNUSED_COMMITMENT_PERSISTING_<n>H). Must be more than cud_unused_min_hours."
  type        = number
  default     = 24
  validation {
    condition     = var.cud_unused_followup_hours >= 1
    error_message = "cud_unused_followup_hours must be at least 1."
  }
}

variable "cud_unused_cooldown_hours" {
  description = "Real-time: hours before the same commitment pool and rule can alert again."
  type        = number
  default     = 24
  validation {
    condition     = var.cud_unused_cooldown_hours >= 1
    error_message = "cud_unused_cooldown_hours must be at least 1."
  }
}

variable "cud_daily_settle_days" {
  description = "Daily: evaluate the day that is this many days old (credits and fee offsets can arrive up to ~2 days late)."
  type        = number
  default     = 2
  validation {
    condition     = var.cud_daily_settle_days >= 1
    error_message = "cud_daily_settle_days must be at least 1."
  }
}

variable "cud_daily_trend_days" {
  description = "Daily: number of settled days shown as the utilization trend in each alert."
  type        = number
  default     = 7
  validation {
    condition     = var.cud_daily_trend_days >= 1 && var.cud_daily_trend_days <= 31
    error_message = "cud_daily_trend_days must be between 1 and 31."
  }
}

variable "cud_daily_cooldown_days" {
  description = "Daily: days before the same commitment pool can alert again (7 = at most a weekly reminder while it stays under-used)."
  type        = number
  default     = 7
  validation {
    condition     = var.cud_daily_cooldown_days >= 1
    error_message = "cud_daily_cooldown_days must be at least 1."
  }
}

variable "cud_slack_webhook_secret_id" {
  description = "Daily: optional Secret Manager secret ID (same project) holding a separate FinOps channel webhook for CUD alerts. Empty = the daily FinOps webhook (ccm-daily-slack-webhook-<env>)."
  type        = string
  default     = ""
}

variable "cud_legacy_discount_1y" {
  description = "Legacy spend-based CUDs only (before the new spend-based data model): 1-year discount used to turn dollar-based credits into commitment-fee dollars."
  type        = number
  default     = 0.28
}

variable "cud_legacy_discount_3y" {
  description = "Legacy spend-based CUDs only: 3-year discount (see cud_legacy_discount_1y)."
  type        = number
  default     = 0.46
}
