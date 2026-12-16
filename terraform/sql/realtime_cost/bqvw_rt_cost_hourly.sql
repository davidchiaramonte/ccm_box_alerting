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
   REAL-TIME COST (LATENCY TRACK) - FILE 06 of 06
   Hourly rollup + validation against the billing export
   -------------------------------------------------------------------------------------
   vw_rt_cost_hourly        hourly estimates per project x service x method: hours frozen by
                            sp_rt_snapshot_hourly (file 10, as estimated at the time) plus live
                            estimates for complete hours after the latest snapshot
   vw_rt_validation_hourly  compares those hours with what the billing export shows once the hour
                            has matured (>= realtime_matured_hours old): gross and net, by service and
                            in total. Run ad hoc; it scans ~9 days of the export.

   [REVIEW REQUIRED - R1] Billing totals for hours younger than realtime_settled_hours can still move (late
   credits), so compare gross first; use net once hours are settled.
   ===================================================================================== */

WITH
last_snap AS (
  SELECT MAX(usage_hour) AS h FROM `${rt_dataset}.rt_cost_hourly_snapshot`
  WHERE usage_hour >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 40 DAY)
),
snap AS (
  SELECT usage_hour, project_id, service, method,
         SUM(gross_cost) AS gross_cost, SUM(est_net_cost) AS est_net_cost,
         SUM(uncovered_on_demand_cost) AS uncovered_on_demand_cost, 'SNAPSHOT' AS source
  FROM `${rt_dataset}.rt_cost_hourly_snapshot`
  WHERE usage_hour >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 40 DAY)
  GROUP BY 1, 2, 3, 4
),
w AS (
  SELECT TIMESTAMP_TRUNC(window_start, HOUR) AS usage_hour, COUNT(DISTINCT window_start) AS n_windows
  FROM `${rt_dataset}.vw_rt_samples`
  WHERE window_start > IFNULL((SELECT h FROM last_snap), TIMESTAMP '1970-01-01')
  GROUP BY 1
),
live AS (
  SELECT TIMESTAMP_TRUNC(c.window_start, HOUR) AS usage_hour, c.project_id, c.service, c.method,
         SUM(c.gross_cost) AS gross_cost, SUM(c.est_net_cost) AS est_net_cost,
         SUM(c.uncovered_on_demand_cost) AS uncovered_on_demand_cost, 'LIVE' AS source
  FROM `${rt_dataset}.rt_cost_5min_project_sku` AS c
  JOIN w ON w.usage_hour = TIMESTAMP_TRUNC(c.window_start, HOUR) AND w.n_windows = 12
  WHERE c.window_start > IFNULL((SELECT h FROM last_snap), TIMESTAMP '1970-01-01')
  GROUP BY 1, 2, 3, 4
)
SELECT * FROM snap
UNION ALL
SELECT * FROM live
