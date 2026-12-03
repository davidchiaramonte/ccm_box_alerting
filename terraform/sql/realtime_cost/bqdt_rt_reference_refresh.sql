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
   REAL-TIME COST (LATENCY TRACK) - FILE 02 of 06
   Hourly reference refresh: unit prices, credit ratios, RAM-per-core, commitments, run rates
   -------------------------------------------------------------------------------------
   Schedule HOURLY (BigQuery scheduled query). Reads ~9 days of the billing export once an hour
   so the 5-minute views (files 03-05) never scan the export themselves.

   Everything is learned from the customer's own billing data:
     rt_ref_sku_prices      unit price = cost / usage per project x SKU x region over matured
                            hours of the last price_days days (the account's effective list or
                            contract price), plus credit ratios from settled hours
     rt_ref_gib_per_core    RAM GiB-hours per vCPU-hour per project x region x machine series
                            (turns metric vCPUs into RAM usage)
     rt_ref_commitments     latest committed vCPUs / GiB per series x region ("Commitment v1:"
                            fee SKUs) for resource-CUD coverage
     rt_ref_run_rate        median hourly gross per SKU over recent matured hours: used for
                            spend that has no metric driver
     rt_ref_hourly_history  matured hourly gross / net per project x SKU (alert baselines)

   [REVIEW REQUIRED - R1] v_matured_hours should match the accuracy track's
   maturing_after_hours (hours after which a usage hour is ~complete in the export).
   ===================================================================================== */

