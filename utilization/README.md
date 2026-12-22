# Utilization and right-sizing (optional)

Tracks **how much of each resource is actually used** and turns that into **right-sizing
recommendations with estimated savings**, as BigQuery views for dashboards (for example Tableau
or Looker Studio). It is the same idea as a "Bigtable utilization + recommended nodes"
dashboard, extended to more services.

It is **off by default**. Turn it on with `enable_utilization = true`. `utilization_services` lists
the services to collect and size (default: all of them):

| Service | Source | Dashboard view | Rules |
| :--- | :--- | :--- | :--- |
| `bigtable` | Cloud Monitoring + billing | `vw_util_bigtable_daily` (+ `_hourly`) | `LOWER_MIN_NODES`, `RAISE_MAX_NODES`, `RESIZE_NODES`, `HOT_NODE` |
| `spanner` | Cloud Monitoring + billing | `vw_util_spanner_daily` | `RESIZE_PROCESSING_UNITS`, `LOWER_MIN_PROCESSING_UNITS`, `RAISE_MAX_PROCESSING_UNITS` |
| `pubsub` | Cloud Monitoring + billing | `vw_util_pubsub_daily` | `UNUSED_SUBSCRIPTION`, `UNUSED_TOPIC`, `LARGE_BACKLOG`, `RETAINED_ACKED_BYTES` |
| `storage` | Cloud Monitoring + billing | `vw_util_storage_daily` | `COLDER_CLASS_CANDIDATE` |
| `logging` | Cloud Monitoring + billing | `vw_util_logging_daily` | `EXCLUSION_CANDIDATE`, `LONG_RETENTION` |
| `networking` | Billing only | `vw_util_networking_daily` | `INTER_ZONE_HOTSPOT` |

Every service's rules also land in **`vw_util_recommendations`** (one shape for all services).

## How it works

```
Cloud Scheduler (hourly, :20) -> Cloud Run job "ccm-util-collector-<env>" (same image as the real-time collector, MODE=utilization)
     Cloud Monitoring timeSeries, 1-hour aligned (mean / max / sum)  ->  BigQuery util_metrics_hourly
Scheduled query (daily): util_metrics_hourly -> util_metrics_daily (rollup)
                         detailed billing export -> util_resource_cost_daily (per-resource cost)
Views: vw_util_projects (environment, owner)
       vw_util_<service>_daily (dashboards)
       vw_util_<service>_recommendations -> vw_util_recommendations (all services)
```

**Collector** (`realtime_cost/collector/main.py`, `MODE=utilization`)
- Reads each metric with 1-hour alignment: the hourly mean (`ALIGN_MEAN`) and, where it matters, the hourly maximum (`ALIGN_MAX`) for gauges; the hourly total (`ALIGN_SUM`, column `value_sum`) for counts and bytes (requests, messages, log bytes). Percentiles (p95) are computed across hours in BigQuery. Metrics reported per database, per log or per storage class are summed to the level the rules need (for example Spanner CPU per instance).
- The **first run backfills** `utilization_backfill_days` (default 42: Cloud Monitoring keeps full-resolution data for 6 weeks), so recommendations work from day one; a service added later gets its own backfill. Later runs continue from the newest stored hour and re-read the last 3 hours for late points.
- Loads through a per-run staging table and replaces the hours it read in one transaction, so re-runs never duplicate rows. One failing metric is logged; the others still load. A run stops after 25 minutes and the next run continues where it stopped.
- Shares the real-time collector's image and service account (`gsvc-ccm-rt-collector-<env>`), but runs as its own job and schedule, so utilization works with real-time cost on or off.

