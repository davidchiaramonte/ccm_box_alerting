/* =====================================================================================
   vw_util_gke_recommendations: GKE node pool right-sizing, plus Recommender rows for GKE
   -------------------------------------------------------------------------------------
   GKE_NODEPOOL_OVERPROVISIONED (COST): over the last window_days of hourly data, the share of the node
   pool's allocatable capacity that pods request - the larger of CPU and memory, since either one stops
   the scheduler - stays low: its 95th percentile is below fill_target. Nodes needed =
   max(min_nodes, average nodes x p95 fill / fill_target), rounded up; the rule fires when that is at least
   one node fewer than the average. Savings = node-hours per month x the pool's net price per node-hour
   (node VM net cost from the detailed export / node-hours), else the cluster's average, else the account's
   net VM price per vCPU-hour x the node's allocatable vCPUs. Autopilot clusters
   (billed per pod) are skipped. Usage vs. requests is in the summary: if pods use far less than they
   request, lowering requests (for example with the Vertical Pod Autoscaler) frees even more nodes.
   Recommender rows for GKE (google.container.*) are added from vw_util_recommender.
   ===================================================================================== */
WITH s AS (
  SELECT
    MAX(IF(service = 'all' AND setting = 'window_days', value, NULL)) AS window_days,
    MAX(IF(service = 'all' AND setting = 'min_hours_observed', value, NULL)) AS min_hours,
    MAX(IF(service = 'gke' AND setting = 'fill_target', value, NULL)) AS fill_target,
    MAX(IF(service = 'gke' AND setting = 'min_nodes', value, NULL)) AS min_nodes,
    MAX(IF(service = 'gke' AND setting = 'min_monthly_savings', value, NULL)) AS min_savings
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
    hour, project_id, location, parent_id AS cluster, resource_id AS node_pool,
    MAX(IF(metric = 'node_count', value_mean, NULL)) AS nodes,
    MAX(IF(metric = 'cpu_allocatable', value_mean, NULL)) AS cpu_alloc,
    MAX(IF(metric = 'memory_allocatable', value_mean, NULL)) AS mem_alloc,
    MAX(IF(metric = 'cpu_requested', value_mean, NULL)) AS cpu_req,
    MAX(IF(metric = 'memory_requested', value_mean, NULL)) AS mem_req,
    MAX(IF(metric = 'cpu_used', value_mean, NULL)) AS cpu_used,
    MAX(IF(metric = 'memory_used', value_mean, NULL)) AS mem_used
  FROM `${dataset}.util_metrics_hourly` CROSS JOIN w
  WHERE service = 'gke' AND hour >= w.w_start
  GROUP BY hour, project_id, location, cluster, node_pool
),
h AS (
  SELECT
    hp.*,
    SAFE_DIVIDE(IFNULL(cpu_req, 0), cpu_alloc) AS cpu_fill,
    SAFE_DIVIDE(IFNULL(mem_req, 0), mem_alloc) AS mem_fill,
    GREATEST(IFNULL(SAFE_DIVIDE(IFNULL(cpu_req, 0), cpu_alloc), 0), IFNULL(SAFE_DIVIDE(IFNULL(mem_req, 0), mem_alloc), 0)) AS fill
  FROM hp
  WHERE nodes > 0 AND cpu_alloc > 0
),
agg AS (
  SELECT
    project_id, location, cluster, node_pool,
    COUNT(*) AS hours, MAX(hour) AS last_hour,
    AVG(nodes) AS avg_nodes, MAX(nodes) AS max_nodes,
    APPROX_QUANTILES(fill, 100)[OFFSET(95)] AS fill_p95,
    APPROX_QUANTILES(cpu_fill, 100)[OFFSET(95)] AS cpu_fill_p95,
    APPROX_QUANTILES(mem_fill, 100)[OFFSET(95)] AS mem_fill_p95,
    SAFE_DIVIDE(SUM(cpu_used), SUM(cpu_req)) AS cpu_used_vs_req,
    SAFE_DIVIDE(SUM(cpu_used), SUM(cpu_alloc)) AS cpu_usage,
    AVG(cpu_alloc / nodes) AS cpu_per_node,
    AVG(mem_alloc / nodes) / POW(1024, 3) AS mem_gib_per_node
  FROM h
  GROUP BY project_id, location, cluster, node_pool
),
sized AS (
  SELECT
    a.*,
    GREATEST(IFNULL(s.min_nodes, 1), CEIL(a.avg_nodes * a.fill_p95 / IFNULL(s.fill_target, 0.7) - 1e-9)) AS rec_nodes,
    IFNULL(s.fill_target, 0.7) AS fill_target, s.min_savings
  FROM agg AS a CROSS JOIN s
  WHERE a.hours >= IFNULL(s.min_hours, 24)
    AND a.last_hour >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 1 DAY)
),
-- Net price per node-hour: pool node VM cost / node-hours (days with both), else the cluster's
node_days AS (
  SELECT usage_date, project_id, parent_id AS cluster, resource_id AS node_pool, MAX(value_mean * hours) AS node_hours
  FROM `${dataset}.util_metrics_daily` CROSS JOIN w
  WHERE service = 'gke' AND metric = 'node_count' AND usage_date >= DATE_SUB(w.w_start_date, INTERVAL 60 DAY)
  GROUP BY 1, 2, 3, 4
),
pool_cost AS (
  SELECT usage_date, project_id, k8s_cluster AS cluster, k8s_node_pool AS node_pool,
         SUM(IF(service_description = 'Compute Engine' AND cost_class = 'CAPACITY', net_cost, 0)) AS vm_net,
         LOGICAL_OR(cud_credits != 0 OR spend_cud_usage) AS cud,
         LOGICAL_OR(REGEXP_CONTAINS(LOWER(IFNULL(sku_description, '')), r'autopilot')) AS autopilot
  FROM `${dataset}.util_resource_cost_daily` CROSS JOIN w
  WHERE service = 'gke' AND k8s_cluster IS NOT NULL AND usage_date >= DATE_SUB(w.w_start_date, INTERVAL 60 DAY)
  GROUP BY 1, 2, 3, 4
),
autopilot AS (
  SELECT project_id, cluster FROM pool_cost CROSS JOIN w WHERE autopilot AND usage_date >= w.w_start_date GROUP BY 1, 2
),
priced_days AS (
  SELECT d.*, c.vm_net, c.cud
  FROM node_days AS d JOIN pool_cost AS c USING (usage_date, project_id, cluster, node_pool)
  WHERE c.vm_net > 0 AND d.node_hours > 0
),
price_pool AS (
  SELECT project_id, cluster, node_pool, SAFE_DIVIDE(SUM(vm_net), SUM(node_hours)) AS price, LOGICAL_OR(cud) AS cud
  FROM priced_days GROUP BY 1, 2, 3
),
price_cluster AS (
  SELECT project_id, cluster, SAFE_DIVIDE(SUM(vm_net), SUM(node_hours)) AS price FROM priced_days GROUP BY 1, 2
),
-- Last resort: the account's net price per vCPU-hour of VMs (GKE nodes and others, vCPU + memory SKUs) x allocatable vCPUs
vcpu_price AS (
  SELECT SAFE_DIVIDE(SUM(IF(cost_class = 'CAPACITY', net_cost, 0)),
                     SUM(IF(cost_class = 'CAPACITY' AND REGEXP_CONTAINS(LOWER(IFNULL(sku_description, '')), r'\bcore\b|vcpu'), usage_amount, 0))) AS price
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service IN ('gke', 'compute') AND service_description = 'Compute Engine'
    AND usage_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 90 DAY)
),
recs AS (
  SELECT
    z.*,
    COALESCE(pp.price, pc.price, (SELECT price FROM vcpu_price) * z.cpu_per_node) AS price,
    CASE WHEN pp.price IS NOT NULL THEN 'node pool net price per node-hour (node VMs), last 90 days'
         WHEN pc.price IS NOT NULL THEN 'cluster average net price per node-hour, last 90 days'
         WHEN (SELECT price FROM vcpu_price) IS NOT NULL THEN 'account net VM price per vCPU-hour x allocatable vCPUs per node' END AS price_basis,
    IFNULL(pp.cud, FALSE) AS cud_covered
  FROM sized AS z
  LEFT JOIN price_pool AS pp USING (project_id, cluster, node_pool)
  LEFT JOIN price_cluster AS pc USING (project_id, cluster)
  LEFT JOIN autopilot AS ap USING (project_id, cluster)
  WHERE ap.cluster IS NULL
    AND z.rec_nodes <= ROUND(z.avg_nodes) - 1
)
SELECT
  TIMESTAMP_ADD(r.last_hour, INTERVAL 1 HOUR) AS as_of,
  'gke' AS service,
  'MONITORING' AS source,
  r.project_id, pj.environment, pj.owner_email, pj.department_name,
  r.location,
  'gke_node_pool' AS resource_type,
  r.cluster AS parent_id,
  r.node_pool AS resource_id,
  CONCAT(r.cluster, '/', r.node_pool) AS resource_label,
  'GKE_NODEPOOL_OVERPROVISIONED' AS rule,
  'COST' AS category,
  CAST(ROUND(r.avg_nodes, 1) AS FLOAT64) AS current_value,
  CAST(r.rec_nodes AS FLOAT64) AS recommended_value,
  'nodes' AS unit,
  FORMAT('avg %.1f nodes (max %d) of %.1f vCPU / %.0f GiB; requested p95 %d%% CPU, %d%% memory; CPU used %d%% of requests',
         r.avg_nodes, CAST(r.max_nodes AS INT64), r.cpu_per_node, r.mem_gib_per_node,
         CAST(ROUND(100 * IFNULL(r.cpu_fill_p95, 0)) AS INT64), CAST(ROUND(100 * IFNULL(r.mem_fill_p95, 0)) AS INT64),
         CAST(ROUND(100 * IFNULL(r.cpu_used_vs_req, 0)) AS INT64)) AS utilization_summary,
  ROUND((r.avg_nodes - r.rec_nodes) * 730 * r.price, 2) AS est_monthly_savings,
  ROUND(r.avg_nodes * 730 * r.price, 2) AS current_monthly_cost,
  ROUND(r.price, 6) AS unit_price,
  r.price_basis,
  r.cud_covered,
  w.window_days,
  r.hours AS hours_observed,
  FORMAT("Pods request at most %d%% of this pool's allocatable capacity (95th percentile; target %d%%), so %d nodes would hold them instead of %.1f. Lower the pool's node count (or its autoscaler minimum), use a smaller machine type, or let the cluster autoscaler with the optimize-utilization profile remove nodes.",
         CAST(ROUND(100 * r.fill_p95) AS INT64), CAST(ROUND(100 * r.fill_target) AS INT64), CAST(r.rec_nodes AS INT64), r.avg_nodes) AS details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype
FROM recs AS r
CROSS JOIN w
LEFT JOIN `${dataset}.vw_util_projects` AS pj ON pj.project_id = r.project_id
WHERE IFNULL((r.avg_nodes - r.rec_nodes) * 730 * r.price, 1e18) >= IFNULL(r.min_savings, 0)
UNION ALL
SELECT * FROM `${dataset}.vw_util_recommender` WHERE service = 'gke'
