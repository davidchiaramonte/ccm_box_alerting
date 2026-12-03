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
   REAL-TIME COST (LATENCY TRACK) - FILE 10
   Hourly snapshot: freezes each completed hour's estimate as it was made
   -------------------------------------------------------------------------------------
   The 5-minute views price every window with the CURRENT reference tables (file 02), so without
   this, past hours would be re-priced every hour. sp_rt_snapshot_hourly (called by the collector
   after each load) appends every hour that is complete (all 12 windows) and settled (ended at
   least v_settle_minutes ago, longer than the collector's re-read lookback) and not yet stored.

   vw_rt_cost_hourly (file 06) reads these frozen hours, plus live estimates for the hours after
   the latest snapshot, so validation and the alert baselines see what was actually estimated.
   ===================================================================================== */

CREATE TABLE IF NOT EXISTS `${rt_dataset}.rt_cost_hourly_snapshot` (
  usage_hour               TIMESTAMP NOT NULL,
  project_id               STRING,
  service                  STRING,
  sku_id                   STRING,
  sku_description          STRING,
  region                   STRING,
  method                   STRING    OPTIONS (description = 'METRIC or RUN_RATE'),
  price_driver             STRING,
  usage_amount             FLOAT64,
  pricing_unit             STRING,
  gross_cost               FLOAT64,
  est_net_cost             FLOAT64,
  uncovered_on_demand_cost FLOAT64,
  snapshot_at              TIMESTAMP NOT NULL OPTIONS (description = 'When the hour was frozen')
)
PARTITION BY DATE(usage_hour)
CLUSTER BY service, project_id
OPTIONS (description = 'Real-time hourly estimates as they were made (one freeze per completed hour)');

CREATE OR REPLACE PROCEDURE `${rt_dataset}.sp_rt_snapshot_hourly`()
OPTIONS (description = 'Appends completed, settled hours of real-time estimates to rt_cost_hourly_snapshot')
BEGIN
  DECLARE v_settle_minutes INT64 DEFAULT 50;  -- > collector LOOKBACK_MINUTES (45) so late points are in
  DECLARE v_now TIMESTAMP DEFAULT CURRENT_TIMESTAMP();
  DECLARE v_last TIMESTAMP DEFAULT (
    SELECT MAX(usage_hour) FROM `${rt_dataset}.rt_cost_hourly_snapshot`
    WHERE usage_hour >= TIMESTAMP_SUB(v_now, INTERVAL 8 DAY));

  INSERT INTO `${rt_dataset}.rt_cost_hourly_snapshot`
  WITH complete_hours AS (
    SELECT TIMESTAMP_TRUNC(window_start, HOUR) AS usage_hour
    FROM `${rt_dataset}.vw_rt_samples`
    WHERE window_start > IFNULL(v_last, TIMESTAMP_SUB(v_now, INTERVAL 8 DAY))
    GROUP BY 1
    HAVING COUNT(DISTINCT window_start) = 12
       AND TIMESTAMP_ADD(TIMESTAMP_TRUNC(MIN(window_start), HOUR), INTERVAL 60 + v_settle_minutes MINUTE) <= v_now
  )
  SELECT TIMESTAMP_TRUNC(c.window_start, HOUR) AS usage_hour, c.project_id, c.service, c.sku_id, c.sku_description,
         c.region, c.method, c.price_driver, SUM(c.usage_amount), ANY_VALUE(c.pricing_unit),
         SUM(c.gross_cost), SUM(c.est_net_cost), SUM(c.uncovered_on_demand_cost), v_now
  FROM `${rt_dataset}.rt_cost_5min_project_sku` AS c
  JOIN complete_hours AS h ON TIMESTAMP_TRUNC(c.window_start, HOUR) = h.usage_hour
  WHERE c.window_start > IFNULL(v_last, TIMESTAMP_SUB(v_now, INTERVAL 8 DAY))
  GROUP BY 1, 2, 3, 4, 5, 6, 7, 8;
END;
