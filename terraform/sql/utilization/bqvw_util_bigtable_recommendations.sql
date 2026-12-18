/* =====================================================================================
   vw_util_bigtable_recommendations: right-sizing rules for Bigtable clusters
   -------------------------------------------------------------------------------------
   Window: the last window_days of hourly data (util_settings). One row per triggered rule:
     LOWER_MIN_NODES (COST)        autoscaled; the cluster sat at its minimum (>= min_binding_share of
                                   hours) while the autoscaler's own recommendation, max(for CPU, for
                                   storage), was lower. Recommended minimum = p95 of that recommendation.
     RAISE_MAX_NODES (PERFORMANCE) autoscaled; at its maximum >= at_max_share of hours while the
                                   autoscaler wanted more. Recommended maximum = highest recommendation.
     RESIZE_NODES (COST/PERF.)     manual scaling; nodes needed = max(CPU p95 node-equivalents / CPU
                                   target, peak bytes / (per-node capacity x storage target), 1).
     HOT_NODE (PERFORMANCE)        hottest-node CPU p95 at or above its target while average CPU p95 is
                                   low: a row-key hotspot, not a size problem. No savings.
   CPU targets follow Google's guidance and drop to the *_replicated settings when the instance has
   2+ clusters (multi-cluster routing assumed).
   est_monthly_savings = node-hours saved per month x the cluster's effective NET node-hour price from
   the detailed billing export (negotiated discounts and CUDs included); negative = extra cost.
   cud_covered = the cluster's node usage received CUD credits (savings only appear once commitments
   are reduced).
   ===================================================================================== */
