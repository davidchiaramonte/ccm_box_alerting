---
name: ccm-alerting-troubleshoot
description: Diagnoses and fixes problems with the CCM anomaly alerting toolkit (no alerts or unexpected alerts, failed scheduled queries or ARIMA training, the daily trigger through the CCM hook, Cloud Run and remote-function errors, Slack and email delivery statuses, Gemini truncation, Cloud Build and Terraform errors, real-time and utilization collector problems, missing billing or Recommender exports). Use when alerts are missing, wrong or duplicated, verify or check_exports reports FAIL, or Terraform errors while deploying this repository.
---

# Troubleshoot the CCM anomaly alerting toolkit

1. **Collect facts read-only.** Run the **ccm-alerting-verify** script and get the exact error: the scheduled query's run message, the Cloud Run or Cloud Build logs, `cost_anomaly_alert_log`, or `billing_process.process_msg` in the CCM dataset.
2. **Match the symptom** in `references/known-issues.md`: cause, read-only confirmation, fix.
3. **Before any fix that changes something,** explain it and wait for the user's yes (AGENTS.md rules). That includes table edits, reruns, grants, secret versions (the user adds those themselves) and `terraform apply`.
4. **After the fix,** rerun verify.

## Quick map

| Symptom | Entry |
| :--- | :--- |
| No alert for a spike you expected | No alerts |
| Too many alerts, or the same anomaly twice | Too many or duplicate alerts |
| `slack_notify_status` / `notify_status` = `NO_TOKEN`, `NO_WEBHOOK`, `NO_SLACK_USER`, `NO_OWNER`, `ERROR: …`; emails not arriving | Delivery |
| Gemini explanation cut off mid-sentence | Gemini |
| Scheduled query run FAILED (ARIMA training, daily trigger, refreshes) | Scheduled queries |
| `process_msg` has `sp_run_daily_alerting: FAILED`, or no outcome | Daily trigger |
| Remote function error, e.g. "Access Denied" or "HTTP 403/500" from the Cloud Run endpoint | Cloud Run and remote function |
| Pub/Sub keeps retrying a message | Cloud Run and remote function |
| `terraform apply` fails building images, or on the default compute service account | Cloud Build |
| 403 on the billing dataset or metrics projects during apply; other Terraform errors | Terraform |
| Real-time samples stale, collector errors, prices 0 | Real-time cost |
| Utilization cost empty, no recommendations, collector errors | Utilization |
| `check_exports.py`: no live billing export, or no Recommender export | Exports |
