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

"""Real-time cost collector (latency track) and utilization collector.

MODE=realtime (default): reads usage metrics from Cloud Monitoring in complete 5-minute windows
and appends them to a BigQuery table (default `rt_metric_samples`). All pricing / cost logic lives
in SQL views. Optionally (ALERTS_ENABLED) it then calls the alert procedure and posts new alerts to Slack.

MODE=utilization: reads per-resource utilization metrics (Bigtable clusters, ...) as hourly mean and
max values and writes them to `util_metrics_hourly` (enable_utilization). The first run backfills
UTIL_BACKFILL_DAYS; later runs continue from the newest stored hour and re-read the last few hours.
Right-sizing rules, cost and savings live in SQL views.

Designed to run as Cloud Run jobs (real-time every 5 minutes, utilization hourly). Standard library
only (no client libraries): Monitoring REST API in, BigQuery load job out.

Each run re-reads the last LOOKBACK_MINUTES of complete windows, so late-arriving points are
picked up; the views keep the newest copy of each (driver, window, dimensions) row.

Environment variables
  BQ_PROJECT_ID       Project that hosts the BigQuery dataset (required)
  BQ_DATASET_ID       Dataset for the samples table (required)
  BQ_TABLE_ID         Samples table (default rt_metric_samples)
  BQ_LOCATION         Dataset location (default US)
  METRICS_PROJECTS    Comma-separated projects to query. A metrics-scope (scoping) project
                      returns series for every project in its scope. (default BQ_PROJECT_ID)
  LOOKBACK_MINUTES    Minutes of complete windows to (re-)read each run (default 45)
  SETTLE_MINUTES      Ignore windows ending less than this many minutes ago (default 4)
  ALIGN_SECONDS       Window size (default 300)
  DISABLED_DRIVERS    Comma-separated driver names to skip
  SAMPLE_TTL_DAYS     Partition expiration used when the table is auto-created (default 35)
  DRY_RUN             "true" = print rows instead of loading
  SNAPSHOT_PROCEDURE  Procedure that freezes completed hours (default <BQ_PROJECT_ID>.<BQ_DATASET_ID>.sp_rt_snapshot_hourly;
                      "none" to skip)
  ALERTS_ENABLED      "true" = after loading, CALL the alert procedure and send new alerts (see ALERT_CHANNELS)
  ALERT_PROCEDURE     Procedure to call (default <BQ_PROJECT_ID>.<BQ_DATASET_ID>.sp_rt_evaluate_alerts)
  ALERT_CHANNELS      Comma-separated: email, slack_dm, slack_channel (default slack_channel)
                        slack_channel = FinOps channel (incoming webhook), awareness
                        slack_dm      = direct message to the project owner (Slack app bot token)
                        email         = email to the project owner (+ CC_EMAILS) through the alerting
                                        service's Pub/Sub topic and SMTP sender
  NOTIFY_INTERVAL_MINUTES  Send notifications at most once per this many minutes (default 60). Rules are
                      still evaluated every run; alerts accumulate and go out together as ONE combined
                      message per destination (channel post, one DM / email per owner).
  SLACK_WEBHOOK_SECRET  Secret holding the FinOps channel incoming-webhook URL
                      (projects/<p>/secrets/<name>[/versions/<v>]); unset or empty = NO_WEBHOOK
  SLACK_BOT_TOKEN_SECRET  Secret holding the Slack app bot token (xoxb-...) for owner DMs; unset = NO_TOKEN
  EMAIL_PUBSUB_TOPIC  projects/<p>/topics/<t> of the alerting service's email topic (for email)
  SMTP_USER           Sender address for email
  CC_EMAILS           Extra email recipients (comma-separated)
  MAX_ALERTS_PER_RUN  Maximum alerts sent per notification (default 100), most urgent first
  FINOPS_ONLY_RULES   Comma-separated rule prefixes sent to the FinOps channel only, never to owners
                      (default UNUSED_COMMITMENT: commitments belong to FinOps, not to a project owner)
  ACCESS_TOKEN        Optional OAuth token (local testing); otherwise the metadata server is used

Utilization mode (MODE=utilization) uses BQ_PROJECT_ID, BQ_DATASET_ID, BQ_LOCATION, METRICS_PROJECTS,
DRY_RUN, ACCESS_TOKEN and:
  UTIL_TABLE          Hourly table (default util_metrics_hourly)
  UTIL_STATE_TABLE    Per-service "collected through" marks, so services with no resources aren't re-read
                      every run (default util_collector_state)
  UTIL_SERVICES       Comma-separated services to collect: bigtable, spanner, pubsub, storage, logging, gke,
                      dataflow (default bigtable; networking and compute are billing-only and need no collection)
  UTIL_BACKFILL_DAYS  History to read when a service has no rows yet (default 42; Cloud Monitoring keeps
                      full-resolution data for 6 weeks)
  UTIL_REFETCH_HOURS  Hours re-read on every run to pick up late points (default 3)
  UTIL_SETTLE_MINUTES Ignore the current hour until this many minutes after it ends (default 10)
  UTIL_CHUNK_HOURS    Hours per load (bounds memory during backfill; default 72)
  UTIL_TIME_BUDGET_SECONDS  Stop starting new chunks after this long; the next run continues (default 1500)
"""

import datetime as dt
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

