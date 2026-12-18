/* =====================================================================================
   vw_util_projects: one row per project seen by the utilization module, with its
   environment and owner (joined by every utilization view)
   -------------------------------------------------------------------------------------
   environment = the project label '${env_label_key}' from the billing export, or else the
   first matching project-ID pattern (Terraform: utilization_environment_patterns), else 'unknown'.
   owner_email / department_name come from the owner mapping used by the alerts.
   ===================================================================================== */
WITH projects AS (
  SELECT DISTINCT project_id FROM `${dataset}.util_metrics_hourly`
  WHERE hour >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 35 DAY) AND project_id IS NOT NULL
  UNION DISTINCT
  SELECT DISTINCT project_id FROM `${dataset}.util_resource_cost_daily`
  WHERE usage_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 35 DAY) AND project_id IS NOT NULL
),
billing AS (
  SELECT project_id,
         ARRAY_AGG(project_name IGNORE NULLS ORDER BY usage_date DESC LIMIT 1)[SAFE_OFFSET(0)] AS project_name,
         ARRAY_AGG(NULLIF(env_label, '') IGNORE NULLS ORDER BY usage_date DESC LIMIT 1)[SAFE_OFFSET(0)] AS env_label
  FROM `${dataset}.util_resource_cost_daily`
  WHERE usage_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 35 DAY)
  GROUP BY project_id
),
owners AS (
  SELECT project_id, STRING_AGG(DISTINCT owner_email, ', ') AS owner_email, ANY_VALUE(department_name) AS department_name
  FROM `${owner_mapping}`
  GROUP BY project_id
)
SELECT
  p.project_id,
  b.project_name,
  COALESCE(b.env_label, CASE ${env_pattern_cases} ELSE 'unknown' END) AS environment,
  IF(b.env_label IS NOT NULL, 'LABEL', 'PATTERN') AS environment_source,
  o.owner_email,
  o.department_name
FROM projects AS p
LEFT JOIN billing AS b USING (project_id)
LEFT JOIN owners AS o USING (project_id)
