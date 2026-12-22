/* =====================================================================================
   vw_util_pubsub_daily: one row per Pub/Sub subscription or topic per day, for dashboards
   -------------------------------------------------------------------------------------
   Subscriptions: messages delivered (sent) and acknowledged per day, undelivered backlog (average and
   peak messages, average bytes), oldest unacknowledged message (peak, hours), retained acknowledged
   bytes (retain_acked_messages). Topics: publish requests, bytes published, retained bytes (topic
   message retention). Cost: net (all credits except promotions) per subscription / topic from the
   detailed export (delivery, backlog storage, ...). Days in ${time_zone}.
   ===================================================================================== */
WITH d AS (
  SELECT
    usage_date AS ds, project_id, resource_type, resource_id,
    MAX(IF(metric = 'sub_sent', value_sum, NULL)) AS messages_sent,
    MAX(IF(metric = 'sub_acks', value_sum, NULL)) AS messages_acked,
    MAX(IF(metric = 'sub_undelivered', value_mean, NULL)) AS undelivered_messages,
    MAX(IF(metric = 'sub_undelivered', value_max, NULL)) AS undelivered_messages_max,
    MAX(IF(metric = 'sub_backlog_bytes', value_mean, NULL)) AS backlog_bytes,
    MAX(IF(metric = 'sub_oldest_unacked_age', value_max, NULL)) / 3600 AS oldest_unacked_hours_max,
    MAX(IF(metric = 'sub_retained_acked_bytes', value_mean, NULL)) AS retained_acked_bytes,
    MAX(IF(metric = 'topic_publish_requests', value_sum, NULL)) AS publish_requests,
    MAX(IF(metric = 'topic_bytes', value_sum, NULL)) AS bytes_published,
    MAX(IF(metric = 'topic_retained_bytes', value_mean, NULL)) AS topic_retained_bytes,
    MAX(IF(metric IN ('sub_undelivered', 'topic_retained_bytes'), hours, NULL)) AS hours_observed
  FROM `${dataset}.util_metrics_daily`
  WHERE service = 'pubsub'
  GROUP BY ds, project_id, resource_type, resource_id
),
cost AS (
  SELECT
    usage_date AS ds, project_id,
    IF(REGEXP_CONTAINS(resource_global_name, r'/subscriptions/'), 'pubsub_subscription', 'pubsub_topic') AS resource_type,
    REGEXP_EXTRACT(resource_global_name, r'/(?:subscriptions|topics)/([^/]+)$') AS resource_id,
    SUM(IF(cost_class = 'STORAGE', net_cost, 0)) AS storage_net_cost,
    SUM(IF(cost_class != 'STORAGE', net_cost, 0)) AS delivery_net_cost,
    SUM(net_cost) AS net_cost,
    SUM(gross_cost) AS gross_cost
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service = 'pubsub' AND REGEXP_CONTAINS(IFNULL(resource_global_name, ''), r'/(subscriptions|topics)/')
  GROUP BY ds, project_id, resource_type, resource_id
)
SELECT
  d.ds, d.project_id, d.resource_type,
  IF(d.resource_type = 'pubsub_subscription', 'subscription', 'topic') AS kind,
  d.resource_id,
  CONCAT(d.project_id, ' / ', d.resource_id) AS project_resource,
  p.environment, p.owner_email, p.department_name,
  d.messages_sent, d.messages_acked, d.undelivered_messages, d.undelivered_messages_max,
  d.backlog_bytes / POW(1024, 3) AS backlog_gib,
  d.oldest_unacked_hours_max,
  d.retained_acked_bytes / POW(1024, 3) AS retained_acked_gib,
  d.publish_requests, d.bytes_published / POW(1024, 3) AS gib_published,
  d.topic_retained_bytes / POW(1024, 3) AS topic_retained_gib,
  d.hours_observed,
  c.delivery_net_cost, c.storage_net_cost, c.net_cost, c.gross_cost
FROM d
LEFT JOIN cost AS c
  ON c.ds = d.ds AND c.project_id = d.project_id AND c.resource_type = d.resource_type AND c.resource_id = d.resource_id
LEFT JOIN `${dataset}.vw_util_projects` AS p ON p.project_id = d.project_id
