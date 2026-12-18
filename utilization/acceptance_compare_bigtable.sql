-- Acceptance check: the utilization module's Bigtable numbers vs. an existing Bigtable metrics table that was
-- built from the same Cloud Monitoring metrics (one row per day x cluster, plus optional per app profile /
-- method / table rows, with the columns ds, project_id, cluster_id, node_count, min_node_count, max_node_count,
-- cpu_load, cpu_load_hottest_node_high_granularity, storage_utilization, recommended_node_count_for_cpu,
-- recommended_node_count_for_storage).
--
-- Replace {{EXISTING_TABLE}} (e.g. a "gcp_bigtable_t"-style table) and {{UTILIZATION_DATASET}}
-- (<alerting-project>.utilization), then run in the BigQuery console. Read-only.
--
-- Expect small differences only:
--   * Day boundaries: the utilization module uses the toolkit's time_zone; if the existing table uses UTC days,
--     compare complete weeks (the default 7-day window) rather than single days.
--   * Daily values here are the average of 24 hourly means; a table averaging raw 1-minute samples gives the
--     same result for complete days.
DECLARE d_from DATE DEFAULT DATE_SUB(CURRENT_DATE(), INTERVAL 8 DAY);
DECLARE d_to DATE DEFAULT DATE_SUB(CURRENT_DATE(), INTERVAL 2 DAY);
DECLARE tol FLOAT64 DEFAULT 0.02;  -- absolute tolerance for utilization fractions (2 percentage points)

WITH theirs AS (
  SELECT project_id, cluster_id,
         AVG(node_count) AS node_count, AVG(min_node_count) AS min_nodes, AVG(max_node_count) AS max_nodes,
         AVG(cpu_load) AS cpu_load, AVG(cpu_load_hottest_node_high_granularity) AS hot,
         AVG(storage_utilization) AS storage, AVG(recommended_node_count_for_cpu) AS rec_cpu,
         AVG(recommended_node_count_for_storage) AS rec_storage
  FROM (
    -- one row per cluster and day (cluster-level rows have no app profile; otherwise collapse duplicates)
    SELECT DATE(ds) AS ds, project_id, cluster_id,
           ANY_VALUE(node_count) AS node_count, ANY_VALUE(min_node_count) AS min_node_count,
           ANY_VALUE(max_node_count) AS max_node_count, ANY_VALUE(cpu_load) AS cpu_load,
           ANY_VALUE(cpu_load_hottest_node_high_granularity) AS cpu_load_hottest_node_high_granularity,
           ANY_VALUE(storage_utilization) AS storage_utilization,
           ANY_VALUE(recommended_node_count_for_cpu) AS recommended_node_count_for_cpu,
           ANY_VALUE(recommended_node_count_for_storage) AS recommended_node_count_for_storage
    FROM `{{EXISTING_TABLE}}`
    WHERE DATE(ds) BETWEEN d_from AND d_to
    GROUP BY 1, 2, 3
  )
  GROUP BY project_id, cluster_id
),
ours AS (
  SELECT project_id, cluster_id,
         AVG(node_count) AS node_count, AVG(min_node_count) AS min_nodes, AVG(max_node_count) AS max_nodes,
         AVG(cpu_load) AS cpu_load, AVG(cpu_load_hottest_node_high_granularity) AS hot,
         AVG(storage_utilization) AS storage, AVG(recommended_node_count_for_cpu) AS rec_cpu,
         AVG(recommended_node_count_for_storage) AS rec_storage, SUM(hours_observed) AS hours
  FROM `{{UTILIZATION_DATASET}}.vw_util_bigtable_daily`
  WHERE ds BETWEEN d_from AND d_to
  GROUP BY project_id, cluster_id
),
joined AS (
  SELECT
    COALESCE(o.project_id, t.project_id) AS project_id, COALESCE(o.cluster_id, t.cluster_id) AS cluster_id,
    o.hours,
    ROUND(o.node_count, 2) AS ours_nodes, ROUND(t.node_count, 2) AS theirs_nodes,
    ROUND(o.cpu_load, 4) AS ours_cpu, ROUND(t.cpu_load, 4) AS theirs_cpu,
    ROUND(o.hot, 4) AS ours_hot, ROUND(t.hot, 4) AS theirs_hot,
    ROUND(o.storage, 4) AS ours_storage, ROUND(t.storage, 4) AS theirs_storage,
    ROUND(o.rec_cpu, 2) AS ours_rec_cpu, ROUND(t.rec_cpu, 2) AS theirs_rec_cpu,
    ROUND(o.rec_storage, 2) AS ours_rec_storage, ROUND(t.rec_storage, 2) AS theirs_rec_storage,
    CASE WHEN o.cluster_id IS NULL THEN 'MISSING_IN_UTILIZATION'
         WHEN t.cluster_id IS NULL THEN 'MISSING_IN_EXISTING'
         WHEN ABS(o.node_count - t.node_count) > 0.5
           OR ABS(IFNULL(o.cpu_load, 0) - IFNULL(t.cpu_load, 0)) > tol
           OR ABS(IFNULL(o.hot, 0) - IFNULL(t.hot, 0)) > tol
           OR ABS(IFNULL(o.storage, 0) - IFNULL(t.storage, 0)) > tol
           OR ABS(IFNULL(o.rec_cpu, 0) - IFNULL(t.rec_cpu, 0)) > 0.5
           OR ABS(IFNULL(o.rec_storage, 0) - IFNULL(t.rec_storage, 0)) > 0.5 THEN 'DIFFERENT'
         ELSE 'MATCH' END AS result
  FROM ours AS o
  FULL OUTER JOIN theirs AS t USING (project_id, cluster_id)
)
SELECT * FROM joined
ORDER BY result != 'MATCH' DESC, project_id, cluster_id;
-- Summary: SELECT result, COUNT(*) FROM (<query above>) GROUP BY result;
