# Design decisions (CCM anomaly alerting toolkit)

## Decoupled from the CCM toolkit, same project

The alerting toolkit mounts on the CCM toolkit's dataset through variables (`project_id`, `instance_id`) instead of sharing one Terraform state.

**Why.** The core pipeline stays open source and independent. Customers can deploy either piece, upgrade them separately and avoid state conflicts.

**Cost.** Both must use the same project, location and `instance_id`.

## Net cost comes from the CCM view

Every query reads `total_net_cost` from `vw_gcp_billing_export_daily_summary`: cost plus all credits except promotions.

**Why.** One definition everywhere. Promotions such as one-off migration credits would otherwise create false dips and spikes.

**After a definition change,** retrain the model.

## Per-project `ARIMA_PLUS`, 400-day window, 0.99 bounds, dollar and percent thresholds

**Why.**
- Each project has its own trend and weekly and yearly seasonality.
- 400 days gives a year of seasonality plus margin.
- Requiring both a dollar and a percent excess (\$500 and 15% by default) avoids noise from tiny projects and from proportionally small swings on huge ones.

**Training cadence.** Monthly keeps cost low.

**Overrides.** Per-project in `anomaly_threshold_settings`.

## Daily trigger through the CCM post-pipeline hook

`daily_alert_schedule = null` plus `post_pipeline_procedures` in the CCM toolkit.

**Why.** Alerts run as soon as fresh data lands, whatever triggered the CCM run. A fixed UTC time can run before the pipeline finishes.

**Failures.** A failure is logged in `process_msg` and never fails the CCM run.

**Fallback.** A fixed schedule (default 12:00 UTC, after a 03:00 Pacific CCM run).

## Gemini explanation with a thinking budget

The alert service asks Vertex AI Gemini for a short explanation and corrective actions, using the top service and SKU increases.

**Thinking budget.** Gemini 3.x "thinking" tokens count against the output limit. `gemini_thinking_budget = 128` keeps explanations from being cut off.

**Optional.** Active Recommender recommendations can be added to the prompt (`enable_recommendations_in_alerts`).

## Channels per pipeline

Daily and real-time alerts each have their own channel list: `email`, `slack_dm`, `slack_channel`.

| Channel | Mechanism | Why |
| :--- | :--- | :--- |
| Owner DMs | A Slack app looks owners up by email | Each owner hears about their own projects |
| FinOps channel | Per-pipeline webhooks | Awareness |

**Combined messages** per run or per interval keep Slack quiet. Delivery status is recorded per channel, so missing secrets show up as `NO_TOKEN` / `NO_WEBHOOK` instead of silent failures.

## CUD alerts go to FinOps only

FinOps owns commitments, so project owners aren't messaged.

| Option | Speed | Precision |
| :--- | :--- | :--- |
| Daily | Slower | Exact (settled billing) |
| Real-time | Fast (`UNUSED_COMMITMENT`) | Estimated |

Customers pick either or both.

## Real-time cost priced from the customer's own billing export

The collector turns Cloud Monitoring usage into cost using unit prices learned from the customer's matured billing hours, so negotiated prices and discounts apply.

**Tuning.**
- `realtime_matured_hours` / `realtime_settled_hours` set when billing hours count as complete or final.
- Calibrate them per customer by measuring how their export fills in. One large customer measured 24 h and 36 h.

## Utilization: one collector for all services

One hourly job collects every service's metrics (the real-time collector's image in `MODE=utilization`).
- **Daily refresh:** rolls up and joins per-resource cost from the **detailed** export.
- **Rules:** written as views, with thresholds in `util_settings`.

**Why.**
- One pipeline and one permission model, rather than per-service tools.
- Hourly mean and max are enough for sizing, since Cloud Monitoring only gives percentiles for distribution metrics.

**Recommender rows** (optional) are blended in for services where Google's recommendations are richer (Compute Engine, GKE, Cloud Storage, Dataflow).

## External IAM is optional (`manage_external_iam`)

The toolkit needs grants outside its project:
- Data Viewer on the billing export dataset
- Monitoring Viewer on the metrics projects

In many organizations, those are locked down. Terraform can't add an IAM binding without permission to set the policy, even if the binding already exists, so `false` skips them and an administrator makes them.

## Unused Dataform variables kept

`enable_dataform_repo` and `dataform_git_*` remain only so older tfvars files load. Dataform is provisioned by the CCM toolkit.
