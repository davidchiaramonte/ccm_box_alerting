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
   REAL-TIME COST ALERTING - FILE 09
   Hourly ARIMA_PLUS model per project x service (schedule DAILY)
   -------------------------------------------------------------------------------------
   Trains one BigQuery ML ARIMA_PLUS model over many series (time_series_id_col): hourly NET cost
   per project x service from SETTLED billing hours (>= v_settled_hours old) over the last
   v_train_days days, zero-filled so idle hours count as 0. Daily and weekly seasonality are
   learned automatically. sp_rt_evaluate_alerts scores the latest complete real-time hour against
   it (rule ARIMA_ANOMALY) - catching spikes that fixed thresholds miss because they are unusual
   for THAT hour of THAT weekday.

   Only the biggest series are modelled (v_max_series by spend, each with at least
   v_min_avg_hourly $/h on average) to bound training cost; everything else is still covered by
   the rule-based alerts.

   [REVIEW REQUIRED - A4] Training cost grows with series x hours. Start with the defaults and
   check the job's bytes billed / slot time; ARIMA needs >= 2-3 weeks of history per series.
   ===================================================================================== */

BEGIN
  DECLARE v_train_days      INT64   DEFAULT 35;
  DECLARE v_settled_hours   INT64   DEFAULT ${settled_hours};  -- realtime_settled_hours
  DECLARE v_max_series      INT64   DEFAULT 500;
  DECLARE v_min_avg_hourly  FLOAT64 DEFAULT 0.01;
  DECLARE v_end   TIMESTAMP DEFAULT TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), HOUR), INTERVAL v_settled_hours HOUR);
  DECLARE v_start TIMESTAMP DEFAULT TIMESTAMP_SUB(v_end, INTERVAL v_train_days DAY);

  CREATE TEMP TABLE hourly AS
  SELECT TIMESTAMP_TRUNC(usage_start_time, HOUR) AS usage_hour,
         CONCAT(IFNULL(project.id, '(no project)'), ' | ', service.description) AS series_id,
         SUM(cost) + SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c)) AS net_cost
  FROM `${billing_export}`
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(v_start, INTERVAL 1 DAY)
    AND usage_start_time >= v_start AND usage_start_time < v_end
    AND IFNULL(cost_type, 'regular') != 'tax'
  GROUP BY 1, 2;

  CREATE TEMP TABLE top_series AS
  SELECT series_id
  FROM hourly
  GROUP BY 1
  HAVING SUM(net_cost) / (v_train_days * 24) >= v_min_avg_hourly
     AND MIN(usage_hour) <= TIMESTAMP_SUB(v_end, INTERVAL 14 DAY)
  QUALIFY ROW_NUMBER() OVER (ORDER BY SUM(net_cost) DESC) <= v_max_series;

  CREATE OR REPLACE MODEL `${rt_dataset}.rt_arima_hourly_net`
  OPTIONS (
    model_type = 'ARIMA_PLUS',
    time_series_timestamp_col = 'usage_hour',
    time_series_data_col = 'net_cost',
    time_series_id_col = 'series_id',
    data_frequency = 'HOURLY',
    auto_arima = TRUE,
    decompose_time_series = TRUE,
    clean_spikes_and_dips = TRUE,
    adjust_step_changes = TRUE,
    holiday_region = 'US'
  ) AS
  SELECT t AS usage_hour, s.series_id, IFNULL(h.net_cost, 0) AS net_cost
  FROM top_series AS s
  CROSS JOIN UNNEST(GENERATE_TIMESTAMP_ARRAY(v_start, TIMESTAMP_SUB(v_end, INTERVAL 1 HOUR), INTERVAL 1 HOUR)) AS t
  LEFT JOIN hourly AS h ON h.series_id = s.series_id AND h.usage_hour = t;
END;
