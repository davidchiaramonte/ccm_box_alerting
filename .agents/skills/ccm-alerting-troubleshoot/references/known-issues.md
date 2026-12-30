# Known issues and fixes (CCM anomaly alerting toolkit)

`<p>` is the project, `<env>` the environment, and `<ccm>` the CCM dataset (`ccm_toolkit[_<instance_id>]`).

## No alerts

Work down this list (all read-only):

1. **Did the daily alert run?**
   - Hook mode: the last CCM run's `process_msg` shows `sp_run_daily_alerting: OK`.
   - Schedule mode: the "Daily Anomaly Alerting Function Trigger" scheduled query's last run.
2. **Is there a model?** The ARIMA model `anomaly_detection.project_net_cost_forecast` must exist. The first apply trains it. If it's missing, check the apply output for `google_bigquery_job.arima_bootstrap`, or retrain (`run_transfer.py --name arima`, after approval).
3. **Was the day an anomaly?** Query `anomaly_detection.vw_project_detect_anomalies_net_cost` for the project and date: `is_anomaly`, `anomaly_direction`, the bounds. Only **Above** anomalies alert.
4. **Did it pass the thresholds?** By default, more than \$500 **and** at least 15% above the upper bound, or the project's row in `anomaly_threshold_settings`. Check `vw_unalerted_anomalies`.
5. **Was it already alerted or suppressed?** `cost_anomaly_alert_log` for that `anomaly_id` (`<project>~<date>~<service>`) and `alert_suppressed`.
6. **Is the data there?** The day must be at least 2 days old, because the model's input view excludes the last 2 incomplete days. `project_daily_spend` must have it (the CCM toolkit's verify).

**Fix.** Depends on the step. Thresholds live in `anomaly_threshold_settings` (a data change; ask first).

## Too many or duplicate alerts

**Same anomaly twice.**
- **Both triggers active:** the hook *and* the fixed schedule. With `daily_alert_schedule = null`, the "Daily Anomaly Alerting Function Trigger" scheduled query must not exist (verify warns). Apply to remove it.
- **Runs overlapping:** a CCM rerun calls the hook again. Already-alerted anomalies are skipped through `cost_anomaly_alert_log`, so repeats come from new `anomaly_id`s, for example a different `most_likely_service`.

**Too many.** Raise `absolute_delta_threshold` or `absolute_percent_threshold` per project in `anomaly_threshold_settings`, or the defaults in `vw_unalerted_anomalies` (a code change).

**Right after a definition change** (for example net cost): retrain the model.

## Delivery

| Status | Meaning | Fix |
| :--- | :--- | :--- |
| `NO_TOKEN` | Bot token secret has no version | The user adds `ccm-slack-bot-token-<env>` |
| `NO_WEBHOOK` | Webhook secret has no version | The user adds `ccm-daily-slack-webhook-<env>` / `ccm-rt-slack-webhook-<env>` |
| `NO_SLACK_USER` | Owner email not found in Slack | Fix `owner_email`, or the person's Slack email |
| `NO_OWNER` | Project missing from `project_owner_mapping` | Load owners (deploy skill, Stage 6) |
| `ERROR: …` | Slack API error, e.g. `missing_scope` or `channel_not_found` | Scopes: `chat:write`, `im:write`, `users:read`, `users:read.email`; App Home → Messages tab on; webhook still valid |
| Email not arriving | `email_alert_success = false`, or Cloud Run logs show an SMTP error | Real `smtp_user`, a valid app password in `ccm-alert-smtp-credentials-<env>`, `smtp_server` and `smtp_port` reachable; check spam folders |

## Gemini

**Symptom.** The explanation stops mid-sentence.

**Cause.** Gemini 3.x thinking tokens count against `gemini_max_output_tokens`.

**Fix.** Keep `gemini_thinking_budget` at 128 (the default), or raise `gemini_max_output_tokens` (default 1000). Use `-1` (dynamic thinking) only with a larger maximum. Plan and apply.

**A different model.** It must be available in Vertex AI for the project's region.

## Scheduled queries

Find the failed run in BigQuery → Scheduled queries, or with `run_transfer.py --name <key>`, which shows the last runs.

