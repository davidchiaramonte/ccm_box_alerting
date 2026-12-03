/*
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
*/

/* =====================================================================================
   REAL-TIME COST ALERTING - FILE 08
   sp_rt_evaluate_alerts(): evaluates the alert rules on the trailing hour and appends new
   alerts to rt_alert_events (the collector calls it after every load, then posts to Slack)
   -------------------------------------------------------------------------------------
   Trailing hour = the last 12 five-minute windows (scaled up if some windows are missing).

   All comparisons use estimated NET cost (credits applied); uncovered cost is gross by definition.
   NEW_PROJECT / NEW_SPEND  project (x service) at >= new_spend_min_hourly now, with no billed
                            spend in the previous 7 days                       (once per 24 h)
   SKU_JUMP                 project x SKU >= jump_min_delta_hourly AND >= jump_min_pct above the
                            median of the same hour of day over the previous 7 days of billing
                            (absent days = 0)                      (cooldown jump_cooldown_hours)
   TREND_48H                project x service: last 24 h > previous 24 h > the 24 h before, each
                            step by >= trend_min_pct_per_day, total >= trend_min_delta_hourly
                            (hours use real-time estimates when complete, else billing; once/24 h)
   ARIMA_ANOMALY            project x service: latest complete real-time hour above the upper
                            bound of the hourly ARIMA_PLUS model (file 09) at arima_prob_threshold
                            and >= jump_min_delta_hourly above expected (cooldown jump_cooldown_hours;
                            skipped if the model does not exist)
   UNCOVERED_ON_DEMAND      CUD-eligible cost above resource commitments, per machine series x
                            region (billing-account level), >= uncovered_min_hourly in every window
                            for >= uncovered_min_minutes. Follow-ups _PERSISTING_6H / _PERSISTING_24H
                            (each once per 24 h) so the on-caller sees it is still going.

   [REVIEW REQUIRED - A1] Thresholds: rt_alert_settings.
   [REVIEW REQUIRED - A2] Baselines come from matured billing hours (>= 12 h old); real-time
   estimates and billing can differ by a few percent (see vw_rt_validation_hourly), which the
   absolute $/h minimums are there to absorb.
   [REVIEW REQUIRED - A3] Suggested commitment = average vCPUs / GiB above commitments over the
   sustained period. Confirm the usage is persistent (and right-size) before buying.
   ===================================================================================== */

