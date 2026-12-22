/* =====================================================================================
   Utilization: default settings (inserts missing rows only; edit values with UPDATE)
   -------------------------------------------------------------------------------------
   Rules read their thresholds from util_settings at query time, so changes take effect
   immediately. Terraform never overwrites a value that already exists.
   Targets follow Google's Bigtable guidance (https://cloud.google.com/bigtable/docs/performance#cpu-usage):
   average CPU at most 70% with single-cluster routing (35% with multi-cluster routing),
   hottest node at most 90% (45%), storage utilization at most 70%. Spanner: high-priority CPU at most
   65% (regional) / 45% (multi-region), 24-hour smoothed CPU at most 90%
   (https://cloud.google.com/spanner/docs/cpu-utilization). Prices are list-price
   fallbacks, used only when the billing export has no usage for the SKU.
   ===================================================================================== */
MERGE `${dataset}.util_settings` AS t
USING (
  SELECT * FROM UNNEST([
    STRUCT('all' AS service, 'window_days' AS setting, CAST(${window_days} AS FLOAT64) AS value,
           'Trailing days of hourly data used by the recommendations' AS description),
    ('all', 'min_hours_observed', 24, 'Resources with fewer hours of data in the window get no recommendation'),
    ('bigtable', 'cpu_target', 0.70, 'Manual clusters: target average CPU (Google guidance, single-cluster routing)'),
    ('bigtable', 'cpu_target_replicated', 0.35, 'Manual clusters in instances with 2+ clusters (Google guidance for multi-cluster routing)'),
    ('bigtable', 'hottest_node_target', 0.90, 'HOT_NODE: hottest-node CPU p95 at or above this (single cluster)'),
    ('bigtable', 'hottest_node_target_replicated', 0.45, 'HOT_NODE threshold in instances with 2+ clusters'),
    ('bigtable', 'hotspot_avg_ratio', 0.50, 'HOT_NODE only when average CPU p95 is below this share of the CPU target (a key hotspot, not a size problem)'),
    ('bigtable', 'storage_target', 0.70, 'Manual clusters: keep storage utilization at or below this share of capacity'),
    ('bigtable', 'min_binding_share', 0.50, 'LOWER_MIN_NODES only when the cluster sat at its minimum for at least this share of hours'),
    ('bigtable', 'at_max_share', 0.05, 'RAISE_MAX_NODES when the cluster sat at its maximum for at least this share of hours'),
    ('bigtable', 'min_monthly_savings', 0, 'Hide COST recommendations below this estimated monthly saving'),
    ('spanner', 'cpu_target', 0.65, 'Manual instances, regional configurations: target high-priority CPU (Google guidance)'),
    ('spanner', 'cpu_target_multi_region', 0.45, 'Manual instances, multi-region configurations: target high-priority CPU (Google guidance)'),
    ('spanner', 'smoothed_cpu_target', 0.90, 'Target 24-hour smoothed CPU (Google guidance)'),
    ('spanner', 'storage_target', 0.75, 'Keep storage at or below this share of the per-processing-unit limit'),
    ('spanner', 'min_binding_share', 0.50, 'LOWER_MIN_PROCESSING_UNITS only when the instance sat at its minimum for at least this share of hours'),
    ('spanner', 'at_max_share', 0.05, 'RAISE_MAX_PROCESSING_UNITS when the instance sat at its maximum for at least this share of hours'),
    ('spanner', 'min_monthly_savings', 0, 'Hide COST recommendations below this estimated monthly saving'),
    ('pubsub', 'backlog_age_hours', 24, 'LARGE_BACKLOG: oldest unacknowledged message at least this old (95th percentile)'),
    ('pubsub', 'retained_min_gib', 1, 'RETAINED_ACKED_BYTES: at least this many GiB of acknowledged messages retained'),
    ('pubsub', 'storage_price_gib_month', 0.27, 'List price per GiB-month of message storage (fallback when the export has none)'),
    ('pubsub', 'min_monthly_savings', 0, 'Hide COST recommendations below this estimated monthly saving'),
    ('storage', 'min_standard_gib', 100, 'COLDER_CLASS_CANDIDATE: at least this many GiB in Standard'),
    ('storage', 'max_read_ratio', 0.10, 'COLDER_CLASS_CANDIDATE: GiB read per month at most this share of the GiB stored'),
    ('storage', 'nearline_price_ratio', 0.5, 'Nearline storage price as a share of Standard (savings estimate)'),
    ('storage', 'retrieval_per_gib', 0.01, 'Nearline retrieval price per GiB read (savings estimate)'),
    ('storage', 'min_monthly_savings', 0, 'Hide COST recommendations below this estimated monthly saving'),
    ('logging', 'min_gib_month', 10, 'EXCLUSION_CANDIDATE: at least this many GiB per month below keep_min_severity'),
    ('logging', 'top_n', 5, 'EXCLUSION_CANDIDATE: at most this many logs / GKE namespaces per project'),
    ('logging', 'keep_min_severity', 300, 'EXCLUSION_CANDIDATE: severities below this are low value (100 DEBUG, 200 INFO, 300 NOTICE, 400 WARNING)'),
    ('logging', 'ingest_price_gib', 0.50, 'List ingestion price per GiB (fallback when the export has no paid ingestion)'),
    ('logging', 'retention_price_gib_month', 0.01, 'List retention price per GiB-month past 30 days (fallback)'),
    ('logging', 'min_monthly_savings', 0, 'Hide COST recommendations below this estimated monthly saving'),
    ('networking', 'inter_zone_min_monthly', 100, 'INTER_ZONE_HOTSPOT: projects with at least this much inter-zone data transfer cost per month'),
    ('gke', 'fill_target', 0.70, 'GKE_NODEPOOL_OVERPROVISIONED: target share of allocatable CPU / memory requested by pods (95th percentile)'),
    ('gke', 'min_nodes', 1, 'GKE_NODEPOOL_OVERPROVISIONED: never recommend fewer nodes than this per pool'),
    ('gke', 'min_monthly_savings', 0, 'Hide COST recommendations below this estimated monthly saving'),
    ('dataflow', 'utilization_target', 0.60, 'UNDERUTILIZED_WORKERS: target worker utilization (CPU); fires when the 95th percentile is below it'),
    ('dataflow', 'min_vcpus', 1, 'UNDERUTILIZED_WORKERS: never recommend fewer vCPUs than this per job'),
    ('dataflow', 'max_system_lag_s', 60, 'UNDERUTILIZED_WORKERS: skip streaming jobs whose system lag p95 is above this (seconds)'),
    ('dataflow', 'worker_price_vcpu_hour', 0.08, 'List worker price per vCPU-hour incl. memory (fallback before billing data exists)'),
    ('dataflow', 'min_monthly_savings', 0, 'Hide COST recommendations below this estimated monthly saving')
  ])
) AS s
ON t.service = s.service AND t.setting = s.setting
WHEN NOT MATCHED THEN
  INSERT (service, setting, value, description, updated_at)
  VALUES (s.service, s.setting, s.value, s.description, CURRENT_TIMESTAMP());