| Error | Cause | Fix |
| :--- | :--- | :--- |
| Access Denied on the billing export | Scheduler service account lacks Data Viewer on the export dataset | Grant it (admin or Terraform with `manage_external_iam = true`; outside the project: explicit yes) |
| Not found: Table `<ccm>.project_daily_spend` | CCM toolkit missing, wrong `instance_id`, or not run yet | Deploy or run the CCM toolkit; match `instance_id` |
| ARIMA training fails on "not enough data" | A project has too few days | Normal for new projects; they're skipped or trained when history grows |
| Permission to act as the service account | The Data Transfer service agent can't mint tokens for `gsvc-ccm-scheduler-<env>` | Apply again (Terraform grants it), or check the IAM binding |
| Daily trigger ran before the CCM run finished (schedule mode) | Fixed time too early | Use the hook (`daily_alert_schedule = null`), or a later UTC time |

## Daily trigger

| `process_msg` | Cause | Fix |
| :--- | :--- | :--- |
| No `sp_run_daily_alerting` outcome | CCM `post_pipeline_procedures` doesn't include it, or `workflow_settings.yaml` wasn't pushed | Add it in the CCM tfvars, apply, push (deploy skill, Stage 6) |
| `FAILED (Procedure is not found …)` | Wrong project or dataset in the setting, or alerting not deployed | Fix the setting |
| `FAILED (Access Denied …)` | The CCM pipeline service account lacks Data Viewer on `anomaly_detection` or Connection User on the alert connection | Apply this toolkit again (it grants both), with `instance_id` matching the CCM toolkit |
| `FAILED (…remote function…)` | The alert service failed | See Cloud Run and remote function |

## Cloud Run and remote function

**Where to look.** Cloud Run → `ccm-anomaly-alert-<env>` → Logs, for the request that failed.

**Remote function 403.**
- The connection's service account needs Cloud Run Invoker. Terraform grants it, so apply again if it was removed.
- An org policy on ingress (`run.allowedIngress`) can also block calls.

**Pub/Sub retrying one message for hours.** The service keeps failing on it, for example an SMTP error. Fix the cause from the logs. If the message can't succeed, ask before seeking the subscription past it:

```bash
gcloud pubsub subscriptions seek ccm-cost-anomalies-push-<env> --time=<now> --project <p>
```

**Service not ready after apply.** The image build failed; see Cloud Build.

## Cloud Build

`terraform apply` runs `gcloud builds submit`. Look in Cloud Build → History for the failed build.

| Error | Cause | Fix |
| :--- | :--- | :--- |
| `gcloud: not found` / exit 127 | gcloud not on PATH for Terraform | Install the Google Cloud CLI and rerun |
| `(gcloud.builds.submit) bucket [<project>_cloudbuild] not found` on the first apply | Older versions started both image builds at once, and on a project's first build they raced to create the Cloud Build staging bucket. The builds now run one after the other | The bucket exists after the first build, so plan and apply again (the failed build is retried) |
| Service account `<number>-compute@developer.gserviceaccount.com` does not exist | Compute Engine API never enabled, so the default compute service account doesn't exist | `gcloud services enable compute.googleapis.com --project <p>` (ask), then apply again |
| Permission denied writing to Artifact Registry, or reading the source bucket | Default compute service account lacks roles (org policy blocks automatic grants) | Terraform grants Storage Object Viewer, Logging Log Writer and Artifact Registry Writer; check they applied |
| Token expired during apply | A `GOOGLE_OAUTH_ACCESS_TOKEN` expired during image builds | Use Application Default Credentials, or export a fresh token and plan and apply again |

## Terraform

