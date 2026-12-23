# Modules and choices (CCM anomaly alerting toolkit)

All modules below are off by default except the core daily anomaly alerts. Turning one on is a tfvars change, then plan and apply. Turning it off again removes its resources; datasets are kept when `deletion_protection = true`.

## Core: daily anomaly alerts (always on)

**What it does.**
- A BigQuery ML `ARIMA_PLUS` model per project, trained monthly on the trailing 400 days of `project_daily_spend`.
- A daily check of each project's spend against the model's 99% bounds.
- For each new spike above the thresholds (default: more than \$500 and at least 15% over the upper bound), the Cloud Run service builds a Gemini explanation with the services and SKUs that grew, and sends it to the chosen channels.

**Needs.**
- The CCM toolkit in the same project, with at least about 13 months of history for yearly seasonality.
- `project_owner_mapping` filled in.
- Channel secrets.

**Daily trigger.**
- **Recommended:** the CCM post-pipeline hook (`daily_alert_schedule = null`).
- **Fallback:** a fixed UTC schedule.

**Channels** (`daily_alert_channels`):

| Channel | Goes to | Needs |
| :--- | :--- | :--- |
| `email` | Project owner + `cc_emails`, one email per anomaly | `smtp_user` (a real mailbox), SMTP server and port, app password in `ccm-alert-smtp-credentials-<env>` |
| `slack_dm` | Project owner as a direct message, one combined DM per run | A Slack app bot token in `ccm-slack-bot-token-<env>`; owners found by email |
| `slack_channel` | FinOps channel, one combined post per run | Incoming webhook URL in `ccm-daily-slack-webhook-<env>` |

**Rough cost.**
- BigQuery: monthly training on small time series, plus small daily queries.
- Vertex AI Gemini: one short call per alert.
- Cloud Run: scales to zero.
- Pub/Sub, Secret Manager and Artifact Registry: a few cents to dollars.

## Recommender-aware alert prompts (`enable_recommendations_in_alerts`)

**What it does.** Adds the project's top 5 active Recommender recommendations (excluding CUD purchases) to the Gemini prompt, so suggestions can name resources and savings.

**Needs.** The CCM toolkit with `enable_recommendations = true`, which creates `vw_active_recommendations`.

## CUD under-utilization alerts (FinOps channel only)

| Option | Variable | How |
| :--- | :--- | :--- |
| Daily, settled (exact) | `cud_utilization_daily_alerts = true` | At the end of each daily run, computes utilization per commitment pool for the day 2 days back. Posts one message per run to `ccm-daily-slack-webhook-<env>`, or `cud_slack_webhook_secret_id` |
| Real-time early warning | `cud_unused_realtime_alerts = true` | Rule `UNUSED_COMMITMENT` in the real-time pipeline. Needs `enable_realtime_alerts` and `slack_channel` in `realtime_alert_channels` |

**Thresholds:** `cud_unused_min_pct` (10% unused), `cud_unused_min_hourly`, `cud_unused_min_hours`, `cud_unused_followup_hours`, `cud_unused_cooldown_hours`, and `cud_daily_settle_days`, `cud_daily_trend_days`, `cud_daily_cooldown_days`.

**Legacy spend-based CUDs only:** `cud_legacy_discount_1y` / `_3y`.

**IAM.** The daily option gives the Cloud Run service account BigQuery Data Viewer on the billing export dataset.

## Real-time cost (`enable_realtime_cost`)

**What it does.** A Cloud Run job, every 5 minutes, turns Cloud Monitoring usage metrics into cost estimates, priced with unit prices learned from the billing export.
- It covers GCE, GKE (with a namespace split), Bigtable, Pub/Sub, VM egress and Cloud NAT; other spend is carried at its recent run rate.
- Outputs go to the `realtime_cost` dataset.

**Needs.**
- **Metrics access:** Monitoring Viewer for `gsvc-ccm-rt-collector-<env>` on `realtime_metrics_projects`. Ideally one metrics-scope project covers every project.
- **Billing export access:** BigQuery Data Viewer on the billing export dataset for `gsvc-ccm-scheduler-<env>`, for the hourly reference refresh.

**Tune.**
- `realtime_matured_hours` (default 12) and `realtime_settled_hours` (default 48): how long until billing hours count as complete or final. Calibrate from the customer's own export with the CCM toolkit repository's `SQL Queries/Example - Cost Nowcast/00 - Measure export latency and settlement (run first).sql`. It's read-only but scans recent export partitions, so dry-run it and quote the size first. It reports `maturing_after_hours` and `settled_after_hours`. Without a measurement, keep the defaults and say so in the summary.

**Details:** `realtime_cost/README.md`.

## Real-time alerts (`enable_realtime_alerts`)

**What it does.** Rule-based and hourly-ARIMA alerts on the real-time estimates. They're sent as combined messages at most every `realtime_notify_interval_minutes`.

**Channels:** `realtime_alert_channels`, using `ccm-rt-slack-webhook-<env>` for the channel post.

**Needs:** real-time cost.

**Tune.** After about a week, review the rules in the `rt_alert_settings` table.

## Utilization and right-sizing (`enable_utilization`)

**What it does.** Collects hourly utilization from Cloud Monitoring. It shares the real-time collector's image and service account, and the first run backfills 42 days.

**Daily refresh** (`utilization_refresh_schedule`, 07:00 UTC):
- rolls the data up per day
- adds per-resource cost from the **detailed** billing export
- writes right-sizing and clean-up recommendations with estimated savings

**Services** (`utilization_services`, default all nine):
- Bigtable and Spanner
- Pub/Sub, Cloud Storage and Cloud Logging
- networking (billing export only)
- Compute Engine (billing, plus Recommender rows)
- GKE node pools and Dataflow jobs

**Recommender rows.** `utilization_include_recommendations = true` adds Recommender rows for Compute Engine, GKE, Cloud Storage and Dataflow. It needs the CCM toolkit's `enable_recommendations`, or set `utilization_recommendations_view`.

**Needs.**
- Monitoring Viewer for the collector on `utilization_metrics_projects`.
- BigQuery Data Viewer for the scheduler service account on the billing export dataset.
- The detailed export (`raw_billing_detailed_table_name`; derived from the standard export's name when blank). Without it, cost and savings stay empty.

**Outputs.** In the `utilization` dataset: `vw_util_recommendations` (all services) and `vw_util_<service>_daily`. Thresholds live in the `util_settings` table.

**Details:** `utilization/README.md`.

## Settings that are tables, not tfvars

| Table | What you tune |
| :--- | :--- |
| `anomaly_detection.anomaly_threshold_settings` | Per-project dollar and percent thresholds, and a maximum acceptable spend |
| `anomaly_detection.project_owner_mapping` | Owner email and department per project |
| `realtime_cost.rt_alert_settings` | Real-time rule thresholds |
| `utilization.util_settings` | Utilization rule thresholds and window |

Edits to these tables are data changes: show the SQL and ask before running it.
