# Utilization and right-sizing (optional)

Tracks **how much of each resource is actually used** and turns that into **right-sizing
recommendations with estimated savings**, as BigQuery views for dashboards (for example Tableau
or Looker Studio). It is the same idea as a "Bigtable utilization + recommended nodes"
dashboard, extended to more services over time.

It is **off by default**. Turn it on with `enable_utilization = true`. Phase 1 covers
**Bigtable**; `utilization_services` lists the services to collect and size.

## How it works

```
Cloud Scheduler (hourly, :20) -> Cloud Run job "ccm-util-collector-<env>" (same image as the real-time collector, MODE=utilization)
     Cloud Monitoring timeSeries, 1-hour aligned, mean + max per resource  ->  BigQuery util_metrics_hourly
Scheduled query (daily): util_metrics_hourly -> util_metrics_daily (rollup)
                         detailed billing export -> util_resource_cost_daily (per-resource cost)
Views: vw_util_projects (environment, owner)
       vw_util_bigtable_hourly -> vw_util_bigtable_daily (dashboard)
                               -> vw_util_bigtable_recommendations -> vw_util_recommendations (all services)
```

**Collector** (`realtime_cost/collector/main.py`, `MODE=utilization`)
- Reads each metric per resource with 1-hour alignment, as the hourly mean (`ALIGN_MEAN`) and, where it matters, the hourly maximum (`ALIGN_MAX`). Percentiles (p95) are computed across hours in BigQuery.
- The **first run backfills** `utilization_backfill_days` (default 42: Cloud Monitoring keeps full-resolution data for 6 weeks), so recommendations work from day one. Later runs continue from the newest stored hour and re-read the last 3 hours for late points.
- Loads through a per-run staging table and replaces the hours it read in one transaction, so re-runs never duplicate rows. One failing metric is logged; the others still load.
- Shares the real-time collector's image and service account (`gsvc-ccm-rt-collector-<env>`), but runs as its own job and schedule, so utilization works with real-time cost on or off.

