/* =====================================================================================
   vw_util_pubsub_recommendations: clean-up and tuning rules for Pub/Sub
   -------------------------------------------------------------------------------------
   Window: the last window_days of hourly data. A subscription counts as observed in an hour when its
   backlog gauge reported, which Pub/Sub does even when idle. Topics report a gauge (retained bytes) only
   with topic message retention on, so UNUSED_TOPIC covers those topics; an idle topic without retention
   reports nothing (its subscriptions show up as UNUSED_SUBSCRIPTION).
     UNUSED_SUBSCRIPTION (COST/HYGIENE)   no message delivered or acknowledged in the window. Savings =
                                          its monthly net cost (backlog storage, ...), if any
     UNUSED_TOPIC (COST/HYGIENE)          no publish request in the window
     LARGE_BACKLOG (PERFORMANCE)          in use, but the oldest unacknowledged message is older than
                                          backlog_age_hours at the 95th percentile: consumers fall behind
     RETAINED_ACKED_BYTES (COST)          acknowledged messages retained (retain_acked_messages) >=
                                          retained_min_gib; savings = retained GiB x storage price
   Storage price per GiB-month: from the account's own Pub/Sub storage SKUs in the billing export (when
   they billed at least 1 GiB-month in 90 days), or storage_price_gib_month otherwise.
   ===================================================================================== */
