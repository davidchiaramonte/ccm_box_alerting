/* =====================================================================================
   vw_util_recommender: Google Cloud Recommender recommendations for the utilization services, in the
   common recommendations shape (source = RECOMMENDER)
   -------------------------------------------------------------------------------------
   Reads the CCM toolkit's vw_active_recommendations (CCM enable_recommendations = true): ACTIVE
   recommendations from the latest Recommender export snapshot. Recommenders map to services:
     google.compute.*   -> compute  (VM machine type, idle VMs / disks / IPs / images, MIG machine type,
                                     commitments)
     google.container.* -> gke      (idle clusters, ...)
     google.storage.*   -> storage  (soft delete, Anywhere Cache)
     google.dataflow.*  -> dataflow
   Only enabled services are kept; other recommenders (BigQuery, Cloud SQL, IAM, ...) stay in the CCM
   views. est_monthly_savings = Recommender's own projection for a 30-day month (its pricing basis is in
   price_basis); current_monthly_cost = the target resource's net cost over the window from the detailed
   export, when the export names it (VMs, disks, buckets, IP addresses, GKE clusters, Dataflow jobs).
   With utilization_include_recommendations = false this view is empty.
   ===================================================================================== */
%{ if recommendations_view != "" ~}
WITH s AS (
  SELECT MAX(IF(service = 'all' AND setting = 'window_days', value, NULL)) AS window_days
  FROM `${dataset}.util_settings`
),
w AS (
  SELECT
    CAST(IFNULL(window_days, 30) AS INT64) AS window_days,
    DATE_SUB(CURRENT_DATE('${time_zone}'), INTERVAL CAST(IFNULL(window_days, 30) AS INT64) DAY) AS w_start_date
  FROM s
),
r AS (
  SELECT
    v.*,
    CASE
      WHEN STARTS_WITH(v.recommender, 'google.compute.') THEN 'compute'
      WHEN STARTS_WITH(v.recommender, 'google.container.') THEN 'gke'
      WHEN STARTS_WITH(v.recommender, 'google.storage.') THEN 'storage'
      WHEN STARTS_WITH(v.recommender, 'google.dataflow.') THEN 'dataflow'
    END AS util_service,
    -- resource_type / resource_name list every target resource ("a, b"); the first one names the row
    TRIM(SPLIT(IFNULL(v.resource_type, ''), ',')[SAFE_OFFSET(0)]) AS kind,
    TRIM(SPLIT(IFNULL(v.resource_name, ''), ',')[SAFE_OFFSET(0)]) AS first_resource
  FROM `${recommendations_view}` AS v
),
cost_rows AS (
  SELECT
    usage_date, project_id, net_cost, cud_credits, spend_cud_usage,
    CASE REGEXP_EXTRACT(resource_global_name, r'/([A-Za-z_]+)/[^/]+$')
      WHEN 'disk' THEN 'disks' WHEN 'snapshot' THEN 'snapshots' WHEN 'image' THEN 'images' WHEN 'address' THEN 'addresses'
      ELSE REGEXP_EXTRACT(resource_global_name, r'/([A-Za-z_]+)/[^/]+$') END AS kind,
    REGEXP_EXTRACT(IFNULL(resource_name, resource_global_name), r'([^/]+)$') AS short_name,
    k8s_cluster, dataflow_job_id
  FROM `${dataset}.util_resource_cost_daily` CROSS JOIN w
  WHERE usage_date >= w.w_start_date AND service IN ('compute', 'gke', 'storage', 'dataflow', 'networking')
),
cost AS (
  -- Net cost per resource, per GKE cluster (nodes + cluster fee) and per Dataflow job, scaled to 30.4 days
  SELECT project_id, kind, short_name AS name,
         SAFE_DIVIDE(SUM(net_cost) * 30.4, COUNT(DISTINCT usage_date)) AS monthly_net,
         LOGICAL_OR(cud_credits != 0 OR spend_cud_usage) AS cud
  FROM cost_rows WHERE short_name IS NOT NULL GROUP BY 1, 2, 3
  UNION ALL
  SELECT project_id, 'clusters', k8s_cluster, SAFE_DIVIDE(SUM(net_cost) * 30.4, COUNT(DISTINCT usage_date)),
         LOGICAL_OR(cud_credits != 0 OR spend_cud_usage)
  FROM cost_rows WHERE k8s_cluster IS NOT NULL GROUP BY 1, 2, 3
  UNION ALL
  SELECT project_id, 'jobs', dataflow_job_id, SAFE_DIVIDE(SUM(net_cost) * 30.4, COUNT(DISTINCT usage_date)),
         LOGICAL_OR(cud_credits != 0 OR spend_cud_usage)
  FROM cost_rows WHERE dataflow_job_id IS NOT NULL GROUP BY 1, 2, 3
),
cost1 AS (
  SELECT project_id, kind, name, MAX(monthly_net) AS monthly_net, LOGICAL_OR(cud) AS cud FROM cost GROUP BY 1, 2, 3
)
SELECT
  r.last_refresh_time AS as_of,
  r.util_service AS service,
  'RECOMMENDER' AS source,
  r.project_id,
  pj.environment,
  COALESCE(r.owner_email, pj.owner_email) AS owner_email,
  COALESCE(r.department_name, pj.department_name) AS department_name,
  r.location,
  NULLIF(r.kind, '') AS resource_type,
  CAST(NULL AS STRING) AS parent_id,
  NULLIF(r.resource_name, '') AS resource_id,
  NULLIF(r.resource_name, '') AS resource_label,
  UPPER(REPLACE(TRIM(IFNULL(r.recommender_subtype, 'RECOMMENDATION')), ' ', '_')) AS rule,
  CASE r.impact_category
    WHEN 'COST' THEN 'COST'
    WHEN 'PERFORMANCE' THEN 'PERFORMANCE'
    WHEN 'RELIABILITY' THEN 'PERFORMANCE'
    WHEN 'MANAGEABILITY' THEN 'HYGIENE'
    WHEN 'SUSTAINABILITY' THEN 'HYGIENE'
    ELSE 'REVIEW' END AS category,
  CAST(NULL AS FLOAT64) AS current_value,
  CAST(NULL AS FLOAT64) AS recommended_value,
  CAST(NULL AS STRING) AS unit,
  CONCAT(COALESCE(NULLIF(r.recommendation_type, 'Other'), r.recommender), IFNULL(CONCAT(' (', r.priority, ')'), '')) AS utilization_summary,
  ROUND(r.estimated_monthly_savings, 2) AS est_monthly_savings,
  ROUND(c.monthly_net, 2) AS current_monthly_cost,
  CAST(NULL AS FLOAT64) AS unit_price,
  CONCAT('Recommender projection', IFNULL(CONCAT(' (', LOWER(r.pricing_type_name), ')'), '')) AS price_basis,
  IFNULL(c.cud, FALSE) AS cud_covered,
  w.window_days,
  CAST(NULL AS INT64) AS hours_observed,
  CONCAT(IFNULL(r.action, IFNULL(r.description, '')), IFNULL(CONCAT(' ', r.link), '')) AS details,
  r.recommender_name,
  r.recommender_subtype
