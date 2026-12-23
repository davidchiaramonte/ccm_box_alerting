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
     rt_ref_commitment_hourly  per matured hour x commitment pool: committed amount, eligible usage
                            and utilization, for resource CUDs (vCPU / GiB) and spend-based CUDs
                            ($/h of commitment fee), rule UNUSED_COMMITMENT
     rt_ref_commitment_skus which SKUs consume each spend-based commitment pool (learned from the
                            consumption model / dollar-based credits on usage rows)
     rt_ref_run_rate        median hourly gross per SKU over recent matured hours: used for
                            spend that has no metric driver
     rt_ref_hourly_history  matured hourly gross / net per project x SKU (alert baselines)

   [REVIEW REQUIRED - R1] v_matured_hours / v_settled_hours come from the Terraform variables
   realtime_matured_hours / realtime_settled_hours; they should match the accuracy track's
   maturing_after_hours / settled_after_hours (measure with the Cost Nowcast example's file 00).
   [REVIEW REQUIRED - R9] Spend-based commitment pools are matched to their usage by name: the fee
   SKU description and the usage rows' consumption_model.description (new spend-based CUD model)
   or dollar-based credit name (legacy model), with words such as "Commitment", "CUD", "dollar
   based" and the term removed (e.g. "Commitment: Compute Flexible CUDs" and "Compute Flexible
   CUDs 1 Year" -> "compute flexible"). Regional commitments name their region in the fee SKU
   ("Cloud SQL Committed Use Discounts - us-west1 - 3 Year") but not in the consumption model
   ("Cloud SQL CUD - 3 Year"): their pool is the name plus the region ("cloud sql us west1"), and
   only usage in that region matches it (match = 'NAME_REGION'). Each commitment term is its own pool
   ("... - 1 Year" and "... - 3 Year" fees of the same name and region are two pools), so a partly idle
   commitment isn't hidden by a busy one. Usage they share is split between them in proportion to the
   fee utilization offsets each pool absorbed over the lookback (pool_share): neither the live metrics
   nor the hourly billing rows say which commitment covered which usage. Legacy dollar-based fees keep
   one pool per name and region (their credits don't name a term reliably). With a single spend pool,
   all spend-CUD usage is matched to it. Check rt_ref_commitment_skus.match after the first refresh;
   unmatched pools are skipped by the real-time rule (the daily settled report still covers them).
   ===================================================================================== */

BEGIN
  DECLARE v_matured_hours  INT64 DEFAULT ${matured_hours};  -- usage hours younger than this are still arriving (realtime_matured_hours)
  DECLARE v_settled_hours  INT64 DEFAULT ${settled_hours};  -- credits treated as final after this (realtime_settled_hours)
  DECLARE v_price_days     INT64 DEFAULT 7;   -- price / ratio lookback
  DECLARE v_run_rate_hours INT64 DEFAULT 6;   -- matured hours for the run-rate median
  DECLARE v_frontier_slack INT64 DEFAULT 3;   -- hours before a service's newest billed hour that are still partial
  DECLARE v_now TIMESTAMP DEFAULT CURRENT_TIMESTAMP();
  -- Legacy spend-based CUDs only (before the new spend-based data model): discount by term, used to
  -- turn dollar-based credits (on-demand value) into commitment-fee dollars
  DECLARE v_legacy_discount_1y FLOAT64 DEFAULT ${cud_legacy_discount_1y};
  DECLARE v_legacy_discount_3y FLOAT64 DEFAULT ${cud_legacy_discount_3y};

  -- Region named in a fee SKU description (regional spend-based commitments, e.g.
  -- "Cloud SQL Committed Use Discounts - us-west1 - 3 Year"), or NULL
  CREATE TEMP FUNCTION cud_region(s STRING) AS (
    REGEXP_EXTRACT(LOWER(IFNULL(s, '')), r'\b((?:us|europe|asia|australia|northamerica|southamerica|me|africa)-[a-z]+[0-9]+)\b')
  );

  -- Commitment pool name from a fee SKU description, consumption model or credit name (without a region)
  CREATE TEMP FUNCTION cud_pool_name(s STRING) AS (
    TRIM(REGEXP_REPLACE(
      REGEXP_REPLACE(LOWER(IFNULL(s, '')),
        r'committed use discounts?|commitments?|\bcuds?\b|\bdiscounts?\b|dollar[ -]based|spend[ -]based|\bv1\b|\bfee\b|\bfor\b|\b[0-9]+[ -]?(years?|yr)\b|\bterm\b|\b(?:us|europe|asia|australia|northamerica|southamerica|me|africa)-[a-z]+[0-9]+\b',
        ' '),
      r'[^a-z0-9]+', ' '))
  );

  -- Pool key of a spend-based commitment fee: its name, plus its region for regional commitments, plus its
  -- term ("Cloud SQL Committed Use Discounts - us-west1 - 3 Year" -> "SPEND|cloud sql us west1 3y")
  CREATE TEMP FUNCTION cud_term(s STRING) AS (
    -- Legacy dollar-based fees get no term: their usage credits don't name one reliably
    IF(REGEXP_CONTAINS(LOWER(IFNULL(s, '')), r'dollar[ -]based'), NULL,
       CONCAT(REGEXP_EXTRACT(LOWER(IFNULL(s, '')), r'\b([0-9]+)[ -]?(?:years?|yr)\b'), 'y'))
  );
  CREATE TEMP FUNCTION cud_pool_key(s STRING) AS (
    CONCAT('SPEND|', cud_pool_name(s), IFNULL(CONCAT(' ', REPLACE(cud_region(s), '-', ' ')), ''),
           IFNULL(CONCAT(' ', cud_term(s)), ''))
  );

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
    -- Net cost = cost + all credits except promotions (same definition as CCM's total_net_cost)
    SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE IFNULL(c.type, '') NOT IN ('COMMITTED_USAGE_DISCOUNT', 'PROMOTION'))) AS other_credits,
    -- Spend-based CUDs. New data model: covered usage is billed at the discounted price under a
    -- non-default consumption model, and FEE_UTILIZATION_OFFSET credits offset the commitment fee by
    -- the amount used. Legacy model: COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE credits on usage rows.
    SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE c.type = 'FEE_UTILIZATION_OFFSET')) AS fee_offset_credits,
    ANY_VALUE(IF(IFNULL(consumption_model.description, 'Default') NOT IN ('Default', ''), consumption_model.description, NULL)) AS spend_cud_model,
    SUM(IF(IFNULL(consumption_model.description, 'Default') NOT IN ('Default', ''), cost, 0)) AS spend_cud_cost,
    ANY_VALUE((SELECT ANY_VALUE(c.name) FROM UNNEST(credits) AS c WHERE c.type = 'COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE')) AS legacy_credit_name,
    SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE c.type = 'COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE')) AS legacy_spend_credits,
    SUM((SELECT IFNULL(SUM(c.amount * (1 - IF(REGEXP_CONTAINS(LOWER(c.name), r'\b3[ -]?years?\b'), v_legacy_discount_3y, v_legacy_discount_1y))), 0)
         FROM UNNEST(credits) AS c WHERE c.type = 'COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE')) AS legacy_spend_fee_credits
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
    -- N1 commitments have no series in the fee SKU ("Commitment v1: Cpu in Americas for 1 Year")
    IF(b.service = 'Compute Engine',
       COALESCE(REGEXP_EXTRACT(b.sku_description, r'^(?:Commitment v1: )?([A-Z][0-9]+[A-Z]?)\b'),
                IF(REGEXP_CONTAINS(b.sku_description, r'^Commitment v1: (Cpu|Ram) in '), 'N1', NULL),
                -- C2 SKUs have no series prefix ("Compute optimized Core running in ...", fee
                -- "Commitment: Compute optimized Core running in ... for 1 Year")
                IF(REGEXP_CONTAINS(b.sku_description, r'(?i)^(?:Commitment: )?Compute optimized (Core|Ram) running in '), 'C2', NULL)),
       NULL) AS cud_series,
    REGEXP_CONTAINS(b.sku_description, r'(?i)custom') AS is_custom,
    -- Resource fee: "Commitment v1: ...", or the older "Commitment: <family> Core|Ram running in ..." naming (C2)
    (STARTS_WITH(b.sku_description, 'Commitment v1:') OR REGEXP_CONTAINS(b.sku_description, r'(?i)^Commitment: .+ (Core|Ram) running in ')) AS is_commitment_fee,
    -- Spend-based commitment fee: carries FEE_UTILIZATION_OFFSET credits (new model) or is named like
    -- "Commitment: ..." / "Commitment - dollar based ..." (legacy model)
    (NOT (STARTS_WITH(b.sku_description, 'Commitment v1:') OR REGEXP_CONTAINS(b.sku_description, r'(?i)^Commitment: .+ (Core|Ram) running in '))
     AND (REGEXP_CONTAINS(b.sku_description, r'(?i)^commitment\s*(:|-\s*dollar)')
          OR b.sku_id IN (SELECT sku_id FROM billing_hourly WHERE fee_offset_credits != 0))) AS is_spend_commitment_fee,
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

  -- Which SKUs consume each spend-based commitment pool, and the factor that turns their gross cost
  -- into commitment-fee dollars (new model: covered usage is already at the discounted price, 1.0;
  -- legacy model: 1 - discount). Matched by pool name (caveat R9): regional pools only to usage in their
  -- region (NAME_REGION), others to usage anywhere (NAME), or to the only pool there is (SINGLE_POOL).
  -- Usage that several pools could cover (1-year and 3-year commitments) is shared by pool_share.
  CREATE OR REPLACE TABLE `${rt_dataset}.rt_ref_commitment_skus`
  OPTIONS (description = 'SKUs that consume each spend-based commitment pool, learned from the billing export (refreshed hourly)')
  AS
  WITH pools AS (
    SELECT cud_pool_key(b.sku_description) AS pool_key,
           ANY_VALUE(cud_pool_name(b.sku_description)) AS name,
           ANY_VALUE(cud_region(b.sku_description)) AS fee_region,
           GREATEST(0, -SUM(b.fee_offset_credits)) AS offset_weight,  -- usage the pool absorbed (new model)
           SUM(b.gross_cost) AS fee_weight                              -- its size, when no pool has offsets
    FROM billing_hourly AS b JOIN sku_class AS c USING (service, sku_id, sku_description)
    WHERE c.is_spend_commitment_fee
    GROUP BY 1
  ),
  usage_side AS (
    SELECT sku_id, region, cud_pool_name(spend_cud_model) AS name, 1.0 AS live_factor
    FROM billing_hourly WHERE spend_cud_model IS NOT NULL
    GROUP BY 1, 2, 3
    UNION ALL
    SELECT sku_id, region, cud_pool_name(legacy_credit_name) AS name,
           IFNULL(SAFE_DIVIDE(SUM(legacy_spend_fee_credits), SUM(legacy_spend_credits)), 1 - v_legacy_discount_1y)
    FROM billing_hourly WHERE legacy_spend_credits != 0
    GROUP BY 1, 2, 3
  ),
  single AS (
    SELECT (SELECT COUNT(*) FROM pools) = 1 AND (SELECT COUNT(DISTINCT name) FROM usage_side) = 1 AS is_single
  ),
  matches AS (
    SELECT p.pool_key, p.offset_weight, p.fee_weight, u.sku_id, u.region, u.name, u.live_factor,
           CASE WHEN p.name = u.name AND p.fee_region = u.region THEN 'NAME_REGION'
                WHEN p.name = u.name AND p.fee_region IS NULL THEN 'NAME'
                ELSE 'SINGLE_POOL' END AS match
    FROM pools AS p
    CROSS JOIN single
    JOIN usage_side AS u
      ON (p.name = u.name AND (p.fee_region IS NULL OR p.fee_region = u.region))
      OR single.is_single
  ),
  kept AS (
    -- Usage goes to the most specific pools that match it: the regional pools of its name and region when
    -- there are any (they win over a pool of the same name without a region), otherwise the others
    SELECT * FROM matches
    WHERE TRUE
    QUALIFY CASE match WHEN 'NAME_REGION' THEN 1 WHEN 'NAME' THEN 2 ELSE 3 END
            = MIN(CASE match WHEN 'NAME_REGION' THEN 1 WHEN 'NAME' THEN 2 ELSE 3 END)
                OVER (PARTITION BY sku_id, region, name)
  ),
  shared AS (
    -- Pools that cover the same usage (1-year and 3-year commitments) share it in proportion to the fee
    -- utilization offsets each absorbed over the lookback, or to their fees when none has offsets yet
    SELECT *,
           IF(SUM(offset_weight) OVER g > 0, SAFE_DIVIDE(offset_weight, SUM(offset_weight) OVER g),
              IFNULL(SAFE_DIVIDE(fee_weight, SUM(fee_weight) OVER g), 1 / COUNT(*) OVER g)) AS pool_share
    FROM kept
    WINDOW g AS (PARTITION BY sku_id, region, name)
  )
  SELECT pool_key, sku_id, region, ANY_VALUE(live_factor * pool_share) AS live_factor,
         ANY_VALUE(pool_share) AS pool_share, match, v_now AS refreshed_at
  FROM shared
  GROUP BY pool_key, sku_id, region, match;

  -- Commitment utilization per matured hour x pool (last 3 days), for rule UNUSED_COMMITMENT.
  --   committed  resource: committed vCPUs / GiB; spend: commitment fee $/h
  --   eligible   usage the commitment could cover, across ALL projects (billing-account sharing):
  --              resource: vCPUs / GiB of the series x region (custom shapes included);
  --              spend: gross $/h of the pool's SKUs x live_factor (overflow billed at on-demand
  --              prices counts in full, which can only overstate use)
  --   used       resource: LEAST(committed, eligible); spend: LEAST(committed, GREATEST(offset or
  --              credit based use, eligible)) - credits can lag, so usage-based figures win when higher
  CREATE OR REPLACE TABLE `${rt_dataset}.rt_ref_commitment_hourly`
  OPTIONS (description = 'Commitment (resource and spend-based CUD) utilization per matured hour x pool, last 3 days (refreshed hourly)')
  AS
  WITH matured AS (
    SELECT b.*, c.price_driver, c.cud_series, c.cud_resource, c.is_commitment_fee, c.is_spend_commitment_fee
    FROM billing_hourly AS b JOIN sku_class AS c USING (service, sku_id, sku_description)
    WHERE TIMESTAMP_DIFF(v_now, TIMESTAMP_ADD(b.usage_hour, INTERVAL 1 HOUR), MINUTE) / 60 >= v_matured_hours
      AND b.usage_hour >= TIMESTAMP_SUB(v_now, INTERVAL 3 DAY)
  ),
  res_fee AS (
    SELECT usage_hour, cud_series, cud_resource, region, SUM(usage_amount) AS committed, SUM(gross_cost) AS committed_cost
    FROM matured WHERE is_commitment_fee AND cud_series IS NOT NULL AND cud_resource IS NOT NULL
    GROUP BY 1, 2, 3, 4
  ),
  res_use AS (
    SELECT usage_hour, cud_series, IF(price_driver = 'gce_core', 'Core', 'Ram') AS cud_resource, region, SUM(usage_amount) AS eligible
    FROM matured WHERE price_driver IN ('gce_core', 'gce_ram') AND cud_series IS NOT NULL AND NOT is_commitment_fee
    GROUP BY 1, 2, 3, 4
  ),
  spend_fee AS (
    SELECT usage_hour, cud_pool_key(sku_description) AS pool_key,
           ANY_VALUE(cud_region(sku_description)) AS fee_region,
           STRING_AGG(DISTINCT sku_description, ' + ' ORDER BY sku_description) AS label,
           SUM(gross_cost) AS committed_cost, -SUM(fee_offset_credits) AS offset_used,
           LOGICAL_AND(REGEXP_CONTAINS(sku_description, r'(?i)dollar[ -]based')) AND SUM(fee_offset_credits) = 0 AS is_legacy
    FROM matured WHERE is_spend_commitment_fee
    GROUP BY 1, 2
  ),
  spend_use AS (
    SELECT m.usage_hour, s.pool_key,
           SUM(m.gross_cost * s.live_factor) AS eligible,
           -SUM(m.legacy_spend_fee_credits) AS legacy_used
    FROM matured AS m JOIN `${rt_dataset}.rt_ref_commitment_skus` AS s USING (sku_id, region)
    GROUP BY 1, 2
  )
  SELECT f.usage_hour, 'RESOURCE' AS commitment_type, 'RESOURCE' AS pricing_model,
         CONCAT('RESOURCE|', f.cud_series, '|', f.cud_resource, '|', f.region) AS pool_key,
         CONCAT(f.cud_series, IF(f.cud_resource = 'Core', ' vCPU', ' RAM')) AS label,
         f.cud_series, f.cud_resource, f.region, IF(f.cud_resource = 'Core', 'vCPU', 'GiB') AS unit,
         f.committed, f.committed_cost, LEAST(f.committed, IFNULL(u.eligible, 0)) AS used, IFNULL(u.eligible, 0) AS eligible,
         TRUE AS has_live_map, v_now AS refreshed_at
  FROM res_fee AS f
  LEFT JOIN res_use AS u USING (usage_hour, cud_series, cud_resource, region)
  WHERE f.committed > 0
  UNION ALL
  SELECT f.usage_hour, 'SPEND', IF(f.is_legacy, 'SPEND_LEGACY', 'SPEND_NEW'), f.pool_key, f.label,
         CAST(NULL AS STRING), CAST(NULL AS STRING), IFNULL(f.fee_region, 'global'), '$/h',
         f.committed_cost, f.committed_cost,
         LEAST(f.committed_cost, GREATEST(IF(f.is_legacy, IFNULL(u.legacy_used, 0), f.offset_used), IFNULL(u.eligible, 0))),
         IFNULL(u.eligible, 0),
         f.pool_key IN (SELECT pool_key FROM `${rt_dataset}.rt_ref_commitment_skus`), v_now
  FROM spend_fee AS f
  LEFT JOIN spend_use AS u USING (usage_hour, pool_key)
  WHERE f.committed_cost > 0;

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
