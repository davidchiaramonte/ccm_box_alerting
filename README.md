# CCM Toolkit Alerting - Decoupled Deployment Guide

This guide provides a comprehensive walkthrough for deploying the **CCM Anomaly Detection & Alerting pipeline** in your private GCP environment.

This repository (`ccm-toolkit-alert`) manages the alerting application, Cloud Run compute engine, Pub/Sub queues, and the alerting BigQuery logic. It is designed as a **decoupled child module** that mounts cleanly on top of the [GCP Cloud Cost Management Toolkit (OSS)](https://github.com/GoogleCloudPlatform/cloud-cost-management-toolkit) core data pipeline.

---

## The Architecture: Decoupled & Modular

To support flexible enterprise deployments and avoid complex state conflicts, the pipeline is split into two independent modules:
1. **[CCM Core Dataform Pipeline (OSS)](https://github.com/GoogleCloudPlatform/cloud-cost-management-toolkit)**: Provisions the BigQuery billing dataset, GCP Dataform repository, and service accounts. (Must be deployed first!)
2. **CCM Anomaly Alerting App (This Repo)**: Provisions the Cloud Run alerting app, Pub/Sub, and Anomaly Detection BigQuery views. It mounts on top of the OSS dataset statically using variables.

## Gemini Alert Explanations

Each alert email includes a short Gemini-generated explanation and corrective actions.

- `gemini_model_name`: Vertex AI model (default `gemini-3.8-flash`).
- `gemini_thinking_budget` (default `128`): Gemini 3.x "thinking" tokens count against `gemini_max_output_tokens`. Without a cap, thinking can consume nearly the whole budget and cut the explanation off mid-sentence. Use `-1` for dynamic thinking (then raise `gemini_max_output_tokens`).
- `gemini_max_output_tokens` (default `1000`).

### Optional: Recommender-aware alerts

Set `enable_recommendations_in_alerts = true` to add the project's active Google Cloud Recommender recommendations (top 5 by estimated monthly savings, excluding CUD purchases) to the Gemini prompt, so corrective actions can name specific resources and Google's estimated savings.

Prerequisites: the CCM toolkit must run with `enable_recommendations = true` and a Recommender BigQuery export, which creates `vw_active_recommendations` in the billing dataset.


## Daily alert timing: run alerts right after the CCM pipeline

The daily anomaly alert must run **after** the CCM pipeline has refreshed `project_daily_spend`. There are two ways:

- **Box setup (default in `prod.tfvars` / `nonprod.tfvars`): triggered by the CCM pipeline.** Terraform creates the procedure `anomaly_detection.sp_run_daily_alerting()` (the same SQL as the daily scheduled query). In the CCM tfvars, set `post_pipeline_procedures = ["<project>.anomaly_detection.sp_run_daily_alerting"]`; here, `daily_alert_schedule = null`. Alerts then go out as soon as each pipeline run finishes, whatever triggered it (Dataform schedule, CI/CD, Data Transfer Service). The outcome is logged on the CCM run's `process_msg` in `billing_process` (`sp_run_daily_alerting: OK` or `FAILED (<error>)`); a failed alert run never fails the CCM run, so check `process_msg` (or alert on `FAILED`) to catch it. Terraform grants the CCM Dataform service account read access to `anomaly_detection` and use of the remote-function connection.
- **Fallback (only if the CCM pipeline can't call it): fixed schedule.** `daily_alert_schedule` (default `every day 12:00`, UTC; BigQuery Data Transfer schedules don't follow daylight saving) runs the alert at a fixed time. With the CCM default of 03:00 local (10:00-11:00 UTC for Pacific time), 12:00 UTC leaves a 1-2 hour buffer. The previous default was 04:00 UTC, which only worked with an evening pipeline schedule.

## Optional: Real-time cost (5-minute estimates)

Set `enable_realtime_cost = true` to deploy a Cloud Run job (every 5 minutes) that turns Cloud Monitoring usage metrics into cost estimates priced from your own billing export. It covers GCE, GKE (including a namespace split), Bigtable, Pub/Sub, VM egress and Cloud NAT, and carries all other spend at its recent run rate.

Outputs land in the `realtime_cost` dataset: `rt_cost_5min_project_sku`, `rt_cost_5min_namespace` and `vw_rt_cost_hourly`. The `uncovered_on_demand_cost` column is a near-real-time signal for spend-based CUD purchases. See [realtime_cost/README.md](realtime_cost/README.md) for setup, permissions and caveats.
