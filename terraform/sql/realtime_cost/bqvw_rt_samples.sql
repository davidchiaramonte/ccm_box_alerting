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

SELECT * EXCEPT (rn)
FROM (
  SELECT s.*,
    ROW_NUMBER() OVER (
      PARTITION BY window_start, driver, project_id, location, machine_type, cluster_name, namespace,
                   resource_id, dim_1, dim_2
      ORDER BY collected_at DESC) AS rn
  FROM `${rt_dataset}.rt_metric_samples` AS s
  WHERE window_start >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 8 DAY)
)
WHERE rn = 1
