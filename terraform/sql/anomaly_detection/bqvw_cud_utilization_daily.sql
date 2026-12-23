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
   vw_cud_utilization_daily: committed use discount (CUD) utilization per day x commitment pool
   -------------------------------------------------------------------------------------
   Reads the last ${lookback_days} days of the raw billing export. Utilization is computed per hour
   (a commitment applies hour by hour) and summed per day (${time_zone}). Billing-account level:
   the export covers every project that shares the commitments.

   Resource CUDs ("Commitment v1: <series> Cpu/Ram in <region>"), per series x vCPU/RAM x region:
     committed = fee SKU usage (vCPUs / GiB per hour)
     used      = usage covered by COMMITTED_USAGE_DISCOUNT credits (usage x |credit| / cost)
     idle cost = fee x unused share, per hour
   Spend-based CUDs, new data model (e.g. Compute Flexible CUDs), per fee SKU pool:
     committed = commitment fee ($/h); used = FEE_UTILIZATION_OFFSET credits; idle = fee + offset
     (exact: this is what the bill shows as unused commitment)
   Spend-based CUDs, legacy model ("Commitment - dollar based ..." fees, before the new model):
     used = COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE credits x (1 - discount for the term: 1 year
     ${cud_legacy_discount_1y}, 3 years ${cud_legacy_discount_3y}), matched to the fee pool by name (approximate)

   is_settled = the day is at least ${settle_days} days old (credits and offsets can arrive late).

   [REVIEW REQUIRED - C1] GPU, local SSD and other commitments without a vCPU / RAM resource are not
   covered. C2 ("Compute optimized") commitments are mapped to C2; memory-optimized and other fee SKUs
   without a machine series are skipped (never treated as spend-based).
   [REVIEW REQUIRED - C2] Legacy spend-based figures assume the default flex discounts; set
   cud_legacy_discount_1y / _3y if the account has different terms.
   ===================================================================================== */

