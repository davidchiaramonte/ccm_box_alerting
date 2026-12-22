/* =====================================================================================
   vw_util_storage_daily: one row per Cloud Storage bucket per day, for dashboards (Tableau)
   -------------------------------------------------------------------------------------
   Bytes stored by class group (standard = STANDARD and the legacy MULTI_REGIONAL / REGIONAL / DRA
   names; nearline; coldline; archive) for live objects, plus noncurrent and soft-deleted bytes; object
   count; bytes read out (network sent bytes) and requests per day; net cost per bucket from the detailed
   export (storage SKUs vs. operations and other; network egress is in vw_util_network_daily when the
   networking service is enabled). Days in ${time_zone}.
   ===================================================================================== */
WITH b AS (
  SELECT
    usage_date AS ds, project_id, location, resource_id AS bucket,
    SPLIT(IFNULL(sub_id, ''), '|')[SAFE_OFFSET(0)] AS storage_class,
    SPLIT(IFNULL(sub_id, ''), '|')[SAFE_OFFSET(1)] AS object_type,
    metric, value_mean, value_sum, hours
  FROM `${dataset}.util_metrics_daily`
  WHERE service = 'storage'
),
d AS (
  SELECT
    ds, project_id, ANY_VALUE(location) AS location, bucket,
    SUM(IF(metric = 'bucket_bytes' AND object_type = 'live-object'
           AND storage_class IN ('STANDARD', 'MULTI_REGIONAL', 'REGIONAL', 'DURABLE_REDUCED_AVAILABILITY'), value_mean, 0)) AS standard_bytes,
    SUM(IF(metric = 'bucket_bytes' AND object_type = 'live-object' AND storage_class = 'NEARLINE', value_mean, 0)) AS nearline_bytes,
    SUM(IF(metric = 'bucket_bytes' AND object_type = 'live-object' AND storage_class = 'COLDLINE', value_mean, 0)) AS coldline_bytes,
    SUM(IF(metric = 'bucket_bytes' AND object_type = 'live-object' AND storage_class = 'ARCHIVE', value_mean, 0)) AS archive_bytes,
    SUM(IF(metric = 'bucket_bytes' AND object_type = 'noncurrent-object', value_mean, 0)) AS noncurrent_bytes,
    SUM(IF(metric = 'bucket_bytes' AND object_type = 'soft-deleted-object', value_mean, 0)) AS soft_deleted_bytes,
    SUM(IF(metric = 'bucket_bytes', value_mean, 0)) AS total_bytes,
    MAX(IF(metric = 'bucket_objects', value_mean, NULL)) AS objects,
    MAX(IF(metric = 'bucket_sent_bytes', value_sum, NULL)) AS bytes_read,
    MAX(IF(metric = 'bucket_requests', value_sum, NULL)) AS requests,
    MAX(IF(metric = 'bucket_bytes', hours, NULL)) AS hours_observed
  FROM b
  GROUP BY ds, project_id, bucket
),
cost AS (
  SELECT
    usage_date AS ds, project_id, REGEXP_EXTRACT(resource_global_name, r'/buckets/([^/]+)$') AS bucket,
    SUM(IF(cost_class = 'STORAGE', net_cost, 0)) AS storage_net_cost,
    SUM(IF(cost_class = 'STORAGE', usage_amount, 0)) AS storage_gib_months,
    SUM(IF(cost_class != 'STORAGE', net_cost, 0)) AS operations_other_net_cost,
    SUM(net_cost) AS net_cost,
    SUM(gross_cost) AS gross_cost
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service = 'storage'
  GROUP BY ds, project_id, bucket
)
SELECT
  d.ds, d.project_id, d.location, d.bucket,
  CONCAT(d.project_id, ' / ', d.bucket) AS project_bucket,
  p.environment, p.owner_email, p.department_name,
  d.standard_bytes / POW(1024, 3) AS standard_gib,
  d.nearline_bytes / POW(1024, 3) AS nearline_gib,
  d.coldline_bytes / POW(1024, 3) AS coldline_gib,
  d.archive_bytes / POW(1024, 3) AS archive_gib,
  d.noncurrent_bytes / POW(1024, 3) AS noncurrent_gib,
  d.soft_deleted_bytes / POW(1024, 3) AS soft_deleted_gib,
  d.total_bytes / POW(1024, 3) AS total_gib,
  d.objects,
  d.bytes_read / POW(1024, 3) AS gib_read,
  d.requests,
  SAFE_DIVIDE(d.bytes_read, d.total_bytes) AS read_ratio,
  d.hours_observed,
  c.storage_net_cost,
  SAFE_DIVIDE(c.storage_net_cost, c.storage_gib_months) AS storage_net_price_gib_month,
  c.operations_other_net_cost, c.net_cost, c.gross_cost
FROM d
LEFT JOIN cost AS c ON c.ds = d.ds AND c.project_id = d.project_id AND c.bucket = d.bucket
LEFT JOIN `${dataset}.vw_util_projects` AS p ON p.project_id = d.project_id
