/* =====================================================================================
   Utilization: daily refresh (scheduled query; also run once by Terraform at deploy)
   -------------------------------------------------------------------------------------
   1. util_metrics_daily: hourly rows rolled up per day (${time_zone}) x resource x metric:
        value_mean = average of the hourly means (matches a "daily average" metrics table)
        value_p95  = 95th percentile of the hourly means within the day
        value_max  = highest hourly maximum
        value_sum  = daily total of count / byte metrics (requests, messages, log bytes)
      Per service: rebuilds from 2 days before its newest stored day, or everything still in the
      hourly table for a service with no daily rows yet (first run, or a service added later), so
      the collector's backfill gets a daily history too.
   2. util_resource_cost_daily: per-resource daily cost of the in-scope services from the
      DETAILED (resource-level) billing export, net cost = cost + all credits except
      promotions (the CCM toolkit's definition). With the networking service enabled, network
      SKUs of Compute Engine and Cloud Storage are attributed to 'networking' (not counted twice); GKE node
      VMs and their disks (label goog-k8s-cluster-name) and Kubernetes Engine fees go to 'gke' when it is
      enabled, other Compute Engine SKUs to 'compute'. The GKE cluster / node pool and Dataflow job ID labels
      are kept per row. Rebuilds
      the last ${cost_rebuild_days} usage days, or ${cost_backfill_days} days on the first run and after a service is added
      (util_collector_state rows 'cost:<service>' record the services already backfilled). Only the
      export partitions of those days are scanned.
   ===================================================================================== */
