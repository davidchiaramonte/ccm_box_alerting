# Terraform variables (generated)

Generated from `terraform/variables.tf` by `tools/gen_variable_reference.py`. Don't edit this file by hand: after changing variables, run `python3 tools/gen_variable_reference.py` from the repository root (`--check` reports drift).

Defaults are the Terraform defaults; an environment `.tfvars` file may override them. A variable marked **required** has no default and must be set in the `.tfvars` file.

**70 variables.** Required: `project_id`, `environment`, `raw_billing_project_id`, `raw_billing_dataset_name`, `raw_billing_table_name`, `instance_id`.

## CORE VARIABLES WITH DEFAULTS

| Variable | Type | Default | Description | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `project_id` | `string` | **required** | The target GCP Project ID where resources are provisioned. Must be the project where the CCM toolkit's dataset (ccm_toolkit[_<instance_id>]) lives. | validated |
| `environment` | `string` | **required** | The environment suffix (e.g., np for non-prod, pd for prod) | validated |
| `region` | `string` | `"us-central1"` | The primary region for compute and regional resources (Compute, Pub/Sub, Artifacts) | validated |
| `location` | `string` | `"US"` | The location for multi-regional resources (BigQuery datasets, GCS buckets). Must match the CCM toolkit's dataset and the billing export. | validated |
| `deletion_protection` | `bool` | `true` | Enable/Disable deletion protection for BigQuery datasets and tables |  |
| `enable_dataform_repo` | `bool` | `false` | Unused: the CCM toolkit repository provisions Dataform. Kept so older tfvars files still load. |  |
| `gemini_model_name` | `string` | `"gemini-3.8-flash"` | The Vertex AI Gemini model name for cost recommendations (fully parameterized) |  |
| `gemini_thinking_budget` | `number` | `128` | Max 'thinking' tokens for Gemini 3.x models. Thinking tokens count against gemini_max_output_tokens, so an uncapped budget can truncate alert text. Use -1 for dynamic thinking. |  |
| `gemini_max_output_tokens` | `number` | `1000` | Max output tokens (thinking + response) for the Gemini alert explanation |  |
| `daily_alert_channels` | `list(string)` | `["email"]` | Where daily anomaly alerts go. Any of: "email" (owner + cc_emails via SMTP, one email per anomaly), "slack_dm" (direct message to the owner from the Slack app, combined per owner per run), "slack_channel" (FinOps channel via incoming webhook, one combined post per run). | validated |
| `realtime_alert_channels` | `list(string)` | `["slack_channel"]` | Where real-time alerts go (needs enable_realtime_alerts). Any of: "slack_channel" (FinOps channel via incoming webhook), "slack_dm" (direct message to the owner from the Slack app), "email" (owner + cc_emails via the alerting service's SMTP sender). Each notification is ONE combined message per destination. | validated |
| `realtime_notify_interval_minutes` | `number` | `60` | Send real-time notifications at most once per this many minutes. Rules are still evaluated every collector run (realtime_collector_schedule); alerts accumulate and go out together as one combined message per destination. 0 = every run. | validated |
| `daily_alert_schedule` | `string` | `"every day 12:00"` | BigQuery Data Transfer schedule (UTC) for the daily anomaly alert, e.g. "every day 12:00". It must run after the CCM pipeline (default 03:00 local; 10:00-11:00 UTC for Pacific time). Set to null when the CCM pipeline calls anomaly_detection.sp_run_daily_alerting via post_pipeline_procedures, so alerts run right after each pipeline run instead. | nullable |
| `enable_recommendations_in_alerts` | `bool` | `false` | Include each project's active Google Cloud Recommender recommendations in the Gemini alert prompt. Requires the CCM toolkit to run with enable_recommendations = true (creates vw_active_recommendations in the billing dataset). |  |
| `cc_emails` | `string` | `""` | Comma-separated list of default email recipients to be CC'd on all alerts |  |
| `time_zone` | `string` | `"America/Los_Angeles"` | Time zone (IANA name) for local usage dates in the CUD utilization and utilization views. Use the same value as the CCM toolkit's time_zone. | validated |
| `raw_billing_project_id` | `string` | **required** | The external GCP Project ID where the raw billing export table is hosted | validated |
| `raw_billing_dataset_name` | `string` | **required** | The external BigQuery dataset name containing raw billing exports |  |
| `raw_billing_table_name` | `string` | **required** | The external BigQuery table name containing raw billing exports | validated |
| `manage_external_iam` | `bool` | `true` | Grant the roles this toolkit needs outside project_id: BigQuery Data Viewer on the billing export dataset (scheduler service account with real-time cost or utilization; Cloud Run service account with daily CUD alerts) and Monitoring Viewer on the metrics projects (collector service account). Set to false when an administrator grants them instead. |  |

## ARTIFACT REGISTRY & CLOUD RUN IMAGE VARS

| Variable | Type | Default | Description | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `gar_repository_name` | `string` | `"ccm-gar-repository"` | The repository ID for the Google Artifact Registry Docker registry |  |
| `cloud_run_image_name` | `string` | `"anomaly-alert"` | The container image name for the anomaly alerting application |  |
| `cloud_run_image_tag` | `string` | `"latest"` | The container image tag version for deployment |  |

## HARDENED SMTP CONFIGURATIONS VARIABLES

| Variable | Type | Default | Description | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `smtp_server` | `string` | `"smtp.gmail.com"` | The SMTP server address. Default chosen as standard Gmail relay supported in GCP. |  |
| `smtp_port` | `number` | `587` | The secure SMTP TLS port. Default 587 is fully open and standard for encrypted relays in GCP. |  |
| `smtp_user` | `string` | `"change-me-smtp-user-email@yourdomain.com"` | The authenticated email account username sending the alerts (e.g. alert-sender@company.com) |  |

## PLAN B: DATAFORM GIT REMOTE MIRROR VARS

| Variable | Type | Default | Description | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `dataform_git_remote_url` | `string` | `""` | Unused (see enable_dataform_repo). Kept so older tfvars files still load. |  |
| `dataform_git_default_branch` | `string` | `"main"` | Unused (see enable_dataform_repo). Kept so older tfvars files still load. |  |
| `dataform_git_host_public_key` | `string` | `""` | Unused (see enable_dataform_repo). Kept so older tfvars files still load. |  |
| `dataform_workspace_name` | `string` | `"ccm-toolkit-oss-for-alert"` | Unused (see enable_dataform_repo). Kept so older tfvars files still load. |  |

## SENSITIVE/CREDENTIAL VARIABLES

| Variable | Type | Default | Description | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `GIT_DATAFORM_SSH_PRIVATE_KEY` | `string` | `""` | Unused (see enable_dataform_repo). Kept so older tfvars files still load; leave unset. | sensitive |
| `REPO_PUBLIC_SSH_KEY` | `string` | `""` | Unused (see enable_dataform_repo). Kept so older tfvars files still load; leave unset. | sensitive |
| `instance_id` | `string` | **required** | Required. The CCM toolkit deployment's instance_id: the dataset ccm_toolkit[_<instance_id>] must exist in project_id. Use "" when the CCM toolkit has a blank instance_id (one billing export). | validated |

## REAL-TIME COST (LATENCY TRACK) - OPTIONAL

| Variable | Type | Default | Description | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `enable_realtime_cost` | `bool` | `false` | Provision the real-time (5-minute) cost collector, dataset and views. See realtime_cost/README.md. |  |
| `realtime_dataset_id` | `string` | `"realtime_cost"` | BigQuery dataset for the real-time cost objects |  |
| `realtime_metrics_projects` | `list(string)` | `[]` | Projects the collector reads Cloud Monitoring metrics from. A metrics-scope (scoping) project returns all projects in its scope. Empty = project_id only. |  |
| `realtime_collector_schedule` | `string` | `"*/5 * * * *"` | Cron schedule (UTC) for the real-time collector | validated |
| `realtime_collector_image_name` | `string` | `"ccm-rt-cost-collector"` | Container image name for the real-time collector |  |
| `realtime_sample_ttl_days` | `number` | `35` | Partition expiration (days) for rt_metric_samples |  |
| `realtime_matured_hours` | `number` | `12` | Real-time path: billing hours at least this old count as complete (prices, run rates, alert baselines, CUD utilization). Set to the age at which ~97% of gross cost is in your export (measure with the CCM toolkit repository's SQL Queries/Example - Cost Nowcast/00 - Measure export latency and settlement (run first).sql: maturing_after_hours). | validated |
| `realtime_settled_hours` | `number` | `48` | Real-time path: billing hours at least this old have final credits (credit and net ratios, hourly ARIMA training). Set to the age at which net cost is ~99.5% final, and no lower than when resource-CUD credits are ~99% visible (same Cost Nowcast query: settled_after_hours). | validated |
| `enable_realtime_alerts` | `bool` | `false` | Evaluate real-time alert rules after each collector run and post new alerts to Slack (needs enable_realtime_cost) |  |
| `realtime_owner_mapping_table` | `string` | `""` | project.dataset.table with project_id, owner_email, department_name used in alerts. Empty = anomaly_detection.project_owner_mapping |  |

## UTILIZATION + RIGHT-SIZING - OPTIONAL, OFF BY DEFAULT

Hourly utilization from Cloud Monitoring (shared collector image and service account), per-resource cost from the DETAILED billing export, and right-sizing recommendations as BigQuery views for dashboards. See utilization/README.md. Needs Monitoring Viewer on the metrics projects and BigQuery Data Viewer on the billing export dataset (same grants as real-time cost).

| Variable | Type | Default | Description | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `enable_utilization` | `bool` | `false` | Collect hourly utilization (Cloud Monitoring) and build the right-sizing views in utilization_dataset_id |  |
| `utilization_services` | `list(string)` | `["bigtable", "spanner", "pubsub", "storage", "logging", "networking", "compute", "gke", "…` | Services to collect and size: bigtable, spanner, pubsub, storage, logging, gke, dataflow (Cloud Monitoring + billing export), compute and networking (billing export only; networking = Networking plus the network SKUs of Compute Engine and Cloud Storage). With utilization_include_recommendations = true, compute, gke, storage and dataflow also get Recommender rows. | validated |
| `utilization_include_recommendations` | `bool` | `false` | Blend Google Cloud Recommender recommendations for Compute Engine, GKE, Cloud Storage and Dataflow into vw_util_recommendations (source = RECOMMENDER). Requires the CCM toolkit with enable_recommendations = true (vw_active_recommendations in the billing dataset), as enable_recommendations_in_alerts does. |  |
| `utilization_recommendations_view` | `string` | `""` | Override for the active-recommendations view, as project.dataset.view (same columns as the CCM toolkit's vw_active_recommendations). Empty = vw_active_recommendations in the billing dataset. |  |
| `utilization_dataset_id` | `string` | `"utilization"` | BigQuery dataset for the utilization tables and views |  |
| `utilization_metrics_projects` | `list(string)` | `[]` | Projects the utilization collector reads (a metrics-scope project covers every project in its scope). Empty = realtime_metrics_projects, or else the alerting project. |  |
| `utilization_collector_schedule` | `string` | `"20 * * * *"` | Cron (UTC) for the utilization collector. Hourly, a few minutes after the hour so the previous hour is complete. | validated |
| `utilization_refresh_schedule` | `string` | `"every day 07:00"` | BigQuery scheduled-query schedule (UTC) for the daily rollup and per-resource cost |  |
| `utilization_backfill_days` | `number` | `42` | History the first collector run reads from Cloud Monitoring (full-resolution data is kept 6 weeks) | validated |
| `utilization_hourly_ttl_days` | `number` | `400` | Partition expiration for util_metrics_hourly; the daily rollup is kept indefinitely |  |
| `utilization_window_days` | `number` | `30` | Initial value of the recommendation window (util_settings window_days; edit the table afterwards) |  |
| `raw_billing_detailed_table_name` | `string` | `""` | Detailed (resource-level) billing export table, in raw_billing_dataset_name. Empty = derived from raw_billing_table_name (gcp_billing_export_v1_X -> gcp_billing_export_resource_v1_X). |  |
| `utilization_environment_label_key` | `string` | `"env"` | Project label (from the billing export) that holds the environment, e.g. env=prod |  |
| `utilization_environment_patterns` | `map(string)` | `{dev = "(^\|-)(dev\|test\|sandbox)(-\|$)" prod = "(^\|-)(prod\|prd)(-\|$)" stg = "(^\|-)(stg\|stag…` | Fallback when a project has no environment label: environment => regex on the project ID (first match wins, in key order) |  |

## CUD UNDER-UTILIZATION ALERTS - OPTIONAL, OFF BY DEFAULT

Alerts when usage falls below committed use discounts (resource and spend-based / flex CUDs), so FinOps can move workloads onto the commitment, right-size, or lower flex CUD amounts. FinOps channel ONLY (owners are not notified). Two options, enable either or both: cud_unused_realtime_alerts   -> real-time rule UNUSED_COMMITMENT (needs enable_realtime_alerts and "slack_channel" in realtime_alert_channels; ccm-rt-slack-webhook-<env>) cud_utilization_daily_alerts -> daily check on settled billing (exact), one combined FinOps post per run (ccm-daily-slack-webhook-<env>, or cud_slack_webhook_secret_id)

| Variable | Type | Default | Description | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `cud_unused_realtime_alerts` | `bool` | `false` | Real-time rule UNUSED_COMMITMENT: alert the FinOps channel when usage stays below a commitment (early warning, estimated). Needs enable_realtime_alerts. |  |
| `cud_utilization_daily_alerts` | `bool` | `false` | Daily CUD utilization check on settled billing (exact). Runs at the end of each daily alert run (sp_run_daily_alerting) and posts one combined message to the FinOps channel. |  |
| `cud_unused_min_pct` | `number` | `0.10` | Both options: minimum unused share of a commitment to alert (0.10 = 10% of the commitment unused, i.e. utilization below 90%). | validated |
| `cud_unused_min_hourly` | `number` | `0` | Both options: minimum idle commitment fee in $/h to alert (cuts noise from small commitments). The daily check uses 24 x this per day. 0 = no minimum. | validated |
| `cud_unused_min_hours` | `number` | `6` | Real-time: hours the under-use must be sustained (in every 5-minute window) before the first alert. | validated |
| `cud_unused_followup_hours` | `number` | `24` | Real-time: sustained hours for the follow-up alert (rule UNUSED_COMMITMENT_PERSISTING_<n>H). Must be more than cud_unused_min_hours. | validated |
| `cud_unused_cooldown_hours` | `number` | `24` | Real-time: hours before the same commitment pool and rule can alert again. | validated |
| `cud_daily_settle_days` | `number` | `2` | Daily: evaluate the day that is this many days old (credits and fee offsets can arrive up to ~2 days late). | validated |
| `cud_daily_trend_days` | `number` | `7` | Daily: number of settled days shown as the utilization trend in each alert. | validated |
| `cud_daily_cooldown_days` | `number` | `7` | Daily: days before the same commitment pool can alert again (7 = at most a weekly reminder while it stays under-used). | validated |
| `cud_slack_webhook_secret_id` | `string` | `""` | Daily: optional Secret Manager secret ID (same project) holding a separate FinOps channel webhook for CUD alerts. Empty = the daily FinOps webhook (ccm-daily-slack-webhook-<env>). |  |
| `cud_legacy_discount_1y` | `number` | `0.28` | Legacy spend-based CUDs only (before the new spend-based data model): 1-year discount used to turn dollar-based credits into commitment-fee dollars. |  |
| `cud_legacy_discount_3y` | `number` | `0.46` | Legacy spend-based CUDs only: 3-year discount (see cud_legacy_discount_1y). |  |