WITH s AS (
  SELECT
    MAX(IF(service = 'all' AND setting = 'window_days', value, NULL)) AS window_days,
    MAX(IF(service = 'all' AND setting = 'min_hours_observed', value, NULL)) AS min_hours,
    MAX(IF(service = 'pubsub' AND setting = 'backlog_age_hours', value, NULL)) AS backlog_age_hours,
    MAX(IF(service = 'pubsub' AND setting = 'retained_min_gib', value, NULL)) AS retained_min_gib,
    MAX(IF(service = 'pubsub' AND setting = 'storage_price_gib_month', value, NULL)) AS storage_price_default,
    MAX(IF(service = 'pubsub' AND setting = 'min_monthly_savings', value, NULL)) AS min_savings
  FROM `${dataset}.util_settings`
),
w AS (
  SELECT
    CAST(IFNULL(window_days, 30) AS INT64) AS window_days,
    TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), HOUR), INTERVAL CAST(IFNULL(window_days, 30) AS INT64) DAY) AS w_start,
    DATE_SUB(CURRENT_DATE('${time_zone}'), INTERVAL CAST(IFNULL(window_days, 30) AS INT64) DAY) AS w_start_date
  FROM s
),
r AS (
  SELECT
    project_id, resource_type, resource_id,
    COUNT(DISTINCT IF(metric IN ('sub_undelivered', 'topic_retained_bytes'), hour, NULL)) AS hours,
    MAX(hour) AS last_hour,
    SUM(IF(metric = 'sub_acks', value_sum, 0)) AS acks,
    SUM(IF(metric = 'sub_sent', value_sum, 0)) AS sent,
    MAX(IF(metric = 'sub_undelivered', value_max, NULL)) AS undelivered_max,
    AVG(IF(metric = 'sub_backlog_bytes', value_mean, NULL)) AS backlog_bytes_avg,
    APPROX_QUANTILES(IF(metric = 'sub_oldest_unacked_age', value_max, NULL), 100)[OFFSET(95)] AS oldest_unacked_p95,
    AVG(IF(metric = 'sub_retained_acked_bytes', value_mean, NULL)) AS retained_acked_avg,
    SUM(IF(metric = 'topic_publish_requests', value_sum, 0)) AS publishes,
    AVG(IF(metric = 'topic_retained_bytes', value_mean, NULL)) AS topic_retained_avg
  FROM `${dataset}.util_metrics_hourly` CROSS JOIN w
  WHERE service = 'pubsub' AND hour >= w.w_start
  GROUP BY project_id, resource_type, resource_id
),
obs AS (
  SELECT r.*, s.backlog_age_hours, s.retained_min_gib, s.min_savings
  FROM r CROSS JOIN s
  WHERE r.hours >= IFNULL(s.min_hours, 24)
    AND r.last_hour >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 1 DAY)
),
cost AS (
  SELECT
    project_id,
    IF(REGEXP_CONTAINS(resource_global_name, r'/subscriptions/'), 'pubsub_subscription', 'pubsub_topic') AS resource_type,
    REGEXP_EXTRACT(resource_global_name, r'/(?:subscriptions|topics)/([^/]+)$') AS resource_id,
    SAFE_DIVIDE(SUM(net_cost) * 30.4, COUNT(DISTINCT usage_date)) AS monthly_net
  FROM `${dataset}.util_resource_cost_daily` CROSS JOIN w
  WHERE service = 'pubsub' AND usage_date >= w.w_start_date AND REGEXP_CONTAINS(IFNULL(resource_global_name, ''), r'/(subscriptions|topics)/')
  GROUP BY project_id, resource_type, resource_id
),
storage_price AS (
  -- Net price per GiB-month of the account's Pub/Sub storage SKUs (backlog / retained messages), last 90 days
  SELECT SAFE_DIVIDE(SUM(net_cost), SUM(usage_amount)) AS price
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service = 'pubsub' AND cost_class = 'STORAGE' AND usage_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 90 DAY)
  HAVING SUM(usage_amount) >= 1
),
recs AS (
  SELECT o.project_id, o.resource_type, o.resource_id, 'UNUSED_SUBSCRIPTION' AS rule,
         IF(IFNULL(c.monthly_net, 0) > 0, 'COST', 'HYGIENE') AS category,
         o.undelivered_max AS current_value, CAST(NULL AS FLOAT64) AS recommended_value, 'undelivered messages (peak)' AS unit,
         IFNULL(c.monthly_net, 0) AS savings, c.monthly_net,
         FORMAT('No message delivered or acknowledged in %d hours of data; up to %d messages waiting unread. Delete the subscription (or attach a consumer); every published message is stored for it until it expires.',
                o.hours, CAST(IFNULL(o.undelivered_max, 0) AS INT64)) AS details
  FROM obs AS o LEFT JOIN cost AS c USING (project_id, resource_type, resource_id)
  WHERE o.resource_type = 'pubsub_subscription' AND o.acks = 0 AND o.sent = 0
  UNION ALL
  SELECT o.project_id, o.resource_type, o.resource_id, 'UNUSED_TOPIC', IF(IFNULL(c.monthly_net, 0) > 0, 'COST', 'HYGIENE'),
         o.topic_retained_avg / POW(1024, 3), CAST(NULL AS FLOAT64), 'GiB retained', IFNULL(c.monthly_net, 0), c.monthly_net,
         FORMAT('No publish request in %d hours of data. Delete the topic (and its subscriptions) if it is no longer used.', o.hours)
  FROM obs AS o LEFT JOIN cost AS c USING (project_id, resource_type, resource_id)
  WHERE o.resource_type = 'pubsub_topic' AND o.publishes = 0
  UNION ALL
  SELECT o.project_id, o.resource_type, o.resource_id, 'LARGE_BACKLOG', 'PERFORMANCE',
         o.oldest_unacked_p95 / 3600, o.backlog_age_hours, 'hours oldest unacked (p95)', CAST(NULL AS FLOAT64), c.monthly_net,
         FORMAT('Consumers fall behind: the oldest unacknowledged message was %.1f hours old at the 95th percentile (threshold %.0f h), peak backlog %d messages. Scale consumers or check for failing acknowledgements; messages expire after the retention period.',
                o.oldest_unacked_p95 / 3600, o.backlog_age_hours, CAST(IFNULL(o.undelivered_max, 0) AS INT64))
  FROM obs AS o LEFT JOIN cost AS c USING (project_id, resource_type, resource_id)
  WHERE o.resource_type = 'pubsub_subscription' AND (o.acks > 0 OR o.sent > 0)
    AND o.oldest_unacked_p95 >= o.backlog_age_hours * 3600
  UNION ALL
  SELECT o.project_id, o.resource_type, o.resource_id, 'RETAINED_ACKED_BYTES', 'COST',
         o.retained_acked_avg / POW(1024, 3), 0, 'GiB retained after acknowledgement',
         o.retained_acked_avg / POW(1024, 3) * COALESCE((SELECT price FROM storage_price), (SELECT storage_price_default FROM s)),
         c.monthly_net,
         FORMAT('The subscription keeps %.2f GiB of already-acknowledged messages (retain_acked_messages). Turn it off, or shorten message retention, unless you replay messages with seek.',
                o.retained_acked_avg / POW(1024, 3))
  FROM obs AS o LEFT JOIN cost AS c USING (project_id, resource_type, resource_id)
  WHERE o.resource_type = 'pubsub_subscription' AND o.retained_acked_avg >= o.retained_min_gib * POW(1024, 3)
)
SELECT
  TIMESTAMP_ADD(o.last_hour, INTERVAL 1 HOUR) AS as_of,
  'pubsub' AS service,
  'MONITORING' AS source,
  x.project_id, pj.environment, pj.owner_email, pj.department_name,
  CAST(NULL AS STRING) AS location,
  x.resource_type,
  CAST(NULL AS STRING) AS parent_id,
  x.resource_id,
  CONCAT(IF(x.resource_type = 'pubsub_subscription', 'subscription/', 'topic/'), x.resource_id) AS resource_label,
  x.rule, x.category,
  CAST(x.current_value AS FLOAT64) AS current_value,
  CAST(x.recommended_value AS FLOAT64) AS recommended_value,
  x.unit,
  IF(x.resource_type = 'pubsub_subscription',
     FORMAT('delivered %d, acked %d, peak backlog %d msgs, oldest unacked p95 %.1f h',
            CAST(o.sent AS INT64), CAST(o.acks AS INT64), CAST(IFNULL(o.undelivered_max, 0) AS INT64), IFNULL(o.oldest_unacked_p95, 0) / 3600),
     FORMAT('publish requests %d, retained %.2f GiB', CAST(o.publishes AS INT64), IFNULL(o.topic_retained_avg, 0) / POW(1024, 3))) AS utilization_summary,
  ROUND(x.savings, 2) AS est_monthly_savings,
  ROUND(x.monthly_net, 2) AS current_monthly_cost,
  CAST(IF(x.rule = 'RETAINED_ACKED_BYTES', COALESCE((SELECT price FROM storage_price), (SELECT storage_price_default FROM s)), NULL) AS FLOAT64) AS unit_price,
  CASE WHEN x.rule = 'RETAINED_ACKED_BYTES' THEN IF((SELECT price FROM storage_price) IS NOT NULL, 'net storage price per GiB-month, billing export', 'list storage price (util_settings)')
       WHEN x.rule IN ('UNUSED_SUBSCRIPTION', 'UNUSED_TOPIC') THEN 'monthly net cost of the resource, billing export' END AS price_basis,
  FALSE AS cud_covered,
  w.window_days,
  o.hours AS hours_observed,
  x.details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype
FROM recs AS x
JOIN obs AS o USING (project_id, resource_type, resource_id)
CROSS JOIN w
LEFT JOIN `${dataset}.vw_util_projects` AS pj ON pj.project_id = x.project_id
WHERE NOT (x.category = 'COST' AND IFNULL(x.savings, 1e18) < IFNULL(o.min_savings, 0))