BEGIN
  -- Per service: first day to rebuild (2 days before its newest daily row, else its oldest hourly row)
  DECLARE v_rollup ARRAY<STRUCT<service STRING, from_day DATE>> DEFAULT (
    SELECT ARRAY_AGG(STRUCT(h.service AS service, COALESCE(DATE_SUB(d.last_day, INTERVAL 2 DAY), h.first_day) AS from_day))
    FROM (SELECT service, DATE(MIN(hour), '${time_zone}') AS first_day FROM `${dataset}.util_metrics_hourly`
          WHERE hour >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL ${hourly_ttl_days} DAY) GROUP BY service) AS h
    LEFT JOIN (SELECT service, MAX(usage_date) AS last_day FROM `${dataset}.util_metrics_daily` GROUP BY service) AS d
    USING (service));
  DECLARE v_rollup_from DATE DEFAULT (SELECT MIN(r.from_day) FROM UNNEST(v_rollup) AS r);
  DECLARE v_last_cost DATE DEFAULT (SELECT MAX(usage_date) FROM `${dataset}.util_resource_cost_daily`);
  -- A service added since the last refresh needs the full backfill (all services are rebuilt once)
  DECLARE v_new_service BOOL DEFAULT EXISTS (
    SELECT 1 FROM UNNEST([${services_list}]) AS s
    WHERE CONCAT('cost:', s) NOT IN (SELECT service FROM `${dataset}.util_collector_state`));
  DECLARE v_cost_from DATE DEFAULT IF(v_last_cost IS NULL OR v_new_service,
    DATE_SUB(CURRENT_DATE('${time_zone}'), INTERVAL ${cost_backfill_days} DAY),
    DATE_SUB(v_last_cost, INTERVAL ${cost_rebuild_days} DAY));

  -- 1. Daily rollup ------------------------------------------------------------------------
  IF v_rollup_from IS NOT NULL THEN
    DELETE FROM `${dataset}.util_metrics_daily` AS t
    WHERE t.usage_date >= v_rollup_from
      AND EXISTS (SELECT 1 FROM UNNEST(v_rollup) AS r WHERE r.service = t.service AND t.usage_date >= r.from_day);
    INSERT INTO `${dataset}.util_metrics_daily`
      (usage_date, service, metric, project_id, location, resource_type, parent_id, resource_id, sub_id, attrs,
       value_mean, value_p95, value_max, hours, refreshed_at, value_sum)
    SELECT
      DATE(h.hour, '${time_zone}') AS usage_date, h.service, h.metric, h.project_id, h.location, h.resource_type,
      h.parent_id, h.resource_id, h.sub_id, ANY_VALUE(h.attrs),
      AVG(h.value_mean), APPROX_QUANTILES(h.value_mean, 100)[OFFSET(95)], MAX(COALESCE(h.value_max, h.value_mean)),
      COUNT(*), CURRENT_TIMESTAMP(), SUM(h.value_sum)
    FROM `${dataset}.util_metrics_hourly` AS h
    JOIN UNNEST(v_rollup) AS r ON r.service = h.service
    WHERE h.hour >= TIMESTAMP(v_rollup_from, '${time_zone}') AND h.hour >= TIMESTAMP(r.from_day, '${time_zone}')
    GROUP BY usage_date, h.service, h.metric, h.project_id, h.location, h.resource_type, h.parent_id, h.resource_id, h.sub_id;
  END IF;

  -- 2. Per-resource cost (detailed export) -------------------------------------------------
  DELETE FROM `${dataset}.util_resource_cost_daily` WHERE usage_date >= v_cost_from;
  INSERT INTO `${dataset}.util_resource_cost_daily`
    (usage_date, service, service_description, project_id, project_name, env_label, region, zone,
     resource_global_name, resource_name, sku_id, sku_description, pricing_unit, cost_class,
     usage_amount, gross_cost, net_cost, cud_credits, spend_cud_usage, refreshed_at,
     k8s_cluster, k8s_node_pool, dataflow_job_id)
  SELECT
    DATE(usage_start_time, '${time_zone}') AS usage_date,
    ${billing_service_expr} AS service,
    service.description, project.id, ANY_VALUE(project.name),
    ANY_VALUE((SELECT l.value FROM UNNEST(project.labels) AS l WHERE l.key = '${env_label_key}' LIMIT 1)),
    location.region, location.zone, resource.global_name, ANY_VALUE(resource.name),
    sku.id, sku.description, usage.pricing_unit,
    -- Hourly-priced SKUs (hour, node hour, ...) are capacity (nodes, processing units, vCPUs); per-month SKUs are storage
    CASE WHEN REGEXP_CONTAINS(IFNULL(usage.pricing_unit, ''), r'hour') THEN 'CAPACITY'
         WHEN REGEXP_CONTAINS(IFNULL(usage.pricing_unit, ''), r'month') THEN 'STORAGE'
         ELSE 'OTHER' END AS cost_class,
    SUM(usage.amount_in_pricing_units),
    SUM(cost),
    SUM(cost) + SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE IFNULL(c.type, '') != 'PROMOTION')),
    SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c
         WHERE c.type IN ('COMMITTED_USAGE_DISCOUNT', 'COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE', 'FEE_UTILIZATION_OFFSET'))),
    LOGICAL_OR(IFNULL(consumption_model.description, 'Default') NOT IN ('Default', '')),
    CURRENT_TIMESTAMP(),
    -- GKE node VMs and Dataflow jobs carry these system labels (MAX ignores rows without them)
    MAX((SELECT l.value FROM UNNEST(labels) AS l WHERE l.key = 'goog-k8s-cluster-name' LIMIT 1)),
    MAX((SELECT l.value FROM UNNEST(labels) AS l WHERE l.key = 'goog-k8s-node-pool-name' LIMIT 1)),
    MAX((SELECT l.value FROM UNNEST(labels) AS l WHERE l.key = 'goog-dataflow-job-id' LIMIT 1))
  FROM `${detailed_export}`
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP(v_cost_from), INTERVAL 1 DAY)
    AND DATE(usage_start_time, '${time_zone}') >= v_cost_from
    AND (${billing_filter})
    AND IFNULL(cost_type, 'regular') != 'tax'
  -- Positional: the CASE above is aliased "service", which BigQuery won't group by (the export has a service column)
  GROUP BY 1, 2, 3, 4, 7, 8, 9, 11, 12, 13, 14;

  -- 3. Record the services whose cost is backfilled ----------------------------------------
  MERGE `${dataset}.util_collector_state` AS t
  USING (SELECT CONCAT('cost:', s) AS service FROM UNNEST([${services_list}]) AS s) AS n
  ON t.service = n.service
  WHEN MATCHED THEN UPDATE SET collected_through = CURRENT_TIMESTAMP(), updated_at = CURRENT_TIMESTAMP(), run_id = 'daily_refresh'
  WHEN NOT MATCHED THEN INSERT (service, collected_through, updated_at, run_id)
    VALUES (n.service, CURRENT_TIMESTAMP(), CURRENT_TIMESTAMP(), 'daily_refresh');
END;