# --------------------------------------------------------------------------------------------
# Metric drivers. Each becomes rows: (window_start, driver, project_id, location, dims..., value)
#   aligner/reducer: Cloud Monitoring aggregation. Gauges use ALIGN_MEAN (value = average level
#   in the window, e.g. cores); deltas use ALIGN_SUM (value = total in the window, e.g. bytes).
#   group: (groupByField, output column)
# --------------------------------------------------------------------------------------------
DRIVERS = [
    {  # vCPUs of running VMs (GCE and GKE Standard nodes) by machine type
        "driver": "gce_reserved_cores",
        "metric": "compute.googleapis.com/instance/cpu/reserved_cores",
        "aligner": "ALIGN_MEAN", "reducer": "REDUCE_SUM",
        "group": [("resource.project_id", "project_id"), ("resource.zone", "location"),
                  ("metadata.system_labels.machine_type", "machine_type")],
    },
    {  # Same, restricted to GKE nodes (series without the label are dropped by the grouping)
        "driver": "gke_node_reserved_cores",
        "metric": "compute.googleapis.com/instance/cpu/reserved_cores",
        "aligner": "ALIGN_MEAN", "reducer": "REDUCE_SUM",
        "group": [("resource.project_id", "project_id"), ("resource.zone", "location"),
                  ("metadata.system_labels.machine_type", "machine_type"),
                  ('metadata.user_labels."goog-k8s-cluster-name"', "cluster_name")],
    },
    {
        "driver": "k8s_container_request_cores",
        "metric": "kubernetes.io/container/cpu/request_cores",
        "aligner": "ALIGN_MEAN", "reducer": "REDUCE_SUM",
        "group": [("resource.project_id", "project_id"), ("resource.location", "location"),
                  ("resource.cluster_name", "cluster_name"), ("resource.namespace_name", "namespace")],
    },
    {
        "driver": "k8s_container_request_bytes",
        "metric": "kubernetes.io/container/memory/request_bytes",
        "aligner": "ALIGN_MEAN", "reducer": "REDUCE_SUM",
        "group": [("resource.project_id", "project_id"), ("resource.location", "location"),
                  ("resource.cluster_name", "cluster_name"), ("resource.namespace_name", "namespace")],
    },
    {
        "driver": "k8s_node_total_cores",
        "metric": "kubernetes.io/node/cpu/total_cores",
        "aligner": "ALIGN_MEAN", "reducer": "REDUCE_SUM",
        "group": [("resource.project_id", "project_id"), ("resource.location", "location"),
                  ("resource.cluster_name", "cluster_name")],
    },
    {
        "driver": "k8s_node_allocatable_cores",
        "metric": "kubernetes.io/node/cpu/allocatable_cores",
        "aligner": "ALIGN_MEAN", "reducer": "REDUCE_SUM",
        "group": [("resource.project_id", "project_id"), ("resource.location", "location"),
                  ("resource.cluster_name", "cluster_name")],
    },
    {
        "driver": "k8s_node_total_bytes",
        "metric": "kubernetes.io/node/memory/total_bytes",
        "aligner": "ALIGN_MEAN", "reducer": "REDUCE_SUM",
        "group": [("resource.project_id", "project_id"), ("resource.location", "location"),
                  ("resource.cluster_name", "cluster_name")],
    },
    {
        "driver": "k8s_node_allocatable_bytes",
        "metric": "kubernetes.io/node/memory/allocatable_bytes",
        "aligner": "ALIGN_MEAN", "reducer": "REDUCE_SUM",
        "group": [("resource.project_id", "project_id"), ("resource.location", "location"),
                  ("resource.cluster_name", "cluster_name")],
    },
    {
        "driver": "bigtable_node_count",
        "metric": "bigtable.googleapis.com/cluster/node_count",
        "aligner": "ALIGN_MEAN", "reducer": "REDUCE_SUM",
        "group": [("resource.project_id", "project_id"), ("resource.zone", "location"),
                  ("resource.instance", "resource_id"), ("metric.storage_type", "dim_1")],
    },
    {
        "driver": "bigtable_disk_bytes",
        "metric": "bigtable.googleapis.com/disk/bytes_used",
        "aligner": "ALIGN_MEAN", "reducer": "REDUCE_SUM",
        "group": [("resource.project_id", "project_id"), ("resource.zone", "location"),
                  ("resource.instance", "resource_id"), ("metric.storage_type", "dim_1")],
    },
    {
        "driver": "pubsub_topic_byte_cost",
        "metric": "pubsub.googleapis.com/topic/byte_cost",
        "aligner": "ALIGN_SUM", "reducer": "REDUCE_SUM",
        "group": [("resource.project_id", "project_id"), ("resource.topic_id", "resource_id")],
    },
    {
        "driver": "pubsub_subscription_byte_cost",
        "metric": "pubsub.googleapis.com/subscription/byte_cost",
        "aligner": "ALIGN_SUM", "reducer": "REDUCE_SUM",
        "group": [("resource.project_id", "project_id"), ("resource.subscription_id", "resource_id")],
    },
    {  # VM egress by destination type (EXTERNAL = internet, CLOUD = other zones/regions, ...)
        "driver": "vm_egress_bytes",
        "metric": "networking.googleapis.com/vm_flow/egress_bytes_count",
        "aligner": "ALIGN_SUM", "reducer": "REDUCE_SUM",
        "group": [("resource.project_id", "project_id"), ("resource.zone", "location"),
                  ("metric.remote_location_type", "dim_1"), ("metric.remote_zone", "dim_2")],
    },
    {
        "driver": "nat_sent_bytes",
        "metric": "router.googleapis.com/nat/sent_bytes_count",
        "aligner": "ALIGN_SUM", "reducer": "REDUCE_SUM",
        "group": [("resource.project_id", "project_id"), ("resource.region", "location"),
                  ("resource.gateway_name", "resource_id")],
    },
    {
        "driver": "nat_received_bytes",
        "metric": "router.googleapis.com/nat/received_bytes_count",
        "aligner": "ALIGN_SUM", "reducer": "REDUCE_SUM",
        "group": [("resource.project_id", "project_id"), ("resource.region", "location"),
                  ("resource.gateway_name", "resource_id")],
    },
]

COLUMNS = ["project_id", "location", "machine_type", "cluster_name", "namespace", "resource_id", "dim_1", "dim_2"]
SCHEMA = (
    [{"name": "window_start", "type": "TIMESTAMP", "mode": "REQUIRED"},
     {"name": "window_seconds", "type": "INT64", "mode": "REQUIRED"},
     {"name": "driver", "type": "STRING", "mode": "REQUIRED"}]
    + [{"name": c, "type": "STRING"} for c in COLUMNS]
    + [{"name": "value", "type": "FLOAT64"},
       {"name": "collected_at", "type": "TIMESTAMP", "mode": "REQUIRED"},
       {"name": "run_id", "type": "STRING"}]
)

# --------------------------------------------------------------------------------------------
# Utilization metric set (MODE=utilization). One row per hour x resource x metric with the hourly
# mean (ALIGN_MEAN) and maximum (ALIGN_MAX). Series are read per resource (no cross-series
# reducer). ids: where each identity column comes from (resource.* / metric.* labels).
# --------------------------------------------------------------------------------------------
BT = "bigtable.googleapis.com/"
BT_CLUSTER = {"resource_type": "bigtable_cluster", "project_id": "resource.project_id", "location": "resource.zone",
              "parent_id": "resource.instance", "resource_id": "resource.cluster"}
SP = "spanner.googleapis.com/"
SP_INSTANCE = {"resource_type": "spanner_instance", "project_id": "resource.project_id", "location": "resource.location",
               "parent_id": "resource.instance_config", "resource_id": "resource.instance_id"}
SP_GROUP = ["resource.project_id", "resource.location", "resource.instance_config", "resource.instance_id"]
PS = "pubsub.googleapis.com/"
PS_SUB = {"resource_type": "pubsub_subscription", "project_id": "resource.project_id", "resource_id": "resource.subscription_id"}
PS_TOPIC = {"resource_type": "pubsub_topic", "project_id": "resource.project_id", "resource_id": "resource.topic_id"}
GCS = "storage.googleapis.com/"
GCS_BUCKET = {"resource_type": "gcs_bucket", "project_id": "resource.project_id", "location": "resource.location",
              "resource_id": "resource.bucket_name"}
GCS_GROUP = ["resource.project_id", "resource.location", "resource.bucket_name"]
LOG = "logging.googleapis.com/"
LOG_BUCKET = {"resource_type": "log_bucket", "project_id": "resource.project_id", "location": "metric.log_bucket_location",
              "resource_id": "metric.log_bucket_id"}
K8S = "kubernetes.io/"
GKE_POOL_LABEL = 'metadata.user_labels."cloud.google.com/gke-nodepool"'
GKE_POOL = {"resource_type": "gke_node_pool", "project_id": "resource.project_id", "location": "resource.location",
            "parent_id": "resource.cluster_name", "resource_id": GKE_POOL_LABEL}
GKE_POOL_GROUP = ["resource.project_id", "resource.location", "resource.cluster_name", GKE_POOL_LABEL]
DF = "dataflow.googleapis.com/"
DF_JOB = {"resource_type": "dataflow_job", "project_id": "resource.project_id", "location": "resource.region",
          "parent_id": "resource.job_name", "resource_id": "metric.job_id"}
