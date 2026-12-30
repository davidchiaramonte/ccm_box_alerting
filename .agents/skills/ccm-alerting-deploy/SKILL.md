---
name: ccm-alerting-deploy
description: Deploys, upgrades or reconfigures the CCM anomaly alerting toolkit in this repository (BigQuery ML anomaly detection, Gemini explanations, email and Slack alerts, and the optional CUD alerts, real-time cost, real-time alerts and utilization modules) on top of an existing CCM toolkit deployment, confirming every setting and stopping for approval before any change. Use when asked to deploy, install, set up, enable a module, configure alert channels, upgrade or prepare tfvars for this repository.
---

# Deploy the CCM anomaly alerting toolkit

This toolkit runs **in the same project as the CCM toolkit** and reads its dataset `ccm_toolkit[_<instance_id>]`. Read `AGENTS.md` first; its safety rules apply throughout.

**Stops (⛔) are hard.** Show what you found or plan to do, and wait for an explicit yes. If anything changes after an approval, show it again.

| File | Use |
| :--- | :--- |
| `scripts/preflight.py` | Read-only checks (Stage 1) |
| `scripts/check_exports.py` | Read-only discovery of the billing exports (standard and detailed) and the Recommender export (Stage 1) |
| `scripts/enable_apis.py` | Lists missing APIs (including Compute Engine for Cloud Build); with `--yes` turns them on (Stage 4, a change) |
| `scripts/run_transfer.py` | Shows a scheduled query; with `--execute` starts it now, for example retraining the ARIMA model (a change) |
| `references/modules.md` | What each optional module does, what it needs, what it costs |
| `references/variables.md` | Every Terraform variable (generated from `terraform/variables.tf`) |
| `references/iam-and-apis.md` | Roles, who grants them, APIs, org policies, Cloud Build |
| `references/manual-steps.md` | Turning on the billing export, Slack app, secrets, SMTP, owner mapping, daily trigger, state bucket, removing modules |
| `assets/deployment-summary.md` | Template for the Stage 3 summary |

**File names.** `<env>` below is this deployment's file name stem: the `environment` value (`np`, `pd`), plus `-<instance_id>` when `instance_id` isn't blank (for example `np-pp`), so two instances never share files. A profile can name another stem (Box: `prod`). Use the same stem for the tfvars, summary, preflight JSON, plan file, commands file and state prefix.

## Stage 0: Start (ask; run nothing against Google Cloud yet)