WITH
base AS (
  SELECT
    TIMESTAMP_TRUNC(usage_start_time, HOUR) AS usage_hour,
    service.description AS service,
    sku.id AS sku_id,
    sku.description AS sku_description,
    COALESCE(NULLIF(location.region, ''), 'global') AS region,
    usage.amount_in_pricing_units AS usage_amount,
    cost,
    (SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE c.type = 'COMMITTED_USAGE_DISCOUNT') AS rcud_credits,
    (SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE c.type = 'FEE_UTILIZATION_OFFSET') AS fee_offset,
    (SELECT ANY_VALUE(c.name) FROM UNNEST(credits) AS c WHERE c.type = 'COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE') AS legacy_credit_name,
    (SELECT IFNULL(SUM(c.amount * (1 - IF(REGEXP_CONTAINS(LOWER(c.name), r'\b3[ -]?years?\b'),
                                          ${cud_legacy_discount_3y}, ${cud_legacy_discount_1y}))), 0)
     FROM UNNEST(credits) AS c WHERE c.type = 'COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE') AS legacy_fee_credits
  FROM `${billing_export}`
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL ${lookback_days + 3} DAY)
    AND usage_start_time >= TIMESTAMP(DATE_SUB(CURRENT_DATE('${time_zone}'), INTERVAL ${lookback_days} DAY), '${time_zone}')
    AND IFNULL(cost_type, 'regular') != 'tax'
    -- Only commitment fees and rows that consumed a commitment matter here
    AND (STARTS_WITH(LOWER(sku.description), 'commitment')
         OR EXISTS (SELECT 1 FROM UNNEST(credits) AS c
                    WHERE c.type IN ('COMMITTED_USAGE_DISCOUNT', 'FEE_UTILIZATION_OFFSET', 'COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE')))
),
classified AS (
  SELECT b.*,
    IF(b.service = 'Compute Engine',
       COALESCE(REGEXP_EXTRACT(b.sku_description, r'^(?:Commitment v1: )?([A-Z][0-9]+[A-Z]?)\b'),
                IF(REGEXP_CONTAINS(b.sku_description, r'^Commitment v1: (Cpu|Ram) in '), 'N1', NULL),
                -- C2 SKUs have no series prefix ("Compute optimized Core running in ...", fee
                -- "Commitment: Compute optimized Core running in ... for 1 Year")
                IF(REGEXP_CONTAINS(b.sku_description, r'(?i)^(?:Commitment: )?Compute optimized (Core|Ram) running in '), 'C2', NULL)),
       NULL) AS cud_series,
    CASE WHEN REGEXP_CONTAINS(LOWER(b.sku_description), r'\b(core|cpu)\b') THEN 'Core'
         WHEN REGEXP_CONTAINS(LOWER(b.sku_description), r'\bram\b') THEN 'Ram' END AS cud_resource,
    -- Resource fee: "Commitment v1: ...", or the older "Commitment: <family> Core|Ram running in ..." naming (C2)
    (STARTS_WITH(b.sku_description, 'Commitment v1:') OR REGEXP_CONTAINS(b.sku_description, r'(?i)^Commitment: .+ (Core|Ram) running in ')) AS is_resource_fee,
    (NOT (STARTS_WITH(b.sku_description, 'Commitment v1:') OR REGEXP_CONTAINS(b.sku_description, r'(?i)^Commitment: .+ (Core|Ram) running in '))
     AND (REGEXP_CONTAINS(b.sku_description, r'(?i)^commitment\s*(:|-\s*dollar)')
          OR LOGICAL_OR(b.fee_offset != 0) OVER (PARTITION BY b.sku_id))) AS is_spend_fee
  FROM base AS b
),
pool_names AS (
  -- Commitment pool name: description without "Commitment", "CUD", "dollar based", the term, etc. A region in
  -- the name (regional commitments, "Cloud SQL Committed Use Discounts - us-west1 - 3 Year") and the term
  -- follow ("cloud sql us west1 3y"), so each commitment is its own pool; the same key as the real-time
  -- reference refresh. Legacy dollar-based names get no term (their credits don't name one reliably).
  SELECT s,
         CONCAT(TRIM(REGEXP_REPLACE(
           REGEXP_REPLACE(LOWER(IFNULL(s, '')),
             r'committed use discounts?|commitments?|\bcuds?\b|\bdiscounts?\b|dollar[ -]based|spend[ -]based|\bv1\b|\bfee\b|\bfor\b|\b[0-9]+[ -]?(years?|yr)\b|\bterm\b|\b(?:us|europe|asia|australia|northamerica|southamerica|me|africa)-[a-z]+[0-9]+\b',
             ' '),
           r'[^a-z0-9]+', ' ')),
           IFNULL(CONCAT(' ', REPLACE(REGEXP_EXTRACT(LOWER(IFNULL(s, '')),
             r'\b((?:us|europe|asia|australia|northamerica|southamerica|me|africa)-[a-z]+[0-9]+)\b'), '-', ' ')), ''),
           IFNULL(CONCAT(' ', IF(REGEXP_CONTAINS(LOWER(IFNULL(s, '')), r'dollar[ -]based'), NULL,
             CONCAT(REGEXP_EXTRACT(LOWER(IFNULL(s, '')), r'\b([0-9]+)[ -]?(?:years?|yr)\b'), 'y'))), '')) AS pool_name,
         REGEXP_EXTRACT(LOWER(IFNULL(s, '')),
           r'\b((?:us|europe|asia|australia|northamerica|southamerica|me|africa)-[a-z]+[0-9]+)\b') AS pool_region
  FROM (SELECT DISTINCT sku_description AS s FROM classified WHERE is_spend_fee
        UNION DISTINCT
        SELECT DISTINCT legacy_credit_name FROM classified WHERE legacy_credit_name IS NOT NULL)
),

-- Resource CUDs ------------------------------------------------------------------------------
res_hourly AS (
  SELECT usage_hour, cud_series, cud_resource, region,
         SUM(IF(is_resource_fee, usage_amount, 0)) AS committed,
         SUM(IF(is_resource_fee, cost, 0)) AS committed_cost,
         SUM(IF(NOT is_resource_fee AND rcud_credits != 0 AND cost > 0, usage_amount * LEAST(1, -rcud_credits / cost), 0)) AS used
  FROM classified
  WHERE cud_series IS NOT NULL AND cud_resource IS NOT NULL
    AND (is_resource_fee OR rcud_credits != 0)
  GROUP BY 1, 2, 3, 4
),
res_daily AS (
  SELECT DATE(usage_hour, '${time_zone}') AS usage_date, 'RESOURCE' AS commitment_type, 'RESOURCE' AS pricing_model,
         CONCAT('RESOURCE|', cud_series, '|', cud_resource, '|', region) AS pool_key,
         CONCAT(cud_series, IF(cud_resource = 'Core', ' vCPU', ' RAM')) AS commitment_label,
         region, IF(cud_resource = 'Core', 'vCPU', 'GiB') AS unit,
         COUNT(*) AS commitment_hours,
         AVG(committed) AS committed_avg,
         AVG(LEAST(committed, used)) AS used_avg,
         SUM(committed_cost) AS committed_cost,
         SUM(committed_cost * SAFE_DIVIDE(GREATEST(0, committed - used), committed)) AS idle_cost
  FROM res_hourly
  WHERE committed > 0
  GROUP BY 1, 2, 3, 4, 5, 6, 7
),

-- Spend-based CUDs ---------------------------------------------------------------------------
spend_fee_hourly AS (
  SELECT c.usage_hour, CONCAT('SPEND|', n.pool_name) AS pool_key, ANY_VALUE(n.pool_region) AS fee_region,
         STRING_AGG(DISTINCT c.sku_description, ' + ' ORDER BY c.sku_description) AS label,
         SUM(c.cost) AS committed_cost, -SUM(c.fee_offset) AS offset_used,
         LOGICAL_AND(REGEXP_CONTAINS(c.sku_description, r'(?i)dollar[ -]based')) AS legacy_name
  FROM classified AS c JOIN pool_names AS n ON n.s = c.sku_description
  WHERE c.is_spend_fee
  GROUP BY 1, 2
),
spend_pools AS (
  SELECT pool_key, LOGICAL_AND(legacy_name) AND SUM(offset_used) = 0 AS is_legacy
  FROM spend_fee_hourly GROUP BY 1
),
legacy_used AS (
  -- Legacy credits matched to the fee pool with the same name, or to the only legacy pool there is
  SELECT c.usage_hour, CONCAT('SPEND|', n.pool_name) AS credit_pool, -SUM(c.legacy_fee_credits) AS used
  FROM classified AS c JOIN pool_names AS n ON n.s = c.legacy_credit_name
  WHERE c.legacy_credit_name IS NOT NULL
  GROUP BY 1, 2
),
legacy_map AS (
  SELECT DISTINCT u.credit_pool, p.pool_key
  FROM (SELECT DISTINCT credit_pool FROM legacy_used) AS u
  CROSS JOIN (SELECT (SELECT COUNTIF(is_legacy) FROM spend_pools) = 1
                     AND (SELECT COUNT(DISTINCT credit_pool) FROM legacy_used) = 1 AS is_single) AS one
  JOIN spend_pools AS p
    ON p.is_legacy AND (p.pool_key = u.credit_pool OR one.is_single)
),
spend_hourly AS (
  SELECT f.usage_hour, f.pool_key, ANY_VALUE(f.label) AS label, ANY_VALUE(f.fee_region) AS fee_region,
         ANY_VALUE(p.is_legacy) AS is_legacy,
         ANY_VALUE(f.committed_cost) AS committed_cost,
         LEAST(ANY_VALUE(f.committed_cost),
               IF(ANY_VALUE(p.is_legacy), IFNULL(SUM(l.used), 0), ANY_VALUE(f.offset_used))) AS used
  FROM spend_fee_hourly AS f
  JOIN spend_pools AS p USING (pool_key)
  LEFT JOIN legacy_map AS m ON m.pool_key = f.pool_key
  LEFT JOIN legacy_used AS l ON l.credit_pool = m.credit_pool AND l.usage_hour = f.usage_hour
  GROUP BY 1, 2
),
spend_daily AS (
  SELECT DATE(usage_hour, '${time_zone}') AS usage_date, 'SPEND' AS commitment_type,
         IF(ANY_VALUE(is_legacy), 'SPEND_LEGACY', 'SPEND_NEW') AS pricing_model, pool_key,
         ANY_VALUE(label) AS commitment_label, IFNULL(ANY_VALUE(fee_region), 'global') AS region, '$/h' AS unit,
         COUNT(*) AS commitment_hours,
         AVG(committed_cost) AS committed_avg,
         AVG(GREATEST(0, used)) AS used_avg,
         SUM(committed_cost) AS committed_cost,
         SUM(GREATEST(0, committed_cost - GREATEST(0, used))) AS idle_cost
  FROM spend_hourly
  WHERE committed_cost > 0
  GROUP BY usage_date, pool_key
)

SELECT
  usage_date, commitment_type, pricing_model, pool_key, commitment_label, region, unit, commitment_hours,
  committed_avg, used_avg, committed_avg - used_avg AS idle_avg,
  committed_cost, committed_cost - idle_cost AS used_cost, idle_cost,
  SAFE_DIVIDE(committed_cost - idle_cost, committed_cost) AS utilization_pct,
  SAFE_DIVIDE(idle_cost, committed_cost) AS idle_pct,
  usage_date <= DATE_SUB(CURRENT_DATE('${time_zone}'), INTERVAL ${settle_days} DAY) AS is_settled
FROM (
  SELECT * FROM res_daily
  UNION ALL
  SELECT * FROM spend_daily
)
