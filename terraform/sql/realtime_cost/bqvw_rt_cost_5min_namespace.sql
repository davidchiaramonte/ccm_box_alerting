/*
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
*/

/* =====================================================================================
   REAL-TIME COST (LATENCY TRACK) - FILE 05 of 06
   rt_cost_5min_namespace: estimated cost per 5-minute window x GKE cluster x namespace
   -------------------------------------------------------------------------------------
   Mirrors GKE cost allocation (split by resource REQUESTS):
     GKE Standard: cluster node cost = the cluster's share of the project's metered vCPU / RAM
       cost for that machine series (rt_cost_5min_project_sku, gce_core / gce_ram rows), by node
       vCPUs. Each namespace gets
         cpu_share x node vCPU cost + memory_share x node RAM cost
       where cpu_share = namespace CPU requests / node total CPU (same for memory).
       kube:system-overhead = (total - allocatable) / total; kube:unallocated = the rest.
     GKE Autopilot: pod requests x the Autopilot price per unit (from the project x SKU view).

   [REVIEW REQUIRED - R6] Covers node vCPU/RAM (Standard) and pod requests (Autopilot) only.
   Cluster fee, node boot disks and network are in rt_cost_5min_project_sku, not here.
   Autopilot handling is untested (the test cluster was Standard).
   [REVIEW REQUIRED - R5] Filter on window_start when querying.
   ===================================================================================== */