BEGIN
  DECLARE v_matured_hours  INT64 DEFAULT 12;  -- usage hours younger than this are still arriving
  DECLARE v_settled_hours  INT64 DEFAULT 48;  -- credits treated as final after this
  DECLARE v_price_days     INT64 DEFAULT 7;   -- price / ratio lookback
  DECLARE v_run_rate_hours INT64 DEFAULT 6;   -- matured hours for the run-rate median
  DECLARE v_frontier_slack INT64 DEFAULT 3;   -- hours before a service's newest billed hour that are still partial
  DECLARE v_now TIMESTAMP DEFAULT CURRENT_TIMESTAMP();

  CREATE TEMP TABLE billing_hourly AS
  SELECT
    TIMESTAMP_TRUNC(usage_start_time, HOUR) AS usage_hour,
    project.id AS project_id,
    service.description AS service,
    sku.id AS sku_id,
    sku.description AS sku_description,
    COALESCE(NULLIF(location.region, ''), 'global') AS region,
    ANY_VALUE(usage.pricing_unit) AS pricing_unit,
    SUM(usage.amount_in_pricing_units) AS usage_amount,
    SUM(cost) AS gross_cost,
    SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE c.type = 'COMMITTED_USAGE_DISCOUNT')) AS cud_credits,
    SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE IFNULL(c.type, '') != 'COMMITTED_USAGE_DISCOUNT')) AS other_credits
  FROM `${billing_export}`
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(v_now, INTERVAL v_price_days + 2 DAY)
    AND usage_start_time >= TIMESTAMP_SUB(v_now, INTERVAL v_price_days + 1 DAY)
    AND IFNULL(cost_type, 'regular') != 'tax'
  GROUP BY 1, 2, 3, 4, 5, 6;

  CREATE TEMP TABLE sku_class AS
  SELECT DISTINCT b.service, b.sku_id, b.sku_description,
    (SELECT ARRAY_AGG(r.price_driver ORDER BY r.price_driver LIMIT 1)[SAFE_OFFSET(0)]
     FROM `${rt_dataset}.rt_driver_sku_rules` AS r
     WHERE REGEXP_CONTAINS(b.service, r.service_regex)
       AND REGEXP_CONTAINS(b.sku_description, CONCAT('(?i)', r.sku_description_regex))
       AND NOT (r.price_driver IN ('gce_core', 'gce_ram')
                AND REGEXP_CONTAINS(b.sku_description, r'(?i)spot|preemptible|sole tenancy|extended|commitment'))
    ) AS price_driver,
    IF(b.service = 'Compute Engine', REGEXP_EXTRACT(b.sku_description, r'^(?:Commitment v1: )?([A-Z][0-9]+[A-Z]?)\b'), NULL) AS cud_series,
    REGEXP_CONTAINS(b.sku_description, r'(?i)custom') AS is_custom,
    STARTS_WITH(b.sku_description, 'Commitment v1:') AS is_commitment_fee,
    CASE WHEN REGEXP_CONTAINS(LOWER(b.sku_description), r'\b(core|cpu)\b') THEN 'Core'
         WHEN REGEXP_CONTAINS(LOWER(b.sku_description), r'\bram\b') THEN 'Ram' END AS cud_resource
  FROM billing_hourly AS b;

  -- Unit prices (matured hours) and credit ratios (settled hours)
  CREATE OR REPLACE TABLE `${rt_dataset}.rt_ref_sku_prices`
  OPTIONS (description = 'Effective unit price and credit ratios per project x SKU x region, learned from the billing export (refreshed hourly)')
  AS
  WITH aged AS (
    SELECT b.*, TIMESTAMP_DIFF(v_now, TIMESTAMP_ADD(b.usage_hour, INTERVAL 1 HOUR), MINUTE) / 60 AS age_hours
    FROM billing_hourly AS b
  )
  SELECT
    a.project_id, a.service, a.sku_id, a.sku_description, a.region, ANY_VALUE(a.pricing_unit) AS pricing_unit,
    ANY_VALUE(c.price_driver) AS price_driver, ANY_VALUE(c.cud_series) AS cud_series,
    ANY_VALUE(c.cud_resource) AS cud_resource, ANY_VALUE(c.is_custom) AS is_custom,
    -- Most recent 48 matured hours first (adapts within ~2 days when a price changes, e.g. a free
    -- tier running out mid-month); falls back to the whole lookback for SKUs not used recently.
    COALESCE(
      SAFE_DIVIDE(SUM(IF(a.age_hours >= v_matured_hours AND a.age_hours < v_matured_hours + 48 AND a.usage_amount > 0, a.gross_cost, 0)),
                  NULLIF(SUM(IF(a.age_hours >= v_matured_hours AND a.age_hours < v_matured_hours + 48 AND a.usage_amount > 0, a.usage_amount, 0)), 0)),
      SAFE_DIVIDE(SUM(IF(a.age_hours >= v_matured_hours AND a.usage_amount > 0, a.gross_cost, 0)),
                  SUM(IF(a.age_hours >= v_matured_hours AND a.usage_amount > 0, a.usage_amount, 0)))) AS unit_price,
    SUM(IF(a.age_hours >= v_matured_hours, a.usage_amount, 0)) AS matured_usage,
    -- Settled hours first; SKUs too new to have settled hours fall back to matured hours (credits
    -- that arrive with usage, e.g. free tier / negotiated discounts, are already there).
    COALESCE(
      SAFE_DIVIDE(SUM(IF(a.age_hours >= v_settled_hours, a.other_credits, 0)),
                  NULLIF(SUM(IF(a.age_hours >= v_settled_hours, a.gross_cost, 0)), 0)),
      SAFE_DIVIDE(SUM(IF(a.age_hours >= v_matured_hours, a.other_credits, 0)),
                  NULLIF(SUM(IF(a.age_hours >= v_matured_hours, a.gross_cost, 0)), 0))) AS other_credit_factor,
    COALESCE(
      SAFE_DIVIDE(SUM(IF(a.age_hours >= v_settled_hours, a.gross_cost + a.cud_credits + a.other_credits, 0)),
                  NULLIF(SUM(IF(a.age_hours >= v_settled_hours, a.gross_cost, 0)), 0)),
      SAFE_DIVIDE(SUM(IF(a.age_hours >= v_matured_hours, a.gross_cost + a.cud_credits + a.other_credits, 0)),
                  NULLIF(SUM(IF(a.age_hours >= v_matured_hours, a.gross_cost, 0)), 0))) AS net_ratio,
    v_now AS refreshed_at
  FROM aged AS a
  JOIN sku_class AS c USING (service, sku_id, sku_description)
  GROUP BY 1, 2, 3, 4, 5;

  -- RAM GiB per vCPU, so metric vCPUs can be turned into RAM usage
  CREATE OR REPLACE TABLE `${rt_dataset}.rt_ref_gib_per_core`
  OPTIONS (description = 'RAM GiB-hours per vCPU-hour by project x region x machine series (refreshed hourly)')
  AS
  SELECT b.project_id, b.region, c.cud_series, c.is_custom,
         SAFE_DIVIDE(SUM(IF(c.price_driver = 'gce_ram', b.usage_amount, 0)),
                     SUM(IF(c.price_driver = 'gce_core', b.usage_amount, 0))) AS gib_per_core,
         v_now AS refreshed_at
  FROM billing_hourly AS b
  JOIN sku_class AS c USING (service, sku_id, sku_description)
  WHERE c.price_driver IN ('gce_core', 'gce_ram')
    AND b.usage_hour < TIMESTAMP_SUB(v_now, INTERVAL v_matured_hours HOUR)
  GROUP BY 1, 2, 3, 4
  HAVING SUM(IF(c.price_driver = 'gce_core', b.usage_amount, 0)) > 0;

  -- Latest committed quantity per commitment bucket (resource CUDs)
  CREATE OR REPLACE TABLE `${rt_dataset}.rt_ref_commitments`
  OPTIONS (description = 'Latest committed vCPUs / GiB per machine series x region from Commitment v1 fee SKUs (refreshed hourly)')
  AS
  SELECT cud_series, cud_resource, region,
         ARRAY_AGG(qty ORDER BY usage_hour DESC LIMIT 1)[OFFSET(0)] AS committed_qty,
         MAX(usage_hour) AS latest_fee_hour, v_now AS refreshed_at
  FROM (
    SELECT b.usage_hour, c.cud_series, c.cud_resource, b.region, SUM(b.usage_amount) AS qty
    FROM billing_hourly AS b JOIN sku_class AS c USING (service, sku_id, sku_description)
    WHERE c.is_commitment_fee AND c.cud_series IS NOT NULL AND c.cud_resource IS NOT NULL
    GROUP BY 1, 2, 3, 4
  )
  GROUP BY 1, 2, 3;

  -- Run rate per SKU: median hourly gross over v_run_rate_hours hours (absent hours count as 0;
  -- same method as the accuracy track's run-rate floor). The window ends at the matured boundary
  -- (now - v_matured_hours) OR, if the export is running late for that service, v_frontier_slack
  -- hours before the service's newest billed hour - whichever is earlier - so an export delay or
  -- stall cannot empty the window and zero the run rates.
  CREATE OR REPLACE TABLE `${rt_dataset}.rt_ref_run_rate`
  OPTIONS (description = 'Median hourly gross per project x SKU x region over the latest complete billing hours (refreshed hourly)')
  AS
  WITH svc_anchor AS (
    SELECT service,
           LEAST(TIMESTAMP_SUB(TIMESTAMP_TRUNC(v_now, HOUR), INTERVAL v_matured_hours + 1 HOUR),
                 TIMESTAMP_SUB(MAX(usage_hour), INTERVAL v_frontier_slack HOUR)) AS anchor_hour
    FROM billing_hourly WHERE gross_cost != 0
    GROUP BY 1
  ),
  win AS (
    SELECT b.*, a.anchor_hour
    FROM billing_hourly AS b
    JOIN svc_anchor AS a USING (service)
    WHERE b.usage_hour <= a.anchor_hour
      AND b.usage_hour >  TIMESTAMP_SUB(a.anchor_hour, INTERVAL v_run_rate_hours HOUR)
  ),
  agg AS (
    SELECT project_id, service, sku_id, sku_description, region, ANY_VALUE(pricing_unit) AS pricing_unit,
           COUNT(*) AS present_hours, ARRAY_AGG(gross_cost ORDER BY gross_cost) AS vals,
           ARRAY_AGG(usage_amount ORDER BY gross_cost) AS usage_vals,
           ANY_VALUE(anchor_hour) AS anchor_hour
    FROM win GROUP BY 1, 2, 3, 4, 5
  )
  SELECT a.project_id, a.service, a.sku_id, a.sku_description, a.region, a.pricing_unit, c.price_driver,
         IFNULL(a.vals[SAFE_OFFSET(CAST(CEIL(v_run_rate_hours / 2) AS INT64) - (v_run_rate_hours - a.present_hours) - 1)], 0) AS hourly_gross,
         IFNULL(a.usage_vals[SAFE_OFFSET(CAST(CEIL(v_run_rate_hours / 2) AS INT64) - (v_run_rate_hours - a.present_hours) - 1)], 0) AS hourly_usage,
         a.anchor_hour AS window_end_hour,
         v_now AS refreshed_at
  FROM agg AS a
  JOIN sku_class AS c USING (service, sku_id, sku_description);

  -- Matured hourly billing history (alert baselines: same hour of day over the previous days,
  -- new-spend detection, 48-hour trend before the real-time history is long enough)
  CREATE OR REPLACE TABLE `${rt_dataset}.rt_ref_hourly_history`
  OPTIONS (description = 'Matured hourly billing history per project x service x SKU x region, last ~8 days (refreshed hourly)')
  AS
  SELECT usage_hour, project_id, service, sku_id, sku_description, region,
         gross_cost, gross_cost + cud_credits + other_credits AS net_cost, v_now AS refreshed_at
  FROM billing_hourly
  WHERE TIMESTAMP_DIFF(v_now, TIMESTAMP_ADD(usage_hour, INTERVAL 1 HOUR), MINUTE) / 60 >= v_matured_hours;
END;
