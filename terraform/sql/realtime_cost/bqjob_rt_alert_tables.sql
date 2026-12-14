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
   REAL-TIME COST ALERTING - FILE 07
   Alert settings and alert events tables
   -------------------------------------------------------------------------------------
   rt_alert_settings  one row of thresholds read by sp_rt_evaluate_alerts (UPDATE to tune)
   Rules compare estimated NET cost (credits applied), so fully credited SKUs (free tiers) do not
   alert; uncovered on-demand cost is gross by definition.
   rt_alert_events    every alert raised (also the API for other consumers); the collector posts
                      rows with notified_at IS NULL to Slack and stamps notified_at/notify_status

   [REVIEW REQUIRED - A1] Default thresholds are starting points for a large account. Tune them
   after a week of events (see the SELECT at the end of README).
   ===================================================================================== */

CREATE TABLE IF NOT EXISTS `${rt_dataset}.rt_alert_settings` (
  config_id                  STRING  NOT NULL,
  new_spend_min_hourly       FLOAT64 NOT NULL OPTIONS (description = 'NEW_SPEND: minimum trailing-hour estimated net ($/h) for a project x service with no billed spend in the previous 7 days'),
  jump_min_delta_hourly      FLOAT64 NOT NULL OPTIONS (description = 'SKU_JUMP: minimum net increase ($/h) over the same-hour-of-day net median of the previous 7 days'),
  jump_min_pct               FLOAT64 NOT NULL OPTIONS (description = 'SKU_JUMP: minimum relative increase (0.5 = +50%)'),
  trend_min_pct_per_day      FLOAT64 NOT NULL OPTIONS (description = 'TREND_48H: minimum growth of each 24 h block over the previous one'),
  trend_min_delta_hourly     FLOAT64 NOT NULL OPTIONS (description = 'TREND_48H: minimum net increase ($/h) of the last 24 h vs. the 24 h block two days ago'),
  uncovered_min_hourly       FLOAT64 NOT NULL OPTIONS (description = 'UNCOVERED_ON_DEMAND: minimum uncovered CUD-eligible cost ($/h), per series x region, in every window'),
  uncovered_min_minutes      INT64   NOT NULL OPTIONS (description = 'UNCOVERED_ON_DEMAND: minutes the uncovered cost must be sustained'),
  jump_cooldown_hours        INT64   NOT NULL OPTIONS (description = 'Hours before the same SKU_JUMP / ARIMA_ANOMALY key can alert again'),
  arima_prob_threshold       FLOAT64          OPTIONS (description = 'ARIMA_ANOMALY: anomaly probability threshold (needs the rt_arima_hourly_net model, file 09)'),
  updated_at                 TIMESTAMP,
  notes                      STRING
);

-- Upgrade from earlier versions (no-op on new installs)
ALTER TABLE `${rt_dataset}.rt_alert_settings` ADD COLUMN IF NOT EXISTS arima_prob_threshold FLOAT64;

MERGE `${rt_dataset}.rt_alert_settings` AS t
USING (SELECT 'default' AS config_id) AS s
ON t.config_id = s.config_id
WHEN NOT MATCHED THEN
  INSERT (config_id, new_spend_min_hourly, jump_min_delta_hourly, jump_min_pct, trend_min_pct_per_day,
          trend_min_delta_hourly, uncovered_min_hourly, uncovered_min_minutes, jump_cooldown_hours, arima_prob_threshold,
          updated_at, notes)
  VALUES ('default', 5.0, 10.0, 0.5, 0.15, 10.0, 10.0, 30, 6, 0.99, CURRENT_TIMESTAMP(),
          'Starting thresholds - tune per account (caveat A1)');

UPDATE `${rt_dataset}.rt_alert_settings` SET arima_prob_threshold = 0.99 WHERE arima_prob_threshold IS NULL;

-- UNUSED_COMMITMENT (CUD under-utilization). These columns are managed by Terraform (variables
-- cud_unused_*): the UPDATE below re-applies them whenever a variable changes, so tune them there.
ALTER TABLE `${rt_dataset}.rt_alert_settings`
  ADD COLUMN IF NOT EXISTS cud_unused_enabled          BOOL    OPTIONS (description = 'UNUSED_COMMITMENT: evaluate the rule (Terraform cud_unused_realtime_alerts)'),
  ADD COLUMN IF NOT EXISTS cud_unused_min_pct          FLOAT64 OPTIONS (description = 'UNUSED_COMMITMENT: minimum unused share of a commitment (0.10 = 10%), in every window'),
  ADD COLUMN IF NOT EXISTS cud_unused_min_hourly       FLOAT64 OPTIONS (description = 'UNUSED_COMMITMENT: minimum idle commitment cost ($/h), in every window'),
  ADD COLUMN IF NOT EXISTS cud_unused_min_minutes      INT64   OPTIONS (description = 'UNUSED_COMMITMENT: minutes the under-use must be sustained before the first alert'),
  ADD COLUMN IF NOT EXISTS cud_unused_followup_minutes INT64   OPTIONS (description = 'UNUSED_COMMITMENT: sustained minutes for the follow-up alert (_PERSISTING_<n>H)'),
  ADD COLUMN IF NOT EXISTS cud_unused_cooldown_hours   INT64   OPTIONS (description = 'UNUSED_COMMITMENT: hours before the same commitment pool and rule can alert again');

