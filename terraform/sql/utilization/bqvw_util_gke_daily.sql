/* =====================================================================================
   vw_util_gke_daily: GKE node pool capacity, requests, usage and cost per day, for dashboards
   -------------------------------------------------------------------------------------
   One row per day x cluster x node pool (Cloud Monitoring, node label cloud.google.com/gke-nodepool):
   nodes, allocatable vCPU / memory, CPU and memory requested by pods (summed per node, then per pool),
   CPU and memory used (non-evictable), and the ratios requested / allocatable (how full the pool is
   for the scheduler and cluster autoscaler) and used / requested. Cost from the detailed export (GKE
   cluster / node pool labels): the pool's node VMs and disks; cluster-level Kubernetes Engine fees
   (cluster management, Autopilot pods) are on a row with node_pool = '(cluster)'. is_autopilot = the
   cluster billed Autopilot SKUs that day. Days in ${time_zone}.
   ===================================================================================== */
WITH m AS (
  SELECT
    usage_date AS ds, project_id, location, parent_id AS cluster, resource_id AS node_pool,
    MAX(IF(metric = 'node_count', value_mean, NULL)) AS nodes,
    MAX(IF(metric = 'node_count', value_max, NULL)) AS nodes_max,
    MAX(IF(metric = 'cpu_allocatable', value_mean, NULL)) AS cpu_allocatable,
    MAX(IF(metric = 'memory_allocatable', value_mean, NULL)) AS memory_allocatable,
    MAX(IF(metric = 'cpu_requested', value_mean, NULL)) AS cpu_requested,
    MAX(IF(metric = 'cpu_requested', value_p95, NULL)) AS cpu_requested_p95,
    MAX(IF(metric = 'memory_requested', value_mean, NULL)) AS memory_requested,
    MAX(IF(metric = 'memory_requested', value_p95, NULL)) AS memory_requested_p95,
    MAX(IF(metric = 'cpu_used', value_mean, NULL)) AS cpu_used,
    MAX(IF(metric = 'cpu_used', value_p95, NULL)) AS cpu_used_p95,
    MAX(IF(metric = 'memory_used', value_mean, NULL)) AS memory_used,
    MAX(IF(metric = 'memory_used', value_max, NULL)) AS memory_used_max,
    MAX(IF(metric = 'node_count', hours, NULL)) AS hours_observed
  FROM `${dataset}.util_metrics_daily`
  WHERE service = 'gke'
  GROUP BY ds, project_id, location, cluster, node_pool
),
cost AS (
  SELECT
    usage_date AS ds, project_id, k8s_cluster AS cluster, IFNULL(k8s_node_pool, '(cluster)') AS node_pool,
    SUM(IF(service_description = 'Compute Engine' AND cost_class = 'CAPACITY', net_cost, 0)) AS node_vm_net_cost,
    SUM(IF(service_description = 'Compute Engine' AND cost_class != 'CAPACITY', net_cost, 0)) AS node_disk_other_net_cost,
    SUM(IF(service_description != 'Compute Engine', net_cost, 0)) AS cluster_fee_net_cost,
    SUM(net_cost) AS net_cost,
    SUM(gross_cost) AS gross_cost,
    LOGICAL_OR(cud_credits != 0 OR spend_cud_usage) AS cud_covered,
    LOGICAL_OR(REGEXP_CONTAINS(LOWER(IFNULL(sku_description, '')), r'autopilot')) AS autopilot_sku
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service = 'gke' AND k8s_cluster IS NOT NULL
  GROUP BY ds, project_id, cluster, node_pool
),
autopilot AS (
  SELECT ds, project_id, cluster, LOGICAL_OR(autopilot_sku) AS is_autopilot FROM cost GROUP BY 1, 2, 3
),
rows_ AS (
  SELECT
    COALESCE(m.ds, c.ds) AS ds, COALESCE(m.project_id, c.project_id) AS project_id, m.location,
    COALESCE(m.cluster, c.cluster) AS cluster, COALESCE(m.node_pool, c.node_pool) AS node_pool,
    m.* EXCEPT (ds, project_id, location, cluster, node_pool),
    c.* EXCEPT (ds, project_id, cluster, node_pool, autopilot_sku)
  FROM m
  FULL OUTER JOIN cost AS c ON c.ds = m.ds AND c.project_id = m.project_id AND c.cluster = m.cluster AND c.node_pool = m.node_pool
)
SELECT
  r.ds, r.project_id, p.environment, p.owner_email, p.department_name,
  r.location, r.cluster, r.node_pool,
  CONCAT(IFNULL(r.cluster, '?'), '/', IFNULL(r.node_pool, '?')) AS cluster_node_pool,
  IFNULL(a.is_autopilot, FALSE) AS is_autopilot,
  r.nodes, r.nodes_max,
  r.cpu_allocatable, r.memory_allocatable / POW(1024, 3) AS memory_allocatable_gib,
  r.cpu_requested, r.cpu_requested_p95,
  r.memory_requested / POW(1024, 3) AS memory_requested_gib, r.memory_requested_p95 / POW(1024, 3) AS memory_requested_p95_gib,
  r.cpu_used, r.cpu_used_p95, r.memory_used / POW(1024, 3) AS memory_used_gib, r.memory_used_max / POW(1024, 3) AS memory_used_max_gib,
  SAFE_DIVIDE(r.cpu_requested, r.cpu_allocatable) AS cpu_request_ratio,
  SAFE_DIVIDE(r.memory_requested, r.memory_allocatable) AS memory_request_ratio,
  SAFE_DIVIDE(r.cpu_used, r.cpu_allocatable) AS cpu_usage_ratio,
  SAFE_DIVIDE(r.memory_used, r.memory_allocatable) AS memory_usage_ratio,
  SAFE_DIVIDE(r.cpu_used, r.cpu_requested) AS cpu_used_vs_requested,
  r.hours_observed,
  r.node_vm_net_cost, r.node_disk_other_net_cost, r.cluster_fee_net_cost,
  SAFE_DIVIDE(r.node_vm_net_cost, r.nodes * r.hours_observed) AS node_hour_net_price,
  r.net_cost, r.gross_cost, r.cud_covered
FROM rows_ AS r
LEFT JOIN autopilot AS a ON a.ds = r.ds AND a.project_id = r.project_id AND a.cluster = r.cluster
LEFT JOIN `${dataset}.vw_util_projects` AS p ON p.project_id = r.project_id
