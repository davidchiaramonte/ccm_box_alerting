# Real-time cost (latency track, optional)

Estimates **cost every 5 minutes, about 10 minutes behind real time**. It works by multiplying live
Cloud Monitoring usage metrics by unit prices learned from your own billing export. The point is
to give alerting a fresh signal hours before the billing export shows the spend. The aim is
to catch changes fast, not to match the invoice to the cent. For dashboard-grade provisional
cost, use the accuracy track: `SQL Queries/Example - Cost Nowcast` in the CCM toolkit repository.

It is **off by default**. Turn it on with `enable_realtime_cost = true`; add `enable_realtime_alerts = true` for Slack alerts (see below).

## How it works

```
Cloud Scheduler (*/5) -> Cloud Run job "ccm-rt-cost-collector-<env>"
     Cloud Monitoring timeSeries (5-minute aligned windows)  ->  BigQuery rt_metric_samples
Scheduled query (hourly): billing export -> rt_ref_sku_prices / rt_ref_gib_per_core /
                                            rt_ref_commitments / rt_ref_run_rate
Views: vw_rt_samples -> vw_rt_driver_usage -> rt_cost_5min_project_sku -> rt_cost_5min_namespace
                                                                      -> vw_rt_cost_hourly -> vw_rt_validation_hourly
```

**Collector** (`collector/main.py`)
- Uses only the Python standard library.
- Every run re-reads the last 45 minutes of complete 5-minute windows, so late data points are picked up. The views keep the newest copy of each window.
- If one metric fails, it is logged and the other metrics still load.

**Pricing is learned from the billing export** (refreshed hourly):
- **Unit price** = cost ÷ usage per project × SKU × region, over matured hours (≥ `realtime_matured_hours`, default 12 h) in the last 7 days. These are your own effective prices, so no pricing export or price list is needed.
- **Net** = gross × that SKU's settled net/gross ratio.
- **CUD-eligible vCPU/RAM** gets resource-CUD coverage: `min(1, committed ÷ live eligible usage)` per machine series × region. Committed quantities come from `Commitment v1:` fee SKUs. The uncovered part is reported as `uncovered_on_demand_cost`, the near-real-time spend-CUD signal.

**Spend without a metric driver** (fixed network SKUs, disks, licences, other services) is carried at its recent hourly run rate, so window totals cover all spend. The run-rate window is the 6 hours ending at the matured boundary (`realtime_matured_hours` ago), or 3 h before that service's newest billed hour if the export is running late. That way a billing-export delay or stall can't zero the run rates.

| Driver | Metric | Priced as |
| :--- | :--- | :--- |
| GCE / GKE Standard vCPU | `compute.googleapis.com/instance/cpu/reserved_cores` by machine type | vCPU-hours × core SKU price (series + region) |
| GCE / GKE Standard RAM | vCPU-hours × GiB-per-vCPU learned from billing | GiB-hours × RAM SKU price |
| GKE namespaces | `kubernetes.io/container/{cpu,memory}` requests vs. node total / allocatable | Requests-based split of node cost, plus `kube:system-overhead` and `kube:unallocated` (same as GKE cost allocation) |
| GKE Autopilot | Container requests in clusters without node VMs | Autopilot vCPU / memory SKU prices |
| Bigtable | `bigtable.googleapis.com/cluster/node_count`, `disk/bytes_used` | Node-hours, GiB-months |
| Pub/Sub | `pubsub.googleapis.com/{topic,subscription}/byte_cost` | TiB × throughput SKU price |
| VM egress | `networking.googleapis.com/vm_flow/egress_bytes_count` by destination | Internet / inter-zone / inter-region GiB |
| Cloud NAT | `router.googleapis.com/nat/{sent,received}_bytes_count` | NAT data-processing GiB |

## Outputs (dataset `realtime_dataset_id`, default `realtime_cost`)

