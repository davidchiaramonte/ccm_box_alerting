# CCM Toolkit Alerting - Decoupled Deployment Guide

> **Deploying with an AI coding agent** (Claude Code, Antigravity, Gemini CLI, Codex, Cursor)? Point it at [`AGENTS.md`](AGENTS.md). The skills in `.agents/skills/` run read-only preflight checks, write a deployment summary and show the Terraform plan, and stop for your approval before changing anything.

This guide provides a comprehensive walkthrough for deploying the **CCM Anomaly Detection & Alerting pipeline** in your private GCP environment.

This repository (`ccm-toolkit-alert`) manages the alerting application, Cloud Run compute engine, Pub/Sub queues, and the alerting BigQuery logic. It is designed as a **decoupled child module** that mounts cleanly on top of the [GCP Cloud Cost Management Toolkit (OSS)](https://github.com/GoogleCloudPlatform/cloud-cost-management-toolkit) core data pipeline.

---

## The Architecture: Decoupled & Modular

To support flexible enterprise deployments and avoid complex state conflicts, the pipeline is split into two independent modules:
1. **[CCM Core Dataform Pipeline (OSS)](https://github.com/GoogleCloudPlatform/cloud-cost-management-toolkit)**: Provisions the BigQuery billing dataset, GCP Dataform repository, and service accounts. (Must be deployed first!)
2. **CCM Anomaly Alerting App (This Repo)**: Provisions the Cloud Run alerting app, Pub/Sub, and Anomaly Detection BigQuery views. It mounts on top of the OSS dataset statically using variables.

## Deploy

Deploy the CCM toolkit first, **in the same project**, and run its pipeline once. Then:

1. **Configure.** Copy the generic template `terraform/environments/alert-test.tfvars` to `terraform/environments/<env>.tfvars` and set at least `project_id`, `environment`, `instance_id` (the CCM toolkit's; required, `""` when blank), `location`, `time_zone` and the billing export (`raw_billing_project_id`, `raw_billing_dataset_name`, `raw_billing_table_name`). `prod.tfvars` and `nonprod.tfvars` are this fork's own deployments. New `*.tfvars` files are git-ignored. Choose the alert channels and optional modules described below. Terraform rejects values left over from templates.
2. **Check (read-only, optional):** `python3 .agents/skills/ccm-alerting-deploy/scripts/preflight.py --var-file terraform/environments/<env>.tfvars`
3. **Plan and apply:**
   ```bash
   cd terraform
   terraform init
   terraform plan -var-file=environments/<env>.tfvars -out=<env>.tfplan
   terraform apply <env>.tfplan
   ```
   The first apply builds two container images with Cloud Build and can take 15-20 minutes. Cloud Build runs as the default compute service account, which exists only once the Compute Engine API is on. If you can't grant roles on the billing export dataset or the metrics projects, set `manage_external_iam = false` and have an administrator grant them (listed in `.agents/skills/ccm-alerting-deploy/references/iam-and-apis.md`).
4. **After apply:** add the channel secret values (see "Alert channels"), load the project owners into `anomaly_detection.project_owner_mapping`, and wire the daily trigger (see "Daily alert timing").
5. **Model training:** the first apply trains the ARIMA model once (the forecast views need it), and a scheduled query retrains it monthly. To retrain sooner: BigQuery → Scheduled queries → "CCM Core - ARIMA Model Monthly Training" → Run transfer now.
6. **Verify:** `python3 .agents/skills/ccm-alerting-verify/scripts/verify.py --var-file terraform/environments/<env>.tfvars`

**Upgrading a deployment from before 2026-12-23:** the billing dataset grants now use dataset access entries, which keep authorized views. The provider can't import those entries and won't create one that already exists, so swap them in three steps:
1. `terraform state rm 'google_bigquery_dataset_iam_member.rt_scheduler_billing_reader[0]' 'google_bigquery_dataset_iam_member.cloudrun_billing_reader[0]'` (only the ones in your state), so Terraform doesn't touch the old grants.
2. Plan: it should only add the two `google_bigquery_dataset_access` entries (and the items below).
3. Right before applying, remove the old grants with BigQuery DCL, which leaves authorized views alone: ``REVOKE `roles/bigquery.dataViewer` ON SCHEMA `<billing project>.<billing dataset>` FROM "serviceAccount:gsvc-ccm-scheduler-<env>@<project>.iam.gserviceaccount.com", "serviceAccount:gsvc-ccm-cloudrun-<env>@<project>.iam.gserviceaccount.com"``. Then apply at once: the two service accounts lose read access only for the seconds in between (8 seconds in our test).
If you apply without step 3, the apply stops with `Unable to create DatasetAccess, existing object already found`, and nothing changes: run the `REVOKE` and apply again. The two forecast views move out of the BigQuery module (`moved` blocks, no change), and the apply retrains the model once. `instance_id` is now required (it defaulted to blank): add `instance_id = ""` if your tfvars doesn't set it. The ARIMA training and the fixed-schedule daily trigger now run in `location` (they always used the provider default, US). US deployments see no change; elsewhere the plan replaces those two scheduled queries, which fixes them. Spend-based CUD pools are now one per commitment (name, region for regional commitments, term), so their `pool_key` values change and CUD alert cooldowns restart once (at most one repeat alert per commitment).

## Gemini Alert Explanations

Each alert email includes a short Gemini-generated explanation and corrective actions.

- `gemini_model_name`: Vertex AI model (default `gemini-3.8-flash`).
- `gemini_thinking_budget` (default `128`): Gemini 3.x "thinking" tokens count against `gemini_max_output_tokens`. Without a cap, thinking can consume nearly the whole budget and cut the explanation off mid-sentence. Use `-1` for dynamic thinking (then raise `gemini_max_output_tokens`).
- `gemini_max_output_tokens` (default `1000`).

### Optional: Recommender-aware alerts

Set `enable_recommendations_in_alerts = true` to add the project's active Google Cloud Recommender recommendations (top 5 by estimated monthly savings, excluding CUD purchases) to the Gemini prompt, so corrective actions can name specific resources and Google's estimated savings.

Prerequisites: the CCM toolkit must run with `enable_recommendations = true` and a Recommender BigQuery export, which creates `vw_active_recommendations` in the billing dataset. No export yet? It's created from the CCM toolkit repository (`create_recommender_export`), not here; `.agents/skills/ccm-alerting-deploy/scripts/check_exports.py` (read-only) shows which billing and Recommender exports exist and are live.


## Alert channels: email, owner Slack DMs, FinOps Slack channel

Each pipeline has its own list of channels, so owners and the FinOps team can be notified differently:

```hcl
daily_alert_channels             = ["email", "slack_dm", "slack_channel"]  # daily ARIMA anomalies (default ["email"])
realtime_alert_channels          = ["slack_dm", "slack_channel"]           # real-time alerts (default ["slack_channel"])
realtime_notify_interval_minutes = 60                                      # real-time: notify at most once an hour (0 = every run)
```

| Channel | Who | How | Daily pipeline | Real-time pipeline |
| :--- | :--- | :--- | :--- | :--- |
| `email` | Project owner + `cc_emails` | Pub/Sub → Cloud Run → SMTP (`smtp_*`) | One email per anomaly, with the Gemini explanation (unchanged) | One combined email per owner per notification |
| `slack_dm` | Project owner, as a direct message | Slack app bot token, owner found by email (`users.lookupByEmail`) | One combined DM per owner per run, with the Gemini explanation | One combined DM per owner per notification |
| `slack_channel` | FinOps channel (awareness; owners are notified separately) | Incoming webhook | One combined post per run (secret `ccm-daily-slack-webhook-<env>`) | One combined post per notification (secret `ccm-rt-slack-webhook-<env>`) |

- **Owners** come from `project_owner_mapping` (`owner_email`). If an owner has no Slack account under that email, the FinOps channel post lists them ("Owner not found in Slack"), and email (if enabled) still reaches them.
- **Separate or shared channels:** the two pipelines use separate webhook secrets, so they can post to different channels, or to the same one (store the same webhook URL in both).
- **Combined messages:** the daily pipeline sends its Slack digest once at the end of each run (remote function `sp_anomaly_alert_digest`). The real-time collector evaluates rules every run but notifies at most once per `realtime_notify_interval_minutes`; everything not yet notified goes out together. Messages are split only if they'd exceed Slack's ~4,000-character guidance.
- **Delivery status** per channel is recorded: `cost_anomaly_alert_log.slack_notify_status` (daily Slack) and `rt_alert_events.notify_status` (real-time), e.g. `slack_dm:SENT; slack_channel:SENT; email:QUEUED`. Other values: `NO_SLACK_USER`, `NO_OWNER`, `NO_TOKEN`, `NO_WEBHOOK`, `ERROR: …`.

**Slack app setup** (once, by a Slack workspace admin):
1. Create a Slack app. Under **OAuth & Permissions**, add the bot token scopes `chat:write`, `im:write`, `users:read`, `users:read.email`.
2. Under **App Home**, turn on the **Messages tab** (so users can receive the app's DMs).
3. Install the app to the workspace and copy the **Bot User OAuth Token** (`xoxb-…`).
4. Under **Incoming Webhooks**, add a webhook for the FinOps channel (one per pipeline if you want separate channels).
5. Store the values as secret versions (Terraform creates the secrets when a channel needs them):

```bash
printf '%s' 'xoxb-...' | gcloud secrets versions add ccm-slack-bot-token-<env> --project <project> --data-file=-
printf '%s' 'https://hooks.slack.com/services/...' | gcloud secrets versions add ccm-daily-slack-webhook-<env> --project <project> --data-file=-
printf '%s' 'https://hooks.slack.com/services/...' | gcloud secrets versions add ccm-rt-slack-webhook-<env> --project <project> --data-file=-
```

Never commit these values. Without a version, alerts are still recorded with `NO_TOKEN` / `NO_WEBHOOK`.

## Daily alert timing: run alerts right after the CCM pipeline

The daily anomaly alert must run **after** the CCM pipeline has refreshed `project_daily_spend`. There are two ways:

- **Recommended: triggered by the CCM pipeline.** Terraform creates the procedure `anomaly_detection.sp_run_daily_alerting()` (the same SQL as the daily scheduled query). In the CCM tfvars, set `post_pipeline_procedures = ["<project>.anomaly_detection.sp_run_daily_alerting"]`; here, `daily_alert_schedule = null`. Alerts then go out as soon as each pipeline run finishes, whatever triggered it (Dataform schedule, CI/CD, Data Transfer Service). The outcome is logged on the CCM run's `process_msg` in `billing_process` (`sp_run_daily_alerting: OK` or `FAILED (<error>)`); a failed alert run never fails the CCM run, so check `process_msg` (or alert on `FAILED`) to catch it. Terraform grants the CCM Dataform service account read access to `anomaly_detection` and use of the remote-function connection.
- **Fallback (only if the CCM pipeline can't call it): fixed schedule.** `daily_alert_schedule` (default `every day 12:00`, UTC; BigQuery Data Transfer schedules don't follow daylight saving) runs the alert at a fixed time. With the CCM default of 03:00 local (10:00-11:00 UTC for Pacific time), 12:00 UTC leaves a 1-2 hour buffer. The previous default was 04:00 UTC, which only worked with an evening pipeline schedule.

## Optional: CUD under-utilization alerts (FinOps channel only)

Alerts when spend drops (shutdowns, right-sizing, migrations) and usage falls below committed use discounts, so the commitment is paid for but unused. It covers resource CUDs (vCPU / RAM per machine series × region) and spend-based CUDs (for example Compute Flexible CUDs, new and legacy billing models), billing-account wide. Alerts go **only** to the FinOps channel, because FinOps owns the commitments; project owners aren't messaged. Each alert suggests options (move eligible workloads onto the commitment, check CUD sharing, right-size at renewal, or lower flex CUD dollars at the next purchase), and FinOps decides.

| Option | Variable | How it works |
| :--- | :--- | :--- |
| Daily, settled (exact) | `cud_utilization_daily_alerts = true` | `anomaly_detection.vw_cud_utilization_daily` computes utilization per day × commitment pool from the raw billing export (hour by hour: committed vs. covered usage for resource CUDs; fee + `FEE_UTILIZATION_OFFSET` for spend-based CUDs). At the end of each daily run, `sp_run_daily_alerting` calls the remote function `sp_cud_utilization_digest`. Cloud Run then runs `sp_cud_utilization_alerts`, logs new alerts in `cud_utilization_alert_log` and posts **one** combined message to the FinOps channel (`ccm-daily-slack-webhook-<env>`, or `cud_slack_webhook_secret_id`). A failure here never affects the anomaly alerts. |
| Real-time early warning (estimated) | `cud_unused_realtime_alerts = true` (with `enable_realtime_alerts`) | Rule `UNUSED_COMMITMENT` in the real-time pipeline; see [realtime_cost/README.md](realtime_cost/README.md). Combined with the other real-time alerts in the FinOps channel post (`ccm-rt-slack-webhook-<env>`). |

Thresholds (tfvars, applied to both options where relevant):

| Variable | Default | Meaning |
| :--- | :--- | :--- |
| `cud_unused_min_pct` | `0.10` | Alert when ≥ 10% of a commitment is unused (utilization below 90%) |
| `cud_unused_min_hourly` | `0` | Minimum idle commitment fee in \$/hour (daily: 24 × this per day) |
| `cud_unused_min_hours` / `cud_unused_followup_hours` | `6` / `24` | Real-time: sustained hours before the first alert / the follow-up |
| `cud_unused_cooldown_hours` | `24` | Real-time repeat suppression per pool and rule |
| `cud_daily_settle_days` | `2` | Daily: evaluate the day that is 2 days old (credits and offsets arrive late) |
| `cud_daily_trend_days` / `cud_daily_cooldown_days` | `7` / `7` | Daily: days of trend shown / at most one alert per pool per week |
| `cud_legacy_discount_1y` / `_3y` | `0.28` / `0.46` | Legacy spend-based model only: discounts used to value dollar-based credits |

The view is always created (it costs nothing until queried) and works for dashboards too. Each daily run scans only commitment-fee rows and rows that received commitment credits, over the last ~14 days of the export. Caveats C1 and C2 are in the view's SQL header.

## Optional: Real-time cost (5-minute estimates)

Set `enable_realtime_cost = true` to deploy a Cloud Run job (every 5 minutes) that turns Cloud Monitoring usage metrics into cost estimates priced from your own billing export. It covers GCE, GKE (including a namespace split), Bigtable, Pub/Sub, VM egress and Cloud NAT, and carries all other spend at its recent run rate.

Outputs land in the `realtime_cost` dataset: `rt_cost_5min_project_sku`, `rt_cost_5min_namespace` and `vw_rt_cost_hourly`. The `uncovered_on_demand_cost` column is a near-real-time signal for spend-based CUD purchases. See [realtime_cost/README.md](realtime_cost/README.md) for setup, permissions and caveats.

## Optional: Utilization and right-sizing

Set `enable_utilization = true` to collect hourly utilization from Cloud Monitoring (a second Cloud Run job sharing the real-time collector's image and service account) and build right-sizing recommendations with estimated monthly savings, priced from the detailed billing export. Services (`utilization_services`, default all): **Bigtable** (nodes, CPU, hottest node, storage, autoscaler recommendations; `LOWER_MIN_NODES`, `RAISE_MAX_NODES`, `RESIZE_NODES`, `HOT_NODE`), **Spanner** (processing units, CPU, storage; `RESIZE_PROCESSING_UNITS`, `LOWER_MIN_PROCESSING_UNITS`, `RAISE_MAX_PROCESSING_UNITS`), **Pub/Sub** (`UNUSED_SUBSCRIPTION`, `UNUSED_TOPIC`, `LARGE_BACKLOG`, `RETAINED_ACKED_BYTES`), **Cloud Storage** (`COLDER_CLASS_CANDIDATE`), **Cloud Logging** (`EXCLUSION_CANDIDATE`, `LONG_RETENTION`), **networking** from the billing export only (cost by traffic class; `INTER_ZONE_HOTSPOT`), **Compute Engine** (cost by VM, disk and SKU type), **GKE** node pools (`GKE_NODEPOOL_OVERPROVISIONED`) and **Dataflow** jobs (`UNDERUTILIZED_WORKERS`). With `utilization_include_recommendations = true` (needs the CCM toolkit's `enable_recommendations`), Recommender recommendations for Compute Engine, GKE, Cloud Storage and Dataflow join the same views.

Outputs land in the `utilization` dataset: `vw_util_recommendations` (all services, one shape for dashboards) and one dashboard view per service (`vw_util_<service>_daily`, plus `vw_util_bigtable_hourly`). Thresholds are rows in `util_settings`. See [utilization/README.md](utilization/README.md) for setup, permissions and caveats.