1. **Mode.** Apply (you run Terraform with the user's gcloud login) or prepare-only (files and commands for their CI). Default: apply.
2. **Account.** Show `gcloud config get-value account` and confirm it's the right identity.
3. **Project and instance.** The project where the CCM toolkit runs, its `instance_id`, and the `environment` (`np` or `pd`, up to 8 lowercase letters or digits; it's part of service account names).
4. **CCM toolkit status.** Is it deployed, and has it run at least once? If not, deploy it first from the CCM repository (its `ccm-core-deploy` skill). If that repository is checked out next to this one, read its tfvars for `project_id`, `instance_id`, `location`, `time_zone` and the billing export, and confirm them with the user.
5. **Profile.** If `deployment-profiles/` has files, ask which applies and read it. Its values are proposals, not approvals.
6. **Upgrade or new install?** An existing `anomaly_detection` dataset or Terraform state means this is an upgrade.

⛔ Wait until the user confirms the account, project, environment, instance and mode.

## Stage 1: Check (read-only; no need to ask)

**The exports.** If the billing exports aren't known yet (or the CCM tfvars isn't at hand), find them:

```bash
python3 .agents/skills/ccm-alerting-deploy/scripts/check_exports.py --project <project> \
  --json-out terraform/environments/<env>.exports.json
```

It reports every standard and detailed billing export it can see (organization-wide with Cloud Asset Viewer, otherwise the named projects), which are live, and the Recommender export. Use the same standard export as the CCM toolkit; utilization needs the detailed one for per-resource cost. **No live standard export:** ⛔ stop; the CCM toolkit can't run either. The steps to turn it on are in `references/manual-steps.md`. **No Recommender export:** this repository never creates exports. It's created from the CCM repository (`ccm-core-deploy`, `create_recommender_export`); until the CCM toolkit builds `vw_active_recommendations`, keep `enable_recommendations_in_alerts` and `utilization_include_recommendations` off.

**The deployment:**

```bash
python3 .agents/skills/ccm-alerting-deploy/scripts/preflight.py \
  --var-file terraform/environments/<env>.tfvars \
  --json-out terraform/environments/<env>.preflight.json
```

Run it after writing a first tfvars file (Stage 2), and again after each change.
- **`FAIL` blocks the deploy.** Explain each one and its fix.
- **`WARN`s and the facts go into the summary.** That includes CCM history days, the detailed export, metrics projects, channels and the default compute service account.

## Stage 2: Configure

Start from `terraform/environments/<env>.tfvars` if it exists and is this deployment's (check `project_id` and `instance_id`). Otherwise copy the generic template `alert-test.tfvars`, or the file a profile names, and replace every value. `nonprod.tfvars` and `prod.tfvars` hold this fork's own deployments, so don't copy their values into another deployment. New `*.tfvars` files are git-ignored, so they stay local unless the user wants them committed. `references/modules.md` explains each choice. Ask only for what the profile, an existing tfvars file or the preflight doesn't answer.

**Always set** (must match the CCM toolkit):
- `project_id`, `instance_id`, `environment`, `region`, `location`, `time_zone`
- `raw_billing_project_id`, `raw_billing_dataset_name`, `raw_billing_table_name`

**Then decide, one at a time:**

| Decision | Variables | Default and advice |
| :--- | :--- | :--- |
| Daily alert channels | `daily_alert_channels` (`email`, `slack_dm`, `slack_channel`) | `["email"]`. Email needs `smtp_user` (a real mailbox) and an SMTP app password secret. Slack needs a Slack app or webhook |
| Who's copied | `cc_emails` | A FinOps distribution list |
| Daily trigger | `daily_alert_schedule` | **`null` (recommended):** the CCM pipeline calls `anomaly_detection.sp_run_daily_alerting` right after each run (Stage 6 wires it). **Otherwise** a fixed UTC time that's always after the CCM run, e.g. `every day 12:00` |
| Gemini | `gemini_model_name`, `gemini_thinking_budget`, `gemini_max_output_tokens` | Keep the defaults unless the user has a reason |
| Recommender in alert prompts | `enable_recommendations_in_alerts` | Only if the CCM toolkit has `enable_recommendations = true` (with data in its Recommender export). A missing export is created from the CCM repository, never here |
| CUD alerts | `cud_utilization_daily_alerts`, `cud_unused_realtime_alerts`, thresholds | Off by default. They go to the FinOps channel only |
| Real-time cost | `enable_realtime_cost`, `realtime_metrics_projects`, `realtime_matured_hours`, `realtime_settled_hours` | Off by default. Use a metrics-scope project in `realtime_metrics_projects`. Calibrate the hours with the CCM repository's Cost Nowcast query 00 (`references/modules.md`), or keep the defaults and say so |
| Real-time alerts | `enable_realtime_alerts`, `realtime_alert_channels`, `realtime_notify_interval_minutes` | Needs real-time cost |
| Utilization | `enable_utilization`, `utilization_services`, `utilization_metrics_projects`, `utilization_include_recommendations`, `raw_billing_detailed_table_name` | Off by default. Needs the detailed billing export for cost |
| External IAM | `manage_external_iam` | `true` lets Terraform grant roles on the billing export dataset and the metrics projects (ask separately). `false` when an admin grants them; list them in the summary |
| Protection | `deletion_protection` | `true` for production |
| State | GCS bucket and prefix | Required for production (`references/manual-steps.md`) |

Leave the unused variables unset: `enable_dataform_repo`, `dataform_git_*`, `GIT_DATAFORM_SSH_PRIVATE_KEY`, `REPO_PUBLIC_SSH_KEY`. Write the tfvars file and rerun the preflight until there are no `FAIL`s.

## Stage 3: Deployment summary ⛔

Fill in `assets/deployment-summary.md` and save it as `terraform/environments/<env>.summary.md`. Show it to the user.

⛔ Wait for explicit approval. Get a separate yes for:
- IAM outside the project (with `manage_external_iam = true`)
- anything that replaces an existing deployment

## Stage 4: Plan ⛔

1. **APIs.** Run `python3 .agents/skills/ccm-alerting-deploy/scripts/enable_apis.py --var-file terraform/environments/<env>.tfvars --check`. It's read-only and lists the missing APIs. The approved summary lists them; if it didn't, ask first. Then run it with `--yes` instead of `--check`. Don't run it with neither flag: in a terminal it asks y/N itself. It includes Compute Engine, whose default service account Cloud Build runs as (Terraform grants it roles, so it must exist first), and waits for that account to appear.
2. **State.** Set up the GCS backend if chosen (`references/manual-steps.md`); creating a bucket needs approval.
3. **Credentials.** Terraform uses Application Default Credentials, and its local-exec steps call `gcloud builds submit`, so gcloud must be logged in as the same identity. A `GOOGLE_OAUTH_ACCESS_TOKEN` lasts about an hour. The first apply builds two images and can take 15-20 minutes, so prefer Application Default Credentials.
4. **Plan:**

   ```bash
   cd terraform
   terraform init            # add -backend-config=... for a GCS backend
   terraform plan -var-file=environments/<env>.tfvars -out=<env>.tfplan
   ```

5. **Summarize:** counts to add, change and destroy; every destroy or replace by name; grants outside the project; anything that differs from the summary.

⛔ Wait for approval. If it destroys or replaces a dataset, table, model or service account, ask about that item on its own. Never use `-auto-approve`.

## Stage 5: Apply, or hand off

- **Apply mode.** `terraform apply <env>.tfplan`. It builds images with Cloud Build (logs in Cloud Build → History), deploys the Cloud Run service and jobs, creates the datasets, procedures and scheduled queries, runs the bootstrap queries (including the first ARIMA training, which the forecast views need), then creates the views. If it fails, use **ccm-alerting-troubleshoot**, fix the cause, then plan and apply again.
- **Prepare-only mode.** A branch with the summary, the backend settings and `terraform/environments/<env>.commands.md`. Commit the tfvars only if the user's CI reads it from the repository (`git add -f`; new `*.tfvars` files are ignored). Never commit state, plan files, preflight JSON or secrets. Pushing needs approval.
  - **The commands file** lists, in order: the APIs to turn on (or "already on"), the state bucket if needed, `terraform init` with the backend settings, plan and review (the expected counts), apply, the secret values the user adds, loading the owner mapping, admin grants (after the apply, since the service accounts must exist first), wiring the daily trigger in the CCM repository, verify, and removal.
  - **Ask who CI runs Terraform as.** The preflight checks the local account, not CI's identity. A local plan (ask first) checks the files; plan against local state, as the CCM repository's deploy skill describes, so nothing is written to CI's bucket. Commit `.terraform.lock.hcl` from it so CI uses the reviewed provider versions.

## Stage 6: After apply (the user acts; you guide)

See `references/manual-steps.md` for exact commands.

1. **Secrets.** For each channel, the user adds the secret value in their own terminal, never in chat:
   - `ccm-alert-smtp-credentials-<env>`
   - `ccm-slack-bot-token-<env>`
   - `ccm-daily-slack-webhook-<env>`
   - `ccm-rt-slack-webhook-<env>`

   The Slack app is created by a Slack workspace admin.
2. **Owners.** `anomaly_detection.project_owner_mapping` decides who gets each project's alerts. Ask where the owner list comes from (a CSV file or a BigQuery table), show the load command, and run it only after approval. Unmapped projects alert only `cc_emails` and the FinOps channel.
3. **Admin grants,** if `manage_external_iam = false`: give the user the list from the summary for their administrator.
4. **Daily trigger,** if `daily_alert_schedule = null` and the CCM toolkit's `post_pipeline_procedures` doesn't list it yet (check its tfvars):
   1. Add `"<project>.anomaly_detection.sp_run_daily_alerting"` to `post_pipeline_procedures` in the CCM toolkit's tfvars.
   2. Plan and apply there (its deploy skill; approval).
   3. Push the regenerated `workflow_settings.yaml`.

## Stage 7: First runs ⛔

1. **The daily model is already trained.** The first apply runs the training once (`google_bigquery_job.arima_bootstrap_…`), because the forecast views read the model and BigQuery checks that when it creates them. The monthly scheduled query retrains it. To retrain now, for example after a full refresh of the CCM toolkit, use `scripts/run_transfer.py --name arima` (it shows the transfer; ⛔ ask, then add `--execute`).
2. **Optional end-to-end test.** Ask before calling `CALL \`<project>.anomaly_detection.sp_run_daily_alerting\`()`. It sends **real** alerts for any unalerted anomalies, to real owners. Most users prefer to wait for the next CCM run.
3. **Collectors.** Real-time and utilization start on their own schedules. The first utilization run backfills 42 days.
4. **Verify.** Run **ccm-alerting-verify** and show the user the table.

## After deploying

- **Problems:** **ccm-alerting-troubleshoot**.
- **How and why:** **ccm-alerting-context**.
- **Tuning:** after a week, review alert volume and tune `anomaly_threshold_settings`, `rt_alert_settings` and `util_settings`, which are tables, not tfvars.
- **If you changed `terraform/variables.tf`:** run `python3 tools/gen_variable_reference.py`.
