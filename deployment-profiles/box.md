# Deployment profile: Box

> [!IMPORTANT]
> Box-specific. This file lives only in the Box fork (`ccm_box_alerting`) and must not go into any open-source copy of the toolkit. Values here are proposals: confirm each one with the user before using it, and never treat this file as approval to act.

**Start from:** `terraform/environments/prod.tfvars`. It already holds Box's values, with `TODO Box` markers on what's still open. It's tracked, so edit it in place and use `prod` as the file stem for the skills' files (`prod.summary.md`, `prod.tfplan`). `nonprod.tfvars` is the same for a Box non-production deployment.

**Environment:** `pd`.

**Prerequisite:** the CCM toolkit from `ccm_box`, deployed in the same project with `instance_id = ""` (dataset `ccm_toolkit`).

## Known values

| Setting | Box value | Notes |
| :--- | :--- | :--- |
| `environment` / `instance_id` | `pd` / `""` | Must match `ccm_box` |
| Billing export | `box-prod-pcloud-dwh-global.gcp_billing.gcp_billing_export_v1_00CAC5_15E646_D9FCCE` (standard) | The same as `ccm_box`. The detailed export in the same dataset (`raw_billing_detailed_table_name = gcp_billing_export_resource_v1_00CAC5_15E646_D9FCCE` in `prod.tfvars`) feeds utilization cost; confirm it with preflight |
| `deletion_protection` | `true` | |
| Daily trigger | `daily_alert_schedule = null` | The CCM pipeline calls `anomaly_detection.sp_run_daily_alerting` (tracker B8). `ccm_box`'s `box-prod.tfvars.template` already lists it in `post_pipeline_procedures` |
| Channels | `prod.tfvars`: `daily_alert_channels = ["email", "slack_dm", "slack_channel"]`, `realtime_alert_channels = ["slack_dm", "slack_channel"]` | Box asked for one FinOps channel with the project owner named in each alert (Q5); owner emails match Slack (calibration workbook). Confirm which channels to keep: `email` needs a real `smtp_user` and an SMTP password |
| Gemini | `gemini_thinking_budget = 128`; `enable_recommendations_in_alerts = false` | Turn the latter on once B2 (Recommender export) is done, if wanted |
| Real-time hours | `realtime_matured_hours = 24`, `realtime_settled_hours = 36` | Measured from Box's export (calibration, 2026-12-16): about 97.6% of gross visible at 24 h, net 99.7% at 36 h |
| Utilization | `enable_utilization = true`; all nine services; `utilization_include_recommendations = true` | Box's Tableau "Bigtable utilization + recommended nodes" view, extended to all services. Recommender rows need `ccm_box`'s `enable_recommendations` (B2) |
| GKE container recommendations | Box also has per-replica VPA recommendations in `box-prod-dp-corteza.recommendations.gcp_gke_autoscaler_recommendations_daily` / `_hourly`, loaded daily from Cloud Monitoring by a Prefect flow (19 projects, 73 clusters, since 2022-10). The utilization module's GKE view works at node-pool level. Container right-sizing is in the cost-optimization SQL pack; its savings need the current request metrics, which Box has been asked to add | Box, 2026-12-30 |
| SMTP / cc | `smtp_user`, `cc_emails` are placeholders (`yourdomain.com`) | Box sets them if email is used |

## Open items (ask; don't guess)

| Item | What's needed | Tracker |
| :--- | :--- | :--- |
| Target project | `project_id`: the same Box project as `ccm_box` (a placeholder in `prod.tfvars`, which Terraform rejects) | — |
| Metrics-scope project | `utilization_metrics_projects` and `realtime_metrics_projects`: a metrics-scope project covering every project with these services, with Monitoring Viewer for `gsvc-ccm-rt-collector-pd` | Q4 |
| IAM grants | Monitoring Viewer (above), and BigQuery Data Viewer on `box-prod-pcloud-dwh-global.gcp_billing` for `gsvc-ccm-scheduler-pd` (and for `gsvc-ccm-cloudrun-pd` if daily CUD alerts are on). If the deployer can't make these: `manage_external_iam = false` and a Box admin grants them | U3 |
| Tableau access | BigQuery Data Viewer on `utilization` for Tableau's service account, plus read access to `anomaly_detection.project_owner_mapping` | U3 |
| Recommender export | Box's export is in `box-prod-pcloud-dwh-global.gcp_billing` (transfer `recommender-bq-datatransfer`), **disabled since 2026-08-30**; Box is re-enabling it. It's re-enabled where it is, never re-created. Then `ccm_box` turns on `enable_recommendations` (B2). Needed for Recommender rows and Recommender-aware prompts | B2 |
| Slack app and secrets | One app (bot scopes `chat:write`, `im:write`, `users:read`, `users:read.email`), webhooks for the FinOps channel(s). Box adds `ccm-slack-bot-token-pd`, `ccm-daily-slack-webhook-pd`, `ccm-rt-slack-webhook-pd` | B9 |
| Owner mapping source | Join path from Box (2026-12-30): `box-prod-dp-corteza.gcp.gcp_projects_all.project_id` → `service_integration_name` → `mapping.service_cat_v.integration_name` → `service_budget_owner` → `mapping.sbo_finops_mapping.sbo_name` → `finops_member`. These are names; `project_owner_mapping` needs `owner_email` (must match Slack) and `department_name`. Ask where the emails live | — |
| Real-time modules | Whether to turn on `enable_realtime_cost` / `enable_realtime_alerts` (off in `prod.tfvars`) | B6 |
| CUD alerts | Daily settled and/or real-time `UNUSED_COMMITMENT`. Q9 done (2026-12-23). Box's spend-based pools, one per commitment:<br>• **Without a region:** Compute Flexible, Dataflow, AlloyDB (3-year).<br>• **Regional** (matched since the regional fix): Cloud Run us-west1 (3-year) and us-west4 (3-year and 1-year), and Cloud SQL us-central1, us-west1 and us-west4 (3-year).<br>• **Would alert at the default 10% idle threshold** (30-day totals): AlloyDB (about 57% used), Cloud Run us-west1 (about 76%), Cloud Run us-west4 1-year (about 83%, visible since pools split by term) and Cloud SQL us-west1 (about 89%) | B11 |
| Utilization acceptance | After deploy, run `utilization/acceptance_compare_bigtable.sql` against Box's Bigtable table | U2 |

## Decisions and reasons

- **Daily alerts through the CCM hook.** Alerts go out as soon as fresh data lands, never before the pipeline finishes.
- **Real-time hours 24 and 36.** Measured on Box's own export, instead of the defaults (12 and 48).
- **All nine utilization services.** Capture everything and filter in Tableau. Box's top spend is Bigtable, Pub/Sub, Compute Engine and GKE, Dataflow, Spanner, networking and logging.
- **One FinOps channel.** Owners are named in each alert; owner DMs are optional.
