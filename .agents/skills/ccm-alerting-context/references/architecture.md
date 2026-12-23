# Architecture (CCM anomaly alerting toolkit)

## Where it sits

This toolkit is a decoupled add-on to the CCM toolkit. It is deployed **after** the CCM toolkit, **in the same project**, and reads:

| From the CCM toolkit | Used for |
| :--- | :--- |
| `ccm_toolkit[_<instance_id>].project_daily_spend` | Training and anomaly detection |
| `ccm_toolkit[_<instance_id>].vw_gcp_billing_export_daily_summary` | Service and SKU root cause; net cost |
| `ccm_toolkit[_<instance_id>].vw_active_recommendations` (optional) | Recommender-aware prompts, utilization Recommender rows |
| The raw billing export (standard; detailed for utilization) | CUD utilization, real-time prices, per-resource cost |

## Daily anomaly path

| Step | Object | What happens |
| :--- | :--- | :--- |
| 1. Training input | view `anomaly_detection.vw_project_input_data_net_cost` | Trailing 400 days per active project, excluding the last 2 incomplete days |
| 2. Training (once during the first apply, then monthly on the 2nd at 10:00 UTC) | scheduled query "CCM Core - ARIMA Model Monthly Training" → BigQuery ML model `project_net_cost_forecast` | `ARIMA_PLUS`, one series per project, `HORIZON = 90`, auto ARIMA. Diagnostics go to `arima_evaluate_project_net_cost_forecast` |
| 3. Detection | view `vw_project_detect_anomalies_net_cost` | `ML.DETECT_ANOMALIES` with 0.99 probability bounds, joined to alert history |
| 4. Filtering | view `vw_unalerted_anomalies` | Only spikes above the bound, more than \$500 **and** at least 15% over, or per-project `anomaly_threshold_settings`, and not yet alerted |
| 5. Trigger | procedure `sp_run_daily_alerting` | Called by the CCM post-pipeline hook (`daily_alert_schedule = null`), or by the "Daily Anomaly Alerting Function Trigger" scheduled query at a fixed UTC time |
| 6. Remote function | BigQuery connection `ccm-bigquery-cloudrun-connection-<env>` → Cloud Run `ccm-anomaly-alert-<env>` | For each anomaly: the top service and SKU increases, a Gemini explanation (Vertex AI `gemini_model_name`), and the owner from `project_owner_mapping`. The result is logged in `cost_anomaly_alert_log` |
| 7. Delivery | Pub/Sub `ccm-cost-anomalies-<env>` → push → Cloud Run (email over SMTP); Slack API (owner DMs); incoming webhook (FinOps channel) | One email per anomaly; one combined DM per owner per run; one combined channel post per run. The status of each goes to `slack_notify_status` |
| 8. CUD check (optional) | `vw_cud_utilization_daily` → `sp_cud_utilization_alerts` → `cud_utilization_alert_log` | At the end of each daily run when `cud_utilization_daily_alerts` is on. FinOps channel only |

## Optional modules

| Module | Runs as | Outputs |
| :--- | :--- | :--- |
| Real-time cost (`enable_realtime_cost`) | Cloud Run job `ccm-rt-cost-collector-<env>` every 5 minutes (Cloud Scheduler) plus an hourly reference refresh (scheduled query) | Dataset `realtime_cost`: `rt_metric_samples`, `rt_cost_5min_project_sku`, `rt_cost_5min_namespace`, `vw_rt_cost_hourly`, `vw_rt_validation_hourly` |
| Real-time alerts (`enable_realtime_alerts`) | The same job evaluates rules (`sp_rt_evaluate_alerts`), plus a daily hourly-ARIMA training (scheduled query) | `rt_alert_events`, `rt_alert_settings`; Slack and email notifications |
| Utilization (`enable_utilization`) | Cloud Run job `ccm-util-collector-<env>` hourly at :20 (same image and service account, `MODE=utilization`); daily rollup and per-resource cost (scheduled query, 07:00 UTC) | Dataset `utilization`: `util_metrics_hourly`, `util_metrics_daily`, `util_resource_cost_daily`, `util_settings`, `vw_util_<service>_daily`, `vw_util_recommendations` |

## Service accounts

| Account | Used by |
| :--- | :--- |
| `gsvc-ccm-cloudrun-<env>` | Alert service |
| `gsvc-ccm-scheduler-<env>` | Scheduled queries, collector invocations |
| `gsvc-ccm-pubsub-sub-<env>` | Push to Cloud Run |
| `gsvc-ccm-datastudio-<env>` | Dashboards |
| `gsvc-ccm-rt-collector-<env>` | Collector jobs |

Roles are listed in `.agents/skills/ccm-alerting-deploy/references/iam-and-apis.md`.

## Schedules

| Job | Schedule |
| :--- | :--- |
| ARIMA training | Monthly, `2 of month 10:00` (UTC) |
| Daily alerts | Right after each CCM run (hook), or `daily_alert_schedule` (UTC) |
| Real-time collector | `realtime_collector_schedule` (default every 5 minutes, UTC) |
| Real-time reference refresh | Every hour |
| Hourly-ARIMA training | Every day 03:00 UTC |
| Utilization collector | `utilization_collector_schedule` (default `20 * * * *`, UTC) |
| Utilization refresh | `utilization_refresh_schedule` (default `every day 07:00`, UTC) |

## Images

Terraform builds two images with Cloud Build:
- `app/` (the alert service)
- `realtime_cost/collector/` (both collector jobs)

They go to Artifact Registry `gar_repository_name` in `region`. The build re-runs when the source files change.
