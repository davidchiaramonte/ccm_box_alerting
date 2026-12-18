/* =====================================================================================
   Utilization: default settings (inserts missing rows only; edit values with UPDATE)
   -------------------------------------------------------------------------------------
   Rules read their thresholds from util_settings at query time, so changes take effect
   immediately. Terraform never overwrites a value that already exists.
   Targets follow Google's Bigtable guidance (https://cloud.google.com/bigtable/docs/performance#cpu-usage):
   average CPU at most 70% with single-cluster routing (35% with multi-cluster routing),
   hottest node at most 90% (45%), storage utilization at most 70%.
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
    ('bigtable', 'min_monthly_savings', 0, 'Hide COST recommendations below this estimated monthly saving')
  ])
) AS s
ON t.service = s.service AND t.setting = s.setting
WHEN NOT MATCHED THEN
  INSERT (service, setting, value, description, updated_at)
  VALUES (s.service, s.setting, s.value, s.description, CURRENT_TIMESTAMP());