UTIL_METRICS = {
    "bigtable": [
        {"metric": "node_count", "type": BT + "cluster/node_count", "aggs": ("mean", "max")},
        {"metric": "cpu_load", "type": BT + "cluster/cpu_load", "aggs": ("mean", "max")},
        {"metric": "cpu_load_hottest_node", "type": BT + "cluster/cpu_load_hottest_node_high_granularity",
         "aggs": ("mean", "max")},
        {"metric": "storage_utilization", "type": BT + "cluster/storage_utilization", "aggs": ("mean", "max")},
        {"metric": "bytes_used", "type": BT + "disk/bytes_used", "aggs": ("mean", "max")},
        {"metric": "storage_capacity", "type": BT + "disk/storage_capacity", "aggs": ("mean",)},
        {"metric": "per_node_storage_capacity", "type": BT + "disk/per_node_storage_capacity", "aggs": ("mean",)},
        {"metric": "autoscaling_min_nodes", "type": BT + "cluster/autoscaling/min_node_count", "aggs": ("mean",)},
        {"metric": "autoscaling_max_nodes", "type": BT + "cluster/autoscaling/max_node_count", "aggs": ("mean",)},
        {"metric": "recommended_nodes_cpu", "type": BT + "cluster/autoscaling/recommended_node_count_for_cpu",
         "aggs": ("mean", "max")},
        {"metric": "recommended_nodes_storage", "type": BT + "cluster/autoscaling/recommended_node_count_for_storage",
         "aggs": ("mean", "max")},
        {"metric": "table_bytes_used", "type": BT + "table/bytes_used", "aggs": ("mean",),
         "ids": dict(BT_CLUSTER, resource_type="bigtable_table", sub_id="resource.table")},
    ],
    "spanner": [
        {"metric": "processing_units", "type": SP + "instance/processing_units", "aggs": ("mean", "max")},
        {"metric": "autoscaling_min_pu", "type": SP + "instance/autoscaling/min_processing_units", "aggs": ("mean",)},
        {"metric": "autoscaling_max_pu", "type": SP + "instance/autoscaling/max_processing_units", "aggs": ("mean",)},
        {"metric": "autoscaling_hp_cpu_target", "type": SP + "instance/autoscaling/high_priority_cpu_utilization_target",
         "aggs": ("mean",)},
        {"metric": "autoscaling_storage_target", "type": SP + "instance/autoscaling/storage_utilization_target",
         "aggs": ("mean",)},
        # CPU metrics are per database: summed to the instance (high priority = what Google's sizing guidance uses)
        {"metric": "cpu_high_priority", "type": SP + "instance/cpu/utilization_by_priority", "aggs": ("mean", "max"),
         "filter": 'metric.labels.priority = "high"', "group": SP_GROUP},
        {"metric": "cpu_total", "type": SP + "instance/cpu/utilization", "aggs": ("mean", "max"), "group": SP_GROUP},
        {"metric": "cpu_smoothed", "type": SP + "instance/cpu/smoothed_utilization", "aggs": ("mean", "max"), "group": SP_GROUP},
        {"metric": "storage_used", "type": SP + "instance/storage/used_bytes", "aggs": ("mean", "max"), "group": SP_GROUP},
        {"metric": "storage_limit_per_pu", "type": SP + "instance/storage/limit_bytes_per_processing_unit", "aggs": ("mean",),
         "group": SP_GROUP, "reducer": "REDUCE_MAX"},
    ],
    "pubsub": [
        {"metric": "sub_undelivered", "type": PS + "subscription/num_undelivered_messages", "aggs": ("mean", "max"), "ids": PS_SUB},
        {"metric": "sub_oldest_unacked_age", "type": PS + "subscription/oldest_unacked_message_age", "aggs": ("mean", "max"),
         "ids": PS_SUB},
        {"metric": "sub_backlog_bytes", "type": PS + "subscription/backlog_bytes", "aggs": ("mean", "max"), "ids": PS_SUB},
        {"metric": "sub_retained_acked_bytes", "type": PS + "subscription/retained_acked_bytes", "aggs": ("mean", "max"),
         "ids": PS_SUB},
        {"metric": "sub_acks", "type": PS + "subscription/ack_message_count", "aggs": ("sum",), "ids": PS_SUB,
         "group": ["resource.project_id", "resource.subscription_id"]},
        {"metric": "sub_sent", "type": PS + "subscription/sent_message_count", "aggs": ("sum",), "ids": PS_SUB,
         "group": ["resource.project_id", "resource.subscription_id"]},
        {"metric": "topic_publish_requests", "type": PS + "topic/send_request_count", "aggs": ("sum",), "ids": PS_TOPIC,
         "group": ["resource.project_id", "resource.topic_id"]},
        {"metric": "topic_bytes", "type": PS + "topic/byte_cost", "aggs": ("sum",), "ids": PS_TOPIC,
         "group": ["resource.project_id", "resource.topic_id"]},
        {"metric": "topic_retained_bytes", "type": PS + "topic/retained_bytes", "aggs": ("mean", "max"), "ids": PS_TOPIC},
    ],
    "storage": [
        # Bytes per storage class and object type (live-object, noncurrent-object, soft-deleted-object, ...)
        {"metric": "bucket_bytes", "type": GCS + "storage/v2/total_bytes", "aggs": ("mean",),
         "ids": dict(GCS_BUCKET, sub_id=["metric.storage_class", "metric.type"])},
        {"metric": "bucket_objects", "type": GCS + "storage/v2/total_count", "aggs": ("mean",), "group": GCS_GROUP},
        {"metric": "bucket_sent_bytes", "type": GCS + "network/sent_bytes_count", "aggs": ("sum",), "group": GCS_GROUP},
        {"metric": "bucket_requests", "type": GCS + "api/request_count", "aggs": ("sum",), "group": GCS_GROUP},
    ],
    "logging": [
        # Ingested log bytes per project x log name x severity x monitored resource type. (Cloud Monitoring
        # filters can't exclude a resource type; the views skip k8s_container here and use k8s_log_bytes.)
        {"metric": "log_bytes", "type": LOG + "byte_count", "aggs": ("sum",),
         "group": ["resource.project_id", "metric.log", "metric.severity", "resource.type"],
         "ids": {"resource_type": "logging_log", "project_id": "resource.project_id", "parent_id": "resource.type",
                 "resource_id": "metric.log", "sub_id": "metric.severity"}},
        # GKE container logs are all named stdout / stderr: group them by cluster x namespace instead
        {"metric": "k8s_log_bytes", "type": LOG + "byte_count", "aggs": ("sum",), "filter": 'resource.type = "k8s_container"',
         "group": ["resource.project_id", "resource.location", "resource.cluster_name", "resource.namespace_name", "metric.severity"],
         "ids": {"resource_type": "k8s_namespace_logs", "project_id": "resource.project_id", "location": "resource.location",
                 "parent_id": "resource.cluster_name", "resource_id": "resource.namespace_name", "sub_id": "metric.severity"}},
        {"metric": "bucket_ingested_bytes", "type": LOG + "billing/log_bucket_bytes_ingested", "aggs": ("sum",),
         "group": ["resource.project_id", "metric.log_bucket_location", "metric.log_bucket_id"], "ids": LOG_BUCKET},
        {"metric": "bucket_stored_bytes", "type": LOG + "billing/bytes_stored", "aggs": ("mean",),
         "group": ["resource.project_id", "metric.log_bucket_location", "metric.log_bucket_id"], "ids": LOG_BUCKET},
    ],
    "gke": [
        # Per node pool (node label cloud.google.com/gke-nodepool): node count, allocatable, used
        {"metric": "node_count", "type": K8S + "node/cpu/allocatable_cores", "aggs": ("mean",), "group": GKE_POOL_GROUP,
         "reducer": "REDUCE_COUNT"},
        {"metric": "cpu_allocatable", "type": K8S + "node/cpu/allocatable_cores", "aggs": ("mean",), "group": GKE_POOL_GROUP},
        {"metric": "memory_allocatable", "type": K8S + "node/memory/allocatable_bytes", "aggs": ("mean",), "group": GKE_POOL_GROUP},
        {"metric": "cpu_used", "type": K8S + "node/cpu/core_usage_time", "aggs": ("mean",), "aligners": {"mean": "ALIGN_RATE"},
         "group": GKE_POOL_GROUP},
        {"metric": "memory_used", "type": K8S + "node/memory/used_bytes", "aggs": ("mean", "max"),
         "filter": 'metric.labels.memory_type = "non-evictable"', "group": GKE_POOL_GROUP},
        # Requests are per container: summed per node, then per node pool through the node -> pool map
        {"metric": "cpu_requested", "type": K8S + "container/cpu/request_cores", "aggs": ("mean", "max"), "node_pool_join": True},
        {"metric": "memory_requested", "type": K8S + "container/memory/request_bytes", "aggs": ("mean", "max"),
         "node_pool_join": True},
    ],
    "dataflow": [
        {"metric": "vcpus", "type": DF + "job/current_num_vcpus", "aggs": ("mean", "max")},
        {"metric": "workers", "type": DF + "job/active_worker_instances", "aggs": ("mean", "max")},
        {"metric": "min_workers", "type": DF + "job/min_worker_instances_limit", "aggs": ("mean",)},
        {"metric": "max_workers", "type": DF + "job/max_worker_instances_limit", "aggs": ("mean",)},
        # Average CPU of the job's workers (a fraction) and the autoscaling target it was given
        {"metric": "worker_utilization", "type": DF + "job/aggregated_worker_utilization", "aggs": ("mean", "max")},
        {"metric": "utilization_hint", "type": DF + "job/worker_utilization_hint", "aggs": ("mean",)},
        {"metric": "memory_capacity", "type": DF + "job/memory_capacity", "aggs": ("mean",)},
        {"metric": "system_lag", "type": DF + "job/system_lag", "aggs": ("mean", "max")},
    ],
}
UTIL_DEFAULT_IDS = {"bigtable": BT_CLUSTER, "spanner": SP_INSTANCE, "pubsub": PS_SUB, "storage": GCS_BUCKET, "logging": LOG_BUCKET,
                    "gke": GKE_POOL, "dataflow": DF_JOB}
