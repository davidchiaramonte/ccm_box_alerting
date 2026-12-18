/* =====================================================================================
   vw_util_bigtable_hourly: one row per Bigtable cluster per hour (Cloud Monitoring)
   -------------------------------------------------------------------------------------
   Plain columns are hourly means; *_max columns are the highest value within the hour.
   CPU and storage utilization are fractions (0.25 = 25%). min/max_node_count and the
   recommended_* columns are only present for autoscaled clusters (the autoscaler's own
   recommendation for CPU and for storage).
   ===================================================================================== */
SELECT
  hour,
  project_id,
  location AS zone,
  parent_id AS instance_id,
  resource_id AS cluster_id,
  ANY_VALUE(IF(metric = 'node_count', JSON_VALUE(attrs, '$.storage_type'), NULL)) AS storage_type,
  MAX(IF(metric = 'node_count', value_mean, NULL)) AS node_count,
  MAX(IF(metric = 'node_count', value_max, NULL)) AS node_count_max,
  MAX(IF(metric = 'autoscaling_min_nodes', value_mean, NULL)) AS min_node_count,
  MAX(IF(metric = 'autoscaling_max_nodes', value_mean, NULL)) AS max_node_count,
  MAX(IF(metric = 'cpu_load', value_mean, NULL)) AS cpu_load,
  MAX(IF(metric = 'cpu_load', value_max, NULL)) AS cpu_load_max,
  MAX(IF(metric = 'cpu_load_hottest_node', value_mean, NULL)) AS cpu_load_hottest_node,
  MAX(IF(metric = 'cpu_load_hottest_node', value_max, NULL)) AS cpu_load_hottest_node_max,
  MAX(IF(metric = 'storage_utilization', value_mean, NULL)) AS storage_utilization,
  MAX(IF(metric = 'storage_utilization', value_max, NULL)) AS storage_utilization_max,
  MAX(IF(metric = 'bytes_used', value_mean, NULL)) AS bytes_used,
  MAX(IF(metric = 'bytes_used', value_max, NULL)) AS bytes_used_max,
  MAX(IF(metric = 'storage_capacity', value_mean, NULL)) AS storage_capacity_bytes,
  MAX(IF(metric = 'per_node_storage_capacity', value_mean, NULL)) AS per_node_storage_capacity_bytes,
  MAX(IF(metric = 'recommended_nodes_cpu', value_mean, NULL)) AS recommended_node_count_for_cpu,
  MAX(IF(metric = 'recommended_nodes_cpu', value_max, NULL)) AS recommended_node_count_for_cpu_max,
  MAX(IF(metric = 'recommended_nodes_storage', value_mean, NULL)) AS recommended_node_count_for_storage,
  MAX(IF(metric = 'recommended_nodes_storage', value_max, NULL)) AS recommended_node_count_for_storage_max,
  COUNT(DISTINCT IF(metric = 'table_bytes_used', sub_id, NULL)) AS table_count
FROM `${dataset}.util_metrics_hourly`
WHERE service = 'bigtable'
GROUP BY hour, project_id, zone, instance_id, cluster_id
