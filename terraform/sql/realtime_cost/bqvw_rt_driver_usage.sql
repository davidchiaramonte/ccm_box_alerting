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
   REAL-TIME COST (LATENCY TRACK) - FILE 03 of 06
   vw_rt_samples (deduplicated) and vw_rt_driver_usage (samples -> billable quantities)
   -------------------------------------------------------------------------------------
   The collector re-reads overlapping windows, so vw_rt_samples keeps the newest copy of each
   (window, driver, dimensions) row.

   vw_rt_driver_usage converts each sample into a quantity in a base unit, tagged with the
   price_driver that prices it:
     gce_core          vCPU-hours  (reserved_cores x window hours), by machine series
     gce_ram           GiB-hours   (vCPU-hours x rt_ref_gib_per_core)
     autopilot_cpu/memory   pod request vCPU-hours / GiB-hours (clusters with no node VMs)
     bigtable_node     node-hours;  bigtable_*_storage  GiB-months
     pubsub_throughput bytes (topic publish + subscription delivery)
     net_*_egress      bytes, classified by destination
     nat_processing    bytes (sent + received)

   [REVIEW REQUIRED - R2] Spot / preemptible VMs are counted as on-demand vCPUs (the metric does
   not expose the provisioning model), so they are over-estimated here.
   [REVIEW REQUIRED - R3] Egress classes: EXTERNAL = internet; CLOUD in another zone of the same
   region = inter-zone; CLOUD in another region = inter-region; same zone / GOOGLE_INTERNAL /
   unknown are treated as free. vm_flow metrics are sampled estimates.
   ===================================================================================== */

WITH s AS (
  SELECT
    *,
    window_seconds / 3600 AS hours,
    -- zone (us-west1-a) -> region (us-west1); regions pass through
    IF(REGEXP_CONTAINS(location, r'^[a-z]+-[a-z]+[0-9]+-[a-z]$'), REGEXP_REPLACE(location, r'-[a-z]$', ''), location) AS region,
    CASE WHEN machine_type IS NULL THEN NULL
         WHEN STARTS_WITH(machine_type, 'custom') THEN 'N1'
         ELSE UPPER(SPLIT(machine_type, '-')[OFFSET(0)]) END AS series,
    IFNULL(machine_type LIKE '%custom%', FALSE) AS is_custom
  FROM `${rt_dataset}.vw_rt_samples`
),
ram_ratio AS (
  SELECT project_id, region, cud_series, is_custom, gib_per_core FROM `${rt_dataset}.rt_ref_gib_per_core`
),
series_ram_ratio AS (
  SELECT region, cud_series, is_custom, AVG(gib_per_core) AS gib_per_core
  FROM `${rt_dataset}.rt_ref_gib_per_core` GROUP BY 1, 2, 3
),
gke_node_windows AS (
  SELECT DISTINCT window_start, project_id, cluster_name FROM s WHERE driver = 'gke_node_reserved_cores'
)
-- GCE / GKE Standard vCPUs
SELECT window_start, window_seconds, project_id, region, 'gce_core' AS price_driver, series AS cud_series, is_custom,
       CAST(NULL AS STRING) AS cluster_name, CAST(NULL AS STRING) AS namespace, CAST(NULL AS STRING) AS resource_id,
       value * hours AS base_qty, 'hour' AS base_unit, driver AS source_driver
FROM s WHERE driver = 'gce_reserved_cores'
UNION ALL
-- RAM, from vCPUs x learned GiB per vCPU   [REVIEW REQUIRED - R2] 4 GiB/vCPU if never seen in billing
SELECT s.window_start, s.window_seconds, s.project_id, s.region, 'gce_ram', s.series, s.is_custom, NULL, NULL, NULL,
       s.value * s.hours * COALESCE(r.gib_per_core, sr.gib_per_core, 4.0), 'gibibyte hour', s.driver
FROM s
LEFT JOIN ram_ratio AS r
  ON r.project_id = s.project_id AND r.region = s.region AND r.cud_series = s.series AND r.is_custom = s.is_custom
LEFT JOIN series_ram_ratio AS sr
  ON sr.region = s.region AND sr.cud_series = s.series AND sr.is_custom = s.is_custom
WHERE s.driver = 'gce_reserved_cores'
UNION ALL
-- GKE Autopilot: pod requests in clusters that expose no node VMs
SELECT s.window_start, s.window_seconds, s.project_id, s.region,
       IF(s.driver = 'k8s_container_request_cores', 'autopilot_cpu', 'autopilot_memory'), NULL, FALSE, s.cluster_name, s.namespace, NULL,
       IF(s.driver = 'k8s_container_request_cores', s.value, s.value / POW(2, 30)) * s.hours,
       IF(s.driver = 'k8s_container_request_cores', 'hour', 'gibibyte hour'), s.driver
FROM s
LEFT JOIN gke_node_windows AS n USING (window_start, project_id, cluster_name)
WHERE s.driver IN ('k8s_container_request_cores', 'k8s_container_request_bytes') AND n.cluster_name IS NULL
UNION ALL
-- Bigtable
SELECT window_start, window_seconds, project_id, region, 'bigtable_node', NULL, FALSE, NULL, NULL, resource_id,
       value * hours, 'hour', driver
FROM s WHERE driver = 'bigtable_node_count'
UNION ALL
SELECT window_start, window_seconds, project_id, region,
       IF(UPPER(IFNULL(dim_1, 'SSD')) LIKE '%HDD%', 'bigtable_hdd_storage', 'bigtable_ssd_storage'), NULL, FALSE, NULL, NULL, resource_id,
       value / POW(2, 30) * hours / 730, 'gibibyte month', driver
FROM s WHERE driver = 'bigtable_disk_bytes'
UNION ALL
-- Pub/Sub throughput (topic publish + subscription delivery)
SELECT window_start, window_seconds, project_id, 'global', 'pubsub_throughput', NULL, FALSE, NULL, NULL, resource_id,
       value, 'byte', driver
FROM s WHERE driver IN ('pubsub_topic_byte_cost', 'pubsub_subscription_byte_cost')
UNION ALL
-- VM egress by destination   [REVIEW REQUIRED - R3]
SELECT window_start, window_seconds, project_id, region,
       CASE
         WHEN dim_1 = 'EXTERNAL' THEN 'net_internet_egress'
         WHEN dim_1 = 'CLOUD' AND REGEXP_CONTAINS(dim_2, r'^[a-z]+-[a-z]+[0-9]+-[a-z]$') AND dim_2 != location
              AND REGEXP_REPLACE(dim_2, r'-[a-z]$', '') = region THEN 'net_inter_zone_egress'
         WHEN dim_1 = 'CLOUD' AND REGEXP_CONTAINS(dim_2, r'^[a-z]+-[a-z]+[0-9]+(-[a-z])?$')
              AND REGEXP_REPLACE(dim_2, r'-[a-z]$', '') != region THEN 'net_inter_region_egress'
       END,
       NULL, FALSE, NULL, NULL, NULL, value, 'byte', driver
FROM s WHERE driver = 'vm_egress_bytes'
UNION ALL
-- Cloud NAT data processing
SELECT window_start, window_seconds, project_id, region, 'nat_processing', NULL, FALSE, NULL, NULL, resource_id,
       value, 'byte', driver
FROM s WHERE driver IN ('nat_sent_bytes', 'nat_received_bytes')
