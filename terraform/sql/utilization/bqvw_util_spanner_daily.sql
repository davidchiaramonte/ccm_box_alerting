/* =====================================================================================
   vw_util_spanner_daily: one row per Spanner instance per day, for dashboards (Tableau)
   -------------------------------------------------------------------------------------
   CPU and storage utilization are fractions (0.25 = 25%). high_priority_cpu_* is the sum over
   databases of high-priority CPU (what Google's sizing guidance uses); smoothed_cpu_max is the
   highest 24-hour smoothed total CPU. min/max_processing_units and the autoscaler targets are only
   present for instances with managed autoscaling. location = the region of a regional configuration,
   else the configuration name (nam6, ...). Cost: net (all credits except promotions) from the
   detailed export; pu_hour_net_price = compute net cost / processing-unit-hours. Days in ${time_zone}.
   ===================================================================================== */
WITH d AS (
  SELECT
    usage_date AS ds, project_id, parent_id AS instance_config, resource_id AS instance_id,
    MAX(IF(metric = 'processing_units', value_mean, NULL)) AS processing_units,
    MAX(IF(metric = 'processing_units', value_max, NULL)) AS processing_units_max,
    MAX(IF(metric = 'processing_units', hours, NULL)) AS hours_observed,
    MAX(IF(metric = 'autoscaling_min_pu', value_mean, NULL)) AS min_processing_units,
    MAX(IF(metric = 'autoscaling_max_pu', value_mean, NULL)) AS max_processing_units,
    MAX(IF(metric = 'autoscaling_hp_cpu_target', value_mean, NULL)) AS autoscaler_cpu_target,
    MAX(IF(metric = 'autoscaling_storage_target', value_mean, NULL)) AS autoscaler_storage_target,
    MAX(IF(metric = 'cpu_high_priority', value_mean, NULL)) AS high_priority_cpu,
    MAX(IF(metric = 'cpu_high_priority', value_p95, NULL)) AS high_priority_cpu_p95,
    MAX(IF(metric = 'cpu_high_priority', value_max, NULL)) AS high_priority_cpu_max,
    MAX(IF(metric = 'cpu_total', value_mean, NULL)) AS total_cpu,
    MAX(IF(metric = 'cpu_smoothed', value_max, NULL)) AS smoothed_cpu_max,
    MAX(IF(metric = 'storage_used', value_mean, NULL)) AS storage_used_bytes,
    MAX(IF(metric = 'storage_limit_per_pu', value_mean, NULL)) AS storage_limit_bytes_per_pu
  FROM `${dataset}.util_metrics_daily`
  WHERE service = 'spanner'
  GROUP BY ds, project_id, instance_config, instance_id
),
cost AS (
  SELECT
    usage_date AS ds, project_id, REGEXP_EXTRACT(resource_global_name, r'/instances/([^/]+)') AS instance_id,
    SUM(IF(cost_class = 'CAPACITY', net_cost, 0)) AS compute_net_cost,
    SUM(IF(cost_class = 'STORAGE', net_cost, 0)) AS storage_net_cost,
    SUM(IF(cost_class = 'OTHER', net_cost, 0)) AS other_net_cost,
    SUM(net_cost) AS net_cost,
    SUM(gross_cost) AS gross_cost,
    LOGICAL_OR(cud_credits != 0 OR spend_cud_usage) AS cud_covered
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service = 'spanner'
  GROUP BY ds, project_id, instance_id
)
SELECT
  d.ds, d.project_id,
  -- Instance-level metrics report location "global", CPU metrics the region: use the configuration's region
  IF(STARTS_WITH(IFNULL(d.instance_config, ''), 'regional-'), SUBSTR(d.instance_config, 10), d.instance_config) AS location,
  d.instance_config, d.instance_id,
  CONCAT(d.project_id, ' / ', d.instance_id) AS project_instance,
  p.environment, p.owner_email, p.department_name,
  NOT STARTS_WITH(IFNULL(d.instance_config, ''), 'regional-') AS is_multi_region,
  d.min_processing_units IS NOT NULL AS is_autoscaling_enabled,
  d.processing_units, d.processing_units_max, d.min_processing_units, d.max_processing_units,
  IF(d.autoscaler_cpu_target > 1, d.autoscaler_cpu_target / 100, d.autoscaler_cpu_target) AS autoscaler_cpu_target,
  IF(d.autoscaler_storage_target > 1, d.autoscaler_storage_target / 100, d.autoscaler_storage_target) AS autoscaler_storage_target,
  d.high_priority_cpu, d.high_priority_cpu_p95, d.high_priority_cpu_max, d.total_cpu, d.smoothed_cpu_max,
  d.storage_used_bytes / 1e9 AS storage_used_gb,
  d.storage_limit_bytes_per_pu * d.processing_units / 1e9 AS storage_limit_gb,
  SAFE_DIVIDE(d.storage_used_bytes, d.storage_limit_bytes_per_pu * d.processing_units) AS storage_utilization,
  d.hours_observed,
  c.compute_net_cost,
  SAFE_DIVIDE(c.compute_net_cost, d.processing_units * d.hours_observed) AS pu_hour_net_price,
  c.storage_net_cost, c.other_net_cost, c.net_cost, c.gross_cost, c.cud_covered
FROM d
LEFT JOIN cost AS c ON c.ds = d.ds AND c.project_id = d.project_id AND c.instance_id = d.instance_id
LEFT JOIN `${dataset}.vw_util_projects` AS p ON p.project_id = d.project_id
