/* =====================================================================================
   vw_util_dataflow_daily: Dataflow job workers, utilization and cost per day, for dashboards
   -------------------------------------------------------------------------------------
   One row per day x job (Cloud Monitoring dataflow_job metrics): vCPUs and workers (average, max),
   the autoscaling limits, aggregated worker utilization (average CPU of the job's workers, a fraction),
   the job's worker utilization hint (autoscaling target), memory capacity and system lag (streaming).
   Cost from the detailed export by the goog-dataflow-job-id label: worker resources (vCPU, memory, disk
   SKUs) vs. other (Streaming Engine, shuffle, ...), job_type from the SKUs (STREAMING / BATCH). Days in
   ${time_zone}.
   ===================================================================================== */
WITH m AS (
  SELECT
    usage_date AS ds, project_id, location AS region, parent_id AS job_name, resource_id AS job_id,
    MAX(IF(metric = 'vcpus', value_mean, NULL)) AS vcpus,
    MAX(IF(metric = 'vcpus', value_max, NULL)) AS vcpus_max,
    MAX(IF(metric = 'workers', value_mean, NULL)) AS workers,
    MAX(IF(metric = 'workers', value_max, NULL)) AS workers_max,
    MAX(IF(metric = 'min_workers', value_mean, NULL)) AS min_workers,
    MAX(IF(metric = 'max_workers', value_mean, NULL)) AS max_workers,
    MAX(IF(metric = 'worker_utilization', value_mean, NULL)) AS worker_utilization,
    MAX(IF(metric = 'worker_utilization', value_p95, NULL)) AS worker_utilization_p95,
    MAX(IF(metric = 'worker_utilization', value_max, NULL)) AS worker_utilization_max,
    MAX(IF(metric = 'utilization_hint', value_mean, NULL)) AS utilization_hint,
    MAX(IF(metric = 'memory_capacity', value_mean, NULL)) AS memory_capacity,
    MAX(IF(metric = 'system_lag', value_max, NULL)) AS system_lag_max_s,
    MAX(IF(metric = 'workers', hours, NULL)) AS hours_observed
  FROM `${dataset}.util_metrics_daily`
  WHERE service = 'dataflow'
  GROUP BY ds, project_id, region, job_name, job_id
),
cost AS (
  SELECT
    usage_date AS ds, project_id, COALESCE(dataflow_job_id, REGEXP_EXTRACT(resource_global_name, r'/jobs/([^/]+)$')) AS job_id,
    SUM(IF(REGEXP_CONTAINS(LOWER(IFNULL(sku_description, '')), r'vcpu|cpu time|\bram\b|memory|disk|\bpd\b|local ssd'), net_cost, 0)) AS worker_net_cost,
    SUM(IF(NOT REGEXP_CONTAINS(LOWER(IFNULL(sku_description, '')), r'vcpu|cpu time|\bram\b|memory|disk|\bpd\b|local ssd'), net_cost, 0)) AS other_net_cost,
    SUM(IF(REGEXP_CONTAINS(LOWER(IFNULL(sku_description, '')), r'vcpu|cpu time'), usage_amount, 0)) AS vcpu_hours_billed,
    SUM(net_cost) AS net_cost,
    SUM(gross_cost) AS gross_cost,
    CASE WHEN LOGICAL_OR(REGEXP_CONTAINS(LOWER(IFNULL(sku_description, '')), r'streaming')) THEN 'STREAMING'
         WHEN LOGICAL_OR(REGEXP_CONTAINS(LOWER(IFNULL(sku_description, '')), r'batch')) THEN 'BATCH' END AS job_type,
    LOGICAL_OR(cud_credits != 0 OR spend_cud_usage) AS cud_covered
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service = 'dataflow'
  GROUP BY ds, project_id, job_id
),
rows_ AS (
  SELECT
    COALESCE(m.ds, c.ds) AS ds, COALESCE(m.project_id, c.project_id) AS project_id, m.region, m.job_name,
    COALESCE(m.job_id, c.job_id) AS job_id,
    m.* EXCEPT (ds, project_id, region, job_name, job_id),
    c.* EXCEPT (ds, project_id, job_id)
  FROM m
  FULL OUTER JOIN cost AS c ON c.ds = m.ds AND c.project_id = m.project_id AND c.job_id = m.job_id
)
SELECT
  r.ds, r.project_id, p.environment, p.owner_email, p.department_name,
  r.region, r.job_name, r.job_id,
  CONCAT(IFNULL(r.job_name, '?'), ' (', IFNULL(r.job_id, '?'), ')') AS job_label,
  r.job_type,
  r.vcpus, r.vcpus_max, r.workers, r.workers_max, r.min_workers, r.max_workers,
  r.worker_utilization, r.worker_utilization_p95, r.worker_utilization_max, r.utilization_hint,
  r.memory_capacity / POW(1024, 3) AS memory_capacity_gib,
  r.system_lag_max_s,
  r.hours_observed,
  r.worker_net_cost, r.other_net_cost, r.net_cost, r.gross_cost, r.vcpu_hours_billed,
  SAFE_DIVIDE(r.worker_net_cost, r.vcpus * r.hours_observed) AS worker_net_per_vcpu_hour,
  r.cud_covered
FROM rows_ AS r
LEFT JOIN `${dataset}.vw_util_projects` AS p ON p.project_id = r.project_id