| Object | Grain | Use |
| :--- | :--- | :--- |
| `rt_cost_5min_project_sku` | 5-minute window × project × SKU × region | Alerting input. `method` = `METRIC` or `RUN_RATE`; also `gross_cost`, `est_net_cost`, `uncovered_on_demand_cost` |
| `rt_cost_5min_namespace` | 5-minute window × GKE cluster × namespace | Drill-down: which namespace is growing |
| `rt_cost_hourly_snapshot` | Hour × project × SKU | Each completed hour **frozen as it was estimated** (the collector calls `sp_rt_snapshot_hourly` after every load), so history isn't re-priced when the reference tables refresh |
| `vw_rt_cost_hourly` | Hour × project × service × method | Snapshot hours plus live estimates for complete hours after the latest snapshot. Used by validation and the trend / ARIMA rules |
| `vw_rt_validation_hourly` | Hour × service | Real-time estimate vs. billing export once hours have matured |

**Always filter on `window_start`** (for example the last 2 hours) when querying the 5-minute views.

## Enable

```hcl
enable_realtime_cost      = true
realtime_metrics_projects = ["my-metrics-scope-project"]   # or a list of projects; empty = project_id
# realtime_collector_schedule = "*/5 * * * *"
# realtime_dataset_id         = "realtime_cost"
```

**Permissions:**
- The collector service account `gsvc-ccm-rt-collector-<env>` needs **Monitoring Viewer** on each project in `realtime_metrics_projects`. Terraform grants it, which needs IAM admin on those projects. A metrics-scope project covering all projects needs only one grant.
- The scheduler service account needs **BigQuery Data Viewer** on the raw billing export dataset. Terraform grants that too.

**Cost:**
- The collector costs a few cents a day: one short Cloud Run job execution every 5 minutes and free BigQuery load jobs. Cloud Monitoring read API calls are free within quota.
- The hourly reference refresh scans about 9 days of the billing export each run. Check its bytes processed.

## Alerts (`enable_realtime_alerts`)

After every load, the collector calls `sp_rt_evaluate_alerts()`. That procedure appends new alerts to `rt_alert_events`. The collector then notifies on the channels in `realtime_alert_channels` (`slack_channel`, `slack_dm`, `email`; see the main README), at most once per `realtime_notify_interval_minutes`. The table is also the API for any other consumer.

| Rule | Fires when | Repeats |
| :--- | :--- | :--- |
| `NEW_PROJECT` / `NEW_SPEND` | A project (× service) is at ≥ `new_spend_min_hourly` net now, with no billed spend in the previous 7 days | Once per 24 h |
| `SKU_JUMP` | A project × SKU is ≥ `jump_min_delta_hourly` **and** ≥ `jump_min_pct` above the median for the same hour of day over the previous 7 days | Every `jump_cooldown_hours` |
| `ARIMA_ANOMALY` | The latest complete hour is above the upper bound of an hourly **ARIMA_PLUS** model per project × service, which learns daily and weekly patterns and is retrained daily at 03:00 UTC from settled billing hours. Probability threshold `arima_prob_threshold`, and ≥ `jump_min_delta_hourly` above expected | Every `jump_cooldown_hours` |
| `TREND_48H` | Net rose in two consecutive 24 h blocks, each by ≥ `trend_min_pct_per_day`, and by ≥ `trend_min_delta_hourly` overall | Once per 24 h |
| `UNCOVERED_ON_DEMAND` | CUD-eligible usage above resource commitments for a series × region is ≥ `uncovered_min_hourly` in every window for ≥ `uncovered_min_minutes`. Follow-ups `…_PERSISTING_6H` / `_24H` | Once per 24 h each |
| `UNUSED_COMMITMENT` | **FinOps channel only** (off unless `cud_unused_realtime_alerts = true`). A commitment pool is under-used: a resource CUD (series × vCPU/RAM × region) or a spend-based CUD (fee pool, e.g. Compute Flexible CUDs), billing-account wide. The unused share is ≥ `cud_unused_min_pct` (default 10%) and the idle fee is ≥ `cud_unused_min_hourly` in every window for ≥ `cud_unused_min_hours` (default 6). Follow-up `…_PERSISTING_<n>H` at `cud_unused_followup_hours` (default 24). Estimate = eligible usage in the latest matured billing hour (all projects, `rt_ref_commitment_hourly`) + the change in live usage of the monitored projects since then. The message lists the projects whose eligible usage fell most vs. yesterday, plus options for FinOps | Every `cud_unused_cooldown_hours` (default 24) per pool and rule |