UTIL_ALIGNERS = {"mean": "ALIGN_MEAN", "max": "ALIGN_MAX", "sum": "ALIGN_SUM"}
UTIL_SCHEMA = [
    {"name": "hour", "type": "TIMESTAMP", "mode": "REQUIRED"},
    {"name": "service", "type": "STRING", "mode": "REQUIRED"},
    {"name": "metric", "type": "STRING", "mode": "REQUIRED"},
    {"name": "project_id", "type": "STRING"},
    {"name": "location", "type": "STRING"},
    {"name": "resource_type", "type": "STRING"},
    {"name": "parent_id", "type": "STRING"},
    {"name": "resource_id", "type": "STRING"},
    {"name": "sub_id", "type": "STRING"},
    {"name": "attrs", "type": "STRING"},
    {"name": "value_mean", "type": "FLOAT64"},
    {"name": "value_max", "type": "FLOAT64"},
    {"name": "collected_at", "type": "TIMESTAMP", "mode": "REQUIRED"},
    {"name": "run_id", "type": "STRING"},
    {"name": "value_sum", "type": "FLOAT64"},
]


def env(name, default=None):
  v = os.environ.get(name, default)
  if v is None:
    sys.exit(f"Missing required environment variable {name}")
  return v


def token():
  if os.environ.get("ACCESS_TOKEN"):
    return os.environ["ACCESS_TOKEN"]
  req = urllib.request.Request(
      "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token",
      headers={"Metadata-Flavor": "Google"})
  with urllib.request.urlopen(req, timeout=10) as r:
    return json.load(r)["access_token"]


def http(method, url, tok, body=None, headers=None, retries=3):
  hdrs = {"Authorization": f"Bearer {tok}"}
  hdrs.update(headers or {})
  for attempt in range(retries):
    req = urllib.request.Request(url, data=body, headers=hdrs, method=method)
    try:
      with urllib.request.urlopen(req, timeout=120) as r:
        return json.loads(r.read().decode() or "{}")
    except urllib.error.HTTPError as e:
      msg = e.read().decode("utf-8", "replace")[:500]
      if e.code in (429, 500, 502, 503, 504) and attempt < retries - 1:
        time.sleep(2 ** attempt)
        continue
      raise RuntimeError(f"HTTP {e.code} {method} {url.split('?')[0]}: {msg}") from e
  return {}


def rfc3339(t):
  return t.strftime("%Y-%m-%dT%H:%M:%SZ")


def field(series, path):
  """Reads a groupBy field (e.g. resource.zone, resource.type, metadata.user_labels."k") from a series."""
  if path == "resource.type":
    return series.get("resource", {}).get("type")
  if path.startswith("resource."):
    return series.get("resource", {}).get("labels", {}).get(path[len("resource."):])
  if path.startswith("metric."):
    return (series.get("metric", {}).get("labels") or {}).get(path[len("metric."):])
  if path.startswith("metadata.system_labels."):
    return ((series.get("metadata") or {}).get("systemLabels") or {}).get(path.split(".", 2)[2])
  if path.startswith("metadata.user_labels."):
    key = path.split(".", 2)[2].strip('"')
    return ((series.get("metadata") or {}).get("userLabels") or {}).get(key)
  return None


