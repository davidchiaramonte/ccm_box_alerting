---
name: ccm-alerting-verify
description: Read-only health check of a deployed CCM anomaly alerting toolkit (anomaly_detection tables, ARIMA model, owner mapping, Cloud Run alert service, Pub/Sub, remote-function connection, scheduled queries and last runs, daily trigger through the CCM hook, recent alert delivery, channel secrets, real-time and utilization collectors). Use after a deploy, or when asked whether alerts, real-time cost or utilization are working.
---

# Verify a CCM anomaly alerting deployment

Everything here is read-only. Confirm the gcloud account and project with the user (AGENTS.md rule 1), then run:

```bash
python3 .agents/skills/ccm-alerting-verify/scripts/verify.py \
  --var-file terraform/environments/<env>.tfvars \
  --json-out terraform/environments/<env>.verify.json
```

## What it checks

| Area | Healthy |
| :--- | :--- |
| `anomaly_detection` | Tables and views present. ARIMA model trained within 40 days. `sp_run_daily_alerting` exists. Owners mapped for the projects with spend. Recent alerts have no `NO_TOKEN` / `NO_WEBHOOK` / `ERROR` |
| Alert service | Cloud Run `ccm-anomaly-alert-<env>` ready. Pub/Sub topic and push subscription exist. BigQuery connection `ccm-bigquery-cloudrun-connection-<env>` exists |
| Scheduled queries | ARIMA monthly training (plus the daily trigger when scheduled, the real-time refresh and hourly ARIMA, and the utilization refresh) exist; last run `SUCCEEDED` |
| Daily trigger | Hook mode: the last CCM run logged `sp_run_daily_alerting: OK`. Schedule mode: the time is shown |
| Channel secrets | Each channel's secret has an enabled version (values are never read) |
| Real-time cost (if on) | Collector job's last execution succeeded; scheduler enabled; newest sample under 30 minutes old |
| Utilization (if on) | Collector job and scheduler healthy; newest hour under 3 hours old; per-resource cost present; recommendation counts per service |

## Reading the result

- **All `PASS` or `INFO`.** Healthy. Tell the user the last alert date, the trigger mode and the module status.
- **Any `FAIL` or `WARN`.** Use **ccm-alerting-troubleshoot**.
- **Normal right after a deploy:**
  - "No runs yet" for the scheduled queries.
  - The ARIMA model missing until the first training (deploy skill, Stage 7).
  - The hook warning until the next CCM run.
  - Few or no utilization recommendations in the first day (rules need 24 hours of observations).

Don't change anything from this skill. Fixes go through the troubleshoot or deploy skill, which ask first.
