# Manual steps (CCM anomaly alerting toolkit)

These are things the user does, or that you do only after they say yes. Show the exact command and what it changes first.

## Turn on the Cloud Billing export

When `check_exports.py` finds no live standard export (the CCM toolkit needs it too), or no detailed export for utilization's per-resource cost. Only the console can do this (no API or Terraform), with **Billing Account Administrator** or **Billing Account Costs Manager**, plus **BigQuery User** on the project that holds the data:

1. Create a BigQuery dataset in a **multi-region location (US or EU)**, the same location as the CCM toolkit. A multi-region dataset gets the previous month backfilled when the export is first turned on; a regional one gets data only from that day.
2. Billing → the billing account → **Billing export** → **BigQuery export** → **Standard usage cost** (and **Detailed usage cost** for utilization) → **Edit settings** → the project and dataset → **Save**.
3. Rerun `check_exports.py` until the export shows as live (first data within hours; the backfill can take up to 5 days).

A new export holds at most about 2 months. Daily anomaly alerts need about 90 days of history: keep the daily trigger off until then (the preflight's "history for ARIMA" gives the date).

## Terraform state in a GCS bucket

Same procedure as in the CCM repository's deploy skill: a versioned bucket, `terraform/backend.tf` with `backend "gcs" {}`, and `terraform init -backend-config="bucket=<bucket>" -backend-config="prefix=ccm-alerting/<env>"`. Use a different prefix from the CCM toolkit's. Creating the bucket and migrating state need approval.

## Secrets (the user runs these in their own terminal)

Terraform creates the secrets for the channels in use. The user adds the values, never pasting them into chat:

```bash
# Email: SMTP app password for smtp_user
printf '%s' '<app password>' | gcloud secrets versions add ccm-alert-smtp-credentials-<env> --project <project> --data-file=-
# Slack DMs: bot token (xoxb-...)
printf '%s' 'xoxb-...' | gcloud secrets versions add ccm-slack-bot-token-<env> --project <project> --data-file=-
# Daily FinOps channel: incoming webhook URL
printf '%s' 'https://hooks.slack.com/services/...' | gcloud secrets versions add ccm-daily-slack-webhook-<env> --project <project> --data-file=-
# Real-time channel: incoming webhook URL (can be the same channel)
printf '%s' 'https://hooks.slack.com/services/...' | gcloud secrets versions add ccm-rt-slack-webhook-<env> --project <project> --data-file=-
```

- **Shell history.** To keep values out of it, prefix the command with a space (in shells configured to ignore those), or use `read -s VALUE` and then `printf '%s' "$VALUE" | …`.
- **Without a version,** alerts are still recorded, with `NO_TOKEN` / `NO_WEBHOOK` as the delivery status.

## Slack app (a Slack workspace admin, once)

1. Create a Slack app. Under **OAuth & Permissions**, add the bot token scopes `chat:write`, `im:write`, `users:read` and `users:read.email`.
2. Under **App Home**, turn on the **Messages** tab, so owners can receive DMs.
3. Install the app to the workspace, and copy the **Bot User OAuth Token** (`xoxb-…`) into `ccm-slack-bot-token-<env>`.
4. For channel posts, turn on **Incoming Webhooks** and add a webhook per channel. Store the URLs in the webhook secrets.

Owners are found by email (`users.lookupByEmail`), so `project_owner_mapping.owner_email` must match their Slack email.

## SMTP

- **The sender** is `smtp_user`, a real mailbox that can send through `smtp_server:smtp_port` (default `smtp.gmail.com:587`, TLS).
- **With Gmail or Google Workspace,** use an app password for that mailbox, or the customer's SMTP relay.
- **The password** goes into `ccm-alert-smtp-credentials-<env>`.

## Project owners (`anomaly_detection.project_owner_mapping`)

Columns: `project_id`, `owner_email`, `department_name`. Ask where the list lives, then show the load and ask before running it.

```bash
# From a CSV with a header row: project_id,owner_email,department_name
bq load --replace --source_format=CSV --skip_leading_rows=1 \
  <project>:anomaly_detection.project_owner_mapping ./owners.csv \
  project_id:STRING,owner_email:STRING,department_name:STRING
```

```sql
-- Or from an existing table (replace the contents)
TRUNCATE TABLE `<project>.anomaly_detection.project_owner_mapping`;
INSERT INTO `<project>.anomaly_detection.project_owner_mapping` (project_id, owner_email, department_name)
SELECT project_id, owner_email, department_name FROM `<source table>`;
```

**Unmapped projects.** Alerts for them still reach `cc_emails` and the FinOps channel; the channel post lists them as "Owner not found".

**Recommendations.** The CCM toolkit's `recommendations_owner_mapping_table` can point to this table, so recommendations get the same owners.

## Daily trigger through the CCM pipeline (recommended)

With `daily_alert_schedule = null`:

1. In the CCM repository's tfvars: `post_pipeline_procedures = ["<project>.anomaly_detection.sp_run_daily_alerting"]`.
2. In that repository: plan, apply (approval), commit and push `workflow_settings.yaml` (approval).
3. After the next CCM run, `billing_process.process_msg` shows `sp_run_daily_alerting: OK`. The verify skill checks it.

A failure there never fails the CCM run. Alert on `FAILED` in `process_msg` if you want to catch it.

## Retraining the ARIMA model

The first apply trains the model (Terraform job `arima_bootstrap_…`), and the monthly scheduled query retrains it on the 2nd of each month at 10:00 UTC. Retrain sooner after anything that changes `project_daily_spend`, for example a full refresh or a net cost definition change:

```bash
python3 .agents/skills/ccm-alerting-deploy/scripts/run_transfer.py --var-file terraform/environments/<env>.tfvars --name arima            # shows it
python3 .agents/skills/ccm-alerting-deploy/scripts/run_transfer.py --var-file terraform/environments/<env>.tfvars --name arima --execute  # after approval
```

Or in the console: BigQuery → Scheduled queries → "CCM Core - ARIMA Model Monthly Training" → Run transfer now.

## Removing a module, or everything

- **A module.** Set its flag to `false`, then plan and apply (approval). With `deletion_protection = true`, datasets are kept. Delete leftover images in Artifact Registry by hand.
- **Outside Terraform state.** `gcloud builds submit` creates the bucket `gs://<project>_cloudbuild` (build uploads) on a project's first build. Delete it after removing everything, if nothing else in the project uses Cloud Build.
- **Everything.** Run `terraform plan -destroy -var-file=environments/<env>.tfvars`, show the plan, and get explicit approval for each dataset that holds data. Then remove `sp_run_daily_alerting` from the CCM toolkit's `post_pipeline_procedures`.