**Cost** comes from the **detailed (resource-level) billing export**: daily cost per resource and SKU, net cost = cost + all credits except promotions (the CCM toolkit's definition). Savings use the resource's own **effective net unit price** (for Bigtable: net node cost ÷ node-hours; Spanner: net compute cost ÷ processing-unit-hours), so negotiated discounts and CUDs are reflected. With `networking` enabled, the network SKUs of Compute Engine and Cloud Storage (data transfer, egress, load balancing, NAT, IP addresses) are attributed to `networking`, not to the service that emitted them. When a service is added, the next daily refresh rebuilds the full cost window once.

## Bigtable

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

CPU targets follow [Google's Bigtable guidance](https://cloud.google.com/bigtable/docs/performance#cpu-usage): 70% average and 90% hottest node with single-cluster routing, **35% / 45% when the instance has 2+ clusters** (multi-cluster routing assumed); storage at most 70%.

## Spanner

| Metric (Cloud Monitoring) | Stored as |
| :--- | :--- |
| `instance/processing_units` | `processing_units` (mean, max) |
| `instance/autoscaling/min_processing_units`, `max_processing_units`, `high_priority_cpu_utilization_target`, `storage_utilization_target` | managed-autoscaler limits and targets (autoscaled instances only) |
| `instance/cpu/utilization_by_priority` (priority = high), `instance/cpu/utilization`, `instance/cpu/smoothed_utilization` | `cpu_high_priority`, `cpu_total`, `cpu_smoothed` (summed over databases; mean, max) |
| `instance/storage/used_bytes`, `instance/storage/limit_bytes_per_processing_unit` | `storage_used` (mean, max), `storage_limit_per_pu` |

Processing units (PU) needed in an hour = the largest of: high-priority CPU × PU ÷ CPU target, 24-hour smoothed CPU × PU ÷ 90%, peak storage ÷ (storage limit per PU × storage target), and 100. Sizes are rounded up to valid values (multiples of 100 below 1,000 PU, of 1,000 above). CPU targets follow [Google's guidance](https://cloud.google.com/spanner/docs/cpu-utilization): high-priority CPU at most **65%** for regional and **45%** for multi-region configurations; with managed autoscaling the instance's own targets are used.

| Rule | When | Recommended value | Savings |
| :--- | :--- | :--- | :--- |
| `RESIZE_PROCESSING_UNITS` (COST or PERFORMANCE) | Manual instance; size differs from the 95th percentile of the hourly need | That size | (current − recommended) × 730 PU-hours × net price per PU-hour |
| `LOWER_MIN_PROCESSING_UNITS` (COST) | Autoscaled; at its minimum ≥ 50% of hours while it needed less | Lower minimum | PU-hours the autoscaler would have released, hour by hour |
| `RAISE_MAX_PROCESSING_UNITS` (PERFORMANCE) | Autoscaled; at its maximum ≥ 5% of hours while it needed more | Higher maximum | Negative (extra PU-hours) |

## Pub/Sub

| Metric (Cloud Monitoring) | Stored as |
| :--- | :--- |
| `subscription/num_undelivered_messages`, `oldest_unacked_message_age`, `backlog_bytes`, `retained_acked_bytes` | backlog gauges per subscription (mean, max) |
| `subscription/ack_message_count`, `sent_message_count` | `sub_acks`, `sub_sent` (hourly totals) |
| `topic/send_request_count`, `topic/byte_cost`, `topic/retained_bytes` | publish requests and bytes (totals), retained bytes (mean, max) |

| Rule | When | Savings |
| :--- | :--- | :--- |
| `UNUSED_SUBSCRIPTION` (COST, or HYGIENE when it costs nothing) | No message delivered or acknowledged in the window | Its monthly net cost (backlog storage, delivery) |
| `UNUSED_TOPIC` (COST / HYGIENE) | No publish request in the window (topics with message retention; see U9) | Its monthly net cost |
| `LARGE_BACKLOG` (PERFORMANCE) | In use, but the oldest unacknowledged message is older than `backlog_age_hours` (24) at the 95th percentile | None |
| `RETAINED_ACKED_BYTES` (COST) | Keeps ≥ `retained_min_gib` (1) of acknowledged messages (`retain_acked_messages`) | Retained GiB × the account's net storage price per GiB-month (from the export when it billed at least 1 GiB-month in 90 days, else `storage_price_gib_month`) |

## Cloud Storage

| Metric (Cloud Monitoring) | Stored as |
| :--- | :--- |
| `storage/v2/total_bytes` | `bucket_bytes` per storage class and object type (live, noncurrent, soft-deleted) |
| `storage/v2/total_count` | `bucket_objects` |
| `network/sent_bytes_count`, `api/request_count` | bytes read out and requests (hourly totals) |

| Rule | When | Savings |
| :--- | :--- | :--- |
| `COLDER_CLASS_CANDIDATE` (COST) | ≥ `min_standard_gib` (100) in Standard, nothing in Nearline / Coldline / Archive yet, and reads per month ≤ `max_read_ratio` (10%) of the size | Standard GiB × the bucket's net Standard price × (1 − `nearline_price_ratio`) − GiB read per month × `retrieval_per_gib`. Suggests Autoclass (no retrieval fees) or Nearline |

## Cloud Logging

| Metric (Cloud Monitoring) | Stored as |
| :--- | :--- |
| `byte_count` per log name × severity × monitored resource type | `log_bytes` (hourly totals) |
| `byte_count` for `k8s_container`, per cluster × namespace × severity | `k8s_log_bytes` (GKE container logs are all named stdout / stderr) |
| `billing/log_bucket_bytes_ingested`, `billing/bytes_stored` per log bucket | ingested bytes (totals), bytes retained past 30 days (mean) |

| Rule | When | Savings |
| :--- | :--- | :--- |
| `EXCLUSION_CANDIDATE` (COST, or HYGIENE when within the free allotment) | Per project, the `top_n` (5) logs and GKE namespaces by volume below `keep_min_severity` (300 = NOTICE, so DEFAULT, DEBUG and INFO), each with ≥ `min_gib_month` (10) of it. Includes a ready-to-use exclusion filter in `details` | Low-severity GiB/month × the project's net ingestion price per GiB, at most the project's monthly ingestion cost |
| `LONG_RETENTION` (COST) | A log bucket (not `_Required`) keeps logs past the default 30 days | The bucket's monthly retention cost, else GiB retained × `retention_price_gib_month` |

Ingestion price per project = the net price of its paid ingestion over 90 days (the first 50 GiB per project per month are free), 0 if it stayed within the free allotment, else the account average, else `ingest_price_gib` (0.50).

## Networking (billing only)

`vw_util_networking_daily` classifies every network SKU by its description into `egress_class`: `INTRA_ZONE`, `INTER_ZONE`, `INTER_REGION`, `INTERNET`, `GOOGLE_SERVICES`, `HYBRID` (Interconnect, VPN, peering), `STORAGE_REPLICATION`, `STORAGE_MULTI_REGION`, `INGRESS`, `LOAD_BALANCING`, `NAT`, `CLOUD_ARMOR`, `PSC`, `CDN`, `IP_ADDRESS`, `NETWORK_SERVICES`, `OTHER_DATA_TRANSFER`, `OTHER`. Rows carry the VM, bucket or forwarding rule from `resource.global_name` where the export has one.

| Rule | When | Savings |
| :--- | :--- | :--- |
| `INTER_ZONE_HOTSPOT` (REVIEW) | A project's inter-zone data transfer costs ≥ `inter_zone_min_monthly` (100) per month; lists the 3 most expensive resources | None (architectural: keep chatty services in one zone, topology-aware routing, same-zone replicas) |

## Settings

All thresholds are rows in **`util_settings`** (edit with `UPDATE`; Terraform only inserts missing rows). Shared: `window_days` (30) and `min_hours_observed` (24, resources with less data get no recommendation). `min_monthly_savings` per service hides small COST rows.

```sql
UPDATE `<project>.utilization.util_settings` SET value = 0.6, updated_at = CURRENT_TIMESTAMP()
WHERE service = 'bigtable' AND setting = 'cpu_target';
```

## Outputs (dataset `utilization_dataset_id`, default `utilization`)

| Object | Grain | Use |
| :--- | :--- | :--- |
| `vw_util_recommendations` | Resource × rule | **All services, one shape** for dashboards: `service`, `source` (`MONITORING`, `BILLING`; `RECOMMENDER` in a later phase), `project_id`, `environment`, `owner_email`, `resource_label`, `rule`, `category` (`COST`, `PERFORMANCE`, `HYGIENE`, `REVIEW`), `current_value` → `recommended_value` (`unit`), `utilization_summary`, `est_monthly_savings` (negative = extra cost), `current_monthly_cost`, `unit_price`, `price_basis`, `cud_covered`, `details` |
| `vw_util_bigtable_daily` | Day × cluster | **Bigtable dashboard view.** Column names follow the common Monitoring-API layout (`ds`, `node_count`, `min_node_count`, `max_node_count`, `cpu_load`, `cpu_load_hottest_node_high_granularity`, `storage_utilization`, `recommended_node_count_for_cpu` / `_for_storage`) as daily averages, plus `*_p95` / `*_max`, `bytes_used_tb`, `capacity_tb`, `table_count`, `is_autoscaling_enabled`, `environment`, owner, and daily net cost (node / storage / other) with `node_hour_net_price` |
| `vw_util_bigtable_hourly` | Hour × cluster | Hourly detail (mean and max) |
| `vw_util_spanner_daily` | Day × instance | Processing units (and autoscaler limits and targets), high-priority CPU (mean, p95, max), total CPU, peak 24-hour smoothed CPU, storage used, limit and utilization, daily net compute / storage / other cost and `pu_hour_net_price` |
| `vw_util_pubsub_daily` | Day × subscription or topic | Messages delivered / acknowledged, backlog (messages, bytes, oldest unacked hours), retained bytes; publish requests and bytes per topic; net cost |
| `vw_util_storage_daily` | Day × bucket | GiB per class (Standard, Nearline, Coldline, Archive), noncurrent and soft-deleted GiB, objects, GiB read, requests, read ratio, net storage and operations cost |
| `vw_util_logging_daily` | Day × log, GKE namespace or log bucket | GiB per severity per log / namespace (`source_type`); per bucket GiB ingested, GiB retained past 30 days, ingestion and retention net cost |
| `vw_util_networking_daily` | Day × SKU × resource | Network cost by `egress_class`, GiB, resource |
| `util_metrics_hourly` / `util_metrics_daily` | Hour / day × resource × metric | Raw storage (hourly kept `utilization_hourly_ttl_days`, default 400; daily kept indefinitely) |
| `util_resource_cost_daily` | Day × resource × SKU | Per-resource cost from the detailed export |

`environment` = the project label `utilization_environment_label_key` (default `env`) from the billing export, else the first matching `utilization_environment_patterns` regex on the project ID (defaults: `dev`/`test`/`sandbox`, `prod`/`prd`, `stg`/`staging`), else `unknown`.

## Enable

```hcl
enable_utilization              = true
utilization_services            = ["bigtable", "spanner", "pubsub", "storage", "logging", "networking"]   # default
utilization_metrics_projects    = ["<metrics-scope-project>"]   # empty = realtime_metrics_projects, else this project
raw_billing_detailed_table_name = ""                            # empty = gcp_billing_export_resource_v1_<same id>
```

**Permissions** (granted by Terraform when it can; otherwise grant them yourself):
- `roles/monitoring.viewer` for `gsvc-ccm-rt-collector-<env>` on the metrics-scope project (or each project it reads). A metrics scope covers every project added to it, so one grant is enough. It covers every service above; no service-specific roles are needed.
- `roles/bigquery.dataViewer` for `gsvc-ccm-scheduler-<env>` on the billing export dataset (the daily refresh reads the detailed export).
- Dashboard users (or the Tableau service account) need `roles/bigquery.dataViewer` on the `utilization` dataset and read access to the owner mapping table (`anomaly_detection.project_owner_mapping` by default), or authorize the views on it.

**Acceptance check against an existing Bigtable metrics table:** `utilization/acceptance_compare_bigtable.sql` compares the daily averages (nodes, CPU, hottest node, storage, autoscaler recommendations) per cluster over the last complete week and lists any cluster outside a 2-percentage-point tolerance.

## Caveats

| ID | Caveat |
| :--- | :--- |
| U1 | **No within-hour percentiles.** Cloud Monitoring's percentile aligners only work on distribution metrics, so the collector stores the hourly mean and maximum, and p95 is taken across hours. Short spikes show in the `*_max` columns. |
| U2 | **Multi-cluster routing is assumed** for Bigtable instances with 2+ clusters (35% CPU target). If an instance uses single-cluster routing per app profile, raise `cpu_target_replicated` or treat its `RESIZE_NODES` rows with care. App-profile routing isn't visible in Cloud Monitoring. |
| U3 | **Bigtable cost per cluster** is matched by project, instance and zone (the detailed export bills Bigtable per instance and zone; an instance has at most one cluster per zone). Clusters without cost rows yet get a regional, then overall, average net node-hour price (`price_basis`). Spanner works the same way per instance. |
| U4 | **Savings on CUD-covered usage** (`cud_covered = TRUE`) only show up on the bill once commitments are reduced or reused. |
| U5 | **Day boundaries** follow `time_zone`; the hourly table is in UTC. A metrics table built on UTC days can differ slightly per day; compare weekly totals. |
| U6 | **Cloud Monitoring API usage**: one read per metric and aggregation per run (all six services: about 56 per hour per metrics project), plus the 6-week backfill once per service. This is far below the default quota; reads beyond the free allotment are billed by the number of time series returned, which grows with the number of subscriptions, buckets and logs. |
| U7 | The daily refresh scans a few days of the detailed export per run (the first run, and the first run after a service is added, scans `utilization_window_days` + 5 days). With on-demand pricing that is billed by bytes; with reservations it uses slots. |
| U8 | **Per-node storage capacity comes from Bigtable's own metric** (`disk/per_node_storage_capacity`), so storage sizing follows whatever limit Bigtable applies to each cluster. In December 2026 new SSD clusters reported 32 TiB (35.18 TB) per node, while older data implied 5 TB per node. A dashboard that hard-codes 5 TB per node will show a different `capacity_tb`; `storage_utilization` comes straight from the metric and matches. |
| U9 | **Pub/Sub activity counts have no data when idle.** Delivered, acknowledged and publish counts only report while there is traffic, so "no data" is read as zero. A subscription is in scope when its backlog gauge reports, which Pub/Sub does for idle subscriptions too. A topic reports a gauge only with topic message retention on, so `UNUSED_TOPIC` covers those topics; an idle topic without retention reports nothing to Cloud Monitoring (it costs nothing, and its subscriptions show up as `UNUSED_SUBSCRIPTION`). Resources deleted during the window drop out. |
| U10 | **Spanner managed autoscaling** (`LOWER_MIN_PROCESSING_UNITS`, `RAISE_MAX_PROCESSING_UNITS`) was tested with synthetic data; the manual path was tested on a live instance. Spanner cost per instance needs about a day of billing data; until then savings use the region's or the account's average price, or are empty. Instance-level Spanner metrics report the location `global`, so `location` is taken from the instance configuration (`regional-us-central1` → `us-central1`; multi-region configurations keep their name). |
| U11 | **Cloud Storage reads are approximated** by bytes sent from the bucket (includes reads by other Google Cloud services and replication). Minimum storage durations (Nearline 30 days) and early-deletion fees are not modeled; Autoclass avoids both. Buckets already holding colder classes (for example with Autoclass) are skipped. |
| U12 | **Cloud Logging volumes**: `byte_count` counts each stored entry once, but ingestion is billed per log bucket, so entries routed to two buckets cost twice. Logs of the free `_Required` bucket (Admin Activity, System Event, Access Transparency) are skipped by the rules. Cloud Monitoring can't filter out one resource type, so GKE container logs are read twice and the views keep only the per-namespace copy. `EXCLUSION_CANDIDATE` savings are per row and not additive. |
| U13 | **Network SKUs are classified by description** (regular expressions); a new SKU name may land in `OTHER_DATA_TRANSFER` or `OTHER`. With `networking` enabled, Cloud Storage egress is no longer part of `vw_util_storage_daily`'s cost. Some network SKUs (load balancer minimums, NAT data processing) carry no resource name. |