**What's in each alert:**
- Every alert has the current vs. typical net \$/hour, the % change, an approximate monthly impact, and the project owner from `project_owner_mapping`.
- Compute Engine / GKE alerts add the top 3 namespaces by change against the same hour yesterday. Workload namespaces come first; GKE buckets (`kube:*`, `kube-system`, `gmp-*`, `gke-*`) are only listed when one of them is the biggest change.
- Uncovered alerts add how long it has lasted, the top projects, and a **suggested extra commitment** (vCPU + GiB) for the FinOps on-caller. The workflow: confirm with the owner that the usage is sustained, then increase CUDs.

**Combined notifications, configurable cadence:** rules run every collector run (`realtime_collector_schedule`, default every 5 minutes), but notifications go out at most once per `realtime_notify_interval_minutes` (default 60; 0 = every run). Everything not yet notified is sent together, most urgent first (uncovered on-demand, then HIGH severity): **one** FinOps channel post, **one** direct message per owner (`slack_dm`), and **one** email per owner (`email`, sent through the alerting service's SMTP sender). Long batches are split at about 3,500 characters.

**Rules compare estimated net cost**, so fully credited SKUs (free tiers) don't alert. Estimated net cost here is gross + **all** credits, learned from the raw export at hourly grain. It is not the CCM toolkit's `total_net_cost` (which includes only some credit types), so totals differ; align the two once one definition is settled. Thresholds are in the one-row table `rt_alert_settings`; change them with `UPDATE`. The `cud_unused_*` columns are the exception: Terraform manages them (variables `cud_unused_*`), so change those in tfvars.

**FinOps-only rules:** `UNUSED_COMMITMENT*` alerts never go to owners (no DM, no email; `notify_status` shows `slack_dm:FINOPS_ONLY`). They need `slack_channel` in `realtime_alert_channels`; otherwise they are recorded with `slack_channel:NOT_CONFIGURED`. The collector's `FINOPS_ONLY_RULES` environment variable holds the rule prefixes (default `UNUSED_COMMITMENT`).

**Slack setup:** for the FinOps channel, create an incoming webhook and store it as a version of the secret below. For owner DMs, set up the Slack app bot token as described in the main README (secret `ccm-slack-bot-token-<env>`).

```bash
printf '%s' 'https://hooks.slack.com/services/...' | \
  gcloud secrets versions add ccm-rt-slack-webhook-<env> --project <project> --data-file=-
```

Without a webhook or bot token, alerts are still recorded; `notify_status` shows the outcome per channel, e.g. `slack_dm:NO_TOKEN; slack_channel:NO_WEBHOOK`.

**Tuning query** (alert volume by rule over the last 7 days):

```sql
SELECT rule, COUNT(*) AS alerts, COUNT(DISTINCT alert_key) AS distinct_keys
FROM `<project>.realtime_cost.rt_alert_events`
WHERE detected_at > TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY)
GROUP BY rule ORDER BY alerts DESC;
```

## Caveats: review before relying on results

| ID | Caveat |
| :--- | :--- |
| **R1** | `realtime_matured_hours` (default 12) should match the age at which your export is about 97% complete, and `realtime_settled_hours` (default 48) the age at which net cost is final. Measure both with the Cost Nowcast example's file 00 (or the calibration workbook, P0-2/P0-3). |
| **R2** | Spot / preemptible VMs are counted as on-demand vCPUs, because the metric doesn't expose the provisioning model. RAM uses a learned GiB-per-vCPU ratio, or 4 GiB if that series was never seen in billing. |
| **R3** | Egress classes are inferred from `remote_location_type` / `remote_zone`. Same-zone, Google-internal and unknown destinations are treated as free. `vm_flow` metrics are sampled estimates. Load balancer and Interconnect egress fall under run rate. |
| **R4** | `rt_fallback_prices` holds approximate list prices, used only when billing has no price yet. A free tier makes the learned price 0, so the estimate is 0 too, matching the bill until the tier runs out. SKU wording for inter-region egress varies; check `rt_driver_sku_rules`. |
| **R5** | The 5-minute views expand run-rate SKUs over every window of the last 8 days, so filter on `window_start`. Materialize hourly rollups for long lookbacks. |
| **R6** | The namespace view covers node vCPU/RAM (Standard) and pod requests (Autopilot) only. Cluster fees, boot disks and network stay in the project × SKU view. Autopilot handling hasn't been tested on a live cluster. |
| **A1** | Default alert thresholds are starting points for a large account (for example \$10/hour minimum jump). Tune them after a week of events. |
| **A2** | Baselines come from matured billing hours (≥ `realtime_matured_hours` old). Real-time estimates and billing can differ by a few percent; the absolute \$/hour minimums absorb that. |
| **A3** | The suggested commitment is the average vCPUs / GiB above commitments while the overage lasted. Confirm the usage is persistent, and right-size, before buying. |
| **A4** | The hourly ARIMA model covers the top 500 project × service series by spend that have at least 14 days of history (35-day training window). Training cost grows with series × hours, so check the daily job's slot time. Series with very steady history get very narrow bounds; the \$/hour minimum keeps that from becoming noise. |
| **R8** | Cloud Monitoring keeps reporting a deleted resource for a few minutes, so short-lived or just-deleted resources are over-counted by up to about 15 minutes (sandbox Bigtable: 4.33 vs. 3.91 node-hours billed). |
| **R7** | Spend starting in a SKU with no metric driver (for example a new service) only shows up once its run rate matures, which takes about 12 hours. Rule-based alerts on the accuracy track cover that gap. |
| **R9** | Spend-based commitment pools are matched to their usage by name: the fee SKU description vs. the usage rows' `consumption_model.description` (new spend-based model) or dollar-based credit name (legacy), with words like "Commitment", "CUD", "dollar based" and the term removed. Regional commitments (for example Cloud Run and Cloud SQL: "Cloud SQL Committed Use Discounts - us-west1 - 3 Year", while usage says "Cloud SQL CUD - 3 Year") form one pool per region and match only usage in that region (`match = 'NAME_REGION'`). Each commitment term is its own pool, so a partly idle 1-year commitment isn't hidden by a busy 3-year one; usage they share is split between them in proportion to the fee utilization offsets each absorbed over the last week (`pool_share`), because neither the live metrics nor the hourly billing rows say which commitment covered which usage. The daily settled check uses each fee's own offsets, so it's exact per commitment. Legacy dollar-based commitments keep one pool per name. With a single spend pool, all spend-CUD usage is matched to it. Check `rt_ref_commitment_skus.match` after the first refresh; unmatched pools are skipped by the real-time rule but still covered by the daily settled check. Savings plans with no commitment fee in the export (for example a Gemini Enterprise Flexible Savings Plan) aren't covered. The billing export must include `consumption_model` (standard and detailed exports do). |
| **A5** | `UNUSED_COMMITMENT` is an early warning; `anomaly_detection.vw_cud_utilization_daily` (settled billing) has the exact figures. Projects outside `realtime_metrics_projects` are assumed flat since the reference hour. A commitment that starts or ends within the last ~12 hours only shows up once a matured billing hour includes it. N1 commitments (fee SKUs without a series, "Commitment v1: Cpu in …") are mapped to N1, and C2 ("Compute optimized") commitments to C2; GPU, local SSD and memory-optimized commitments aren't covered. |