**Cost** comes from the **detailed (resource-level) billing export**: daily cost per resource and SKU, net cost = cost + all credits except promotions (the CCM toolkit's definition). Savings use the resource's own **effective net unit price** (for Bigtable: net node cost ÷ node-hours), so negotiated discounts and CUDs are reflected.

## Bigtable (phase 1)

| Metric (Cloud Monitoring) | Stored as |
| :--- | :--- |
| `cluster/node_count` | `node_count` (mean, max) |
| `cluster/cpu_load` | `cpu_load` (mean, max) |
| `cluster/cpu_load_hottest_node_high_granularity` | `cpu_load_hottest_node` (mean, max) |
| `cluster/storage_utilization` | `storage_utilization` (mean, max) |
| `disk/bytes_used`, `disk/storage_capacity`, `disk/per_node_storage_capacity` | bytes used (mean, max), capacity |
| `cluster/autoscaling/min_node_count`, `max_node_count` | autoscaling limits (autoscaled clusters only) |
| `cluster/autoscaling/recommended_node_count_for_cpu`, `_for_storage` | the autoscaler's own recommendation (mean, max) |
| `table/bytes_used` | per-table storage (table count) |

**Rules** (`vw_util_bigtable_recommendations`, window = `window_days` of hourly data, default 30):

| Rule | When | Recommended value | Savings |
| :--- | :--- | :--- | :--- |
| `LOWER_MIN_NODES` (COST) | Autoscaled; at its minimum ≥ 50% of hours while the autoscaler recommended fewer nodes | Minimum = 95th percentile of max(recommended for CPU, for storage) | Node-hours the autoscaler would have released, hour by hour |
| `RAISE_MAX_NODES` (PERFORMANCE) | Autoscaled; at its maximum ≥ 5% of hours while the autoscaler wanted more | Maximum = highest recommendation | Negative (extra node-hours) |
| `RESIZE_NODES` (COST or PERFORMANCE) | Manual scaling; size differs from what CPU and storage need | max(CPU p95 node-equivalents ÷ CPU target, peak bytes ÷ (per-node capacity × storage target), 1) | (current − recommended) × 730 node-hours |
| `HOT_NODE` (PERFORMANCE) | Hottest-node CPU p95 ≥ target while average CPU p95 is low | Row-key / hot-tablet review, not more nodes | None |

CPU targets follow [Google's Bigtable guidance](https://cloud.google.com/bigtable/docs/performance#cpu-usage): 70% average and 90% hottest node with single-cluster routing, **35% / 45% when the instance has 2+ clusters** (multi-cluster routing assumed); storage at most 70%. All thresholds are rows in **`util_settings`** (edit with `UPDATE`; Terraform only inserts missing rows):

```sql
UPDATE `<project>.utilization.util_settings` SET value = 0.6, updated_at = CURRENT_TIMESTAMP()
WHERE service = 'bigtable' AND setting = 'cpu_target';
```

## Outputs (dataset `utilization_dataset_id`, default `utilization`)

| Object | Grain | Use |
| :--- | :--- | :--- |
| `vw_util_recommendations` | Resource × rule | **All services, one shape** for dashboards: `service`, `source` (`MONITORING`; `RECOMMENDER` in a later phase), `project_id`, `environment`, `owner_email`, `resource_label`, `rule`, `category`, `current_value` → `recommended_value` (`unit`), `utilization_summary`, `est_monthly_savings` (negative = extra cost), `current_monthly_cost`, `unit_price`, `cud_covered`, `details` |
| `vw_util_bigtable_daily` | Day × cluster | **Bigtable dashboard view.** Column names follow the common Monitoring-API layout (`ds`, `node_count`, `min_node_count`, `max_node_count`, `cpu_load`, `cpu_load_hottest_node_high_granularity`, `storage_utilization`, `recommended_node_count_for_cpu` / `_for_storage`) as daily averages, plus `*_p95` / `*_max`, `bytes_used_tb`, `capacity_tb`, `table_count`, `is_autoscaling_enabled`, `environment`, owner, and daily net cost (node / storage / other) with `node_hour_net_price` |
| `vw_util_bigtable_hourly` | Hour × cluster | Hourly detail (mean and max) |
| `util_metrics_hourly` / `util_metrics_daily` | Hour / day × resource × metric | Raw storage (hourly kept `utilization_hourly_ttl_days`, default 400; daily kept indefinitely) |
| `util_resource_cost_daily` | Day × resource × SKU | Per-resource cost from the detailed export |

`environment` = the project label `utilization_environment_label_key` (default `env`) from the billing export, else the first matching `utilization_environment_patterns` regex on the project ID (defaults: `dev`/`test`/`sandbox`, `prod`/`prd`, `stg`/`staging`), else `unknown`.

## Enable

```hcl
enable_utilization              = true
utilization_services            = ["bigtable"]
utilization_metrics_projects    = ["<metrics-scope-project>"]   # empty = realtime_metrics_projects, else this project
raw_billing_detailed_table_name = ""                            # empty = gcp_billing_export_resource_v1_<same id>
```

**Permissions** (granted by Terraform when it can; otherwise grant them yourself):
- `roles/monitoring.viewer` for `gsvc-ccm-rt-collector-<env>` on the metrics-scope project (or each project it reads). A metrics scope covers every project added to it, so one grant is enough.
- `roles/bigquery.dataViewer` for `gsvc-ccm-scheduler-<env>` on the billing export dataset (the daily refresh reads the detailed export).
- Dashboard users (or the Tableau service account) need `roles/bigquery.dataViewer` on the `utilization` dataset and read access to the owner mapping table (`anomaly_detection.project_owner_mapping` by default), or authorize the views on it.

**Acceptance check against an existing Bigtable metrics table:** `utilization/acceptance_compare_bigtable.sql` compares the daily averages (nodes, CPU, hottest node, storage, autoscaler recommendations) per cluster over the last complete week and lists any cluster outside a 2-percentage-point tolerance.

## Caveats

| ID | Caveat |
| :--- | :--- |
| U1 | **No within-hour percentiles.** Cloud Monitoring's percentile aligners only work on distribution metrics, so the collector stores the hourly mean and maximum, and p95 is taken across hours. Short spikes show in the `*_max` columns. |
| U2 | **Multi-cluster routing is assumed** for instances with 2+ clusters (35% CPU target). If an instance uses single-cluster routing per app profile, raise `cpu_target_replicated` or treat its `RESIZE_NODES` rows with care. App-profile routing isn't visible in Cloud Monitoring. |
| U3 | **Bigtable cost per cluster** is matched by project, instance and zone (the detailed export bills Bigtable per instance and zone; an instance has at most one cluster per zone). Clusters without cost rows yet get a regional, then overall, average net node-hour price (`price_basis`). |
| U4 | **Savings on CUD-covered usage** (`cud_covered = TRUE`) only show up on the bill once commitments are reduced or reused. |
| U5 | **Day boundaries** follow `time_zone`; the hourly table is in UTC. A metrics table built on UTC days can differ slightly per day; compare weekly totals. |
| U6 | **Cloud Monitoring API usage**: one read per metric and aggregation per run (Bigtable: 19 per hour), plus the 6-week backfill once. This is far below the default quota; reads beyond the free allotment are billed. |
| U7 | The daily refresh scans a few days of the detailed export per run (the first run scans `utilization_window_days` + 5 days). With on-demand pricing that is billed by bytes; with reservations it uses slots. |
| U8 | **Per-node storage capacity comes from Bigtable's own metric** (`disk/per_node_storage_capacity`), so storage sizing follows whatever limit Bigtable applies to each cluster. In December 2026 new SSD clusters reported 32 TiB (35.18 TB) per node, while older data implied 5 TB per node. A dashboard that hard-codes 5 TB per node will show a different `capacity_tb`; `storage_utilization` comes straight from the metric and matches. |
