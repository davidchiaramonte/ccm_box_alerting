/* =====================================================================================
   vw_util_bigtable_daily: one row per Bigtable cluster per day, for dashboards (Tableau)
   -------------------------------------------------------------------------------------
   Column names follow the common "Bigtable metrics from the Monitoring API" layout (ds,
   node_count, min_node_count, max_node_count, cpu_load, cpu_load_hottest_node_high_granularity,
   storage_utilization, recommended_node_count_for_cpu / _for_storage), so an existing dashboard
   can be repointed. Those columns are DAILY AVERAGES (average of the hourly means). Extras:
     *_p95 / *_max   95th percentile of the hourly means within the day / highest hourly maximum.
                     Across a date range, a dashboard's "95th percentile" of cpu_load = p95 of
                     daily averages (what most existing dashboards show).
     bytes_used_tb, capacity_tb (decimal TB), table_count, hours_observed (24 = complete day)
     cost: net cost (all credits except promotions) per cluster from the detailed export:
           node (capacity), storage, other; node_hour_net_price = node net cost / node-hours.
   Usage days are in ${time_zone}.
   ===================================================================================== */
WITH d AS (
  SELECT
    usage_date AS ds, project_id, location AS zone, parent_id AS instance_id, resource_id AS cluster_id,
    ANY_VALUE(IF(metric = 'node_count', JSON_VALUE(attrs, '$.storage_type'), NULL)) AS storage_type,
    MAX(IF(metric = 'node_count', value_mean, NULL)) AS node_count,
    MAX(IF(metric = 'node_count', value_max, NULL)) AS node_count_max,
    MAX(IF(metric = 'autoscaling_min_nodes', value_mean, NULL)) AS min_node_count,
    MAX(IF(metric = 'autoscaling_max_nodes', value_mean, NULL)) AS max_node_count,
    MAX(IF(metric = 'cpu_load', value_mean, NULL)) AS cpu_load,
    MAX(IF(metric = 'cpu_load', value_p95, NULL)) AS cpu_load_p95,
    MAX(IF(metric = 'cpu_load', value_max, NULL)) AS cpu_load_max,
    MAX(IF(metric = 'cpu_load_hottest_node', value_mean, NULL)) AS cpu_load_hottest_node_high_granularity,
    MAX(IF(metric = 'cpu_load_hottest_node', value_p95, NULL)) AS cpu_load_hottest_node_p95,
    MAX(IF(metric = 'cpu_load_hottest_node', value_max, NULL)) AS cpu_load_hottest_node_max,
    MAX(IF(metric = 'storage_utilization', value_mean, NULL)) AS storage_utilization,
    MAX(IF(metric = 'storage_utilization', value_p95, NULL)) AS storage_utilization_p95,
    MAX(IF(metric = 'storage_utilization', value_max, NULL)) AS storage_utilization_max,
    MAX(IF(metric = 'recommended_nodes_cpu', value_mean, NULL)) AS recommended_node_count_for_cpu,
    MAX(IF(metric = 'recommended_nodes_storage', value_mean, NULL)) AS recommended_node_count_for_storage,
    MAX(IF(metric = 'bytes_used', value_mean, NULL)) / 1e12 AS bytes_used_tb,
    MAX(IF(metric = 'storage_capacity', value_mean, NULL)) / 1e12 AS capacity_tb,
    COUNT(DISTINCT IF(metric = 'table_bytes_used', sub_id, NULL)) AS table_count,
    MAX(IF(metric = 'node_count', hours, NULL)) AS hours_observed
  FROM `${dataset}.util_metrics_daily`
  WHERE service = 'bigtable'
  GROUP BY ds, project_id, zone, instance_id, cluster_id
),
-- Bigtable bills per instance and zone (one cluster per zone): resource.global_name = .../instances/<id>
cost AS (
  SELECT
    usage_date AS ds, project_id, REGEXP_EXTRACT(resource_global_name, r'/instances/([^/]+)') AS instance_id, zone,
    SUM(IF(cost_class = 'CAPACITY', net_cost, 0)) AS node_net_cost,
    SUM(IF(cost_class = 'CAPACITY', usage_amount, 0)) AS node_hours,
    SUM(IF(cost_class = 'STORAGE', net_cost, 0)) AS storage_net_cost,
    SUM(IF(cost_class = 'OTHER', net_cost, 0)) AS other_net_cost,
    SUM(net_cost) AS net_cost,
    SUM(gross_cost) AS gross_cost,
    LOGICAL_OR(cud_credits != 0 OR spend_cud_usage) AS cud_covered
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service = 'bigtable'
  GROUP BY ds, project_id, instance_id, zone
)
SELECT
  d.ds,
  d.project_id,
  d.zone,
  d.instance_id,
  d.cluster_id,
  CONCAT(d.project_id, ' / ', d.cluster_id) AS project_cluster,
  p.environment,
  p.owner_email,
  p.department_name,
  d.storage_type,
  d.min_node_count IS NOT NULL AS is_autoscaling_enabled,
  d.node_count, d.node_count_max, d.min_node_count, d.max_node_count,
  d.cpu_load, d.cpu_load_p95, d.cpu_load_max,
  d.cpu_load_hottest_node_high_granularity, d.cpu_load_hottest_node_p95, d.cpu_load_hottest_node_max,
  d.storage_utilization, d.storage_utilization_p95, d.storage_utilization_max,
  d.recommended_node_count_for_cpu, d.recommended_node_count_for_storage,
  d.bytes_used_tb, d.capacity_tb, d.table_count, d.hours_observed,
  c.node_net_cost, c.node_hours, SAFE_DIVIDE(c.node_net_cost, c.node_hours) AS node_hour_net_price,
  c.storage_net_cost, c.other_net_cost, c.net_cost, c.gross_cost, c.cud_covered
FROM d
LEFT JOIN cost AS c
  ON c.ds = d.ds AND c.project_id = d.project_id AND c.instance_id = d.instance_id AND c.zone = d.zone
LEFT JOIN `${dataset}.vw_util_projects` AS p
  ON p.project_id = d.project_id