WITH
s AS (
  SELECT *, IF(REGEXP_CONTAINS(location, r'^[a-z]+-[a-z]+[0-9]+-[a-z]$'), REGEXP_REPLACE(location, r'-[a-z]$', ''), location) AS region,
         CASE WHEN machine_type IS NULL THEN NULL WHEN STARTS_WITH(machine_type, 'custom') THEN 'N1'
              ELSE UPPER(SPLIT(machine_type, '-')[OFFSET(0)]) END AS series,
         IFNULL(machine_type LIKE '%custom%', FALSE) AS is_custom
  FROM `${rt_dataset}.vw_rt_samples`
),
pxs AS (
  SELECT * FROM `${rt_dataset}.rt_cost_5min_project_sku` WHERE method = 'METRIC'
),
-- Project vCPUs per series (all VMs) vs. this cluster's node vCPUs per series
project_cores AS (
  SELECT window_start, project_id, region, series, is_custom, SUM(value) AS cores
  FROM s WHERE driver = 'gce_reserved_cores' GROUP BY 1, 2, 3, 4, 5
),
cluster_cores AS (
  SELECT window_start, project_id, region, cluster_name, series, is_custom, SUM(value) AS cores
  FROM s WHERE driver = 'gke_node_reserved_cores' GROUP BY 1, 2, 3, 4, 5, 6
),
series_cost AS (
  -- metered vCPU / RAM cost per project x region x series (matched back via the SKU description)
  SELECT p.window_start, p.project_id, p.region,
         COALESCE(REGEXP_EXTRACT(p.sku_description, r'^([A-Z][0-9]+[A-Z]?)\b'),
                  IF(REGEXP_CONTAINS(p.sku_description, r'(?i)^Compute optimized (Core|Ram) running in '), 'C2', NULL)) AS series,
         REGEXP_CONTAINS(p.sku_description, r'(?i)custom') AS is_custom,
         SUM(IF(p.price_driver = 'gce_core', p.gross_cost, 0)) AS core_gross,
         SUM(IF(p.price_driver = 'gce_core', p.est_net_cost, 0)) AS core_net,
         SUM(IF(p.price_driver = 'gce_ram', p.gross_cost, 0)) AS ram_gross,
         SUM(IF(p.price_driver = 'gce_ram', p.est_net_cost, 0)) AS ram_net
  FROM pxs AS p WHERE p.price_driver IN ('gce_core', 'gce_ram')
  GROUP BY 1, 2, 3, 4, 5
),
cluster_cost AS (
  SELECT c.window_start, c.project_id, c.region, c.cluster_name,
         SUM(SAFE_DIVIDE(c.cores, pc.cores) * sc.core_gross) AS core_gross,
         SUM(SAFE_DIVIDE(c.cores, pc.cores) * sc.core_net)   AS core_net,
         SUM(SAFE_DIVIDE(c.cores, pc.cores) * sc.ram_gross)  AS ram_gross,
         SUM(SAFE_DIVIDE(c.cores, pc.cores) * sc.ram_net)    AS ram_net
  FROM cluster_cores AS c
  JOIN project_cores AS pc USING (window_start, project_id, region, series, is_custom)
  LEFT JOIN series_cost AS sc USING (window_start, project_id, region, series, is_custom)
  GROUP BY 1, 2, 3, 4
),
node_capacity AS (
  SELECT window_start, project_id, cluster_name,
         SUM(IF(driver = 'k8s_node_total_cores', value, 0)) AS total_cores,
         SUM(IF(driver = 'k8s_node_allocatable_cores', value, 0)) AS alloc_cores,
         SUM(IF(driver = 'k8s_node_total_bytes', value, 0)) AS total_bytes,
         SUM(IF(driver = 'k8s_node_allocatable_bytes', value, 0)) AS alloc_bytes
  FROM s WHERE driver LIKE 'k8s_node_%' GROUP BY 1, 2, 3
),
ns_requests AS (
  SELECT window_start, project_id, cluster_name, namespace,
         SUM(IF(driver = 'k8s_container_request_cores', value, 0)) AS req_cores,
         SUM(IF(driver = 'k8s_container_request_bytes', value, 0)) AS req_bytes
  FROM s WHERE driver IN ('k8s_container_request_cores', 'k8s_container_request_bytes')
  GROUP BY 1, 2, 3, 4
),
shares AS (
  SELECT r.window_start, r.project_id, r.cluster_name, r.namespace, r.req_cores, r.req_bytes,
         SAFE_DIVIDE(r.req_cores, n.total_cores) AS cpu_share, SAFE_DIVIDE(r.req_bytes, n.total_bytes) AS mem_share
  FROM ns_requests AS r JOIN node_capacity AS n USING (window_start, project_id, cluster_name)
  UNION ALL
  SELECT window_start, project_id, cluster_name, 'kube:system-overhead', total_cores - alloc_cores, total_bytes - alloc_bytes,
         SAFE_DIVIDE(total_cores - alloc_cores, total_cores), SAFE_DIVIDE(total_bytes - alloc_bytes, total_bytes)
  FROM node_capacity
  UNION ALL
  SELECT n.window_start, n.project_id, n.cluster_name, 'kube:unallocated',
         GREATEST(0, n.alloc_cores - IFNULL(SUM(r.req_cores), 0)), GREATEST(0, n.alloc_bytes - IFNULL(SUM(r.req_bytes), 0)),
         GREATEST(0, SAFE_DIVIDE(n.alloc_cores - IFNULL(SUM(r.req_cores), 0), n.total_cores)),
         GREATEST(0, SAFE_DIVIDE(n.alloc_bytes - IFNULL(SUM(r.req_bytes), 0), n.total_bytes))
  FROM node_capacity AS n LEFT JOIN ns_requests AS r USING (window_start, project_id, cluster_name)
  GROUP BY n.window_start, n.project_id, n.cluster_name, n.alloc_cores, n.alloc_bytes, n.total_cores, n.total_bytes
),
standard_rows AS (
  SELECT sh.window_start, sh.project_id, cc.region, sh.cluster_name, sh.namespace, 'STANDARD' AS cluster_mode,
         sh.req_cores AS cpu_requested, sh.req_bytes / POW(2, 30) AS memory_requested_gib,
         sh.cpu_share, sh.mem_share,
         IFNULL(sh.cpu_share * cc.core_gross, 0) + IFNULL(sh.mem_share * cc.ram_gross, 0) AS gross_cost,
         IFNULL(sh.cpu_share * cc.core_net, 0) + IFNULL(sh.mem_share * cc.ram_net, 0) AS est_net_cost
  FROM shares AS sh
  JOIN cluster_cost AS cc USING (window_start, project_id, cluster_name)
),
autopilot_unit AS (
  SELECT window_start, project_id, region, price_driver,
         SAFE_DIVIDE(SUM(gross_cost), SUM(usage_amount)) AS gross_per_unit,
         SAFE_DIVIDE(SUM(est_net_cost), SUM(usage_amount)) AS net_per_unit
  FROM pxs WHERE price_driver IN ('autopilot_cpu', 'autopilot_memory')
  GROUP BY 1, 2, 3, 4
),
autopilot_rows AS (
  SELECT u.window_start, u.project_id, u.region, u.cluster_name, u.namespace, 'AUTOPILOT' AS cluster_mode,
         SUM(IF(u.price_driver = 'autopilot_cpu', u.base_qty / (u.window_seconds / 3600), 0)) AS cpu_requested,
         SUM(IF(u.price_driver = 'autopilot_memory', u.base_qty / (u.window_seconds / 3600), 0)) AS memory_requested_gib,
         CAST(NULL AS FLOAT64) AS cpu_share, CAST(NULL AS FLOAT64) AS mem_share,
         SUM(u.base_qty * a.gross_per_unit) AS gross_cost, SUM(u.base_qty * a.net_per_unit) AS est_net_cost
  FROM `${rt_dataset}.vw_rt_driver_usage` AS u
  JOIN autopilot_unit AS a USING (window_start, project_id, region, price_driver)
  WHERE u.price_driver IN ('autopilot_cpu', 'autopilot_memory')
  GROUP BY 1, 2, 3, 4, 5
)
SELECT window_start, TIMESTAMP_ADD(window_start, INTERVAL 300 SECOND) AS window_end, * EXCEPT (window_start)
FROM standard_rows
UNION ALL
SELECT window_start, TIMESTAMP_ADD(window_start, INTERVAL 300 SECOND), * EXCEPT (window_start)
FROM autopilot_rows
