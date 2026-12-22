/* =====================================================================================
   vw_util_logging_recommendations: log volume and retention rules for Cloud Logging
   -------------------------------------------------------------------------------------
   Window: the last window_days of hourly data. Volumes per month = bytes in the window x 730 / hours
   since logging data starts in the window (sources that log occasionally are not scaled up).
     EXCLUSION_CANDIDATE (COST/HYGIENE)  per project, the top_n logs and GKE namespaces by low-severity
                                         volume (severity below keep_min_severity: 300 = NOTICE, i.e.
                                         DEFAULT, DEBUG and INFO) with at least min_gib_month of it.
                                         Savings = low-severity GiB/month x the project's net ingestion
                                         price, at most the project's monthly ingestion cost. Logs of
                                         the free _Required bucket are skipped.
     LONG_RETENTION (COST)               log buckets (not _Required) that keep logs past the default
                                         30 days. Savings = the bucket's monthly retention cost from the
                                         detailed export, else GiB retained x retention_price_gib_month.
   Ingestion price per GiB, per project: net price of its paid ingestion (last 90 days; the first 50 GiB
   per project per month are free), 0 if its ingestion stayed within the free allotment, else the
   account average, else ingest_price_gib. Each row's savings are an estimate for that source alone.
   ===================================================================================== */
