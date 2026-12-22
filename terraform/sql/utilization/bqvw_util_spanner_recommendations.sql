/* =====================================================================================
   vw_util_spanner_recommendations: right-sizing rules for Spanner instances
   -------------------------------------------------------------------------------------
   Window: the last window_days of hourly data (util_settings). Processing units (PU) needed in an hour =
   the largest of: high-priority CPU x PU / CPU target, 24-hour smoothed CPU x PU / smoothed target,
   peak storage / (storage limit per PU x storage target), and 100; rounded up to a valid size (multiples
   of 100 below 1,000 PU, of 1,000 above). Targets follow Google's guidance (high-priority CPU 65% for
   regional and 45% for multi-region configurations, smoothed CPU 90%); with managed autoscaling the
   instance's own autoscaler targets are used instead.
     RESIZE_PROCESSING_UNITS (COST/PERF.)  manual instance: size = 95th percentile of the hourly need
     LOWER_MIN_PROCESSING_UNITS (COST)     autoscaled; at its minimum >= min_binding_share of hours while
                                           it needed less
     RAISE_MAX_PROCESSING_UNITS (PERF.)    autoscaled; at its maximum >= at_max_share of hours while it
                                           needed more
   est_monthly_savings = PU-hours per month x the instance's effective NET price per PU-hour (compute
   net cost from the detailed export / PU-hours observed); negative = extra cost.
   ===================================================================================== */