def collect_driver(d, metrics_project, start, end, align_s, tok, run_id, collected_at):
  params = [("filter", f'metric.type = "{d["metric"]}"'),
            ("interval.startTime", rfc3339(start)), ("interval.endTime", rfc3339(end)),
            ("aggregation.alignmentPeriod", f"{align_s}s"),
            ("aggregation.perSeriesAligner", d["aligner"]),
            ("aggregation.crossSeriesReducer", d["reducer"]),
            ("pageSize", "1000")]
  params += [("aggregation.groupByFields", g) for g, _ in d["group"]]
  rows, page = [], None
  while True:
    q = params + ([("pageToken", page)] if page else [])
    url = f"https://monitoring.googleapis.com/v3/projects/{metrics_project}/timeSeries?" + urllib.parse.urlencode(q)
    resp = http("GET", url, tok)
    for s in resp.get("timeSeries", []):
      dims = {col: field(s, g) for g, col in d["group"]}
      for p in s.get("points", []):
        p_end = dt.datetime.strptime(p["interval"]["endTime"][:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=dt.timezone.utc)
        w_start = p_end - dt.timedelta(seconds=align_s)
        if w_start < start:
          continue
        v = p["value"]
        val = float(v.get("doubleValue", v.get("int64Value", 0)))
        row = {"window_start": rfc3339(w_start), "window_seconds": align_s, "driver": d["driver"],
               "value": val, "collected_at": collected_at, "run_id": run_id}
        row.update({c: dims.get(c) for c in COLUMNS})
        rows.append(row)
    page = resp.get("nextPageToken")
    if not page:
      return rows


def load_rows(rows, project, dataset, table, location, ttl_days, tok):
  meta = {"configuration": {"load": {
      "destinationTable": {"projectId": project, "datasetId": dataset, "tableId": table},
      "sourceFormat": "NEWLINE_DELIMITED_JSON",
      "writeDisposition": "WRITE_APPEND", "createDisposition": "CREATE_IF_NEEDED",
      "schema": {"fields": SCHEMA},
      "timePartitioning": {"type": "DAY", "field": "window_start",
                           "expirationMs": str(int(ttl_days) * 86400000)},
      "clustering": {"fields": ["driver", "project_id"]},
  }}, "jobReference": {"projectId": project, "location": location}}
  boundary = uuid.uuid4().hex
  data = "\n".join(json.dumps(r) for r in rows)
  body = (f"--{boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n{json.dumps(meta)}\r\n"
          f"--{boundary}\r\nContent-Type: application/octet-stream\r\n\r\n{data}\r\n--{boundary}--").encode()
  job = http("POST", f"https://bigquery.googleapis.com/upload/bigquery/v2/projects/{project}/jobs?uploadType=multipart",
             tok, body, {"Content-Type": f"multipart/related; boundary={boundary}"})
  ref = job["jobReference"]
  for _ in range(60):
    st = http("GET", f"https://bigquery.googleapis.com/bigquery/v2/projects/{project}/jobs/{ref['jobId']}?location={ref.get('location', location)}", tok)
    if st["status"]["state"] == "DONE":
      if st["status"].get("errorResult"):
        raise RuntimeError(f"Load job failed: {st['status']}")
      return st.get("statistics", {}).get("load", {}).get("outputRows")
    time.sleep(2)
  raise RuntimeError("Load job did not finish in time")


def bq_query(sql, project, location, tok, timeout_s=180):
  """Runs a query/script and waits for it; returns the rows (list of lists of strings)."""
  body = json.dumps({"query": sql, "useLegacySql": False, "location": location, "timeoutMs": 60000}).encode()
  res = http("POST", f"https://bigquery.googleapis.com/bigquery/v2/projects/{project}/queries", tok, body,
             {"Content-Type": "application/json"})
  t0 = time.time()
  while not res.get("jobComplete") and time.time() - t0 < timeout_s:
    ref = res["jobReference"]
    res = http("GET", f"https://bigquery.googleapis.com/bigquery/v2/projects/{project}/queries/{ref['jobId']}"
               f"?location={ref.get('location', location)}&timeoutMs=30000", tok)
  if not res.get("jobComplete"):
    raise RuntimeError("query did not finish in time")
  return [[c.get("v") for c in r["f"]] for r in res.get("rows", [])]


def read_secret(secret, tok):
  """Latest (or given) version of a Secret Manager secret, or None if unset / unreadable."""
  if not secret:
    return None
  name = secret if "/versions/" in secret else f"{secret}/versions/latest"
  try:
    resp = http("GET", f"https://secretmanager.googleapis.com/v1/{name}:access", tok, retries=1)
  except RuntimeError as e:  # no version yet / no access: record alerts without sending
    print(json.dumps({"severity": "WARNING", "message": f"Secret not readable ({secret.split('/')[-1]}): {e}"}))
    return None
  import base64
  return base64.b64decode(resp["payload"]["data"]).decode().strip() or None


# --- Slack helpers (same behavior as app/slack_notify.py; duplicated because this image is one file) ---
VALID_CHANNELS = ("email", "slack_dm", "slack_channel")


def parse_channels(value):
  out = []
  for item in (value or "").replace(";", ",").split(","):
    item = item.strip().lower()
    if item in VALID_CHANNELS and item not in out:
      out.append(item)
  return out


def chunk_messages(header, items, limit=3500):
  """One message per destination; split only if it would exceed Slack's ~4,000-character guidance."""
  chunks, current, size = [], [], len(header)
  for item in items:
    if current and size + len(item) + 2 > limit:
      chunks.append(current)
      current, size = [], len(header)
    current.append(item)
    size += len(item) + 2
  if current:
    chunks.append(current)
  return [header + (f" (part {i + 1}/{len(chunks)})" if len(chunks) > 1 else "") + "\n\n" + "\n\n".join(c)
          for i, c in enumerate(chunks)]


def _slack_request(req):
  for attempt in range(3):
    try:
      with urllib.request.urlopen(req, timeout=20) as r:
        return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
      if e.code == 429 and attempt < 2:
        time.sleep(min(int(e.headers.get("Retry-After", "2")), 30))
        continue
      return e.code, e.read().decode("utf-8", "replace")[:200]
    except urllib.error.URLError as e:
      return 0, str(e.reason)
  return 429, "rate limited"


def post_slack(url, text):
  """Incoming webhook post. Returns SENT or ERROR: ..."""
  req = urllib.request.Request(url, data=json.dumps({"text": text}).encode(),
                               headers={"Content-Type": "application/json"}, method="POST")
  status, body = _slack_request(req)
  return "SENT" if status == 200 else f"ERROR: HTTP {status} {body[:80]}"


class SlackBot:
  """Owner direct messages through a Slack app bot token (scopes: chat:write, im:write, users:read, users:read.email)."""

  def __init__(self, bot_token):
    self.bot_token = bot_token
    self.ids = {}

  def api(self, method, payload=None, query=None):
    url = "https://slack.com/api/" + method + ("?" + urllib.parse.urlencode(query) if query else "")
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(url, data=data, method="POST" if data else "GET",
                                 headers={"Authorization": f"Bearer {self.bot_token}",
                                          "Content-Type": "application/json; charset=utf-8"})
    status, body = _slack_request(req)
    try:
      return json.loads(body)
    except ValueError:
      return {"ok": False, "error": f"HTTP {status}"}

  def dm(self, email, text):
    email = email.strip().lower()
    if email not in self.ids:
      res = self.api("users.lookupByEmail", query={"email": email})
      self.ids[email] = res["user"]["id"] if res.get("ok") else None
      if not res.get("ok") and res.get("error") != "users_not_found":
        self.ids[email] = None
        self.errors = getattr(self, "errors", {})
        self.errors[email] = res.get("error")  # e.g. missing_scope, invalid_auth: setup problem
    if not self.ids[email]:
      err = getattr(self, "errors", {}).get(email)
      return f"ERROR: users.lookupByEmail {err}" if err else "NO_SLACK_USER"
    opened = self.api("conversations.open", {"users": self.ids[email]})
    if not opened.get("ok"):
      return f"ERROR: conversations.open {opened.get('error')}"
    sent = self.api("chat.postMessage", {"channel": opened["channel"]["id"], "text": text,
                                         "unfurl_links": False, "unfurl_media": False})
    return "SENT" if sent.get("ok") else f"ERROR: chat.postMessage {sent.get('error')}"


def mrkdwn_to_html(text):
  """Slack mrkdwn (as written by the alert procedure) -> simple HTML for email."""
  import html as _html
  import re
  t = _html.escape(text or "")
  t = re.sub(r":[a-z0-9_+\-]+:", "", t)               # emoji codes
  t = re.sub(r"\*([^*\n]+)\*", r"<b>\1</b>", t)
  t = re.sub(r"`([^`\n]+)`", r"<code>\1</code>", t)
  return t.strip().replace("\n", "<br>")


def queue_email(topic, sender, recipients, subject, html_body, text_body, tok):
  """Publishes the same envelope the daily alerting service uses; its Pub/Sub push endpoint sends it by SMTP."""
  import base64
  payload = {
      "metadata": {"appId": "ccm-realtime-alerts", "messageId": f"ccm_rt_{uuid.uuid4().hex[:12]}",
                   "timestamp": rfc3339(dt.datetime.now(dt.timezone.utc)), "priority": "high"},
      "headers": {"from": {"name": "GCP FinOps Alerting System", "email": sender},
                  "to": [{"name": r.split("@")[0].title(), "email": r} for r in recipients],
                  "subject": subject},
      "content": {"html": html_body, "text": text_body}}
  body = json.dumps({"messages": [{"data": base64.b64encode(json.dumps(payload).encode()).decode()}]}).encode()
  try:
    http("POST", f"https://pubsub.googleapis.com/v1/{topic}:publish", tok, body, {"Content-Type": "application/json"})
    return "QUEUED"
  except RuntimeError as e:
    return f"ERROR: {str(e)[:80]}"


def run_alerts(project, dataset, location, tok):
  """Evaluates the alert rules (every run), then - at most once per NOTIFY_INTERVAL_MINUTES - sends everything
  not yet notified as ONE combined message per destination: one FinOps channel post, one direct message per
  owner, one email per owner."""
  proc = env("ALERT_PROCEDURE", f"{project}.{dataset}.sp_rt_evaluate_alerts")
  limit = int(env("MAX_ALERTS_PER_RUN", "100"))
  channels = parse_channels(env("ALERT_CHANNELS", "slack_channel"))
  interval = int(env("NOTIFY_INTERVAL_MINUTES", "60"))
  bq_query(f"CALL `{proc}`()", project, location, tok)
  events = f"`{project}.{dataset}.rt_alert_events`"
  pending = bq_query(
      f"SELECT alert_id, rule, message, FORMAT_TIMESTAMP('%H:%M UTC', window_end), IFNULL(owner_email, ''), "
      f"IFNULL(project_id, '') FROM {events} "
      f"WHERE notified_at IS NULL AND detected_at > TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 1 DAY) "
      f"ORDER BY IF(severity = 'HIGH', 0, 1), IF(STARTS_WITH(rule, 'UNCOVERED'), 0, 1), detected_at LIMIT {limit}",
      project, location, tok)
  if not pending:
    return {"new_alerts": 0}
  # Cadence: send at most once per interval (measured from the last notification). Alerts keep accumulating
  # in rt_alert_events meanwhile and go out together in the next combined message.
  last = bq_query(f"SELECT TIMESTAMP_DIFF(CURRENT_TIMESTAMP(), MAX(notified_at), MINUTE) FROM {events} "
                  f"WHERE detected_at > TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY)", project, location, tok)
  minutes_since = int(last[0][0]) if last and last[0][0] is not None else None
  if minutes_since is not None and minutes_since < interval:
    return {"pending": len(pending), "next_notification_in_minutes": interval - minutes_since}

  data_through = max(p[3] for p in pending)
  statuses = {p[0]: [] for p in pending}
  if not channels:
    for a in statuses:
      statuses[a].append("NO_CHANNEL")

  # Rules for FinOps only (e.g. UNUSED_COMMITMENT): no owner DM or email, channel post only
  finops_prefixes = tuple(p.strip() for p in env("FINOPS_ONLY_RULES", "UNUSED_COMMITMENT").split(",") if p.strip())

  def finops_only(row):
    return bool(finops_prefixes) and row[1].startswith(finops_prefixes)

  def owners_of(row):
    if finops_only(row):
      return []
    return [o.strip().lower() for o in row[4].split(",") if "@" in o]

  def no_owner_status(row, channel):
    return f"{channel}:FINOPS_ONLY" if finops_only(row) else f"{channel}:NO_OWNER"

  by_owner = {}
  for row in pending:
    for o in owners_of(row):
      by_owner.setdefault(o, []).append(row)

  not_on_slack = []
  if "slack_dm" in channels:
    bot_token = read_secret(env("SLACK_BOT_TOKEN_SECRET", ""), tok)
    bot = SlackBot(bot_token) if bot_token else None
    for row in pending:
      if not owners_of(row):
        statuses[row[0]].append(no_owner_status(row, "slack_dm"))
    for owner, rows in by_owner.items():
      n = len(rows)
      header = f":bell: *{n} cost alert{'s' if n > 1 else ''} on projects you own* (data through {data_through})"
      if not bot:
        result = "NO_TOKEN"
      else:
        results = [bot.dm(owner, t) for t in chunk_messages(header, [r[2] for r in rows])]
        result = next((x for x in results if x != "SENT"), "SENT")
      if result == "NO_SLACK_USER":
        not_on_slack.append(owner)
      for r in rows:
        statuses[r[0]].append(f"slack_dm:{result}")

  if "email" in channels:
    topic, sender = env("EMAIL_PUBSUB_TOPIC", ""), env("SMTP_USER", "")
    cc = [c.strip() for c in env("CC_EMAILS", "").split(",") if "@" in c]
    for owner, rows in by_owner.items():
      n = len(rows)
      subject = f"{n} real-time cost alert{'s' if n > 1 else ''} on projects you own"
      html_body = ("<html><body style=\"font-family: sans-serif; color: #333; line-height: 1.5;\">"
                   f"<p>{subject} (data through {data_through}):</p>"
                   + "".join(f"<p style=\"border-left: 4px solid #1a73e8; padding-left: 10px;\">{mrkdwn_to_html(r[2])}</p>" for r in rows)
                   + "<p>Thanks,<br>GCP FinOps Alerting System</p></body></html>")
      result = (queue_email(topic, sender, [owner] + cc, subject, html_body, subject, tok)
                if topic and sender else "NOT_CONFIGURED")
      for r in rows:
        statuses[r[0]].append(f"email:{result}")
    for row in pending:
      if not owners_of(row):
        statuses[row[0]].append(no_owner_status(row, "email"))

  if "slack_channel" in channels:
    url = read_secret(env("SLACK_WEBHOOK_SECRET", ""), tok)
    url = url if url and url.startswith("https://") else None
    n = len(pending)
    header = f":bell: *{n} new cost alert{'s' if n > 1 else ''}* (data through {data_through})"
    items = [p[2] for p in pending]
    if not_on_slack:
      items.append(":warning: Owner not found in Slack (no direct message sent): " + ", ".join(sorted(set(not_on_slack))))
    if url:
      results = [post_slack(url, t) for t in chunk_messages(header, items)]
      result = next((x for x in results if x != "SENT"), "SENT")
    else:
      result = "NO_WEBHOOK"
    for p in pending:
      statuses[p[0]].append(f"slack_channel:{result}")
  else:
    # FinOps-only alerts have nowhere else to go: make that visible in notify_status
    for p in pending:
      if finops_only(p):
        statuses[p[0]].append("slack_channel:NOT_CONFIGURED")

  final = {a: "; ".join(v) for a, v in statuses.items()}
  cases = " ".join("WHEN '%s' THEN '%s'" % (a, st.replace("'", "").replace("\\", "")[:300]) for a, st in final.items())
  ids = ", ".join("'%s'" % a for a in final)
  bq_query(f"UPDATE {events} SET notified_at = CURRENT_TIMESTAMP(), notify_status = CASE alert_id {cases} END "
           f"WHERE alert_id IN ({ids}) AND detected_at > TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 2 DAY)",
           project, location, tok)
  return {"notified_alerts": len(pending), "channels": channels, "owners": len(by_owner),
          "rules": sorted({p[1] for p in pending}), "statuses": sorted(set(final.values()))}


def parse_ts(s):
  return dt.datetime.strptime(s[:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=dt.timezone.utc)


_POOL_MAPS = {}


def gke_node_pools(metrics_project, start, end, tok):
  """(project, location, cluster, node) -> GKE node pool, from the node label cloud.google.com/gke-nodepool."""
  key = (metrics_project, start, end)
  if key not in _POOL_MAPS:
    pools = {}
    params = [("filter", f'metric.type = "{K8S}node/cpu/allocatable_cores"'),
              ("interval.startTime", rfc3339(start)), ("interval.endTime", rfc3339(end)),
              ("aggregation.alignmentPeriod", "3600s"), ("aggregation.perSeriesAligner", "ALIGN_MEAN"),
              ("aggregation.crossSeriesReducer", "REDUCE_SUM")]
    params += [("aggregation.groupByFields", g) for g in
               ("resource.project_id", "resource.location", "resource.cluster_name", "resource.node_name", GKE_POOL_LABEL)]
    page = None
    while True:
      q = params + [("pageSize", "100000")] + ([("pageToken", page)] if page else [])
      resp = http("GET", f"https://monitoring.googleapis.com/v3/projects/{metrics_project}/timeSeries?"
                  + urllib.parse.urlencode(q), tok)
      for s in resp.get("timeSeries", []):
        pools[(field(s, "resource.project_id"), field(s, "resource.location"), field(s, "resource.cluster_name"),
               field(s, "resource.node_name"))] = field(s, GKE_POOL_LABEL)
      page = resp.get("nextPageToken")
      if not page:
        break
    _POOL_MAPS.clear()
    _POOL_MAPS[key] = pools
  return _POOL_MAPS[key]


def collect_util_metric(svc, spec, metrics_project, start, end, tok, out, run_id, collected_at):
  """Adds hourly mean / max / sum points of one metric to `out` (keyed by hour x resource x metric).
  Optional spec keys: filter (added to the metric filter), group (+ reducer, default REDUCE_SUM) to combine
  series, e.g. per-database CPU into one instance value; aligners to override the aligner of an aggregation
  (e.g. ALIGN_RATE for a cumulative counter); node_pool_join to sum per-container GKE series per node and add
  the nodes up per node pool; list-valued ids are joined with '|'."""
  ids = spec.get("ids") or UTIL_DEFAULT_IDS[svc]
  pools = gke_node_pools(metrics_project, start, end, tok) if spec.get("node_pool_join") else None

  def ident_of(s):
    res = {}
    for k, v in ids.items():
      if k == "resource_type":
        res[k] = v
      elif isinstance(v, list):
        parts = [field(s, p) for p in v]
        res[k] = "|".join(p or "" for p in parts) if any(parts) else None
      else:
        res[k] = field(s, v)
    return res

  flt = f'metric.type = "{spec["type"]}"' + (f' AND {spec["filter"]}' if spec.get("filter") else "")
  group = spec.get("group")
  if pools is not None:
    group = ["resource.project_id", "resource.location", "resource.cluster_name", "metadata.system_labels.node_name"]
  for agg in spec["aggs"]:
    params = [("filter", flt),
              ("interval.startTime", rfc3339(start)), ("interval.endTime", rfc3339(end)),
              ("aggregation.alignmentPeriod", "3600s"),
              ("aggregation.perSeriesAligner", spec.get("aligners", {}).get(agg, UTIL_ALIGNERS[agg])),
              ("pageSize", "100000")]
    if group:
      params += [("aggregation.crossSeriesReducer", spec.get("reducer", "REDUCE_SUM"))]
      params += [("aggregation.groupByFields", g) for g in group]
    page = None
    while True:
      q = params + ([("pageToken", page)] if page else [])
      url = f"https://monitoring.googleapis.com/v3/projects/{metrics_project}/timeSeries?" + urllib.parse.urlencode(q)
      resp = http("GET", url, tok)
      for s in resp.get("timeSeries", []):
        if pools is not None:
          # Per-node sum -> the node's pool (nodes gone before the pool map was read are skipped)
          pool = pools.get((field(s, "resource.project_id"), field(s, "resource.location"), field(s, "resource.cluster_name"),
                            field(s, "metadata.system_labels.node_name")))
          if not pool:
            continue
          ident = {"resource_type": GKE_POOL["resource_type"], "project_id": field(s, "resource.project_id"),
                   "location": field(s, "resource.location"), "parent_id": field(s, "resource.cluster_name"), "resource_id": pool}
        else:
          ident = ident_of(s)
        attrs = json.dumps((s.get("metric", {}).get("labels") or {}), sort_keys=True)
        for p in s.get("points", []):
          hour = parse_ts(p["interval"]["endTime"]) - dt.timedelta(hours=1)
          if hour < start or hour >= end:
            continue
          v = p["value"]
          val = float(v.get("doubleValue", v.get("int64Value", 0)))
          key = (rfc3339(hour), spec["metric"], ident.get("project_id"), ident.get("location"),
                 ident.get("parent_id"), ident.get("resource_id"), ident.get("sub_id"))
          row = out.get(key)
          if row is None:
            row = out[key] = {"hour": key[0], "service": svc, "metric": spec["metric"],
                              "project_id": key[2], "location": key[3], "resource_type": ident.get("resource_type"),
                              "parent_id": key[4], "resource_id": key[5], "sub_id": key[6], "attrs": attrs,
                              "value_mean": None, "value_max": None, "value_sum": None,
                              "collected_at": collected_at, "run_id": run_id}
          if pools is not None:
            row["value_" + agg] = (row["value_" + agg] or 0) + val  # nodes of the same pool add up
          else:
            row["value_" + agg] = val
      page = resp.get("nextPageToken")
      if not page:
        break


def load_util_rows(rows, project, dataset, table, location, tok):
  """Resumable-upload load job (no size limit) into a staging table, replacing its contents."""
  meta = {"configuration": {"load": {
      "destinationTable": {"projectId": project, "datasetId": dataset, "tableId": table},
      "sourceFormat": "NEWLINE_DELIMITED_JSON",
      "writeDisposition": "WRITE_TRUNCATE", "createDisposition": "CREATE_IF_NEEDED",
      "schema": {"fields": UTIL_SCHEMA},
  }}, "jobReference": {"projectId": project, "location": location}}
  data = "\n".join(json.dumps(r) for r in rows).encode()
  init = urllib.request.Request(
      f"https://bigquery.googleapis.com/upload/bigquery/v2/projects/{project}/jobs?uploadType=resumable",
      data=json.dumps(meta).encode(), method="POST",
      headers={"Authorization": f"Bearer {tok}", "Content-Type": "application/json; charset=UTF-8",
               "X-Upload-Content-Type": "application/octet-stream", "X-Upload-Content-Length": str(len(data))})
  with urllib.request.urlopen(init, timeout=120) as r:
    session = r.headers["Location"]
  put = urllib.request.Request(session, data=data, method="PUT",
                               headers={"Content-Type": "application/octet-stream"})
  with urllib.request.urlopen(put, timeout=600) as r:
    job = json.loads(r.read().decode())
  ref = job["jobReference"]
  for _ in range(150):
    st = http("GET", f"https://bigquery.googleapis.com/bigquery/v2/projects/{project}/jobs/{ref['jobId']}"
                     f"?location={ref.get('location', location)}", tok)
    if st["status"]["state"] == "DONE":
      if st["status"].get("errorResult"):
        raise RuntimeError(f"Load job failed: {st['status']}")
      return int(st.get("statistics", {}).get("load", {}).get("outputRows", 0))
    time.sleep(2)
  raise RuntimeError("Load job did not finish in time")


def floor_hour(t):
  return t.replace(minute=0, second=0, microsecond=0)


def main_utilization():
  project = env("BQ_PROJECT_ID")
  dataset = env("BQ_DATASET_ID")
  location = env("BQ_LOCATION", "US")
  table = env("UTIL_TABLE", "util_metrics_hourly")
  state_table = env("UTIL_STATE_TABLE", "util_collector_state")
  metrics_projects = [p.strip() for p in env("METRICS_PROJECTS", project).split(",") if p.strip()]
  services = [s.strip() for s in env("UTIL_SERVICES", "bigtable").split(",") if s.strip() in UTIL_METRICS]
  backfill_days = int(env("UTIL_BACKFILL_DAYS", "42"))
  refetch = int(env("UTIL_REFETCH_HOURS", "3"))
  settle = int(env("UTIL_SETTLE_MINUTES", "10"))
  chunk = int(env("UTIL_CHUNK_HOURS", "72"))
  budget = int(env("UTIL_TIME_BUDGET_SECONDS", "1500"))
  dry = env("DRY_RUN", "false").lower() == "true"

  t0 = time.time()
  now = dt.datetime.now(dt.timezone.utc)
  end = floor_hour(now - dt.timedelta(minutes=settle))
  run_id = uuid.uuid4().hex[:12]
  collected_at = rfc3339(now)
  tok = token()
  target = f"`{project}.{dataset}.{table}`"
  state = f"`{project}.{dataset}.{state_table}`"

  # Where to continue per service: the later of the newest stored hour and the last completed run (a
  # service with no resources stores no rows), re-reading the last few hours; otherwise backfill
  newest = {}
  try:
    for svc, h in bq_query(
        f"SELECT service, FORMAT_TIMESTAMP('%Y-%m-%dT%H:%M:%SZ', GREATEST(IFNULL(d.newest_end, TIMESTAMP '1970-01-01'), "
        f"IFNULL(s.collected_through, TIMESTAMP '1970-01-01'))) "
        f"FROM (SELECT service, TIMESTAMP_ADD(MAX(hour), INTERVAL 1 HOUR) AS newest_end FROM {target} "
        f"      WHERE hour >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL {backfill_days + 2} DAY) GROUP BY service) AS d "
        f"FULL OUTER JOIN (SELECT service, collected_through FROM {state} "
        f"      WHERE collected_through >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL {backfill_days + 2} DAY)) AS s "
        f"USING (service)", project, location, tok):
      newest[svc] = parse_ts(h)
  except RuntimeError as e:
    if not dry:
      raise
    print(json.dumps({"severity": "WARNING", "message": f"newest-hour lookup failed (dry run): {e}"}))

  summary, errors, stopped = {}, [], None
  for svc in services:
    start = (newest[svc] - dt.timedelta(hours=refetch)) if svc in newest else end - dt.timedelta(days=backfill_days)
    start = floor_hour(start)
    svc_errors = len(errors)
    t = start
    while t < end:
      if time.time() - t0 > budget:
        stopped = f"time budget reached at {rfc3339(t)}; the next run continues"
        break
      t2 = min(t + dt.timedelta(hours=chunk), end)
      out = {}
      for mp in metrics_projects:
        for spec in UTIL_METRICS[svc]:
          try:
            collect_util_metric(svc, spec, mp, t, t2, tok, out, run_id, collected_at)
          except RuntimeError as e:  # one failing metric must not stop the others
            errors.append(f"{mp}/{svc}/{spec['metric']}: {str(e)[:300]}")
      rows = list(out.values())
      s = summary.setdefault(svc, {"from": rfc3339(start), "to": rfc3339(end), "rows": 0, "chunks": 0})
      s["rows"] += len(rows)
      s["chunks"] += 1
      if dry:
        for r in rows[:20]:
          print(json.dumps(r))
      elif rows:
        staging = f"{table}_staging_{run_id}"
        load_util_rows(rows, project, dataset, staging, location, tok)
        cols = ", ".join(f["name"] for f in UTIL_SCHEMA)
        stg = f"`{project}.{dataset}.{staging}`"
        bq_query(f"ALTER TABLE {stg} SET OPTIONS (expiration_timestamp = TIMESTAMP_ADD(CURRENT_TIMESTAMP(), INTERVAL 1 DAY));\n"
                 f"BEGIN TRANSACTION;\n"
                 f"DELETE FROM {target} WHERE hour >= TIMESTAMP('{rfc3339(t)}') AND hour < TIMESTAMP('{rfc3339(t2)}') "
                 f"AND service = '{svc}';\n"
                 f"INSERT INTO {target} ({cols}) SELECT {cols} FROM {stg};\n"
                 f"COMMIT TRANSACTION;\n"
                 f"DROP TABLE {stg};", project, location, tok, timeout_s=300)
      t = t2
    if stopped:
      break
    # Completed the service without errors: remember it, so the next run starts near `end` even with no rows
    if not dry and len(errors) == svc_errors and start < end:
      try:
        bq_query(f"MERGE {state} AS s USING (SELECT '{svc}' AS service) AS n ON s.service = n.service "
                 f"WHEN MATCHED THEN UPDATE SET collected_through = TIMESTAMP('{rfc3339(end)}'), "
                 f"updated_at = CURRENT_TIMESTAMP(), run_id = '{run_id}' "
                 f"WHEN NOT MATCHED THEN INSERT (service, collected_through, updated_at, run_id) "
                 f"VALUES ('{svc}', TIMESTAMP('{rfc3339(end)}'), CURRENT_TIMESTAMP(), '{run_id}')",
                 project, location, tok)
      except RuntimeError as e:
        errors.append(f"state/{svc}: {str(e)[:300]}")
  print(json.dumps({"severity": "ERROR" if errors else "INFO", "message": "utilization collector run",
                    "run_id": run_id, "end": rfc3339(end), "by_service": summary, "stopped": stopped,
                    "seconds": round(time.time() - t0), "errors": errors[:20]}))
  return 0 if summary or not errors else 1


def main():
  if os.environ.get("MODE", "realtime").lower() == "utilization":
    return main_utilization()
  project = env("BQ_PROJECT_ID")
  dataset = env("BQ_DATASET_ID")
  table = env("BQ_TABLE_ID", "rt_metric_samples")
  location = env("BQ_LOCATION", "US")
  metrics_projects = [p.strip() for p in env("METRICS_PROJECTS", project).split(",") if p.strip()]
  align_s = int(env("ALIGN_SECONDS", "300"))
  lookback = int(env("LOOKBACK_MINUTES", "45"))
  settle = int(env("SETTLE_MINUTES", "4"))
  disabled = {x.strip() for x in env("DISABLED_DRIVERS", "").split(",") if x.strip()}
  dry = env("DRY_RUN", "false").lower() == "true"

  now = dt.datetime.now(dt.timezone.utc)
  end_epoch = int((now - dt.timedelta(minutes=settle)).timestamp()) // align_s * align_s
  end = dt.datetime.fromtimestamp(end_epoch, dt.timezone.utc)
  start = end - dt.timedelta(minutes=lookback)
  run_id = uuid.uuid4().hex[:12]
  collected_at = rfc3339(now)
  tok = token()

  rows, summary, errors = [], {}, []
  for mp in metrics_projects:
    for d in DRIVERS:
      if d["driver"] in disabled:
        continue
      try:
        r = collect_driver(d, mp, start, end, align_s, tok, run_id, collected_at)
        rows += r
        summary[d["driver"]] = summary.get(d["driver"], 0) + len(r)
      except RuntimeError as e:  # one failing metric must not stop the others
        errors.append(f"{mp}/{d['driver']}: {e}")

  loaded = None
  if rows and not dry:
    loaded = load_rows(rows, project, dataset, table, location, env("SAMPLE_TTL_DAYS", "35"), tok)
  if dry:
    for r in rows[:50]:
      print(json.dumps(r))
  snapshot = None
  snap_proc = env("SNAPSHOT_PROCEDURE", f"{project}.{dataset}.sp_rt_snapshot_hourly")
  if not dry and snap_proc.lower() != "none":
    try:
      bq_query(f"CALL `{snap_proc}`()", project, location, tok)
      snapshot = "ok"
    except RuntimeError as e:
      errors.append(f"snapshot: {e}")
  alerts = None
  if not dry and env("ALERTS_ENABLED", "false").lower() == "true":
    try:
      alerts = run_alerts(project, dataset, location, tok)
    except RuntimeError as e:
      errors.append(f"alerts: {e}")
  print(json.dumps({"severity": "ERROR" if errors else "INFO", "message": "rt collector run",
                    "run_id": run_id, "window_start": rfc3339(start), "window_end": rfc3339(end),
                    "rows": len(rows), "loaded": loaded, "by_driver": summary, "snapshot": snapshot, "alerts": alerts,
                    "errors": errors}))
  # Partial failures (e.g. a metric type with no data / no permission) are logged, not fatal.
  return 0 if rows or not errors else 1


if __name__ == "__main__":
  sys.exit(main())