WITH s AS (
  SELECT
    MAX(IF(service = 'all' AND setting = 'window_days', value, NULL)) AS window_days,
    MAX(IF(service = 'all' AND setting = 'min_hours_observed', value, NULL)) AS min_hours,
    MAX(IF(service = 'bigtable' AND setting = 'cpu_target', value, NULL)) AS cpu_target,
    MAX(IF(service = 'bigtable' AND setting = 'cpu_target_replicated', value, NULL)) AS cpu_target_rep,
    MAX(IF(service = 'bigtable' AND setting = 'hottest_node_target', value, NULL)) AS hot_target,
    MAX(IF(service = 'bigtable' AND setting = 'hottest_node_target_replicated', value, NULL)) AS hot_target_rep,
    MAX(IF(service = 'bigtable' AND setting = 'hotspot_avg_ratio', value, NULL)) AS hotspot_ratio,
    MAX(IF(service = 'bigtable' AND setting = 'storage_target', value, NULL)) AS storage_target,
    MAX(IF(service = 'bigtable' AND setting = 'min_binding_share', value, NULL)) AS min_binding_share,
    MAX(IF(service = 'bigtable' AND setting = 'at_max_share', value, NULL)) AS at_max_share,
    MAX(IF(service = 'bigtable' AND setting = 'min_monthly_savings', value, NULL)) AS min_savings
  FROM `${dataset}.util_settings`
),
w AS (
  SELECT
    CAST(IFNULL(window_days, 30) AS INT64) AS window_days,
    TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), HOUR), INTERVAL CAST(IFNULL(window_days, 30) AS INT64) DAY) AS w_start,
    DATE_SUB(CURRENT_DATE('${time_zone}'), INTERVAL CAST(IFNULL(window_days, 30) AS INT64) DAY) AS w_start_date
  FROM s
),
h AS (
  SELECT
    b.*,
    -- The autoscaler's recommendation for the hour (NULL for manual clusters)
    IF(COALESCE(b.recommended_node_count_for_cpu, b.recommended_node_count_for_storage) IS NULL, NULL,
       GREATEST(IFNULL(b.recommended_node_count_for_cpu, 0), IFNULL(b.recommended_node_count_for_storage, 0))) AS rec_h,
    IF(COALESCE(b.recommended_node_count_for_cpu_max, b.recommended_node_count_for_storage_max) IS NULL, NULL,
       GREATEST(IFNULL(b.recommended_node_count_for_cpu_max, 0), IFNULL(b.recommended_node_count_for_storage_max, 0))) AS rec_h_max
  FROM `${dataset}.vw_util_bigtable_hourly` AS b
  CROSS JOIN w
  WHERE b.hour >= w.w_start AND b.node_count IS NOT NULL
),
clusters_per_instance AS (
  SELECT project_id, instance_id, COUNT(DISTINCT cluster_id) AS clusters
  FROM h
  WHERE hour >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 2 DAY)
  GROUP BY project_id, instance_id
),
latest AS (
  SELECT project_id, zone, instance_id, cluster_id,
         ARRAY_AGG(STRUCT(hour, node_count, min_node_count, max_node_count, per_node_storage_capacity_bytes)
                   ORDER BY hour DESC LIMIT 1)[OFFSET(0)] AS l
  FROM h
  GROUP BY project_id, zone, instance_id, cluster_id
),
agg AS (
  SELECT
    project_id, zone, instance_id, cluster_id,
    COUNT(*) AS hours,
    MAX(hour) AS last_hour,
    AVG(node_count) AS avg_nodes,
    APPROX_QUANTILES(cpu_load, 100)[OFFSET(95)] AS cpu_p95,
    APPROX_QUANTILES(cpu_load_hottest_node, 100)[OFFSET(95)] AS hot_p95,
    APPROX_QUANTILES(storage_utilization, 100)[OFFSET(95)] AS storage_p95,
    MAX(bytes_used_max) AS bytes_max,
    APPROX_QUANTILES(cpu_load * node_count, 100)[OFFSET(95)] AS cpu_nodes_p95,  -- busy node-equivalents
    APPROX_QUANTILES(rec_h, 100)[OFFSET(95)] AS rec_p95,
    MAX(rec_h_max) AS rec_max,
    COUNTIF(min_node_count IS NOT NULL AND node_count <= min_node_count + 0.01) AS hours_at_min,
    COUNTIF(max_node_count IS NOT NULL AND node_count_max >= max_node_count - 0.01) AS hours_at_max
  FROM h
  GROUP BY project_id, zone, instance_id, cluster_id
),
base AS (
  SELECT
    a.*,
    ROUND(l.l.node_count) AS cur_nodes,
    l.l.min_node_count AS min_nodes,
    l.l.max_node_count AS max_nodes,
    l.l.per_node_storage_capacity_bytes AS node_capacity,
    l.l.min_node_count IS NOT NULL AS autoscaled,
    IFNULL(ci.clusters, 1) AS clusters,
    IF(IFNULL(ci.clusters, 1) > 1, s.cpu_target_rep, s.cpu_target) AS cpu_tgt,
    IF(IFNULL(ci.clusters, 1) > 1, s.hot_target_rep, s.hot_target) AS hot_tgt,
    s.storage_target, s.hotspot_ratio, s.min_binding_share, s.at_max_share, s.min_savings
  FROM agg AS a
  JOIN latest AS l USING (project_id, zone, instance_id, cluster_id)
  LEFT JOIN clusters_per_instance AS ci USING (project_id, instance_id)
  CROSS JOIN s
  WHERE a.hours >= IFNULL(s.min_hours, 24)
    AND a.last_hour >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 1 DAY)  -- cluster still exists
),
sized AS (
  SELECT
    b.*,
    GREATEST(1, CAST(CEIL(IFNULL(b.rec_p95, 1) - 1e-9) AS INT64)) AS rec_min_nodes,
    CAST(CEIL(IFNULL(b.rec_max, 0) - 1e-9) AS INT64) AS rec_max_nodes,
    CAST(CEIL(IFNULL(SAFE_DIVIDE(b.cpu_nodes_p95, b.cpu_tgt), 0) - 1e-9) AS INT64) AS nodes_for_cpu,
    CAST(CEIL(IFNULL(SAFE_DIVIDE(b.bytes_max, b.node_capacity * b.storage_target), 0) - 1e-9) AS INT64) AS nodes_for_storage
  FROM base AS b
),
hourly_effect AS (
  -- Node-hours per window the rule would change, measured hour by hour against the autoscaler
  SELECT
    z.project_id, z.zone, z.instance_id, z.cluster_id,
    SUM(IF(h.min_node_count IS NOT NULL AND h.node_count <= h.min_node_count + 0.01,
           GREATEST(0, h.node_count - GREATEST(CEIL(h.rec_h - 1e-9), z.rec_min_nodes)), 0)) AS lower_min_node_hours,
    SUM(IF(h.max_node_count IS NOT NULL AND h.node_count_max >= h.max_node_count - 0.01,
           GREATEST(0, LEAST(h.rec_h_max, z.rec_max_nodes) - h.max_node_count), 0)) AS raise_max_node_hours
  FROM h
  JOIN sized AS z USING (project_id, zone, instance_id, cluster_id)
  GROUP BY z.project_id, z.zone, z.instance_id, z.cluster_id
),
recs AS (
  SELECT z.project_id, z.zone, z.instance_id, z.cluster_id, 'LOWER_MIN_NODES' AS rule, 'COST' AS category,
         z.min_nodes AS current_value, CAST(z.rec_min_nodes AS FLOAT64) AS recommended_value, 'min nodes' AS unit,
         e.lower_min_node_hours * 730 / z.hours AS node_hours_per_month,
         FORMAT('Autoscaled cluster at its minimum of %d nodes %d%% of the time while the autoscaler recommended %d or fewer (95th percentile). Lowering the minimum to %d lets it scale down.',
                CAST(z.min_nodes AS INT64), CAST(ROUND(100 * z.hours_at_min / z.hours) AS INT64), z.rec_min_nodes, z.rec_min_nodes) AS details
  FROM sized AS z JOIN hourly_effect AS e USING (project_id, zone, instance_id, cluster_id)
  WHERE z.autoscaled AND z.min_nodes > z.rec_min_nodes AND SAFE_DIVIDE(z.hours_at_min, z.hours) >= z.min_binding_share
  UNION ALL
  SELECT z.project_id, z.zone, z.instance_id, z.cluster_id, 'RAISE_MAX_NODES', 'PERFORMANCE',
         z.max_nodes, CAST(z.rec_max_nodes AS FLOAT64), 'max nodes',
         -e.raise_max_node_hours * 730 / z.hours,
         FORMAT('Autoscaled cluster at its maximum of %d nodes %d%% of the time while the autoscaler wanted up to %d. Raise the maximum (or reduce load) to avoid CPU or storage pressure.',
                CAST(z.max_nodes AS INT64), CAST(ROUND(100 * z.hours_at_max / z.hours) AS INT64), z.rec_max_nodes)
  FROM sized AS z JOIN hourly_effect AS e USING (project_id, zone, instance_id, cluster_id)
  WHERE z.autoscaled AND SAFE_DIVIDE(z.hours_at_max, z.hours) >= z.at_max_share AND z.rec_max_nodes > z.max_nodes
  UNION ALL
  SELECT z.project_id, z.zone, z.instance_id, z.cluster_id, 'RESIZE_NODES',
         IF(GREATEST(1, z.nodes_for_cpu, z.nodes_for_storage) < z.cur_nodes, 'COST', 'PERFORMANCE'),
         z.cur_nodes, CAST(GREATEST(1, z.nodes_for_cpu, z.nodes_for_storage) AS FLOAT64), 'nodes',
         (z.cur_nodes - GREATEST(1, z.nodes_for_cpu, z.nodes_for_storage)) * 730,
         FORMAT('Manually scaled cluster with %d nodes needs %d for CPU (p95 %d%% vs. target %d%%) and %d for storage (peak %.2f TB at a %d%% target). Consider autoscaling.',
                CAST(z.cur_nodes AS INT64), z.nodes_for_cpu, CAST(ROUND(100 * IFNULL(z.cpu_p95, 0)) AS INT64),
                CAST(ROUND(100 * z.cpu_tgt) AS INT64), z.nodes_for_storage, IFNULL(z.bytes_max, 0) / 1e12,
                CAST(ROUND(100 * z.storage_target) AS INT64))
  FROM sized AS z
  WHERE NOT z.autoscaled AND GREATEST(1, z.nodes_for_cpu, z.nodes_for_storage) != z.cur_nodes
  UNION ALL
  SELECT z.project_id, z.zone, z.instance_id, z.cluster_id, 'HOT_NODE', 'PERFORMANCE',
         z.hot_p95, z.hot_tgt, 'hottest-node CPU', CAST(NULL AS FLOAT64),
         FORMAT('Hottest node CPU p95 %d%% (target %d%%) while average CPU p95 is %d%%: load is concentrated on a few nodes (check row-key design and hot tablets); adding nodes will not fix it.',
                CAST(ROUND(100 * z.hot_p95) AS INT64), CAST(ROUND(100 * z.hot_tgt) AS INT64), CAST(ROUND(100 * IFNULL(z.cpu_p95, 0)) AS INT64))
  FROM sized AS z
  WHERE z.hot_p95 >= z.hot_tgt AND IFNULL(z.cpu_p95, 0) < z.cpu_tgt * z.hotspot_ratio
),
-- Effective NET node-hour price: the cluster's own (window), else its region's, else any (90 days)
cost_cluster AS (
  SELECT project_id, REGEXP_EXTRACT(resource_global_name, r'/instances/([^/]+)') AS instance_id, zone,
         SAFE_DIVIDE(SUM(IF(cost_class = 'CAPACITY', net_cost, 0)), SUM(IF(cost_class = 'CAPACITY', usage_amount, 0))) AS node_price,
         SUM(net_cost) AS net_cost_window, COUNT(DISTINCT usage_date) AS cost_days,
         LOGICAL_OR(cost_class = 'CAPACITY' AND (cud_credits != 0 OR spend_cud_usage)) AS cud_covered
  FROM `${dataset}.util_resource_cost_daily` CROSS JOIN w
  WHERE service = 'bigtable' AND usage_date >= w.w_start_date
  GROUP BY project_id, instance_id, zone
),
price_region AS (
  SELECT region, SAFE_DIVIDE(SUM(net_cost), SUM(usage_amount)) AS node_price
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service = 'bigtable' AND cost_class = 'CAPACITY' AND usage_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 90 DAY)
  GROUP BY region
),
price_any AS (
  SELECT SAFE_DIVIDE(SUM(net_cost), SUM(usage_amount)) AS node_price
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service = 'bigtable' AND cost_class = 'CAPACITY' AND usage_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 90 DAY)
),
priced AS (
  SELECT
    r.*, z.hours, z.last_hour, z.avg_nodes, z.cpu_p95, z.hot_p95, z.storage_p95,
    COALESCE(cc.node_price, pr.node_price, pa.node_price) AS node_price,
    CASE WHEN cc.node_price IS NOT NULL THEN 'cluster net node-hour price, last window'
         WHEN pr.node_price IS NOT NULL THEN 'region net node-hour price, last 90 days'
         WHEN pa.node_price IS NOT NULL THEN 'average net node-hour price, last 90 days' END AS price_basis,
    COALESCE(SAFE_DIVIDE(cc.net_cost_window * 30.4, cc.cost_days),
             z.avg_nodes * 730 * COALESCE(cc.node_price, pr.node_price, pa.node_price)) AS current_monthly_cost,
    IFNULL(cc.cud_covered, FALSE) AS cud_covered
  FROM recs AS r
  JOIN sized AS z USING (project_id, zone, instance_id, cluster_id)
  LEFT JOIN cost_cluster AS cc USING (project_id, instance_id, zone)
  LEFT JOIN price_region AS pr ON pr.region = REGEXP_REPLACE(r.zone, r'-[a-z]$', '')
  CROSS JOIN price_any AS pa
)
SELECT
  TIMESTAMP_ADD(p.last_hour, INTERVAL 1 HOUR) AS as_of,
  'bigtable' AS service,
  'MONITORING' AS source,
  p.project_id,
  pj.environment,
  pj.owner_email,
  pj.department_name,
  p.zone AS location,
  'bigtable_cluster' AS resource_type,
  p.instance_id AS parent_id,
  p.cluster_id AS resource_id,
  CONCAT(p.instance_id, '/', p.cluster_id) AS resource_label,
  p.rule,
  p.category,
  p.current_value,
  p.recommended_value,
  p.unit,
  FORMAT('avg nodes %.1f; CPU p95 %d%%; hottest node p95 %d%%; storage p95 %d%%',
         p.avg_nodes, CAST(ROUND(100 * IFNULL(p.cpu_p95, 0)) AS INT64), CAST(ROUND(100 * IFNULL(p.hot_p95, 0)) AS INT64),
         CAST(ROUND(100 * IFNULL(p.storage_p95, 0)) AS INT64)) AS utilization_summary,
  ROUND(p.node_hours_per_month * p.node_price, 2) AS est_monthly_savings,
  ROUND(p.current_monthly_cost, 2) AS current_monthly_cost,
  ROUND(p.node_price, 4) AS unit_price,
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
WHERE NOT (p.category = 'COST' AND IFNULL(p.node_hours_per_month * p.node_price, 1e18) < IFNULL(s.min_savings, 0))