FROM r
CROSS JOIN w
LEFT JOIN cost1 AS c ON c.project_id = r.project_id AND c.kind = r.kind AND c.name = r.first_resource
LEFT JOIN `${dataset}.vw_util_projects` AS pj ON pj.project_id = r.project_id
WHERE r.util_service IN (${services_list})
%{ else ~}
-- utilization_include_recommendations = false: no Recommender rows (same columns as vw_util_recommendations)
SELECT
  CAST(NULL AS TIMESTAMP) AS as_of, CAST(NULL AS STRING) AS service, CAST(NULL AS STRING) AS source,
  CAST(NULL AS STRING) AS project_id, CAST(NULL AS STRING) AS environment, CAST(NULL AS STRING) AS owner_email,
  CAST(NULL AS STRING) AS department_name, CAST(NULL AS STRING) AS location, CAST(NULL AS STRING) AS resource_type,
  CAST(NULL AS STRING) AS parent_id, CAST(NULL AS STRING) AS resource_id, CAST(NULL AS STRING) AS resource_label,
  CAST(NULL AS STRING) AS rule, CAST(NULL AS STRING) AS category, CAST(NULL AS FLOAT64) AS current_value,
  CAST(NULL AS FLOAT64) AS recommended_value, CAST(NULL AS STRING) AS unit, CAST(NULL AS STRING) AS utilization_summary,
  CAST(NULL AS FLOAT64) AS est_monthly_savings, CAST(NULL AS FLOAT64) AS current_monthly_cost, CAST(NULL AS FLOAT64) AS unit_price,
  CAST(NULL AS STRING) AS price_basis, CAST(NULL AS BOOL) AS cud_covered, CAST(NULL AS INT64) AS window_days,
  CAST(NULL AS INT64) AS hours_observed, CAST(NULL AS STRING) AS details, CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype
FROM UNNEST([1])
WHERE FALSE
%{ endif ~}
