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
rt AS (
  SELECT usage_hour, service,
         SUM(gross_cost) AS rt_gross, SUM(est_net_cost) AS rt_net,
         SUM(IF(method = 'METRIC', gross_cost, 0)) AS rt_metric_gross
  FROM `${rt_dataset}.vw_rt_cost_hourly`
  GROUP BY 1, 2
),
bill AS (
  SELECT TIMESTAMP_TRUNC(usage_start_time, HOUR) AS usage_hour, service.description AS service,
         SUM(cost) AS bill_gross,
         -- Net cost = cost + all credits except promotions (same definition as CCM's total_net_cost)
         SUM(cost) + SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE IFNULL(c.type, '') != 'PROMOTION')) AS bill_net
  FROM `${billing_export}`
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 10 DAY)
    AND usage_start_time >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 9 DAY)
    AND usage_start_time <  TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL ${matured_hours + 1} HOUR)
    AND IFNULL(cost_type, 'regular') != 'tax'
  GROUP BY 1, 2
),
j AS (
  SELECT COALESCE(rt.usage_hour, b.usage_hour) AS usage_hour, COALESCE(rt.service, b.service) AS service,
         IFNULL(rt.rt_gross, 0) AS rt_gross, IFNULL(rt.rt_net, 0) AS rt_net, IFNULL(rt.rt_metric_gross, 0) AS rt_metric_gross,
         IFNULL(b.bill_gross, 0) AS bill_gross, IFNULL(b.bill_net, 0) AS bill_net
  FROM rt FULL OUTER JOIN bill AS b USING (usage_hour, service)
  WHERE COALESCE(rt.usage_hour, b.usage_hour) IN (SELECT usage_hour FROM rt)
    AND COALESCE(rt.usage_hour, b.usage_hour) < TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL ${matured_hours + 1} HOUR)
)
SELECT usage_hour, service, rt_gross, bill_gross, rt_net, bill_net, rt_metric_gross,
       SAFE_DIVIDE(rt_gross - bill_gross, ABS(bill_gross)) AS gross_pct_error,
       SAFE_DIVIDE(rt_net - bill_net, ABS(bill_net)) AS net_pct_error
FROM j
UNION ALL
SELECT usage_hour, '(ALL SERVICES)', SUM(rt_gross), SUM(bill_gross), SUM(rt_net), SUM(bill_net), SUM(rt_metric_gross),
       SAFE_DIVIDE(SUM(rt_gross) - SUM(bill_gross), ABS(SUM(bill_gross))),
       SAFE_DIVIDE(SUM(rt_net) - SUM(bill_net), ABS(SUM(bill_net)))
FROM j GROUP BY usage_hour
