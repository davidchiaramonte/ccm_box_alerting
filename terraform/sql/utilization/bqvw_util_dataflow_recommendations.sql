/* =====================================================================================
   vw_util_dataflow_recommendations: Dataflow worker right-sizing, plus Recommender rows for Dataflow
   -------------------------------------------------------------------------------------
   UNDERUTILIZED_WORKERS (COST): a job still running (data in the last day) whose workers stay idle:
   over the hours it ran in the last window_days, the 95th percentile of aggregated worker utilization
   (average CPU of its workers) is below utilization_target, and (streaming) the system lag stayed at or
   below max_system_lag_s at the 95th percentile, so fewer resources would not fall behind.
   Busy vCPUs per hour = worker utilization x vCPUs; vCPUs needed = max(min_vcpus, p95 busy vCPUs /
   utilization_target), rounded up; the rule fires when that is at least one vCPU below the job's current
   vCPUs (its latest hour). Savings = the job's monthly worker cost (vCPU, memory and disk SKUs, by the
   goog-dataflow-job-id label) x (1 - needed / current); before billing data exists, (current - needed)
   vCPUs x 730 h x the account's net worker price per vCPU-hour, else worker_price_vcpu_hour. Batch jobs
   that already finished get no row (each run is a new job ID); see vw_util_dataflow_daily for them.
   Recommender rows for Dataflow come from vw_util_recommender.
   ===================================================================================== */
