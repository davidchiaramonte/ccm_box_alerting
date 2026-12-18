/* =====================================================================================
   Utilization: daily refresh (scheduled query; also run once by Terraform at deploy)
   -------------------------------------------------------------------------------------
   1. util_metrics_daily: hourly rows rolled up per day (${time_zone}) x resource x metric:
        value_mean = average of the hourly means (matches a "daily average" metrics table)
        value_p95  = 95th percentile of the hourly means within the day
        value_max  = highest hourly maximum
      Rebuilds from 2 days before the newest stored day, or everything still in the hourly
      table on the first run (so the collector's backfill gets a daily history too).
   2. util_resource_cost_daily: per-resource daily cost of the in-scope services from the
      DETAILED (resource-level) billing export, net cost = cost + all credits except
      promotions (the CCM toolkit's definition). Rebuilds the last ${cost_rebuild_days} usage days, or
      ${cost_backfill_days} days on the first run. Only a few days of export partitions are scanned.
   ===================================================================================== */
BEGIN
  DECLARE v_last_rollup DATE DEFAULT (SELECT MAX(usage_date) FROM `${dataset}.util_metrics_daily`);
  DECLARE v_first_hour DATE DEFAULT (
    SELECT DATE(MIN(hour), '${time_zone}') FROM `${dataset}.util_metrics_hourly`
    WHERE hour >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL ${hourly_ttl_days} DAY));
  DECLARE v_rollup_from DATE DEFAULT COALESCE(DATE_SUB(v_last_rollup, INTERVAL 2 DAY), v_first_hour);
  DECLARE v_last_cost DATE DEFAULT (SELECT MAX(usage_date) FROM `${dataset}.util_resource_cost_daily`);
  DECLARE v_cost_from DATE DEFAULT COALESCE(
    DATE_SUB(v_last_cost, INTERVAL ${cost_rebuild_days} DAY),
    DATE_SUB(CURRENT_DATE('${time_zone}'), INTERVAL ${cost_backfill_days} DAY));

  -- 1. Daily rollup ------------------------------------------------------------------------
  IF v_rollup_from IS NOT NULL THEN
    DELETE FROM `${dataset}.util_metrics_daily` WHERE usage_date >= v_rollup_from;
    INSERT INTO `${dataset}.util_metrics_daily`
      (usage_date, service, metric, project_id, location, resource_type, parent_id, resource_id, sub_id, attrs,
       value_mean, value_p95, value_max, hours, refreshed_at)
    SELECT
      DATE(hour, '${time_zone}') AS usage_date, service, metric, project_id, location, resource_type,
      parent_id, resource_id, sub_id, ANY_VALUE(attrs),
      AVG(value_mean), APPROX_QUANTILES(value_mean, 100)[OFFSET(95)], MAX(COALESCE(value_max, value_mean)),
      COUNT(*), CURRENT_TIMESTAMP()
    FROM `${dataset}.util_metrics_hourly`
    WHERE hour >= TIMESTAMP(v_rollup_from, '${time_zone}')
    GROUP BY usage_date, service, metric, project_id, location, resource_type, parent_id, resource_id, sub_id;
  END IF;

  -- 2. Per-resource cost (detailed export) -------------------------------------------------
  DELETE FROM `${dataset}.util_resource_cost_daily` WHERE usage_date >= v_cost_from;
  INSERT INTO `${dataset}.util_resource_cost_daily`
    (usage_date, service, service_description, project_id, project_name, env_label, region, zone,
     resource_global_name, resource_name, sku_id, sku_description, pricing_unit, cost_class,
     usage_amount, gross_cost, net_cost, cud_credits, spend_cud_usage, refreshed_at)
  SELECT
    DATE(usage_start_time, '${time_zone}') AS usage_date,
    CASE service.description ${billing_service_case} END AS service,
    service.description, project.id, ANY_VALUE(project.name),
    ANY_VALUE((SELECT l.value FROM UNNEST(project.labels) AS l WHERE l.key = '${env_label_key}' LIMIT 1)),
    location.region, location.zone, resource.global_name, ANY_VALUE(resource.name),
    sku.id, sku.description, usage.pricing_unit,
    -- Hourly-priced SKUs are capacity (nodes, processing units, vCPUs); per-month SKUs are storage
    CASE WHEN usage.pricing_unit = 'hour' THEN 'CAPACITY'
         WHEN REGEXP_CONTAINS(IFNULL(usage.pricing_unit, ''), r'month') THEN 'STORAGE'
         ELSE 'OTHER' END AS cost_class,
    SUM(usage.amount_in_pricing_units),
    SUM(cost),
    SUM(cost) + SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE IFNULL(c.type, '') != 'PROMOTION')),
    SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c
         WHERE c.type IN ('COMMITTED_USAGE_DISCOUNT', 'COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE', 'FEE_UTILIZATION_OFFSET'))),
    LOGICAL_OR(IFNULL(consumption_model.description, 'Default') NOT IN ('Default', '')),
    CURRENT_TIMESTAMP()
  FROM `${detailed_export}`
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP(v_cost_from), INTERVAL 1 DAY)
    AND DATE(usage_start_time, '${time_zone}') >= v_cost_from
    AND service.description IN (${billing_service_list})
    AND IFNULL(cost_type, 'regular') != 'tax'
  -- Positional: the CASE above is aliased "service", which BigQuery won't group by (the export has a service column)
  GROUP BY 1, 2, 3, 4, 7, 8, 9, 11, 12, 13, 14;
END;
