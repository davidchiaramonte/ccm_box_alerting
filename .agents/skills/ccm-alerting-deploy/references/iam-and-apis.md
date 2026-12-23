# IAM, APIs, Cloud Build and org policies (CCM anomaly alerting toolkit)

## The person or CI identity that runs Terraform

**Target project.** `roles/owner` is simplest. Without Owner, these roles together are enough:

| Role | Why |
| :--- | :--- |
| `roles/resourcemanager.projectIamAdmin` | Project-level grants to the toolkit's service accounts and the default compute service account |
| `roles/iam.serviceAccountAdmin` + `roles/iam.serviceAccountUser` | Create service accounts, allow service agents to impersonate them, deploy Cloud Run as them |
| `roles/serviceusage.serviceUsageAdmin` | Turn on the APIs below |
| `roles/bigquery.admin` | Datasets, tables, views, routines, the BigQuery ML model, the connection, scheduled queries |
| `roles/run.admin` | Cloud Run service and jobs |
| `roles/artifactregistry.admin` | Image repository |
| `roles/cloudbuild.builds.editor` | `gcloud builds submit` (Terraform calls it to build the images) |
| `roles/pubsub.admin` | Topic and push subscription |
| `roles/secretmanager.admin` | Channel secrets and their access grants |
| `roles/cloudscheduler.admin` | Collector schedules (real-time or utilization only) |

The preflight tests the matching permissions.

**Outside the target project** (only with `manage_external_iam = true`):
- the ability to change the billing export dataset's access (`bigquery.datasets.update`)
- IAM on each metrics project (`resourcemanager.projects.setIamPolicy`)

## Grants outside the target project

| Grant | Principal | When | Made by |
| :--- | :--- | :--- | :--- |
| BigQuery Data Viewer on dataset `raw_billing_project_id.raw_billing_dataset_name` | `gsvc-ccm-scheduler-<env>` | Real-time cost or utilization | Terraform (`manage_external_iam = true`) or an admin |
| BigQuery Data Viewer on the same dataset | `gsvc-ccm-cloudrun-<env>` | `cud_utilization_daily_alerts` | Terraform or an admin |
| Monitoring Viewer on each project in `realtime_metrics_projects` / `utilization_metrics_projects` (or the metrics-scope project) | `gsvc-ccm-rt-collector-<env>` | Real-time cost or utilization | Terraform or an admin |
| BigQuery Data Viewer on `utilization`, and read access to `anomaly_detection.project_owner_mapping` | Dashboard service account (e.g. Tableau, Looker) | Dashboards | An admin |

All of these need the user's separate, explicit yes when Terraform makes them.

**Billing dataset grants use dataset access entries.** Terraform makes them with `google_bigquery_dataset_access` (role `READER`, the dataset form of Data Viewer), not `google_bigquery_dataset_iam_member`. The IAM-member resources rewrite the dataset's access list and can drop authorized views, routines and datasets on a shared billing dataset. An administrator making the grant by hand should also add a dataset permission, not replace the policy.

## Service accounts Terraform creates (target project)

| Service account | Purpose | Key roles |
| :--- | :--- | :--- |
| `gsvc-ccm-cloudrun-<env>` | Alert service: emails and the daily Slack digest | BigQuery Data Editor and Job User, Vertex AI User, Pub/Sub Publisher, Secret Accessor |
| `gsvc-ccm-scheduler-<env>` | Scheduled queries; invoking the collector jobs | BigQuery Data Editor, Job User, Connection User; Cloud Run Invoker on the jobs |
| `gsvc-ccm-pubsub-sub-<env>` | Pub/Sub push to Cloud Run | Cloud Run Invoker |
| `gsvc-ccm-datastudio-<env>` | Dashboards | BigQuery Data Viewer and Job User |
| `gsvc-ccm-rt-collector-<env>` | Real-time and utilization collector jobs | BigQuery Data Editor on `realtime_cost` and `utilization`, Job User, Data Viewer on `anomaly_detection`, Secret Accessor on its webhook and the bot token |

**The CCM pipeline's service account** (`gsvc-ccm-toolkit[-<instance_id>]`) also gets:
- Data Viewer on `anomaly_detection`
- Connection User on the alert connection

That's so the post-pipeline hook can call `sp_run_daily_alerting`.

**Service agents.**
- The Pub/Sub service agent can mint tokens for `gsvc-ccm-pubsub-sub-<env>`.
- The BigQuery Data Transfer service agent can mint tokens for `gsvc-ccm-scheduler-<env>`.

## Cloud Build and the default compute service account

Terraform runs `gcloud builds submit` for:
- the alert service image (from the repository root)
- the collector image (from `realtime_cost/collector`), when a collector module is on

**Default compute service account.** Builds run as `<project-number>-compute@developer.gserviceaccount.com`. Terraform grants it Storage Object Viewer, Logging Log Writer and Artifact Registry Writer.
- That account only exists once the **Compute Engine API** has been turned on in the project. The preflight warns when it's missing.
- `scripts/enable_apis.py` turns Compute Engine on (with the other missing APIs, after approval) and waits for the account to appear.

**Org policy.** With `constraints/iam.automaticIamGrantsForDefaultServiceAccounts` enforced (the default for newer organizations), that account starts with no roles. That's why Terraform grants the three above.

## APIs Terraform turns on

**Always:**
- `aiplatform`, `artifactregistry`, `bigqueryconnection`, `bigquerydatatransfer`, `bigquery`, `cloudbuild`
- `cloudresourcemanager`, `dataform`, `iam`, `pubsub`, `run`, `secretmanager`, `serviceusage`, `storage`

All with the suffix `.googleapis.com`.

**With real-time cost or utilization:** also `cloudscheduler` and `monitoring`.

They stay on after `terraform destroy` (`disable_on_destroy = false`). The CCM toolkit's Terraform manages some of the same API entries (`bigquery`, `dataform`, `iam`, `secretmanager`). That's harmless: each state only makes sure the API is on, and neither turns it off.

**Before Terraform runs** (Stage 4), `scripts/enable_apis.py` turns on everything above plus the bootstrap APIs: `cloudresourcemanager` (Terraform reads the project) and `compute` (default compute service account for Cloud Build). It lists what's missing, and turns it on with `--yes` after the user approves.

## Org policies that can get in the way

| Constraint | Effect | What to do |
| :--- | :--- | :--- |
| `constraints/gcp.resourceLocations` | Blocks the region or the BigQuery location | Choose allowed locations |
| `constraints/run.allowedIngress` | The alert service uses ingress `all`, because Pub/Sub push and the BigQuery remote function call it. Authentication is still required (IAM invoker), so it isn't public | Ask for an exception, or adapt the ingress setting and routing (a code change) |
| `constraints/iam.allowedPolicyMemberDomains` | Blocks grants to principals outside the organization's domains | All principals here are service accounts in the project; affects only external dashboard principals |
| `constraints/iam.automaticIamGrantsForDefaultServiceAccounts` | Default compute service account starts with no roles | Terraform grants the roles Cloud Build needs |
