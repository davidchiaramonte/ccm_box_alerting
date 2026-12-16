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

/* Seeds rt_driver_sku_rules and rt_fallback_prices (rows are only inserted when missing, so
   local edits are kept). See README and caveat R4. */

MERGE `${rt_dataset}.rt_driver_sku_rules` AS t
USING (
  SELECT * FROM UNNEST([
    STRUCT('gce_core' AS price_driver, r'^Compute Engine$' AS service_regex,
           r'^([A-Z][0-9]+[A-Z]? .*instance core|compute optimized core running in)' AS sku_description_regex,
           'Matched to machine series + region; excludes spot/preemptible/sole-tenant' AS notes),
    ('gce_ram', r'^Compute Engine$', r'^([A-Z][0-9]+[A-Z]? .*instance ram|compute optimized ram running in)', 'Matched to machine series + region'),
    ('autopilot_cpu', r'^Kubernetes Engine$', r'autopilot.*(cpu|vcpu)', 'GKE Autopilot pod vCPU requests [untested]'),
    ('autopilot_memory', r'^Kubernetes Engine$', r'autopilot.*(memory|ram)', 'GKE Autopilot pod memory requests [untested]'),
    ('bigtable_node', r'^Cloud Bigtable$', r'node', 'Bigtable node-hours'),
    ('bigtable_ssd_storage', r'^Cloud Bigtable$', r'ssd.*storage|storage.*ssd', 'Bigtable SSD storage'),
    ('bigtable_hdd_storage', r'^Cloud Bigtable$', r'hdd.*storage|storage.*hdd', 'Bigtable HDD storage'),
    ('pubsub_throughput', r'^Cloud Pub/Sub$', r'^message delivery basic', 'Publish + subscribe throughput'),
    ('net_internet_egress', r'^(Compute Engine|Networking)$', r'internet data transfer out', 'VM egress to the internet'),
    ('net_inter_zone_egress', r'^(Compute Engine|Networking)$', r'inter zone data transfer out', 'VM egress to another zone, same region'),
    ('net_inter_region_egress', r'^(Compute Engine|Networking)$', r'inter region data transfer out|data transfer out between regions', 'VM egress to another region [REVIEW R4: SKU wording varies]'),
    ('nat_processing', r'^Networking$', r'cloud nat data processing', 'Cloud NAT data processing')
  ])
) AS s
ON t.price_driver = s.price_driver
-- Upgrade the shipped gce_core / gce_ram patterns (C2 SKUs added); customized rows are left alone
WHEN MATCHED AND t.price_driver IN ('gce_core', 'gce_ram')
  AND t.sku_description_regex IN (r'^[A-Z][0-9]+[A-Z]? .*instance core', r'^[A-Z][0-9]+[A-Z]? .*instance ram') THEN
  UPDATE SET sku_description_regex = s.sku_description_regex
WHEN NOT MATCHED THEN INSERT ROW;

MERGE `${rt_dataset}.rt_fallback_prices` AS t
USING (
  SELECT * FROM UNNEST([
    STRUCT('pubsub_throughput' AS price_driver, 'tebibyte' AS pricing_unit, 40.0 AS unit_price, 'List price; first 10 GiB/month free' AS notes),
    ('nat_processing', 'gibibyte', 0.045, 'List price'),
    ('net_internet_egress', 'gibibyte', 0.12, 'Premium tier, Americas, first tier'),
    ('net_inter_zone_egress', 'gibibyte', 0.01, 'List price'),
    ('net_inter_region_egress', 'gibibyte', 0.02, 'Within North America'),
    ('bigtable_node', 'hour', 0.65, 'us-central1 list price'),
    ('bigtable_ssd_storage', 'gibibyte month', 0.17, 'List price'),
    ('bigtable_hdd_storage', 'gibibyte month', 0.026, 'List price')
  ])
) AS s
ON t.price_driver = s.price_driver
WHEN NOT MATCHED THEN INSERT ROW;