UPDATE `${rt_dataset}.rt_alert_settings`
SET cud_unused_enabled          = ${cud_unused_enabled},
    cud_unused_min_pct          = ${cud_unused_min_pct},
    cud_unused_min_hourly       = ${cud_unused_min_hourly},
    cud_unused_min_minutes      = ${cud_unused_min_minutes},
    cud_unused_followup_minutes = ${cud_unused_followup_minutes},
    cud_unused_cooldown_hours   = ${cud_unused_cooldown_hours}
WHERE config_id = 'default';

CREATE TABLE IF NOT EXISTS `${rt_dataset}.rt_alert_events` (
  alert_id              STRING    NOT NULL,
  alert_key             STRING    NOT NULL OPTIONS (description = 'Rule + scope; used for repeat suppression'),
  rule                  STRING    NOT NULL OPTIONS (description = 'NEW_PROJECT, NEW_SPEND, SKU_JUMP, TREND_48H, ARIMA_ANOMALY, UNCOVERED_ON_DEMAND[_PERSISTING_6H|_24H], UNUSED_COMMITMENT[_PERSISTING_<n>H]'),
  severity              STRING,
  detected_at           TIMESTAMP NOT NULL,
  window_end            TIMESTAMP OPTIONS (description = 'End of the latest 5-minute window the alert is based on'),
  project_id            STRING,
  service               STRING,
  sku_description       STRING,
  region                STRING,
  cud_series            STRING,
  current_hourly_gross  FLOAT64   OPTIONS (description = 'Trailing-hour gross ($/h)'),
  current_hourly_net    FLOAT64,
  baseline_hourly_net   FLOAT64   OPTIONS (description = 'Rule baseline, estimated net ($/h)'),
  expected_upper_hourly FLOAT64   OPTIONS (description = 'ARIMA_ANOMALY: upper bound of the expected net ($/h)'),
  delta_hourly          FLOAT64   OPTIONS (description = 'current_hourly_net - baseline_hourly_net'),
  pct_change            FLOAT64,
  uncovered_hourly      FLOAT64,
  uncovered_vcpu        FLOAT64   OPTIONS (description = 'Average vCPUs above commitments (suggested extra commitment)'),
  uncovered_ram_gib     FLOAT64   OPTIONS (description = 'Average RAM GiB above commitments (suggested extra commitment)'),
  committed_vcpu        FLOAT64,
  sustained_minutes     INT64,
  top_namespaces        STRING,
  top_projects          STRING,
  owner_email           STRING,
  department_name       STRING,
  message               STRING    OPTIONS (description = 'Slack mrkdwn text'),
  notified_at           TIMESTAMP,
  notify_status         STRING    OPTIONS (description = 'SENT, NO_WEBHOOK, ERROR: ...')
)
PARTITION BY DATE(detected_at)
CLUSTER BY rule, project_id;

-- Upgrade from earlier versions (no-op on new installs)
ALTER TABLE `${rt_dataset}.rt_alert_events` ADD COLUMN IF NOT EXISTS expected_upper_hourly FLOAT64;

-- UNUSED_COMMITMENT columns
ALTER TABLE `${rt_dataset}.rt_alert_events`
  ADD COLUMN IF NOT EXISTS commitment_type       STRING  OPTIONS (description = 'UNUSED_COMMITMENT: RESOURCE or SPEND'),
  ADD COLUMN IF NOT EXISTS commitment_label      STRING  OPTIONS (description = 'UNUSED_COMMITMENT: commitment pool, e.g. N2 vCPU (resource) or the fee SKU (spend-based)'),
  ADD COLUMN IF NOT EXISTS commitment_unit       STRING  OPTIONS (description = 'vCPU, GiB or $/h'),
  ADD COLUMN IF NOT EXISTS committed_amount      FLOAT64 OPTIONS (description = 'Average committed vCPUs / GiB / fee $/h over the sustained period'),
  ADD COLUMN IF NOT EXISTS idle_amount           FLOAT64 OPTIONS (description = 'Average unused vCPUs / GiB / fee $/h over the sustained period'),
  ADD COLUMN IF NOT EXISTS committed_hourly_cost FLOAT64 OPTIONS (description = 'Commitment fee ($/h)'),
  ADD COLUMN IF NOT EXISTS idle_hourly_cost      FLOAT64 OPTIONS (description = 'Commitment fee paid for unused commitment ($/h)'),
  ADD COLUMN IF NOT EXISTS idle_pct              FLOAT64 OPTIONS (description = 'Unused share of the commitment (0.25 = 25%)');