WITH s AS (
  SELECT
    MAX(IF(service = 'all' AND setting = 'window_days', value, NULL)) AS window_days,
    MAX(IF(service = 'all' AND setting = 'min_hours_observed', value, NULL)) AS min_hours,
    MAX(IF(service = 'dataflow' AND setting = 'utilization_target', value, NULL)) AS target,
    MAX(IF(service = 'dataflow' AND setting = 'min_vcpus', value, NULL)) AS min_vcpus,
    MAX(IF(service = 'dataflow' AND setting = 'max_system_lag_s', value, NULL)) AS max_lag,
    MAX(IF(service = 'dataflow' AND setting = 'worker_price_vcpu_hour', value, NULL)) AS price_default,
    MAX(IF(service = 'dataflow' AND setting = 'min_monthly_savings', value, NULL)) AS min_savings
  FROM `${dataset}.util_settings`
),
w AS (
  SELECT
    CAST(IFNULL(window_days, 30) AS INT64) AS window_days,
    TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), HOUR), INTERVAL CAST(IFNULL(window_days, 30) AS INT64) DAY) AS w_start,
    DATE_SUB(CURRENT_DATE('${time_zone}'), INTERVAL CAST(IFNULL(window_days, 30) AS INT64) DAY) AS w_start_date
  FROM s
),
hp AS (
  SELECT
    hour, project_id, location AS region, parent_id AS job_name, resource_id AS job_id,
    MAX(IF(metric = 'vcpus', value_mean, NULL)) AS vcpus,
    MAX(IF(metric = 'vcpus', value_max, NULL)) AS vcpus_max,
    MAX(IF(metric = 'workers', value_mean, NULL)) AS workers,
    MAX(IF(metric = 'min_workers', value_mean, NULL)) AS min_workers,
    MAX(IF(metric = 'max_workers', value_mean, NULL)) AS max_workers,
    MAX(IF(metric = 'worker_utilization', value_mean, NULL)) AS util,
    MAX(IF(metric = 'utilization_hint', value_mean, NULL)) AS hint,
    MAX(IF(metric = 'system_lag', value_max, NULL)) AS lag_max
  FROM `${dataset}.util_metrics_hourly` CROSS JOIN w
  WHERE service = 'dataflow' AND hour >= w.w_start
  GROUP BY hour, project_id, region, job_name, job_id
),
agg AS (
  SELECT
    project_id, region, job_name, job_id,
    COUNTIF(workers > 0) AS hours,
    MAX(IF(workers > 0, hour, NULL)) AS last_hour,
    AVG(IF(workers > 0, NULLIF(vcpus, 0), NULL)) AS avg_vcpus,
    -- Current size: the latest hour's highest vCPU count
    ARRAY_AGG(IF(workers > 0, NULLIF(vcpus_max, 0), NULL) IGNORE NULLS ORDER BY hour DESC LIMIT 1)[SAFE_OFFSET(0)] AS cur_vcpus,
    APPROX_QUANTILES(IF(workers > 0, util * NULLIF(vcpus, 0), NULL), 100)[OFFSET(95)] AS busy_vcpus_p95,
    AVG(IF(workers > 0, workers, NULL)) AS avg_workers,
    MAX(min_workers) AS min_workers, MAX(max_workers) AS max_workers,
    APPROX_QUANTILES(IF(workers > 0, util, NULL), 100)[OFFSET(95)] AS util_p95,
    AVG(IF(workers > 0, util, NULL)) AS util_avg,
    APPROX_QUANTILES(lag_max, 100)[OFFSET(95)] AS lag_p95,
    MAX(hint) AS hint
  FROM hp
  GROUP BY project_id, region, job_name, job_id
),
job_cost AS (
  -- Worker resources (vCPU, memory, disk) per job over the window, and billed vCPU-hours
  SELECT
    project_id, COALESCE(dataflow_job_id, REGEXP_EXTRACT(resource_global_name, r'/jobs/([^/]+)$')) AS job_id,
    SAFE_DIVIDE(SUM(IF(REGEXP_CONTAINS(LOWER(IFNULL(sku_description, '')), r'vcpu|cpu time|\bram\b|memory|disk|\bpd\b|local ssd'), net_cost, 0)) * 30.4,
                COUNT(DISTINCT usage_date)) AS worker_monthly,
    SAFE_DIVIDE(SUM(net_cost) * 30.4, COUNT(DISTINCT usage_date)) AS monthly_net,
    SUM(IF(REGEXP_CONTAINS(LOWER(IFNULL(sku_description, '')), r'vcpu|cpu time'), usage_amount, 0)) AS vcpu_hours,
    LOGICAL_OR(cud_credits != 0 OR spend_cud_usage) AS cud
  FROM `${dataset}.util_resource_cost_daily` CROSS JOIN w
  WHERE service = 'dataflow' AND usage_date >= w.w_start_date
  GROUP BY 1, 2
),
account_price AS (
  -- Net worker cost per vCPU-hour across the account's Dataflow jobs, last 90 days
  SELECT SAFE_DIVIDE(SUM(IF(REGEXP_CONTAINS(LOWER(IFNULL(sku_description, '')), r'vcpu|cpu time|\bram\b|memory|disk|\bpd\b|local ssd'), net_cost, 0)),
                     SUM(IF(REGEXP_CONTAINS(LOWER(IFNULL(sku_description, '')), r'vcpu|cpu time'), usage_amount, 0))) AS price
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service = 'dataflow' AND usage_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 90 DAY)
),
sized AS (
  SELECT
    a.*,
    c.worker_monthly, c.monthly_net, IFNULL(c.cud, FALSE) AS cud_covered,
    -- vCPUs from the metric, else billed vCPU-hours per hour running
    COALESCE(a.cur_vcpus, SAFE_DIVIDE(c.vcpu_hours, a.hours)) AS vcpus_eff,
    COALESCE(a.busy_vcpus_p95, a.util_p95 * SAFE_DIVIDE(c.vcpu_hours, a.hours)) AS busy_p95,
    IFNULL(s.target, 0.6) AS target, IFNULL(s.min_vcpus, 1) AS min_vcpus, s.min_savings,
    COALESCE((SELECT price FROM account_price), s.price_default) AS price_fallback,
    IF((SELECT price FROM account_price) IS NOT NULL, 'account net worker price per vCPU-hour, last 90 days',
       'list worker price per vCPU-hour (util_settings)') AS fallback_basis,
    IFNULL(s.max_lag, 60) AS max_lag
  FROM agg AS a
  CROSS JOIN s
  LEFT JOIN job_cost AS c USING (project_id, job_id)
  WHERE a.hours >= IFNULL(s.min_hours, 24)
    AND a.last_hour >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 1 DAY)
    AND a.util_p95 < IFNULL(s.target, 0.6)
    AND (a.lag_p95 IS NULL OR a.lag_p95 <= IFNULL(s.max_lag, 60))
),
recs AS (
  SELECT
    z.*,
    GREATEST(z.min_vcpus, CEIL(z.busy_p95 / z.target - 1e-9)) AS rec_vcpus
  FROM sized AS z
  WHERE z.vcpus_eff IS NOT NULL AND z.busy_p95 IS NOT NULL
),
priced AS (
  SELECT
    r.*,
    IF(r.worker_monthly > 0, r.worker_monthly * (1 - r.rec_vcpus / r.vcpus_eff),
       (r.vcpus_eff - r.rec_vcpus) * 730 * r.price_fallback) AS savings,
    IF(r.worker_monthly > 0, 'job monthly worker cost (vCPU, memory, disk), billing export', r.fallback_basis) AS price_basis,
    IF(r.worker_monthly > 0, SAFE_DIVIDE(r.worker_monthly, r.vcpus_eff * 730), r.price_fallback) AS unit_price
  FROM recs AS r
  WHERE r.rec_vcpus <= r.vcpus_eff - 1
)
SELECT
  TIMESTAMP_ADD(p.last_hour, INTERVAL 1 HOUR) AS as_of,
  'dataflow' AS service,
  'MONITORING' AS source,
  p.project_id, pj.environment, pj.owner_email, pj.department_name,
  p.region AS location,
  'dataflow_job' AS resource_type,
  p.job_name AS parent_id,
  p.job_id AS resource_id,
  p.job_name AS resource_label,
  'UNDERUTILIZED_WORKERS' AS rule,
  'COST' AS category,
  CAST(ROUND(p.vcpus_eff, 1) AS FLOAT64) AS current_value,
  CAST(p.rec_vcpus AS FLOAT64) AS recommended_value,
  'vCPUs' AS unit,
  FORMAT('%.1f vCPUs now, avg %.1f workers (max workers %s); worker utilization avg %d%%, p95 %d%% (target %d%%); busy vCPUs p95 %.2f; system lag p95 %s',
         p.vcpus_eff, IFNULL(p.avg_workers, 0), IFNULL(CAST(CAST(p.max_workers AS INT64) AS STRING), 'n/a'),
         CAST(ROUND(100 * IFNULL(p.util_avg, 0)) AS INT64), CAST(ROUND(100 * p.util_p95) AS INT64), CAST(ROUND(100 * p.target) AS INT64),
         p.busy_p95, IFNULL(FORMAT('%d s', CAST(p.lag_p95 AS INT64)), 'n/a')) AS utilization_summary,
  ROUND(p.savings, 2) AS est_monthly_savings,
  ROUND(COALESCE(p.monthly_net, p.vcpus_eff * 730 * p.price_fallback), 2) AS current_monthly_cost,
  ROUND(p.unit_price, 6) AS unit_price,
  p.price_basis,
  p.cud_covered,
  w.window_days,
  p.hours AS hours_observed,
  FORMAT("Workers use %d%% CPU at the 95th percentile on %.1f vCPUs; %d vCPUs would do at the %d%% target. Use a smaller worker machine type or fewer workers (maxNumWorkers / numWorkers); for an autoscaled streaming job, lower its minimum workers or raise its worker utilization hint (now %s).",
         CAST(ROUND(100 * p.util_p95) AS INT64), p.vcpus_eff, CAST(p.rec_vcpus AS INT64), CAST(ROUND(100 * p.target) AS INT64),
         IFNULL(FORMAT('%d%%', CAST(ROUND(100 * p.hint) AS INT64)), 'not set')) AS details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype
FROM priced AS p
CROSS JOIN w
LEFT JOIN `${dataset}.vw_util_projects` AS pj ON pj.project_id = p.project_id
WHERE IFNULL(p.savings, 1e18) >= IFNULL(p.min_savings, 0)
UNION ALL
SELECT * FROM `${dataset}.vw_util_recommender` WHERE service = 'dataflow'
