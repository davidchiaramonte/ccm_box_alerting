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
   REAL-TIME COST (LATENCY TRACK) - FILE 04 of 06
   rt_cost_5min_project_sku: estimated cost per 5-minute window x project x SKU x region
   -------------------------------------------------------------------------------------
   Two kinds of rows, so window totals cover ALL spend:
     METRIC    metric-driven usage (file 03) x unit price learned from billing (file 02)
     RUN_RATE  SKUs without a metric driver (or whose driver has no samples for that project):
               recent matured hourly run rate / 12

   Unit price choice (price_level): 1 = same project + region (+ machine series),
   2 = any project, same region, 3 = same project, any region, 4 = any project / region,
   5 = rt_fallback_prices (list price). Within a level, the SKU with the most recent usage wins.

   Net cost:
     CUD-eligible vCPU / RAM: coverage = min(1, committed / eligible usage rate across ALL
       projects) per series x resource x region (billing-account sharing);
       est_net = gross x (1 - coverage) x (1 + other credit factor);
       uncovered_on_demand_cost = gross x (1 - coverage)   <- spend-CUD purchase signal
       (the commitment fee itself is a RUN_RATE row, as in the bill)
     Everything else: gross x settled net/gross ratio of that SKU.

   [REVIEW REQUIRED - R4] Fallback list prices are approximate; a free tier makes the learned
   price 0 (then the estimate is 0 too, matching the bill until the tier runs out).
   [REVIEW REQUIRED - R5] Filter on window_start (e.g. last few hours) when querying: the view
   expands run-rate SKUs over every window of the last 8 days.
   ===================================================================================== */

