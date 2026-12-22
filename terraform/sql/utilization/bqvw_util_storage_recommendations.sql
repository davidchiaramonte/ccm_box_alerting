/* =====================================================================================
   vw_util_storage_recommendations: colder-storage rule for Cloud Storage buckets
   -------------------------------------------------------------------------------------
   COLDER_CLASS_CANDIDATE (COST): over the last window_days, the bucket keeps at least min_standard_gib
   of live data in Standard (incl. legacy MULTI_REGIONAL / REGIONAL), holds nothing in Nearline /
   Coldline / Archive yet (not already tiered, e.g. by Autoclass), and reads back at most max_read_ratio
   of its size per month (network sent bytes, which include reads by Google Cloud services).
     savings = Standard GiB x the bucket's Standard net price per GiB-month x (1 - nearline_price_ratio)
               - GiB read per month x retrieval_per_gib (Nearline retrieval; Autoclass has none)
   The bucket's Standard price comes from its storage SKUs in the detailed export, else its location's,
   else the account average. Recommender's own Cloud Storage recommendations (soft delete, Anywhere
   Cache) are added from vw_util_recommender (source = RECOMMENDER).
   ===================================================================================== */
WITH s AS (
  SELECT
    MAX(IF(service = 'all' AND setting = 'window_days', value, NULL)) AS window_days,
    MAX(IF(service = 'all' AND setting = 'min_hours_observed', value, NULL)) AS min_hours,
    MAX(IF(service = 'storage' AND setting = 'min_standard_gib', value, NULL)) AS min_standard_gib,
    MAX(IF(service = 'storage' AND setting = 'max_read_ratio', value, NULL)) AS max_read_ratio,
    MAX(IF(service = 'storage' AND setting = 'nearline_price_ratio', value, NULL)) AS nearline_ratio,
    MAX(IF(service = 'storage' AND setting = 'retrieval_per_gib', value, NULL)) AS retrieval_per_gib,
    MAX(IF(service = 'storage' AND setting = 'min_monthly_savings', value, NULL)) AS min_savings
  FROM `${dataset}.util_settings`
),
w AS (
  SELECT
    CAST(IFNULL(window_days, 30) AS INT64) AS window_days,
    TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), HOUR), INTERVAL CAST(IFNULL(window_days, 30) AS INT64) DAY) AS w_start,
    DATE_SUB(CURRENT_DATE('${time_zone}'), INTERVAL CAST(IFNULL(window_days, 30) AS INT64) DAY) AS w_start_date
  FROM s
),
hb AS (
  -- per bucket and hour
  SELECT
    hour, project_id, resource_id AS bucket, ANY_VALUE(location) AS location,
    SUM(IF(metric = 'bucket_bytes' AND ENDS_WITH(IFNULL(sub_id, ''), '|live-object')
           AND SPLIT(sub_id, '|')[SAFE_OFFSET(0)] IN ('STANDARD', 'MULTI_REGIONAL', 'REGIONAL', 'DURABLE_REDUCED_AVAILABILITY'), value_mean, 0)) AS std_bytes,
    SUM(IF(metric = 'bucket_bytes' AND SPLIT(IFNULL(sub_id, ''), '|')[SAFE_OFFSET(0)] IN ('NEARLINE', 'COLDLINE', 'ARCHIVE'), value_mean, 0)) AS cold_bytes,
    COUNTIF(metric = 'bucket_bytes') > 0 AS observed,
    SUM(IF(metric = 'bucket_sent_bytes', value_sum, 0)) AS sent_bytes,
    MAX(IF(metric = 'bucket_objects', value_mean, NULL)) AS objects
  FROM `${dataset}.util_metrics_hourly` CROSS JOIN w
  WHERE service = 'storage' AND hour >= w.w_start
  GROUP BY hour, project_id, bucket
),
agg AS (
  SELECT
    project_id, bucket, ANY_VALUE(location) AS location,
    COUNTIF(observed) AS hours, MAX(IF(observed, hour, NULL)) AS last_hour,
    AVG(IF(observed, std_bytes, NULL)) AS std_bytes,
    MAX(cold_bytes) AS cold_bytes_max,
    SUM(sent_bytes) AS sent_bytes,
    AVG(objects) AS objects
  FROM hb
  GROUP BY project_id, bucket
),
cand AS (
  SELECT
    a.*,
    a.std_bytes / POW(1024, 3) AS std_gib,
    -- bytes read per 30.4 days, scaled from the hours observed
    a.sent_bytes / POW(1024, 3) * 730 / a.hours AS gib_read_month,
    s.nearline_ratio, s.retrieval_per_gib, s.min_savings
  FROM agg AS a CROSS JOIN s
  WHERE a.hours >= IFNULL(s.min_hours, 24)
    AND a.last_hour >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 2 DAY)
    AND a.std_bytes >= s.min_standard_gib * POW(1024, 3)
    AND IFNULL(a.cold_bytes_max, 0) = 0
    AND SAFE_DIVIDE(a.sent_bytes * 730 / a.hours, a.std_bytes) <= s.max_read_ratio
),
-- Standard net price per GiB-month: the bucket's storage SKUs, else its location's, else all buckets (90 days)
stor_cost AS (
  SELECT project_id, REGEXP_EXTRACT(resource_global_name, r'/buckets/([^/]+)$') AS bucket, usage_date, region,
         net_cost, usage_amount, sku_description
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service = 'storage' AND cost_class = 'STORAGE' AND usage_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 90 DAY)
    AND REGEXP_CONTAINS(LOWER(sku_description), r'standard|multi-region|regional storage')
),
price_bucket AS (
  SELECT project_id, bucket, SAFE_DIVIDE(SUM(net_cost), SUM(usage_amount)) AS price FROM stor_cost GROUP BY 1, 2 HAVING SUM(usage_amount) > 0
),
price_location AS (
  SELECT LOWER(region) AS location, SAFE_DIVIDE(SUM(net_cost), SUM(usage_amount)) AS price FROM stor_cost GROUP BY 1 HAVING SUM(usage_amount) > 0
),
price_any AS (SELECT SAFE_DIVIDE(SUM(net_cost), SUM(usage_amount)) AS price FROM stor_cost HAVING SUM(usage_amount) > 0),
bucket_cost AS (
  SELECT project_id, REGEXP_EXTRACT(resource_global_name, r'/buckets/([^/]+)$') AS bucket,
         SAFE_DIVIDE(SUM(net_cost) * 30.4, COUNT(DISTINCT usage_date)) AS monthly_net
  FROM `${dataset}.util_resource_cost_daily` CROSS JOIN w
  WHERE service = 'storage' AND usage_date >= w.w_start_date
  GROUP BY 1, 2
),
priced AS (
  SELECT
    c.*,
    COALESCE(pb.price, pl.price, pa.price) AS std_price,
    CASE WHEN pb.price IS NOT NULL THEN 'bucket net Standard price per GiB-month, last 90 days'
         WHEN pl.price IS NOT NULL THEN 'location net Standard price per GiB-month, last 90 days'
         WHEN pa.price IS NOT NULL THEN 'average net Standard price per GiB-month, last 90 days' END AS price_basis,
    bc.monthly_net
  FROM cand AS c
  LEFT JOIN price_bucket AS pb USING (project_id, bucket)
  LEFT JOIN price_location AS pl ON pl.location = LOWER(c.location)
  CROSS JOIN price_any AS pa
  LEFT JOIN bucket_cost AS bc USING (project_id, bucket)
)
SELECT
  TIMESTAMP_ADD(p.last_hour, INTERVAL 1 HOUR) AS as_of,
  'storage' AS service,
  'MONITORING' AS source,
  p.project_id, pj.environment, pj.owner_email, pj.department_name,
  p.location,
  'gcs_bucket' AS resource_type,
  CAST(NULL AS STRING) AS parent_id,
  p.bucket AS resource_id,
  p.bucket AS resource_label,
  'COLDER_CLASS_CANDIDATE' AS rule,
  'COST' AS category,
  p.std_gib AS current_value,
  CAST(NULL AS FLOAT64) AS recommended_value,
  'GiB in Standard' AS unit,
  FORMAT('%.1f GiB in Standard; read %.2f GiB/month (%.1f%% of stored); %d objects',
         p.std_gib, p.gib_read_month, 100 * SAFE_DIVIDE(p.gib_read_month, p.std_gib), CAST(IFNULL(p.objects, 0) AS INT64)) AS utilization_summary,
  ROUND(p.std_gib * p.std_price * (1 - p.nearline_ratio) - p.gib_read_month * p.retrieval_per_gib, 2) AS est_monthly_savings,
  ROUND(p.monthly_net, 2) AS current_monthly_cost,
  ROUND(p.std_price, 6) AS unit_price,
  p.price_basis,
  FALSE AS cud_covered,
  w.window_days,
  p.hours AS hours_observed,
  FORMAT('Rarely read: %.1f GiB in Standard with %.2f GiB read per month. Enable Autoclass (moves objects to colder classes automatically, no retrieval fees) or move to Nearline (about %d%% of the Standard price, %.2f per GiB retrieved).',
         p.std_gib, p.gib_read_month, CAST(ROUND(100 * p.nearline_ratio) AS INT64), p.retrieval_per_gib) AS details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype
FROM priced AS p
CROSS JOIN w
LEFT JOIN `${dataset}.vw_util_projects` AS pj ON pj.project_id = p.project_id
WHERE IFNULL(p.std_gib * p.std_price * (1 - p.nearline_ratio) - p.gib_read_month * p.retrieval_per_gib, 1e18) >= IFNULL(p.min_savings, 0)
UNION ALL
SELECT * FROM `${dataset}.vw_util_recommender` WHERE service = 'storage'
