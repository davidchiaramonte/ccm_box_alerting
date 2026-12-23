# Deployment summary: CCM anomaly alerting, `<env>`

<!-- The agent fills this in (Stage 3), saves it as terraform/environments/<env>.summary.md and shows it to the user.
     Every value says where it came from: profile, existing tfvars, CCM tfvars, preflight, user, or default. -->

**Status:** draft, waiting for approval
**Prepared:** <date>
**Mode:** apply / prepare-only
**gcloud account:** <account>

## Target and prerequisite

| Setting | Value | Source |
| :--- | :--- | :--- |
| Project | `<project_id>` (number `<n>`) | |
| Environment / instance | `<environment>` / `<instance_id>` (must match the CCM toolkit) | |
| Region / location / time zone | `<region>` / `<location>` / `<time_zone>` | |
| CCM toolkit | `ccm_toolkit[_<instance_id>]`: last run `<status>`, `<n>` days of history, `<n>` projects | preflight |
| Billing export | `<standard table>`; detailed: `<table or not used>` | preflight |
| Terraform state | `gs://<bucket>/<prefix>` or local | |

## Daily anomaly alerts

| Setting | Value |
| :--- | :--- |
| Channels | `<daily_alert_channels>` |
| Trigger | CCM post-pipeline hook (`daily_alert_schedule = null`) / fixed `<schedule>` UTC |
| Email | sender `<smtp_user>` via `<smtp_server>:<port>`; cc `<cc_emails>` |
| Gemini | `<model>`, thinking budget `<n>`, max tokens `<n>` |
| Recommender in prompts | on / off |

## Optional modules

| Module | On? | Settings |
| :--- | :--- | :--- |
| CUD alerts (daily / real-time) | | `<thresholds, webhook>` |
| Real-time cost | | metrics projects `<list>`; matured / settled hours `<n>` / `<n>` |
| Real-time alerts | | channels `<list>`, notify every `<n>` min |
| Utilization | | services `<list>`; metrics projects `<list>`; Recommender rows on / off |

## Changes Terraform will make

**APIs turned on** (Stage 4, `enable_apis.py --yes`, including Compute Engine for Cloud Build; Terraform also manages them): `<list; or already on>`

**Resources:**
- service accounts `gsvc-ccm-{cloudrun,scheduler,pubsub-sub,datastudio}-<env>` (+ `rt-collector`)
- Artifact Registry repository and images (built with Cloud Build)
- Cloud Run service `ccm-anomaly-alert-<env>`
- Pub/Sub topic and push subscription
- BigQuery dataset `anomaly_detection` with tables, views, procedures and the remote-function connection
- scheduled queries (ARIMA monthly training; plus `<others>`)
- secrets `<list>`
- `<real-time / utilization datasets, jobs, schedulers>`

**IAM outside the project:** needs a separate yes.

| Grant | Principal | Made by |
| :--- | :--- | :--- |
| BigQuery Data Viewer on `<billing dataset>` | `<scheduler / cloudrun SA>` | Terraform / admin `<who>` |
| Monitoring Viewer on `<metrics project(s)>` | `gsvc-ccm-rt-collector-<env>` | Terraform / admin `<who>` |

**Deletion protection:** `<true/false>`

## Outside Terraform state

Things this deployment creates or relies on that `terraform destroy` doesn't remove. List each one, with who removes it at teardown.

| Item | Where | Created by |
| :--- | :--- | :--- |
| Cloud Build staging bucket `gs://<project>_cloudbuild` | `<project>` | `gcloud builds submit` on the first image build |
| State bucket `<gs://…>` (if created for this deployment) | `<project>` | `<you, after approval / existing>` |
| Secret values (versions added by hand) | Secret Manager, `<project>` | `<user>` (removed with the secrets) |
| `post_pipeline_procedures` entry and pushed `workflow_settings.yaml` | CCM toolkit tfvars and Git branch | `<you, after approval>` |
| Admin grants (if `manage_external_iam = false`) | `<billing dataset, metrics projects>` | `<admin>` |

## Rough monthly cost

- **Core:** small BigQuery queries, monthly training on small time series, one Gemini call per alert, Cloud Run scaling to zero.
- **Real-time:** a 5-minute job, Monitoring reads, and an hourly scheduled query.
- **Utilization:** an hourly job, about 78 Monitoring reads per hour per metrics project, and a daily scan of a few days of the detailed export.

## After apply (who does what)

1. Secret values: `<who>` adds `<secrets>` in their own terminal.
2. Owner mapping: load from `<source>` (approval).
3. Daily trigger, if `daily_alert_schedule = null` and the CCM `post_pipeline_procedures` doesn't list `sp_run_daily_alerting` yet: add it, plan and apply there, push `workflow_settings.yaml` (approval). Otherwise: already wired / fixed schedule `<schedule>`.
4. ARIMA model: trained once during apply (bootstrap job); the monthly scheduled query retrains it.
5. Admin grants, if `manage_external_iam = false`: `<list>`.

## Preflight warnings

<Every WARN, with what you'll do about it.>

## Open questions

<Anything still unknown; deploy doesn't start until answered or explicitly deferred.>