WITH s AS (
  SELECT
    MAX(IF(service = 'all' AND setting = 'window_days', value, NULL)) AS window_days,
    MAX(IF(service = 'all' AND setting = 'min_hours_observed', value, NULL)) AS min_hours,
    MAX(IF(service = 'logging' AND setting = 'min_gib_month', value, NULL)) AS min_gib_month,
    MAX(IF(service = 'logging' AND setting = 'top_n', value, NULL)) AS top_n,
    MAX(IF(service = 'logging' AND setting = 'keep_min_severity', value, NULL)) AS keep_min_severity,
    MAX(IF(service = 'logging' AND setting = 'ingest_price_gib', value, NULL)) AS ingest_price_default,
    MAX(IF(service = 'logging' AND setting = 'retention_price_gib_month', value, NULL)) AS retention_price_default,
    MAX(IF(service = 'logging' AND setting = 'min_monthly_savings', value, NULL)) AS min_savings
  FROM `${dataset}.util_settings`
),
w AS (
  SELECT
    CAST(IFNULL(window_days, 30) AS INT64) AS window_days,
    TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), HOUR), INTERVAL CAST(IFNULL(window_days, 30) AS INT64) DAY) AS w_start,
    DATE_SUB(CURRENT_DATE('${time_zone}'), INTERVAL CAST(IFNULL(window_days, 30) AS INT64) DAY) AS w_start_date
  FROM s
),
lh AS (
  SELECT
    h.hour, h.metric, h.project_id, h.location, h.parent_id, h.resource_id, h.value_mean, h.value_sum,
    CASE UPPER(IFNULL(h.sub_id, 'DEFAULT'))
      WHEN 'DEBUG' THEN 100 WHEN 'INFO' THEN 200 WHEN 'NOTICE' THEN 300 WHEN 'WARNING' THEN 400
      WHEN 'ERROR' THEN 500 WHEN 'CRITICAL' THEN 600 WHEN 'ALERT' THEN 700 WHEN 'EMERGENCY' THEN 800
      ELSE 0 END AS severity_num,
    UPPER(IFNULL(h.sub_id, 'DEFAULT')) AS severity
  FROM `${dataset}.util_metrics_hourly` AS h CROSS JOIN w
  WHERE h.service = 'logging' AND h.hour >= w.w_start
),
span AS (
  SELECT
    TIMESTAMP_DIFF(MAX(hour), MIN(hour), HOUR) + 1 AS span_hours,
    MAX(hour) AS last_hour
  FROM lh
  WHERE metric IN ('log_bytes', 'k8s_log_bytes')
),
-- Logs (GKE container logs are counted per namespace instead) and GKE namespaces
src AS (
  SELECT
    lh.project_id,
    IF(lh.metric = 'log_bytes', 'logging_log', 'k8s_namespace_logs') AS resource_type,
    lh.location, lh.parent_id, lh.resource_id,
    SUM(lh.value_sum) AS bytes_total,
    SUM(IF(lh.severity_num < IFNULL(s.keep_min_severity, 300), lh.value_sum, 0)) AS bytes_low,
    SUM(IF(lh.severity IN ('DEFAULT', 'DEBUG'), lh.value_sum, 0)) AS bytes_debug_default,
    SUM(IF(lh.severity IN ('INFO', 'NOTICE'), lh.value_sum, 0)) AS bytes_info_notice,
    SUM(IF(lh.severity_num >= 400, lh.value_sum, 0)) AS bytes_warning_plus
  FROM lh CROSS JOIN s
  WHERE (lh.metric = 'log_bytes' AND IFNULL(lh.parent_id, '') != 'k8s_container'
         AND NOT REGEXP_CONTAINS(IFNULL(lh.resource_id, ''),
               r'^(cloudaudit|externalaudit)\.googleapis\.com(/|%2F)(activity|system_event|access_transparency)$'))
     OR lh.metric = 'k8s_log_bytes'
  GROUP BY lh.project_id, resource_type, lh.location, lh.parent_id, lh.resource_id
),
ranked AS (
  SELECT
    x.*,
    x.bytes_total / POW(1024, 3) * 730 / sp.span_hours AS gib_month,
    x.bytes_low / POW(1024, 3) * 730 / sp.span_hours AS low_gib_month,
    ROW_NUMBER() OVER (PARTITION BY x.project_id ORDER BY x.bytes_low DESC) AS rnk
  FROM src AS x CROSS JOIN span AS sp CROSS JOIN s
  WHERE sp.span_hours >= IFNULL(s.min_hours, 24)
    AND sp.last_hour >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 1 DAY)
),
-- Ingestion (per-GiB SKUs) per project, last 90 days and in the window
ingest AS (
  SELECT
    project_id,
    SUM(usage_amount) AS gib,
    SUM(IF(net_cost > 0, usage_amount, 0)) AS paid_gib,
    SUM(IF(net_cost > 0, net_cost, 0)) AS paid_net
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service = 'logging' AND cost_class != 'STORAGE' AND usage_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 90 DAY)
  GROUP BY project_id
),
ingest_window AS (
  SELECT project_id, SAFE_DIVIDE(SUM(net_cost) * 30.4, COUNT(DISTINCT usage_date)) AS monthly_net
  FROM `${dataset}.util_resource_cost_daily` CROSS JOIN w
  WHERE service = 'logging' AND cost_class != 'STORAGE' AND usage_date >= w.w_start_date
  GROUP BY project_id
),
account_price AS (
  SELECT SAFE_DIVIDE(SUM(paid_net), SUM(paid_gib)) AS price FROM ingest HAVING SUM(paid_gib) > 0
),
excl AS (
  SELECT
    r.*,
    CASE WHEN i.paid_gib > 0 THEN i.paid_net / i.paid_gib
         WHEN i.gib > 0 THEN 0
         ELSE COALESCE((SELECT price FROM account_price), s.ingest_price_default) END AS price,
    CASE WHEN i.paid_gib > 0 THEN 'project net ingestion price per GiB (paid usage, last 90 days)'
         WHEN i.gib > 0 THEN 'project ingestion within the free monthly allotment (last 90 days)'
         WHEN (SELECT price FROM account_price) IS NOT NULL THEN 'average net ingestion price per GiB, last 90 days'
         ELSE 'list ingestion price (util_settings)' END AS price_basis,
    iw.monthly_net AS project_monthly_ingestion,
    s.keep_min_severity, s.min_savings
  FROM ranked AS r
  CROSS JOIN s
  LEFT JOIN ingest AS i USING (project_id)
  LEFT JOIN ingest_window AS iw USING (project_id)
  WHERE r.rnk <= IFNULL(s.top_n, 5) AND r.low_gib_month >= IFNULL(s.min_gib_month, 10)
),
-- Log buckets: GiB retained past 30 days (metric) and retention cost (detailed export)
bucket_m AS (
  SELECT
    project_id, location, resource_id AS bucket,
    AVG(IF(metric = 'bucket_stored_bytes', value_mean, NULL)) AS stored_bytes,
    COUNTIF(metric = 'bucket_stored_bytes') AS hours,
    SUM(IF(metric = 'bucket_ingested_bytes', value_sum, 0)) AS ingested_bytes,
    MAX(hour) AS last_hour
  FROM lh
  WHERE metric IN ('bucket_stored_bytes', 'bucket_ingested_bytes')
  GROUP BY project_id, location, bucket
),
bucket_c AS (
  SELECT
    project_id,
    REGEXP_EXTRACT(resource_global_name, r'/locations/([^/]+)/buckets/') AS location,
    REGEXP_EXTRACT(resource_global_name, r'/buckets/([^/]+)$') AS bucket,
    SAFE_DIVIDE(SUM(IF(cost_class = 'STORAGE', net_cost, 0)) * 30.4, COUNT(DISTINCT usage_date)) AS retention_monthly,
    SAFE_DIVIDE(SUM(net_cost) * 30.4, COUNT(DISTINCT usage_date)) AS monthly_net,
    SAFE_DIVIDE(SUM(IF(cost_class = 'STORAGE', net_cost, 0)), SUM(IF(cost_class = 'STORAGE', usage_amount, 0))) AS retention_price,
    MAX(usage_date) AS last_date
  FROM `${dataset}.util_resource_cost_daily` CROSS JOIN w
  WHERE service = 'logging' AND usage_date >= w.w_start_date AND REGEXP_CONTAINS(IFNULL(resource_global_name, ''), r'/buckets/')
  GROUP BY project_id, location, bucket
),
ret AS (
  SELECT
    COALESCE(m.project_id, c.project_id) AS project_id,
    COALESCE(m.location, c.location) AS location,
    COALESCE(m.bucket, c.bucket) AS bucket,
    m.stored_bytes / POW(1024, 3) AS stored_gib, m.hours, m.ingested_bytes, c.retention_monthly, c.monthly_net,
    COALESCE(TIMESTAMP_ADD(m.last_hour, INTERVAL 1 HOUR), TIMESTAMP(DATE_ADD(c.last_date, INTERVAL 1 DAY), '${time_zone}')) AS as_of,
    COALESCE(c.retention_price, s.retention_price_default) AS price,
    IF(c.retention_price IS NOT NULL, 'net retention price per GiB-month, billing export', 'list retention price (util_settings)') AS price_basis,
    COALESCE(IF(c.retention_monthly > 0, c.retention_monthly, NULL),
             m.stored_bytes / POW(1024, 3) * COALESCE(c.retention_price, s.retention_price_default)) AS savings,
    IF(c.retention_monthly > 0, 'BILLING', 'MONITORING') AS savings_source,
    s.min_hours, s.min_savings
  FROM bucket_m AS m
  FULL OUTER JOIN bucket_c AS c ON c.project_id = m.project_id AND c.location = m.location AND c.bucket = m.bucket
  CROSS JOIN s
),
recs AS (
  SELECT
    TIMESTAMP_ADD((SELECT last_hour FROM span), INTERVAL 1 HOUR) AS as_of,
    'MONITORING' AS source,
    e.project_id,
    e.location,
    e.resource_type,
    e.parent_id,
    e.resource_id,
    IF(e.resource_type = 'logging_log', CONCAT(IFNULL(e.resource_id, '?'), ' (', IFNULL(e.parent_id, '?'), ')'),
       CONCAT(IFNULL(e.parent_id, '?'), '/', IFNULL(e.resource_id, '?'))) AS resource_label,
    'EXCLUSION_CANDIDATE' AS rule,
    IF(e.low_gib_month * e.price > 0, 'COST', 'HYGIENE') AS category,
    e.gib_month AS current_value,
    e.gib_month - e.low_gib_month AS recommended_value,
    'GiB per month' AS unit,
    FORMAT('%.1f GiB/month: DEFAULT/DEBUG %.1f, INFO/NOTICE %.1f, WARNING and above %.1f; rank %d in the project',
           e.gib_month, e.bytes_debug_default / POW(1024, 3) * 730 / (SELECT span_hours FROM span),
           e.bytes_info_notice / POW(1024, 3) * 730 / (SELECT span_hours FROM span),
           e.bytes_warning_plus / POW(1024, 3) * 730 / (SELECT span_hours FROM span), e.rnk) AS utilization_summary,
    LEAST(e.low_gib_month * e.price, IFNULL(e.project_monthly_ingestion, 1e18)) AS savings,
    LEAST(e.gib_month * e.price, IFNULL(e.project_monthly_ingestion, 1e18)) AS monthly_cost,
    e.price AS unit_price,
    e.price_basis,
    CAST((SELECT span_hours FROM span) AS INT64) AS hours_observed,
    FORMAT('%.1f GiB/month below %s. Add an exclusion filter on the _Default sink (or the sink that stores it), e.g. %s, or sample it; or lower the log level at the source.',
           e.low_gib_month,
           CASE CAST(IFNULL(e.keep_min_severity, 300) AS INT64) WHEN 100 THEN 'DEBUG' WHEN 200 THEN 'INFO' WHEN 300 THEN 'NOTICE'
             WHEN 400 THEN 'WARNING' WHEN 500 THEN 'ERROR' ELSE CAST(CAST(e.keep_min_severity AS INT64) AS STRING) END,
           IF(e.resource_type = 'logging_log',
              FORMAT('resource.type="%s" AND log_id("%s") AND severity<%s', IFNULL(e.parent_id, ''), IFNULL(e.resource_id, ''),
                     CASE CAST(IFNULL(e.keep_min_severity, 300) AS INT64) WHEN 100 THEN 'DEBUG' WHEN 200 THEN 'INFO' WHEN 300 THEN 'NOTICE'
                       WHEN 400 THEN 'WARNING' WHEN 500 THEN 'ERROR' ELSE 'NOTICE' END),
              FORMAT('resource.type="k8s_container" AND resource.labels.cluster_name="%s" AND resource.labels.namespace_name="%s" AND severity<%s',
                     IFNULL(e.parent_id, ''), IFNULL(e.resource_id, ''),
                     CASE CAST(IFNULL(e.keep_min_severity, 300) AS INT64) WHEN 100 THEN 'DEBUG' WHEN 200 THEN 'INFO' WHEN 300 THEN 'NOTICE'
                       WHEN 400 THEN 'WARNING' WHEN 500 THEN 'ERROR' ELSE 'NOTICE' END))) AS details,
    e.min_savings
  FROM excl AS e
  UNION ALL
  SELECT
    r.as_of,
    IF(r.stored_gib IS NULL, 'BILLING', 'MONITORING') AS source,
    r.project_id,
    r.location,
    'log_bucket' AS resource_type,
    CAST(NULL AS STRING) AS parent_id,
    r.bucket AS resource_id,
    CONCAT(IFNULL(r.location, '?'), '/', IFNULL(r.bucket, '?')) AS resource_label,
    'LONG_RETENTION' AS rule,
    'COST' AS category,
    r.stored_gib AS current_value,
    CAST(0 AS FLOAT64) AS recommended_value,
    'GiB retained past 30 days' AS unit,
    FORMAT('%s GiB retained past the default 30 days; retention cost %s per month',
           IFNULL(FORMAT('%.1f', r.stored_gib), 'n/a'), IFNULL(FORMAT('%.2f', r.retention_monthly), 'n/a')) AS utilization_summary,
    r.savings,
    r.monthly_net AS monthly_cost,
    r.price AS unit_price,
    IF(r.savings_source = 'BILLING', 'monthly net retention cost of the bucket, billing export', r.price_basis) AS price_basis,
    r.hours AS hours_observed,
    FORMAT('The bucket keeps logs past the default 30 days (about %.2f per month). Shorten its retention to 30 days if older logs are not needed, or keep long-term copies in Cloud Storage (Archive class) or BigQuery through a sink.',
           IFNULL(r.savings, 0)) AS details,
    r.min_savings
  FROM ret AS r
  WHERE IFNULL(r.bucket, '') != '_Required'
    AND (r.stored_gib > 0 OR r.retention_monthly > 0)
    AND (r.retention_monthly > 0 OR r.hours >= IFNULL(r.min_hours, 24))
)
SELECT
  x.as_of,
  'logging' AS service,
  x.source,
  x.project_id, pj.environment, pj.owner_email, pj.department_name,
  x.location,
  x.resource_type,
  x.parent_id,
  x.resource_id,
  x.resource_label,
  x.rule, x.category,
  CAST(x.current_value AS FLOAT64) AS current_value,
  CAST(x.recommended_value AS FLOAT64) AS recommended_value,
  x.unit,
  x.utilization_summary,
  ROUND(x.savings, 2) AS est_monthly_savings,
  ROUND(x.monthly_cost, 2) AS current_monthly_cost,
  ROUND(x.unit_price, 6) AS unit_price,
  x.price_basis,
  FALSE AS cud_covered,
  w.window_days,
  CAST(x.hours_observed AS INT64) AS hours_observed,
  x.details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype
FROM recs AS x
CROSS JOIN w
LEFT JOIN `${dataset}.vw_util_projects` AS pj ON pj.project_id = x.project_id
WHERE NOT (x.category = 'COST' AND IFNULL(x.savings, 1e18) < IFNULL(x.min_savings, 0))
