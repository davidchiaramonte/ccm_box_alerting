-- sp_cud_utilization_alerts(): daily CUD under-utilization check on SETTLED billing (FinOps only).
-- Called by the alerting Cloud Run service (remote function sp_cud_utilization_digest, which runs at the end of
-- sp_run_daily_alerting); it then posts the new rows of cud_utilization_alert_log to the FinOps Slack channel.
--
-- A commitment pool alerts when, on the latest settled day (today - ${settle_days} days, ${time_zone}):
--   unused share >= ${min_pct} AND idle commitment fees >= ${min_daily_idle} $ for the day
-- and it has not alerted for a settled day in the last ${cooldown_days} days. Thresholds are Terraform variables
-- (cud_unused_min_pct, cud_unused_min_hourly x 24, cud_daily_settle_days, cud_daily_cooldown_days).
BEGIN
  DECLARE v_day DATE DEFAULT DATE_SUB(CURRENT_DATE('${time_zone}'), INTERVAL ${settle_days} DAY);

  CREATE TEMP TABLE cud_days AS
  SELECT * FROM `${vw_cud_utilization_daily}`
  WHERE usage_date BETWEEN DATE_SUB(v_day, INTERVAL ${trend_days - 1} DAY) AND v_day;

  INSERT INTO `${cud_utilization_alert_log}`
    (alert_id, detected_at, usage_date, pool_key, commitment_type, pricing_model, commitment_label, region, unit,
     committed_avg, idle_avg, committed_cost, idle_cost, utilization_pct, idle_days, trend_days, streak_days, message)
  WITH flagged AS (
    SELECT d.*, IFNULL(d.idle_pct >= ${min_pct} AND d.idle_cost >= ${min_daily_idle}, FALSE) AS is_idle
    FROM cud_days AS d
  ),
  hist AS (
    SELECT pool_key, COUNTIF(is_idle) AS idle_days, COUNT(*) AS days,
           DATE_DIFF(v_day, IFNULL(MAX(IF(NOT is_idle, usage_date, NULL)), DATE_SUB(MIN(usage_date), INTERVAL 1 DAY)), DAY) AS streak_days,
           STRING_AGG(FORMAT('%.0f%%', 100 * utilization_pct), ', ' ORDER BY usage_date) AS trend
    FROM flagged GROUP BY 1
  )
  SELECT
    GENERATE_UUID(), CURRENT_TIMESTAMP(), f.usage_date, f.pool_key, f.commitment_type, f.pricing_model, f.commitment_label,
    f.region, f.unit, f.committed_avg, f.idle_avg, f.committed_cost, f.idle_cost, f.utilization_pct,
    h.idle_days, h.days, h.streak_days,
    CONCAT(
      FORMAT(':chart_with_downwards_trend: *CUD UNDER-UTILIZED* (%s, settled day %s): *%s*%s\n',
             CASE f.pricing_model WHEN 'RESOURCE' THEN 'resource CUD' WHEN 'SPEND_LEGACY' THEN 'spend-based CUD, legacy model, approximate'
                  ELSE 'spend-based CUD' END,
             FORMAT_DATE('%a %Y-%m-%d', f.usage_date), f.commitment_label,
             IF(f.commitment_type = 'RESOURCE', CONCAT(' in *', f.region, '*'), '')),
      FORMAT('Utilization *%.0f%%*: on average *%s of %s* committed went unused; *%.2f $* of commitment fees paid for unused commitment that day (about %.0f $/month at this rate).\n',
             100 * f.utilization_pct,
             IF(f.unit = '$/h', FORMAT('%.2f $/h', f.idle_avg), FORMAT('%.1f %s', f.idle_avg, f.unit)),
             IF(f.unit = '$/h', FORMAT('%.2f $/h', f.committed_avg), FORMAT('%.1f %s', f.committed_avg, f.unit)),
             f.idle_cost, f.idle_cost * 30.4),
      FORMAT('Last %d days utilization: %s (below the %.0f%% target on %d of %d days, %d in a row).\n',
             h.days, h.trend, 100 * (1 - ${min_pct}), h.idle_days, h.days, h.streak_days),
      IF(f.commitment_type = 'RESOURCE',
         'Options for FinOps: move eligible workloads (same machine series and region, any project sharing the CUD) onto the commitment, or check CUD sharing; resource CUDs cannot be cancelled mid-term, so right-size at renewal.',
         'Options for FinOps: shift eligible spend under the commitment, check that the projects using it share the CUD, or lower the commitment amount (e.g. flex CUD dollars) at the next purchase or renewal.'))
  FROM flagged AS f
  JOIN hist AS h USING (pool_key)
  WHERE f.usage_date = v_day AND f.is_idle
    AND NOT EXISTS (
      SELECT 1 FROM `${cud_utilization_alert_log}` AS l
      WHERE l.pool_key = f.pool_key AND l.usage_date > DATE_SUB(v_day, INTERVAL ${cooldown_days} DAY));
END
