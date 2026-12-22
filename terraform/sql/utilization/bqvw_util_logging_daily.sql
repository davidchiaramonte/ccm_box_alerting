/* =====================================================================================
   vw_util_logging_daily: Cloud Logging volume and cost per day, for dashboards (Tableau)
   -------------------------------------------------------------------------------------
   One row per day x project x source. source_type:
     LOG            one log (log name x monitored resource type): GiB per severity. Cloud Logging's
                    byte_count counts each entry once if it is stored in at least one log bucket
                    (excluded entries are not counted). GKE container logs are under K8S_NAMESPACE.
     K8S_NAMESPACE  GKE container logs (stdout / stderr) per cluster x namespace, GiB per severity
     LOG_BUCKET     one log bucket: GiB ingested (billed per bucket, so an entry routed to two buckets
                    counts twice), GiB retained past the default 30 days, and its net cost (all
                    credits except promotions) from the detailed export: ingestion (per-GiB SKUs,
                    first 50 GiB per project per month free) and retention (per GiB-month SKUs)
   required_bucket_log: Admin Activity / System Event / Access Transparency audit logs, stored free of
   charge in the _Required bucket. Days in ${time_zone}.
   ===================================================================================== */
WITH m AS (
  SELECT
    usage_date AS ds, project_id, location, parent_id, resource_id, metric,
    CASE metric WHEN 'log_bytes' THEN 'LOG' WHEN 'k8s_log_bytes' THEN 'K8S_NAMESPACE' ELSE 'LOG_BUCKET' END AS source_type,
    UPPER(IFNULL(sub_id, 'DEFAULT')) AS severity,
    value_mean, value_sum, hours
  FROM `${dataset}.util_metrics_daily`
  WHERE service = 'logging'
    -- byte_count can't be filtered to exclude GKE containers at collection; they are counted per namespace
    AND NOT (metric = 'log_bytes' AND IFNULL(parent_id, '') = 'k8s_container')
),
d AS (
  SELECT
    ds, project_id, source_type, location, parent_id, resource_id,
    SUM(IF(metric IN ('log_bytes', 'k8s_log_bytes', 'bucket_ingested_bytes'), value_sum, 0)) AS bytes_total,
    SUM(IF(source_type != 'LOG_BUCKET' AND severity IN ('DEFAULT', ''), value_sum, 0)) AS bytes_default,
    SUM(IF(source_type != 'LOG_BUCKET' AND severity = 'DEBUG', value_sum, 0)) AS bytes_debug,
    SUM(IF(source_type != 'LOG_BUCKET' AND severity = 'INFO', value_sum, 0)) AS bytes_info,
    SUM(IF(source_type != 'LOG_BUCKET' AND severity = 'NOTICE', value_sum, 0)) AS bytes_notice,
    SUM(IF(source_type != 'LOG_BUCKET' AND severity = 'WARNING', value_sum, 0)) AS bytes_warning,
    SUM(IF(source_type != 'LOG_BUCKET' AND severity IN ('ERROR', 'CRITICAL', 'ALERT', 'EMERGENCY'), value_sum, 0)) AS bytes_error_plus,
    MAX(IF(metric = 'bucket_stored_bytes', value_mean, NULL)) AS bytes_retained,
    MAX(hours) AS hours_observed
  FROM m
  GROUP BY ds, project_id, source_type, location, parent_id, resource_id
),
-- Net cost per log bucket and day (resource.global_name .../locations/<location>/buckets/<bucket>)
cost AS (
  SELECT
    usage_date AS ds, project_id,
    REGEXP_EXTRACT(resource_global_name, r'/locations/([^/]+)/buckets/') AS location,
    REGEXP_EXTRACT(resource_global_name, r'/buckets/([^/]+)$') AS bucket,
    SUM(IF(cost_class != 'STORAGE', usage_amount, 0)) AS billed_ingested_gib,
    SUM(IF(cost_class != 'STORAGE', net_cost, 0)) AS ingestion_net_cost,
    SUM(IF(cost_class = 'STORAGE', net_cost, 0)) AS retention_net_cost,
    SUM(net_cost) AS net_cost,
    SUM(gross_cost) AS gross_cost
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service = 'logging'
  GROUP BY ds, project_id, location, bucket
),
buckets AS (
  SELECT
    COALESCE(b.ds, c.ds) AS ds, COALESCE(b.project_id, c.project_id) AS project_id, 'LOG_BUCKET' AS source_type,
    COALESCE(b.location, c.location) AS location, CAST(NULL AS STRING) AS parent_id, COALESCE(b.resource_id, c.bucket) AS resource_id,
    b.bytes_total, b.bytes_default, b.bytes_debug, b.bytes_info, b.bytes_notice, b.bytes_warning, b.bytes_error_plus,
    b.bytes_retained, b.hours_observed,
    c.billed_ingested_gib, c.ingestion_net_cost, c.retention_net_cost, c.net_cost, c.gross_cost
  FROM (SELECT * FROM d WHERE source_type = 'LOG_BUCKET') AS b
  FULL OUTER JOIN cost AS c
    ON c.ds = b.ds AND c.project_id = b.project_id AND c.location = b.location AND c.bucket = b.resource_id
),
all_rows AS (
  SELECT
    ds, project_id, source_type, location, parent_id, resource_id,
    bytes_total, bytes_default, bytes_debug, bytes_info, bytes_notice, bytes_warning, bytes_error_plus,
    bytes_retained, hours_observed,
    CAST(NULL AS FLOAT64) AS billed_ingested_gib, CAST(NULL AS FLOAT64) AS ingestion_net_cost,
    CAST(NULL AS FLOAT64) AS retention_net_cost, CAST(NULL AS FLOAT64) AS net_cost, CAST(NULL AS FLOAT64) AS gross_cost
  FROM d
  WHERE source_type != 'LOG_BUCKET'
  UNION ALL
  SELECT * FROM buckets
)
SELECT
  r.ds, r.project_id, p.environment, p.owner_email, p.department_name,
  r.source_type,
  r.location,
  CASE r.source_type WHEN 'LOG' THEN r.parent_id WHEN 'K8S_NAMESPACE' THEN 'k8s_container' END AS monitored_resource_type,
  IF(r.source_type = 'LOG', r.resource_id, NULL) AS log_name,
  IF(r.source_type = 'K8S_NAMESPACE', r.parent_id, NULL) AS k8s_cluster,
  IF(r.source_type = 'K8S_NAMESPACE', r.resource_id, NULL) AS k8s_namespace,
  IF(r.source_type = 'LOG_BUCKET', r.resource_id, NULL) AS log_bucket,
  CASE r.source_type
    WHEN 'LOG' THEN CONCAT(IFNULL(r.resource_id, '?'), ' (', IFNULL(r.parent_id, '?'), ')')
    WHEN 'K8S_NAMESPACE' THEN CONCAT(IFNULL(r.parent_id, '?'), '/', IFNULL(r.resource_id, '?'))
    ELSE CONCAT(IFNULL(r.location, '?'), '/', IFNULL(r.resource_id, '?')) END AS source_label,
  r.source_type = 'LOG' AND REGEXP_CONTAINS(IFNULL(r.resource_id, ''),
    r'^(cloudaudit|externalaudit)\.googleapis\.com(/|%2F)(activity|system_event|access_transparency)$') AS required_bucket_log,
  r.bytes_total / POW(1024, 3) AS gib_total,
  r.bytes_default / POW(1024, 3) AS gib_default,
  r.bytes_debug / POW(1024, 3) AS gib_debug,
  r.bytes_info / POW(1024, 3) AS gib_info,
  r.bytes_notice / POW(1024, 3) AS gib_notice,
  r.bytes_warning / POW(1024, 3) AS gib_warning,
  r.bytes_error_plus / POW(1024, 3) AS gib_error_or_higher,
  r.bytes_retained / POW(1024, 3) AS gib_retained_past_30d,
  r.hours_observed,
  r.billed_ingested_gib, r.ingestion_net_cost, r.retention_net_cost, r.net_cost, r.gross_cost
FROM all_rows AS r
LEFT JOIN `${dataset}.vw_util_projects` AS p ON p.project_id = r.project_id