WITH
usage AS (
  SELECT window_start, window_seconds, project_id, region, price_driver, cud_series, is_custom,
         ANY_VALUE(base_unit) AS base_unit, SUM(base_qty) AS base_qty
  FROM `${rt_dataset}.vw_rt_driver_usage`
  WHERE price_driver IS NOT NULL
  GROUP BY 1, 2, 3, 4, 5, 6, 7
),
prices AS (
  SELECT * FROM `${rt_dataset}.rt_ref_sku_prices`
  WHERE price_driver IS NOT NULL AND unit_price IS NOT NULL
),
candidates AS (
  SELECT
    u.*, p.service, p.sku_id, p.sku_description, p.region AS price_region, p.pricing_unit, p.unit_price,
    p.other_credit_factor, p.net_ratio, p.matured_usage,
    CASE
      WHEN p.project_id = u.project_id AND p.region = u.region THEN 1
      WHEN p.region = u.region THEN 2
      WHEN p.project_id = u.project_id THEN 3
      ELSE 4
    END AS price_level
  FROM usage AS u
  JOIN prices AS p
    ON p.price_driver = u.price_driver
   AND (u.price_driver NOT IN ('gce_core', 'gce_ram')
        OR (p.cud_series = u.cud_series AND p.is_custom = u.is_custom AND p.region = u.region))
  UNION ALL
  SELECT u.*,
    CASE WHEN u.price_driver LIKE 'bigtable%' THEN 'Cloud Bigtable' WHEN u.price_driver LIKE 'pubsub%' THEN 'Cloud Pub/Sub'
         WHEN u.price_driver LIKE 'autopilot%' THEN 'Kubernetes Engine' WHEN u.price_driver = 'nat_processing' THEN 'Networking'
         ELSE 'Compute Engine' END,
    CAST(NULL AS STRING), CONCAT('(list price fallback) ', u.price_driver), u.region, f.pricing_unit, f.unit_price,
    CAST(NULL AS FLOAT64), CAST(NULL AS FLOAT64), 0.0, 5
  FROM usage AS u
  JOIN `${rt_dataset}.rt_fallback_prices` AS f ON f.price_driver = u.price_driver
),
chosen AS (
  SELECT * EXCEPT (rn)
  FROM (
    SELECT c.*, ROW_NUMBER() OVER (
             PARTITION BY window_start, project_id, region, price_driver, cud_series, is_custom
             ORDER BY price_level, matured_usage DESC) AS rn
    FROM candidates AS c
  )
  WHERE rn = 1
),
priced AS (
  SELECT
    c.*,
    c.base_qty * CASE
      WHEN c.base_unit = c.pricing_unit THEN 1
      WHEN c.base_unit = 'gibibyte hour'  AND c.pricing_unit = 'gibibyte month' THEN 1 / 730
      WHEN c.base_unit = 'gibibyte month' AND c.pricing_unit = 'gibibyte hour'  THEN 730
      WHEN c.base_unit = 'byte' AND c.pricing_unit = 'gibibyte' THEN 1 / POW(2, 30)
      WHEN c.base_unit = 'byte' AND c.pricing_unit = 'tebibyte' THEN 1 / POW(2, 40)
      WHEN c.base_unit = 'byte' AND c.pricing_unit = 'mebibyte' THEN 1 / POW(2, 20)
      WHEN c.base_unit = 'byte' AND c.pricing_unit = 'gigabyte' THEN 1 / 1e9
      WHEN c.base_unit = 'byte' AND c.pricing_unit = 'terabyte' THEN 1 / 1e12
    END AS usage_amount,
    c.price_driver IN ('gce_core', 'gce_ram') AND NOT c.is_custom AS is_cud_eligible,
    IF(c.price_driver = 'gce_core', 'Core', IF(c.price_driver = 'gce_ram', 'Ram', NULL)) AS cud_resource
  FROM chosen AS c
),
eligible_rate AS (
  -- eligible usage per hour across all projects (billing-account sharing)
  SELECT window_start, cud_series, cud_resource, region, SUM(base_qty) / ANY_VALUE(window_seconds / 3600) AS eligible_per_hour
  FROM priced WHERE is_cud_eligible
  GROUP BY 1, 2, 3, 4
),
coverage AS (
  SELECT e.*, IFNULL(m.committed_qty, 0) AS committed_qty,
         LEAST(1.0, SAFE_DIVIDE(IFNULL(m.committed_qty, 0), e.eligible_per_hour)) AS coverage_ratio
  FROM eligible_rate AS e
  LEFT JOIN `${rt_dataset}.rt_ref_commitments` AS m USING (cud_series, cud_resource, region)
),
metric_rows AS (
  SELECT
    p.window_start, p.window_seconds, p.project_id, p.service, p.sku_id, p.sku_description, p.region,
    'METRIC' AS method, p.price_driver, p.price_level, p.usage_amount, p.pricing_unit, p.unit_price,
    p.usage_amount * p.unit_price AS gross_cost,
    IF(p.is_cud_eligible,
       p.usage_amount * p.unit_price * (1 - IFNULL(c.coverage_ratio, 0)) * (1 + IFNULL(p.other_credit_factor, 0)),
       p.usage_amount * p.unit_price * IFNULL(p.net_ratio, 1)) AS est_net_cost,
    p.is_cud_eligible, c.coverage_ratio,
    IF(p.is_cud_eligible, p.usage_amount * p.unit_price * (1 - IFNULL(c.coverage_ratio, 0)), NULL) AS uncovered_on_demand_cost
  FROM priced AS p
  LEFT JOIN coverage AS c
    ON p.is_cud_eligible AND c.window_start = p.window_start AND c.cud_series = p.cud_series
   AND c.cud_resource = p.cud_resource AND c.region = p.region
),
windows AS (
  SELECT DISTINCT window_start, window_seconds FROM `${rt_dataset}.vw_rt_samples`
),
metered_drivers AS (
  SELECT DISTINCT window_start, project_id, price_driver FROM usage
),
run_rate_rows AS (
  SELECT
    w.window_start, w.window_seconds, r.project_id, r.service, r.sku_id, r.sku_description, r.region,
    'RUN_RATE' AS method, r.price_driver, CAST(NULL AS INT64) AS price_level,
    r.hourly_usage * w.window_seconds / 3600 AS usage_amount, r.pricing_unit,
    SAFE_DIVIDE(r.hourly_gross, r.hourly_usage) AS unit_price,
    r.hourly_gross * w.window_seconds / 3600 AS gross_cost,
    r.hourly_gross * w.window_seconds / 3600 * IFNULL(p.net_ratio, 1) AS est_net_cost,
    FALSE AS is_cud_eligible, CAST(NULL AS FLOAT64) AS coverage_ratio, CAST(NULL AS FLOAT64) AS uncovered_on_demand_cost
  FROM `${rt_dataset}.rt_ref_run_rate` AS r
  CROSS JOIN windows AS w
  LEFT JOIN `${rt_dataset}.rt_ref_sku_prices` AS p
    ON p.project_id IS NOT DISTINCT FROM r.project_id AND p.sku_id = r.sku_id AND p.region = r.region
  LEFT JOIN metered_drivers AS m
    ON m.window_start = w.window_start AND m.project_id IS NOT DISTINCT FROM r.project_id AND m.price_driver = r.price_driver
  WHERE r.hourly_gross != 0
    AND m.price_driver IS NULL
)
SELECT
  window_start, TIMESTAMP_ADD(window_start, INTERVAL window_seconds SECOND) AS window_end,
  project_id, service, sku_id, sku_description, region, method, price_driver, price_level,
  usage_amount, pricing_unit, unit_price, gross_cost, est_net_cost,
  is_cud_eligible, coverage_ratio, uncovered_on_demand_cost
FROM metric_rows
UNION ALL
SELECT
  window_start, TIMESTAMP_ADD(window_start, INTERVAL window_seconds SECOND),
  project_id, service, sku_id, sku_description, region, method, price_driver, price_level,
  usage_amount, pricing_unit, unit_price, gross_cost, est_net_cost,
  is_cud_eligible, coverage_ratio, uncovered_on_demand_cost
FROM run_rate_rows