| Error | Fix |
| :--- | :--- |
| 403 creating IAM members on the billing dataset or a metrics project | Set `manage_external_iam = false`, have an admin make those grants (deploy skill summary), then plan and apply |
| Validation error: placeholder or format (`project_id`, `environment`, `instance_id`, …) | Replace the template value |
| `Error 409: Already exists` | Use the original state (GCS backend), or `terraform import` (ask; plan afterwards to confirm no destroy) |
| `SERVICE_DISABLED` right after enabling | Wait 1-2 minutes; plan and apply again |
| Plan wants to replace `anomaly_detection` or a table | Stop and ask. Usually a changed `location`, or a schema change that needs a migration |
| `google_bigquery_job.arima_bootstrap` fails, e.g. not enough data, or `Not found: Table …project_daily_spend` | The first training needs the CCM toolkit to have run in this project, with the same `instance_id`, and some history. Run the CCM pipeline, then plan and apply again |
| `Not found: Model …project_net_cost_forecast` while creating `vw_project_detect_anomalies_net_cost` or `vw_project_explain_forecast_net_cost` | Terraform marks the bootstrap job created as soon as BigQuery accepts it, so a training that fails surfaces here instead. Find the job ID with `terraform state show google_bigquery_job.arima_bootstrap`, read its error with `bq show --location=<location> -j <job_id>`, fix the cause (usually the row above), then plan and apply again |
| **Upgrading:** the plan destroys `google_bigquery_dataset_iam_member.rt_scheduler_billing_reader[0]` / `cloudrun_billing_reader[0]` and creates `google_bigquery_dataset_access` ones | These grants moved to dataset access entries (they keep authorized views). The provider can't import access entries and refuses to create one that already exists. Each step is a change, so ask first: (1) `terraform state rm 'google_bigquery_dataset_iam_member.rt_scheduler_billing_reader[0]' 'google_bigquery_dataset_iam_member.cloudrun_billing_reader[0]'`; (2) plan again (only the two access entries are added); (3) right before the apply, ``REVOKE `roles/bigquery.dataViewer` ON SCHEMA `<billing project>.<dataset>` FROM "serviceAccount:gsvc-ccm-scheduler-<env>@<project>.iam.gserviceaccount.com", "serviceAccount:gsvc-ccm-cloudrun-<env>@<project>.iam.gserviceaccount.com"`` (DCL keeps authorized views), then apply at once. The access gap is a few seconds |
| `Unable to create DatasetAccess, existing object already found: map[role:READER userByEmail:…]` | The entry exists already, usually the old IAM grant from before the upgrade above. Nothing was changed | Run the `REVOKE` from the row above for that service account, then apply again right away |
| **Upgrading:** the plan moves `module.bigquery_infra["anomaly_detection"].google_bigquery_table.view[…]` to `google_bigquery_table.vw_project_…` and creates `google_bigquery_job.arima_bootstrap` | Expected: the forecast views now wait for the first training, and the job retrains the model once |

## Real-time cost

| Symptom | Cause | Fix |
| :--- | :--- | :--- |
| Collector logs `PERMISSION_DENIED` from Cloud Monitoring | No Monitoring Viewer on a metrics project | Grant `roles/monitoring.viewer` to `gsvc-ccm-rt-collector-<env>` there (explicit yes, or an admin) |
| Estimates 0 for a SKU | No learned price yet (fallback list prices) or a free tier (caveat R4) | Wait for matured billing hours; check `rt_fallback_prices` |
| Samples stale | Scheduler paused, or job failing | Check the Cloud Scheduler job and the job's last execution logs |
| Real-time vs. billing differ | Normal within a few percent (caveats A2, R8) | Tune `realtime_matured_hours` / `realtime_settled_hours` to the export |

## Utilization

| Symptom | Cause | Fix |
| :--- | :--- | :--- |
| Cost and savings empty | Detailed export missing, misnamed, or not readable by the scheduler service account (caveat U-B) | Set `raw_billing_detailed_table_name`; grant Data Viewer; check the refresh's last run |
| No recommendations yet | Rules need about 24 hours of observations (`min_hours_observed` in `util_settings`) | Wait a day |
| A service has no rows | Service not in `utilization_services`, project outside `utilization_metrics_projects`, or no Monitoring access there | Add it, or grant Monitoring Viewer |
| Collector errors for one service | Read the job execution's logs; each service is collected separately | Fix that service's access, or remove it from `utilization_services` |

## Exports

**No live billing export.** `check_exports.py` reports `FAIL no live standard billing export found`, or only stale exports. The CCM toolkit can't run without one, so neither can this toolkit. Ask the user where it should be and rerun with `--projects <billing project>` (an organization-wide search needs Cloud Asset Viewer on the organization). If there's none, a billing account admin turns it on in the console (`ccm-alerting-deploy`, `references/manual-steps.md`); there's no API for it.

**No detailed export.** Utilization collects metrics, but cost and savings stay empty (caveat U-B). Turn on the detailed usage cost export in the same console page, then set `raw_billing_detailed_table_name` if its name isn't the standard one with `resource_` added.

**Under 90 days of history.** A new billing export holds at most about 2 months. The daily anomaly model needs about 90 days: keep the daily trigger off (`daily_alert_schedule = null`, and `sp_run_daily_alerting` not yet in the CCM toolkit's `post_pipeline_procedures`) until the date the preflight gives.

**No Recommender export, or `vw_active_recommendations` missing.** This repository reads recommendations only through the CCM toolkit's view. Create the export from the CCM repository (`ccm-core-deploy`: `create_recommender_export`, then `enable_recommendations` once it has data). Until then, keep `enable_recommendations_in_alerts` and `utilization_include_recommendations` off.