CREATE OR REPLACE PROCEDURE `${rt_dataset}.sp_rt_evaluate_alerts`()
OPTIONS (description = 'Evaluates real-time cost alert rules and appends new alerts to rt_alert_events')
BEGIN
  DECLARE v_now TIMESTAMP DEFAULT CURRENT_TIMESTAMP();
  DECLARE v_last TIMESTAMP;
  DECLARE v_n_windows INT64;

  SET v_last = (SELECT MAX(window_start) FROM `${rt_dataset}.vw_rt_samples`
                WHERE window_start >= TIMESTAMP_SUB(v_now, INTERVAL 3 HOUR));
  IF v_last IS NULL THEN
    RETURN;
  END IF;

  CREATE TEMP TABLE cfg AS
  SELECT * FROM `${rt_dataset}.rt_alert_settings` WHERE config_id = 'default';

  -- Last 48 h of 5-minute estimates (one scan of the view)
  CREATE TEMP TABLE rt5 AS
  SELECT *,
         IF(price_driver IN ('gce_core', 'gce_ram'), REGEXP_EXTRACT(sku_description, r'^([A-Z][0-9]+[A-Z]?)\b'), NULL) AS cud_series
  FROM `${rt_dataset}.rt_cost_5min_project_sku`
  WHERE window_start > TIMESTAMP_SUB(v_last, INTERVAL 48 HOUR) AND window_start <= v_last;

  SET v_n_windows = (SELECT COUNT(DISTINCT window_start) FROM rt5 WHERE window_start > TIMESTAMP_SUB(v_last, INTERVAL 1 HOUR));

  -- Trailing hour per project x service x SKU x region ($/h)
  CREATE TEMP TABLE cur AS
  SELECT project_id, service, sku_id, sku_description, region,
         SUM(gross_cost) * 12 / v_n_windows AS gross_h, SUM(est_net_cost) * 12 / v_n_windows AS net_h
  FROM rt5 WHERE window_start > TIMESTAMP_SUB(v_last, INTERVAL 1 HOUR)
  GROUP BY 1, 2, 3, 4, 5;

  CREATE TEMP TABLE hist AS
  SELECT * FROM `${rt_dataset}.rt_ref_hourly_history`
  WHERE usage_hour >= TIMESTAMP_SUB(v_last, INTERVAL 8 DAY);

  CREATE TEMP TABLE owners AS
  SELECT project_id, STRING_AGG(DISTINCT owner_email, ', ') AS owner_email, ANY_VALUE(department_name) AS department_name
  FROM `${owner_mapping_table}` GROUP BY 1;

  -- Namespace drill-down: trailing hour vs. the same hour yesterday, per project
  CREATE TEMP TABLE ns_top AS
  WITH ns AS (
    SELECT project_id, cluster_name, namespace,
           SUM(IF(window_start > TIMESTAMP_SUB(v_last, INTERVAL 1 HOUR), gross_cost, 0)) * 12 / v_n_windows AS now_h,
           SUM(IF(window_start >  TIMESTAMP_SUB(v_last, INTERVAL 25 HOUR)
                  AND window_start <= TIMESTAMP_SUB(v_last, INTERVAL 24 HOUR), gross_cost, 0)) AS yday_h,
           COUNTIF(window_start >  TIMESTAMP_SUB(v_last, INTERVAL 25 HOUR)
                   AND window_start <= TIMESTAMP_SUB(v_last, INTERVAL 24 HOUR)) AS yday_rows
    FROM `${rt_dataset}.rt_cost_5min_namespace`
    WHERE window_start > TIMESTAMP_SUB(v_last, INTERVAL 25 HOUR) AND window_start <= v_last
    GROUP BY 1, 2, 3
  )
  -- Workload namespaces first; GKE / system buckets (kube:*, kube-system, gmp-*, gke-*) are only
  -- listed when one of them is the biggest change in the project
  , ranked AS (
    SELECT ns.*,
           IF(yday_rows > 0, now_h - yday_h, now_h) AS change_h,
           (STARTS_WITH(namespace, 'kube:') OR namespace = 'kube-system' OR STARTS_WITH(namespace, 'gmp-')
            OR STARTS_WITH(namespace, 'gke-')) AS is_system
    FROM ns
  ),
  flagged AS (
    SELECT r.*, change_h = MAX(change_h) OVER (PARTITION BY project_id) AS is_top_change FROM ranked AS r
  )
  SELECT project_id,
         STRING_AGG(
           IF(yday_rows > 0,
              FORMAT('%s/%s %+.2f $/h (now %.2f)', cluster_name, namespace, change_h, now_h),
              FORMAT('%s/%s %.2f $/h', cluster_name, namespace, now_h)),
           '; ' ORDER BY change_h DESC LIMIT 3) AS top_namespaces
  FROM flagged
  WHERE NOT is_system OR is_top_change
  GROUP BY 1;

  CREATE TEMP TABLE candidates (
    alert_key STRING, rule STRING, cooldown_hours INT64, project_id STRING, service STRING,
    sku_description STRING, region STRING, cud_series STRING,
    current_hourly_gross FLOAT64, current_hourly_net FLOAT64, baseline_hourly_net FLOAT64, expected_upper_hourly FLOAT64,
    uncovered_hourly FLOAT64, uncovered_vcpu FLOAT64, uncovered_ram_gib FLOAT64, committed_vcpu FLOAT64,
    sustained_minutes INT64, top_projects STRING
  );

  -- NEW_PROJECT / NEW_SPEND
  INSERT INTO candidates (alert_key, rule, cooldown_hours, project_id, service, current_hourly_gross,
                          current_hourly_net, baseline_hourly_net)
  WITH svc_now AS (
    SELECT project_id, service, SUM(gross_h) AS gross_h, SUM(net_h) AS net_h FROM cur GROUP BY 1, 2
  ),
  svc_hist AS (SELECT project_id, service, SUM(gross_cost) AS g FROM hist GROUP BY 1, 2),
  proj_hist AS (SELECT project_id, SUM(gross_cost) AS g FROM hist GROUP BY 1)
  SELECT
    CONCAT(IF(IFNULL(ph.g, 0) = 0, 'NEW_PROJECT', 'NEW_SPEND'), '|', IFNULL(n.project_id, ''), '|', n.service),
    IF(IFNULL(ph.g, 0) = 0, 'NEW_PROJECT', 'NEW_SPEND'), 24, n.project_id, n.service, n.gross_h, n.net_h, 0
  FROM svc_now AS n
  CROSS JOIN cfg
  LEFT JOIN svc_hist AS sh ON sh.project_id IS NOT DISTINCT FROM n.project_id AND sh.service = n.service
  LEFT JOIN proj_hist AS ph ON ph.project_id IS NOT DISTINCT FROM n.project_id
  WHERE n.net_h >= cfg.new_spend_min_hourly AND IFNULL(sh.g, 0) = 0;

  -- SKU_JUMP: vs. median of the same hour of day over the previous 7 days (absent days = 0)
  INSERT INTO candidates (alert_key, rule, cooldown_hours, project_id, service, sku_description, region,
                          current_hourly_gross, current_hourly_net, baseline_hourly_net)
  WITH base AS (
    SELECT project_id, service, sku_id, region,
           ARRAY_AGG(net_cost ORDER BY net_cost) AS vals, COUNT(*) AS present_days
    FROM hist
    WHERE EXTRACT(HOUR FROM usage_hour) = EXTRACT(HOUR FROM v_last)
      AND usage_hour >= TIMESTAMP_SUB(v_last, INTERVAL 7 DAY)
    GROUP BY 1, 2, 3, 4
  ),
  base_med AS (
    SELECT * EXCEPT (vals), IF(4 - (7 - present_days) >= 1, vals[OFFSET(4 - (7 - present_days) - 1)], 0) AS median_h
    FROM base
  ),
  svc_seen AS (SELECT DISTINCT project_id, service FROM hist)
  SELECT CONCAT('SKU_JUMP|', IFNULL(c.project_id, ''), '|', c.service, '|', c.sku_description, '|', c.region),
         'SKU_JUMP', cfg.jump_cooldown_hours, c.project_id, c.service, c.sku_description, c.region,
         c.gross_h, c.net_h, IFNULL(b.median_h, 0)
  FROM cur AS c
  CROSS JOIN cfg
  JOIN svc_seen AS s ON s.project_id IS NOT DISTINCT FROM c.project_id AND s.service = c.service  -- new services -> NEW_SPEND
  LEFT JOIN base_med AS b
    ON b.project_id IS NOT DISTINCT FROM c.project_id AND b.service = c.service
   AND b.sku_id IS NOT DISTINCT FROM c.sku_id AND b.region = c.region
  WHERE c.net_h - IFNULL(b.median_h, 0) >= cfg.jump_min_delta_hourly
    AND (IFNULL(b.median_h, 0) <= 0 OR SAFE_DIVIDE(c.net_h - b.median_h, b.median_h) >= cfg.jump_min_pct);

  -- TREND_48H: three consecutive 24 h blocks per project x service
  INSERT INTO candidates (alert_key, rule, cooldown_hours, project_id, service,
                          current_hourly_gross, current_hourly_net, baseline_hourly_net)
  WITH rt_complete AS (
    -- frozen hourly estimates (as made at the time) + live complete hours
    SELECT usage_hour AS h, project_id, service, SUM(gross_cost) AS g, SUM(est_net_cost) AS n
    FROM `${rt_dataset}.vw_rt_cost_hourly`
    WHERE usage_hour > TIMESTAMP_SUB(TIMESTAMP_TRUNC(v_last, HOUR), INTERVAL 72 HOUR)
    GROUP BY 1, 2, 3
  ),
  billing_h AS (
    SELECT usage_hour AS h, project_id, service, SUM(gross_cost) AS g, SUM(net_cost) AS n
    FROM hist WHERE usage_hour > TIMESTAMP_SUB(TIMESTAMP_TRUNC(v_last, HOUR), INTERVAL 72 HOUR)
    GROUP BY 1, 2, 3
  ),
  rt_hours AS (SELECT DISTINCT h FROM rt_complete),
  combined AS (
    SELECT h, project_id, service, g, n FROM rt_complete
    UNION ALL
    SELECT b.h, b.project_id, b.service, b.g, b.n FROM billing_h AS b
    WHERE b.h NOT IN (SELECT h FROM rt_hours)
  ),
  blocks AS (
    SELECT project_id, service,
      SUM(IF(h >  TIMESTAMP_SUB(TIMESTAMP_TRUNC(v_last, HOUR), INTERVAL 24 HOUR), g, 0)) / 24 AS c_h,
      SUM(IF(h >  TIMESTAMP_SUB(TIMESTAMP_TRUNC(v_last, HOUR), INTERVAL 24 HOUR), n, 0)) / 24 AS c_n,
      SUM(IF(h >  TIMESTAMP_SUB(TIMESTAMP_TRUNC(v_last, HOUR), INTERVAL 48 HOUR)
             AND h <= TIMESTAMP_SUB(TIMESTAMP_TRUNC(v_last, HOUR), INTERVAL 24 HOUR), n, 0)) / 24 AS b_n,
      SUM(IF(h >  TIMESTAMP_SUB(TIMESTAMP_TRUNC(v_last, HOUR), INTERVAL 72 HOUR)
             AND h <= TIMESTAMP_SUB(TIMESTAMP_TRUNC(v_last, HOUR), INTERVAL 48 HOUR), n, 0)) / 24 AS a_n
    FROM combined
    WHERE h > TIMESTAMP_SUB(TIMESTAMP_TRUNC(v_last, HOUR), INTERVAL 72 HOUR) AND h <= TIMESTAMP_TRUNC(v_last, HOUR)
    GROUP BY 1, 2
  )
  SELECT CONCAT('TREND_48H|', IFNULL(project_id, ''), '|', service), 'TREND_48H', 24, project_id, service, c_h, c_n, a_n
  FROM blocks CROSS JOIN cfg
  WHERE a_n > 0
    AND b_n >= a_n * (1 + cfg.trend_min_pct_per_day)
    AND c_n >= b_n * (1 + cfg.trend_min_pct_per_day)
    AND c_n - a_n >= cfg.trend_min_delta_hourly;

  -- ARIMA_ANOMALY: latest complete real-time hour vs. the hourly ARIMA_PLUS model (file 09).
  -- Skipped quietly if the model does not exist yet.
  BEGIN
    DECLARE v_prob FLOAT64 DEFAULT (SELECT IFNULL(arima_prob_threshold, 0.99) FROM cfg);
    DECLARE v_hour TIMESTAMP DEFAULT (
      SELECT MAX(usage_hour) FROM `${rt_dataset}.vw_rt_cost_hourly`
      WHERE usage_hour >= TIMESTAMP_SUB(v_now, INTERVAL 3 HOUR));
    IF v_hour IS NOT NULL THEN
      CREATE TEMP TABLE arima_actual AS
      SELECT usage_hour, CONCAT(IFNULL(project_id, '(no project)'), ' | ', service) AS series_id, project_id, service,
             SUM(gross_cost) AS g, SUM(est_net_cost) AS n
      FROM `${rt_dataset}.vw_rt_cost_hourly`
      WHERE usage_hour = v_hour
      GROUP BY 1, 2, 3, 4;

      -- ML.DETECT_ANOMALIES needs a literal threshold, hence EXECUTE IMMEDIATE
      EXECUTE IMMEDIATE FORMAT("""
        INSERT INTO candidates (alert_key, rule, cooldown_hours, project_id, service, current_hourly_gross,
                                current_hourly_net, baseline_hourly_net, expected_upper_hourly)
        SELECT CONCAT('ARIMA_ANOMALY|', a.series_id), 'ARIMA_ANOMALY', cfg.jump_cooldown_hours, a.project_id, a.service,
               a.g, a.n, (d.lower_bound + d.upper_bound) / 2, d.upper_bound
        FROM ML.DETECT_ANOMALIES(
               MODEL `${rt_dataset}.rt_arima_hourly_net`,
               STRUCT(%f AS anomaly_prob_threshold),
               (SELECT usage_hour, series_id, n AS net_cost FROM arima_actual)) AS d
        JOIN arima_actual AS a USING (series_id, usage_hour)
        CROSS JOIN cfg
        WHERE d.is_anomaly AND a.n > d.upper_bound
          AND a.n - (d.lower_bound + d.upper_bound) / 2 >= cfg.jump_min_delta_hourly""", v_prob);
    END IF;
  EXCEPTION WHEN ERROR THEN
    SELECT 'ARIMA_ANOMALY skipped: ' || @@error.message AS note;
  END;

  -- UNCOVERED_ON_DEMAND (spend-CUD signal), per series x region across all projects
  INSERT INTO candidates (alert_key, rule, cooldown_hours, service, region, cud_series, current_hourly_gross,
                          current_hourly_net, uncovered_hourly, uncovered_vcpu, uncovered_ram_gib, committed_vcpu,
                          sustained_minutes, top_projects)
  WITH w AS (
    SELECT window_start, cud_series, region,
           SUM(uncovered_on_demand_cost) * 12 AS uncovered_h,
           SUM(gross_cost) * 12 AS gross_h, SUM(est_net_cost) * 12 AS net_h,
           SUM(IF(price_driver = 'gce_core', usage_amount * 12 * (1 - IFNULL(coverage_ratio, 0)), 0)) AS uncovered_vcpu,
           SUM(IF(price_driver = 'gce_ram', usage_amount * 12 * (1 - IFNULL(coverage_ratio, 0)), 0)) AS uncovered_gib
    FROM rt5 WHERE is_cud_eligible
    GROUP BY 1, 2, 3
  ),
  flagged AS (
    SELECT w.*, w.uncovered_h >= cfg.uncovered_min_hourly AS above FROM w CROSS JOIN cfg
  ),
  runs AS (
    SELECT cud_series, region,
           MAX(IF(NOT above, window_start, NULL)) AS last_below,
           MIN(window_start) AS first_window
    FROM flagged GROUP BY 1, 2
  ),
  sustained AS (
    SELECT f.cud_series, f.region,
           TIMESTAMP_DIFF(v_last, COALESCE(r.last_below, TIMESTAMP_SUB(r.first_window, INTERVAL 5 MINUTE)), MINUTE) AS sustained_minutes,
           AVG(f.uncovered_h) AS uncovered_h, AVG(f.gross_h) AS gross_h, AVG(f.net_h) AS net_h,
           AVG(f.uncovered_vcpu) AS uncovered_vcpu, AVG(f.uncovered_gib) AS uncovered_gib
    FROM flagged AS f JOIN runs AS r USING (cud_series, region)
    WHERE f.window_start > COALESCE(r.last_below, TIMESTAMP '1970-01-01') AND f.above
    GROUP BY 1, 2, 3
  ),
  latest AS (SELECT cud_series, region FROM flagged WHERE window_start = v_last AND above),
  proj AS (
    SELECT cud_series, region,
           STRING_AGG(FORMAT('%s %.2f $/h', IFNULL(project_id, '(none)'), u), ', ' ORDER BY u DESC LIMIT 3) AS top_projects
    FROM (SELECT cud_series, region, project_id, SUM(uncovered_on_demand_cost) * 12 / v_n_windows AS u
          FROM rt5 WHERE is_cud_eligible AND window_start > TIMESTAMP_SUB(v_last, INTERVAL 1 HOUR)
          GROUP BY 1, 2, 3)
    GROUP BY 1, 2
  ),
  commits AS (
    SELECT cud_series, region, SUM(IF(cud_resource = 'Core', committed_qty, 0)) AS committed_vcpu
    FROM `${rt_dataset}.rt_ref_commitments` GROUP BY 1, 2
  )
  SELECT
    CONCAT(m.rule, '|', s.cud_series, '|', s.region), m.rule, 24, 'Compute Engine', s.region, s.cud_series,
    s.gross_h, s.net_h, s.uncovered_h, s.uncovered_vcpu, s.uncovered_gib, IFNULL(c.committed_vcpu, 0),
    s.sustained_minutes, p.top_projects
  FROM sustained AS s
  JOIN latest USING (cud_series, region)
  CROSS JOIN cfg
  CROSS JOIN UNNEST([STRUCT(
      CASE WHEN s.sustained_minutes >= 1440 THEN 'UNCOVERED_ON_DEMAND_PERSISTING_24H'
           WHEN s.sustained_minutes >= 360  THEN 'UNCOVERED_ON_DEMAND_PERSISTING_6H'
           ELSE 'UNCOVERED_ON_DEMAND' END AS rule)]) AS m
  LEFT JOIN proj AS p USING (cud_series, region)
  LEFT JOIN commits AS c USING (cud_series, region)
  WHERE s.sustained_minutes >= cfg.uncovered_min_minutes;

  -- Append alerts not raised for the same key within its cooldown
  INSERT INTO `${rt_dataset}.rt_alert_events`
    (alert_id, alert_key, rule, severity, detected_at, window_end, project_id, service, sku_description, region,
     cud_series, current_hourly_gross, current_hourly_net, baseline_hourly_net, expected_upper_hourly, delta_hourly, pct_change,
     uncovered_hourly, uncovered_vcpu, uncovered_ram_gib, committed_vcpu, sustained_minutes, top_namespaces,
     top_projects, owner_email, department_name, message)
  SELECT
    GENERATE_UUID(), c.alert_key, c.rule,
    CASE WHEN c.rule LIKE 'UNCOVERED%' OR c.rule = 'NEW_PROJECT' THEN 'HIGH'
         WHEN c.current_hourly_net - IFNULL(c.baseline_hourly_net, 0) >= 5 * cfg.jump_min_delta_hourly THEN 'HIGH'
         ELSE 'MEDIUM' END,
    v_now, TIMESTAMP_ADD(v_last, INTERVAL 5 MINUTE), c.project_id, c.service, c.sku_description, c.region, c.cud_series,
    c.current_hourly_gross, c.current_hourly_net, c.baseline_hourly_net, c.expected_upper_hourly,
    c.current_hourly_net - IFNULL(c.baseline_hourly_net, 0),
    SAFE_DIVIDE(c.current_hourly_net - c.baseline_hourly_net, c.baseline_hourly_net),
    c.uncovered_hourly, c.uncovered_vcpu, c.uncovered_ram_gib, c.committed_vcpu, c.sustained_minutes,
    IF(c.service IN ('Compute Engine', 'Kubernetes Engine'), n.top_namespaces, NULL),
    c.top_projects, o.owner_email, o.department_name,
    CASE
      WHEN c.rule LIKE 'UNCOVERED%' THEN FORMAT(
        ':moneybag: *%s* (spend-CUD signal): *%s* in *%s*\n*%.2f $/h* of CUD-eligible usage is above commitments (about %.0f $/month if it persists), sustained for *%d min*.\nSuggested extra commitment: about *%.1f vCPU* + *%.0f GiB* (current commitment: %.1f vCPU).\nTop projects: %s\nNext step: confirm with the owner that this is sustained, expected usage, then increase CUDs.',
        REPLACE(c.rule, '_', ' '), c.cud_series, c.region, c.uncovered_hourly, c.uncovered_hourly * 730,
        c.sustained_minutes, IFNULL(c.uncovered_vcpu, 0), IFNULL(c.uncovered_ram_gib, 0), IFNULL(c.committed_vcpu, 0),
        IFNULL(c.top_projects, 'n/a'))
      ELSE CONCAT(FORMAT(
        '%s *%s*: `%s` / %s%s\nNow *%.2f $/h net* (%.2f $/h before credits)%s.\nOwner: %s',
        CASE WHEN c.rule IN ('NEW_PROJECT', 'NEW_SPEND') THEN ':new:' WHEN c.rule = 'TREND_48H' THEN ':chart_with_upwards_trend:'
             WHEN c.rule = 'ARIMA_ANOMALY' THEN ':crystal_ball:' ELSE ':rotating_light:' END,
        REPLACE(c.rule, '_', ' '), IFNULL(c.project_id, '(no project)'), c.service,
        IF(c.sku_description IS NULL, '', CONCAT(' / ', c.sku_description, ' (', c.region, ')')),
        c.current_hourly_net, c.current_hourly_gross,
        CASE c.rule
          WHEN 'SKU_JUMP' THEN FORMAT(' vs. a typical %.2f $/h net for this hour (%s, about %+.0f $/month)', c.baseline_hourly_net,
                                      IF(c.baseline_hourly_net > 0,
                                         FORMAT('%+.0f%%', 100 * SAFE_DIVIDE(c.current_hourly_net - c.baseline_hourly_net, c.baseline_hourly_net)),
                                         'new SKU'),
                                      (c.current_hourly_net - c.baseline_hourly_net) * 730)
          WHEN 'ARIMA_ANOMALY' THEN FORMAT(' in the last complete hour vs. an expected %.2f $/h for this hour and weekday (upper bound %.2f $/h, ARIMA), about %+.0f $/month',
                                           c.baseline_hourly_net, c.expected_upper_hourly, (c.current_hourly_net - c.baseline_hourly_net) * 730)
          WHEN 'TREND_48H' THEN FORMAT(', up from %.2f $/h net two days ago (24 h averages), about %+.0f $/month', c.baseline_hourly_net,
                                       (c.current_hourly_net - c.baseline_hourly_net) * 730)
          ELSE FORMAT(', with no billed spend in the previous 7 days (about %.0f $/month if it persists)', c.current_hourly_net * 730)
        END,
        IFNULL(CONCAT(o.owner_email, IFNULL(CONCAT(' (', o.department_name, ')'), '')), 'not mapped')),
        IF(c.service IN ('Compute Engine', 'Kubernetes Engine') AND n.top_namespaces IS NOT NULL,
           CONCAT('\nTop namespaces: ', n.top_namespaces), ''))
    END
  FROM candidates AS c
  CROSS JOIN cfg
  LEFT JOIN owners AS o ON o.project_id = c.project_id
  LEFT JOIN ns_top AS n ON n.project_id = c.project_id
  WHERE NOT EXISTS (
    SELECT 1 FROM `${rt_dataset}.rt_alert_events` AS e
    WHERE e.alert_key = c.alert_key
      AND e.detected_at > TIMESTAMP_SUB(v_now, INTERVAL c.cooldown_hours HOUR)
      AND DATE(e.detected_at) >= DATE_SUB(DATE(v_now), INTERVAL 8 DAY)
  );
END;
