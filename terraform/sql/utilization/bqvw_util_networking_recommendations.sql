/* =====================================================================================
   vw_util_networking_recommendations: network cost review (billing data only)
   -------------------------------------------------------------------------------------
   INTER_ZONE_HOTSPOT (REVIEW): per project, inter-zone data transfer (egress_class INTER_ZONE in
   vw_util_networking_daily) costs at least inter_zone_min_monthly per month over the last window_days.
   Lists the 3 most expensive resources (usually VMs / GKE nodes). No savings estimate: the fix is
   architectural (keep chatty services in one zone, topology-aware routing, same-zone replicas), and
   regional resources replicate across zones by design. Monthly = window total x 30.4 / days with
   networking cost in the window.
   ===================================================================================== */
WITH s AS (
  SELECT
    MAX(IF(service = 'all' AND setting = 'window_days', value, NULL)) AS window_days,
    MAX(IF(service = 'networking' AND setting = 'inter_zone_min_monthly', value, NULL)) AS min_monthly
  FROM `${dataset}.util_settings`
),
w AS (
  SELECT
    CAST(IFNULL(window_days, 30) AS INT64) AS window_days,
    DATE_SUB(CURRENT_DATE('${time_zone}'), INTERVAL CAST(IFNULL(window_days, 30) AS INT64) DAY) AS w_start_date
  FROM s
),
n AS (
  SELECT x.* FROM `${dataset}.vw_util_networking_daily` AS x CROSS JOIN w WHERE x.ds >= w.w_start_date
),
days AS (
  SELECT COUNT(DISTINCT ds) AS n_days, MAX(ds) AS last_ds FROM n
),
iz AS (
  SELECT * FROM n WHERE egress_class = 'INTER_ZONE'
),
proj AS (
  SELECT
    project_id,
    SUM(net_cost) * 30.4 / ANY_VALUE(d.n_days) AS monthly_net,
    SUM(usage_gib) * 30.4 / ANY_VALUE(d.n_days) AS gib_month,
    SAFE_DIVIDE(SUM(net_cost), SUM(usage_gib)) AS net_per_gib,
    COUNT(DISTINCT IFNULL(resource_global_name, '')) AS resources,
    ARRAY_TO_STRING(ARRAY_AGG(DISTINCT region IGNORE NULLS ORDER BY region LIMIT 5), ', ') AS regions
  FROM iz CROSS JOIN days AS d
  GROUP BY project_id
),
res AS (
  SELECT
    project_id,
    COALESCE(resource_name, REGEXP_EXTRACT(resource_global_name, r'[^/]+$'), '(no resource name)') AS res_name,
    SUM(net_cost) * 30.4 / ANY_VALUE(d.n_days) AS monthly_net,
    SUM(usage_gib) * 30.4 / ANY_VALUE(d.n_days) AS gib_month
  FROM iz CROSS JOIN days AS d
  GROUP BY project_id, res_name
),
top AS (
  SELECT project_id,
         STRING_AGG(FORMAT('%s (%.0f GiB, %.2f/month)', res_name, IFNULL(gib_month, 0), monthly_net), '; ' ORDER BY monthly_net DESC LIMIT 3) AS top_resources
  FROM res
  GROUP BY project_id
)
SELECT
  TIMESTAMP(DATE_ADD(d.last_ds, INTERVAL 1 DAY), '${time_zone}') AS as_of,
  'networking' AS service,
  'BILLING' AS source,
  p.project_id, pj.environment, pj.owner_email, pj.department_name,
  CAST(NULL AS STRING) AS location,
  'project' AS resource_type,
  CAST(NULL AS STRING) AS parent_id,
  p.project_id AS resource_id,
  p.project_id AS resource_label,
  'INTER_ZONE_HOTSPOT' AS rule,
  'REVIEW' AS category,
  CAST(p.gib_month AS FLOAT64) AS current_value,
  CAST(NULL AS FLOAT64) AS recommended_value,
  'GiB inter-zone per month' AS unit,
  FORMAT('%.0f GiB/month across zones (%s) from %d resources, %.2f per month', IFNULL(p.gib_month, 0), IFNULL(p.regions, '?'),
         p.resources, p.monthly_net) AS utilization_summary,
  CAST(NULL AS FLOAT64) AS est_monthly_savings,
  ROUND(p.monthly_net, 2) AS current_monthly_cost,
  ROUND(p.net_per_gib, 6) AS unit_price,
  'net inter-zone price per GiB, billing export' AS price_basis,
  FALSE AS cud_covered,
  w.window_days,
  CAST(NULL AS INT64) AS hours_observed,
  FORMAT('Inter-zone data transfer costs %.2f per month. Top: %s. Keep chatty services in the same zone (GKE topology-aware routing, zonal node pools, same-zone read replicas or caches); traffic between zones of regional resources is expected.',
         p.monthly_net, IFNULL(t.top_resources, 'n/a')) AS details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype
FROM proj AS p
CROSS JOIN s
CROSS JOIN w
CROSS JOIN days AS d
LEFT JOIN top AS t USING (project_id)
LEFT JOIN `${dataset}.vw_util_projects` AS pj ON pj.project_id = p.project_id
WHERE p.monthly_net >= IFNULL(s.min_monthly, 100)