WITH s AS (
  SELECT
    MAX(IF(service = 'all' AND setting = 'window_days', value, NULL)) AS window_days,
    MAX(IF(service = 'all' AND setting = 'min_hours_observed', value, NULL)) AS min_hours,
    MAX(IF(service = 'spanner' AND setting = 'cpu_target', value, NULL)) AS cpu_target,
    MAX(IF(service = 'spanner' AND setting = 'cpu_target_multi_region', value, NULL)) AS cpu_target_mr,
    MAX(IF(service = 'spanner' AND setting = 'smoothed_cpu_target', value, NULL)) AS smoothed_target,
    MAX(IF(service = 'spanner' AND setting = 'storage_target', value, NULL)) AS storage_target,
    MAX(IF(service = 'spanner' AND setting = 'min_binding_share', value, NULL)) AS min_binding_share,
    MAX(IF(service = 'spanner' AND setting = 'at_max_share', value, NULL)) AS at_max_share,
    MAX(IF(service = 'spanner' AND setting = 'min_monthly_savings', value, NULL)) AS min_savings
  FROM `${dataset}.util_settings`
),
w AS (
  SELECT
    CAST(IFNULL(window_days, 30) AS INT64) AS window_days,
    TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), HOUR), INTERVAL CAST(IFNULL(window_days, 30) AS INT64) DAY) AS w_start,
    DATE_SUB(CURRENT_DATE('${time_zone}'), INTERVAL CAST(IFNULL(window_days, 30) AS INT64) DAY) AS w_start_date
  FROM s
),
hp AS (
  SELECT
    hour, project_id, parent_id AS instance_config, resource_id AS instance_id,
    -- Instance-level metrics report location "global", CPU metrics the region: use the configuration's region
    ANY_VALUE(IF(STARTS_WITH(IFNULL(parent_id, ''), 'regional-'), SUBSTR(parent_id, 10), parent_id)) AS location,
    MAX(IF(metric = 'processing_units', value_mean, NULL)) AS pu,
    MAX(IF(metric = 'processing_units', value_max, NULL)) AS pu_max,
    MAX(IF(metric = 'autoscaling_min_pu', value_mean, NULL)) AS min_pu,
    MAX(IF(metric = 'autoscaling_max_pu', value_mean, NULL)) AS max_pu,
    MAX(IF(metric = 'autoscaling_hp_cpu_target', value_mean, NULL)) AS as_cpu_target,
    MAX(IF(metric = 'autoscaling_storage_target', value_mean, NULL)) AS as_storage_target,
    MAX(IF(metric = 'cpu_high_priority', value_mean, NULL)) AS hp_cpu,
    MAX(IF(metric = 'cpu_smoothed', value_max, NULL)) AS smoothed_max,
    MAX(IF(metric = 'storage_used', value_max, NULL)) AS used_max,
    MAX(IF(metric = 'storage_limit_per_pu', value_mean, NULL)) AS limit_per_pu
  FROM `${dataset}.util_metrics_hourly` CROSS JOIN w
  WHERE service = 'spanner' AND hour >= w.w_start
  GROUP BY hour, project_id, instance_config, instance_id
),
h AS (
  SELECT
    x.*,
    NOT STARTS_WITH(IFNULL(x.instance_config, ''), 'regional-') AS multi_region,
    -- Targets: the autoscaler's own for autoscaled instances (a fraction; read as a percentage if above 1),
    -- else the settings
    COALESCE(IF(x.as_cpu_target > 1, x.as_cpu_target / 100, x.as_cpu_target),
             IF(NOT STARTS_WITH(IFNULL(x.instance_config, ''), 'regional-'), s.cpu_target_mr, s.cpu_target)) AS cpu_tgt,
    COALESCE(IF(x.as_storage_target > 1, x.as_storage_target / 100, x.as_storage_target), s.storage_target) AS storage_tgt,
    s.smoothed_target
  FROM hp AS x CROSS JOIN s
  WHERE x.pu IS NOT NULL
),
need AS (
  SELECT
    h.*,
    GREATEST(100,
             IFNULL(h.hp_cpu * h.pu / h.cpu_tgt, 0),
             IFNULL(h.smoothed_max * h.pu / h.smoothed_target, 0),
             IFNULL(SAFE_DIVIDE(h.used_max, h.limit_per_pu * h.storage_tgt), 0)) AS need_raw
  FROM h
),
agg AS (
  SELECT
    project_id, location, instance_config, instance_id,
    COUNT(*) AS hours, MAX(hour) AS last_hour, AVG(pu) AS avg_pu,
    ARRAY_AGG(STRUCT(pu, min_pu, max_pu) ORDER BY hour DESC LIMIT 1)[OFFSET(0)] AS l,
    APPROX_QUANTILES(need_raw, 100)[OFFSET(95)] AS need_p95,
    MAX(IF(max_pu IS NOT NULL AND pu_max >= max_pu - 0.01, need_raw, NULL)) AS need_at_max,
    APPROX_QUANTILES(hp_cpu, 100)[OFFSET(95)] AS hp_cpu_p95,
    MAX(smoothed_max) AS smoothed_peak,
    MAX(SAFE_DIVIDE(used_max, limit_per_pu * pu)) AS storage_util_peak,
    COUNTIF(min_pu IS NOT NULL AND pu <= min_pu + 0.01) AS hours_at_min,
    COUNTIF(max_pu IS NOT NULL AND pu_max >= max_pu - 0.01) AS hours_at_max,
    ANY_VALUE(cpu_tgt) AS cpu_tgt, ANY_VALUE(multi_region) AS multi_region
  FROM need
  GROUP BY project_id, location, instance_config, instance_id
),
sized AS (
  SELECT
    a.*, a.l.pu AS cur_pu, a.l.min_pu AS min_pu, a.l.max_pu AS max_pu, a.l.min_pu IS NOT NULL AS autoscaled,
    -- valid sizes: multiples of 100 PU below 1,000, multiples of 1,000 from 1,000
    IF(a.need_p95 <= 1000, CEIL(a.need_p95 / 100 - 1e-9) * 100, CEIL(a.need_p95 / 1000 - 1e-9) * 1000) AS rec_pu,
    IF(a.need_at_max IS NULL, NULL,
       IF(a.need_at_max <= 1000, CEIL(a.need_at_max / 100 - 1e-9) * 100, CEIL(a.need_at_max / 1000 - 1e-9) * 1000)) AS rec_max_pu,
    s.min_binding_share, s.at_max_share, s.min_savings
  FROM agg AS a CROSS JOIN s
  WHERE a.hours >= IFNULL(s.min_hours, 24)
    AND a.last_hour >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 1 DAY)
),
hourly_effect AS (
  SELECT
    z.project_id, z.instance_id,
    SUM(IF(n.min_pu IS NOT NULL AND n.pu <= n.min_pu + 0.01,
           GREATEST(0, n.pu - GREATEST(z.rec_pu, IF(n.need_raw <= 1000, CEIL(n.need_raw / 100 - 1e-9) * 100,
                                                     CEIL(n.need_raw / 1000 - 1e-9) * 1000))), 0)) AS lower_min_pu_hours,
    SUM(IF(n.max_pu IS NOT NULL AND n.pu_max >= n.max_pu - 0.01,
           GREATEST(0, LEAST(n.need_raw, z.rec_max_pu) - n.max_pu), 0)) AS raise_max_pu_hours
  FROM need AS n JOIN sized AS z USING (project_id, instance_id)
  GROUP BY z.project_id, z.instance_id
),
recs AS (
  SELECT z.project_id, z.instance_id, 'RESIZE_PROCESSING_UNITS' AS rule,
         IF(z.rec_pu < z.cur_pu, 'COST', 'PERFORMANCE') AS category,
         z.cur_pu AS current_value, z.rec_pu AS recommended_value, 'processing units' AS unit,
         (z.cur_pu - z.rec_pu) * 730 AS pu_hours_per_month,
         FORMAT('Manually sized instance with %d PU needs %d (high-priority CPU p95 %d%% vs. target %d%%, peak 24-hour smoothed CPU %d%%, peak storage %d%% of the limit). Consider managed autoscaling.',
                CAST(z.cur_pu AS INT64), CAST(z.rec_pu AS INT64), CAST(ROUND(100 * IFNULL(z.hp_cpu_p95, 0)) AS INT64),
                CAST(ROUND(100 * z.cpu_tgt) AS INT64), CAST(ROUND(100 * IFNULL(z.smoothed_peak, 0)) AS INT64),
                CAST(ROUND(100 * IFNULL(z.storage_util_peak, 0)) AS INT64)) AS details
  FROM sized AS z
  WHERE NOT z.autoscaled AND z.rec_pu != z.cur_pu
  UNION ALL
  SELECT z.project_id, z.instance_id, 'LOWER_MIN_PROCESSING_UNITS', 'COST', z.min_pu, z.rec_pu, 'min processing units',
         e.lower_min_pu_hours * 730 / z.hours,
         FORMAT('Autoscaled instance at its minimum of %d PU %d%% of the time while it needed %d or fewer (95th percentile, at its autoscaler targets). Lowering the minimum to %d lets it scale down.',
                CAST(z.min_pu AS INT64), CAST(ROUND(100 * z.hours_at_min / z.hours) AS INT64), CAST(z.rec_pu AS INT64), CAST(z.rec_pu AS INT64))
  FROM sized AS z JOIN hourly_effect AS e USING (project_id, instance_id)
  WHERE z.autoscaled AND z.min_pu > z.rec_pu AND SAFE_DIVIDE(z.hours_at_min, z.hours) >= z.min_binding_share
  UNION ALL
  SELECT z.project_id, z.instance_id, 'RAISE_MAX_PROCESSING_UNITS', 'PERFORMANCE', z.max_pu, z.rec_max_pu, 'max processing units',
         -e.raise_max_pu_hours * 730 / z.hours,
         FORMAT('Autoscaled instance at its maximum of %d PU %d%% of the time while it needed up to %d at its autoscaler targets. Raise the maximum to avoid CPU pressure.',
                CAST(z.max_pu AS INT64), CAST(ROUND(100 * z.hours_at_max / z.hours) AS INT64), CAST(z.rec_max_pu AS INT64))
  FROM sized AS z JOIN hourly_effect AS e USING (project_id, instance_id)
  WHERE z.autoscaled AND SAFE_DIVIDE(z.hours_at_max, z.hours) >= z.at_max_share AND z.rec_max_pu > z.max_pu
),
-- Effective NET price per PU-hour: compute (CAPACITY) net cost / PU-hours, per instance, else region, else all
pu_days AS (
  SELECT usage_date, project_id, resource_id AS instance_id,
         ANY_VALUE(IF(STARTS_WITH(IFNULL(parent_id, ''), 'regional-'), SUBSTR(parent_id, 10), parent_id)) AS location,
         MAX(value_mean * hours) AS pu_hours
  FROM `${dataset}.util_metrics_daily` CROSS JOIN w
  WHERE service = 'spanner' AND metric = 'processing_units' AND usage_date >= DATE_SUB(w.w_start_date, INTERVAL 60 DAY)
  GROUP BY usage_date, project_id, instance_id
),
cost_days AS (
  SELECT usage_date, project_id, REGEXP_EXTRACT(resource_global_name, r'/instances/([^/]+)') AS instance_id,
         SUM(IF(cost_class = 'CAPACITY', net_cost, 0)) AS compute_net, SUM(net_cost) AS net,
         LOGICAL_OR(cost_class = 'CAPACITY' AND (cud_credits != 0 OR spend_cud_usage)) AS cud
  FROM `${dataset}.util_resource_cost_daily` CROSS JOIN w
  WHERE service = 'spanner' AND usage_date >= DATE_SUB(w.w_start_date, INTERVAL 60 DAY)
  GROUP BY usage_date, project_id, instance_id
),
priced_days AS (
  SELECT p.*, c.compute_net, c.net, c.cud, p.usage_date >= (SELECT w_start_date FROM w) AS in_window
  FROM pu_days AS p JOIN cost_days AS c USING (usage_date, project_id, instance_id)
  WHERE c.compute_net > 0
),
price_instance AS (
  SELECT project_id, instance_id, SAFE_DIVIDE(SUM(compute_net), SUM(pu_hours)) AS pu_price,
         SAFE_DIVIDE(SUM(net) * 30.4, COUNT(DISTINCT usage_date)) AS monthly_net, LOGICAL_OR(cud) AS cud
  FROM priced_days WHERE in_window GROUP BY project_id, instance_id
),
price_region AS (
  SELECT location, SAFE_DIVIDE(SUM(compute_net), SUM(pu_hours)) AS pu_price FROM priced_days GROUP BY location
),
price_any AS (SELECT SAFE_DIVIDE(SUM(compute_net), SUM(pu_hours)) AS pu_price FROM priced_days),
priced AS (
  SELECT
    r.*, z.location, z.instance_config, z.hours, z.last_hour, z.avg_pu, z.hp_cpu_p95, z.smoothed_peak, z.storage_util_peak,
    COALESCE(pi.pu_price, pr.pu_price, pa.pu_price) AS pu_price,
    CASE WHEN pi.pu_price IS NOT NULL THEN 'instance net PU-hour price, last window'
         WHEN pr.pu_price IS NOT NULL THEN 'location net PU-hour price, last 90 days'
         WHEN pa.pu_price IS NOT NULL THEN 'average net PU-hour price, last 90 days' END AS price_basis,
    COALESCE(pi.monthly_net, z.avg_pu * 730 * COALESCE(pi.pu_price, pr.pu_price, pa.pu_price)) AS current_monthly_cost,
    IFNULL(pi.cud, FALSE) AS cud_covered
  FROM recs AS r
  JOIN sized AS z USING (project_id, instance_id)
  LEFT JOIN price_instance AS pi USING (project_id, instance_id)
  LEFT JOIN price_region AS pr ON pr.location = z.location
  CROSS JOIN price_any AS pa
)
SELECT
  TIMESTAMP_ADD(p.last_hour, INTERVAL 1 HOUR) AS as_of,
  'spanner' AS service,
  'MONITORING' AS source,
  p.project_id, pj.environment, pj.owner_email, pj.department_name,
  p.location,
  'spanner_instance' AS resource_type,
  p.instance_config AS parent_id,
  p.instance_id AS resource_id,
  p.instance_id AS resource_label,
  p.rule, p.category,
  CAST(p.current_value AS FLOAT64) AS current_value,
  CAST(p.recommended_value AS FLOAT64) AS recommended_value,
  p.unit,
  FORMAT('avg PU %d; high-priority CPU p95 %d%%; peak smoothed CPU %d%%; peak storage %d%% of limit',
         CAST(ROUND(p.avg_pu) AS INT64), CAST(ROUND(100 * IFNULL(p.hp_cpu_p95, 0)) AS INT64),
         CAST(ROUND(100 * IFNULL(p.smoothed_peak, 0)) AS INT64), CAST(ROUND(100 * IFNULL(p.storage_util_peak, 0)) AS INT64)) AS utilization_summary,
  ROUND(p.pu_hours_per_month * p.pu_price, 2) AS est_monthly_savings,
  ROUND(p.current_monthly_cost, 2) AS current_monthly_cost,
  ROUND(p.pu_price, 6) AS unit_price,
  p.price_basis,
  p.cud_covered,
  w.window_days,
  p.hours AS hours_observed,
  p.details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype
FROM priced AS p
CROSS JOIN w
CROSS JOIN s
LEFT JOIN `${dataset}.vw_util_projects` AS pj ON pj.project_id = p.project_id
WHERE NOT (p.category = 'COST' AND IFNULL(p.pu_hours_per_month * p.pu_price, 1e18) < IFNULL(s.min_savings, 0))
