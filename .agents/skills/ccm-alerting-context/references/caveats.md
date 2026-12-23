# Caveats (CCM anomaly alerting toolkit)

## Daily anomaly alerts

| Caveat | Effect | Workaround |
| :--- | :--- | :--- |
| Alerts look at days at least 2 days old | A spike today alerts in about 2-3 days | Real-time cost and alerts (hours), or the CCM toolkit's Cost Nowcast example |
| Only spikes **above** the bound alert | Drops (shutdowns) don't alert | CUD alerts catch commitments left idle by drops |
| Default thresholds: \$500 and 15% | Small projects rarely alert; large ones need a large jump | Per-project `anomaly_threshold_settings` |
| Monthly training | Big structural changes take until the next training to settle in | Retrain once (`run_transfer.py --name arima --execute`, after approval) |
| New projects | Need history before the model covers them | — |
| Owners come from `project_owner_mapping` | Unmapped projects go only to `cc_emails` and the FinOps channel | Keep the mapping current |
| Gemini text is advisory | It can be wrong or generic | Owners verify before acting; Recommender-aware prompts help |

## CUD alerts

- **C1.** GPU and other commitment types not modeled are skipped, not alerted.
- **C2.** "Compute optimized" (C2) commitments are mapped as resource CUDs.

Details are in the header of `terraform/sql/anomaly_detection/bqvw_cud_utilization_daily.sql`.

**Real-time rule.** It matches spend-based pools by name (R9), per region for regional commitments such as Cloud Run and Cloud SQL. Each commitment term is its own pool; usage that several commitments could cover is split between them by the offsets each absorbed. Run the calibration query Q9 on a new customer's export to confirm every fee matches.

## Real-time cost and alerts

See the caveat table in `realtime_cost/README.md`. The main ones:

| Caveat | What it means |
| :--- | :--- |
| R1 | Calibrate matured and settled hours to the export |
| R2 | Spot VMs are counted as on-demand |
| R3 | Egress classes are inferred |
| R4 | Fallback list prices are used until learned prices exist |
| R8 | Just-deleted resources are counted for about 15 minutes |
| A1 | Thresholds are starting points; tune them after a week |
| A2 | Estimates differ from billing by a few percent |
| A4 | Hourly ARIMA covers the top 500 series |

## Utilization

See `utilization/README.md` (Caveats). The main ones:

| Caveat | What it means |
| :--- | :--- |
| U-A | One metrics-scope project covers many projects |
| U-B | Cost needs the detailed export |
| U1 | No within-hour percentiles; spikes show in the `*_max` columns |
| U3 | Price fallbacks for new resources |
| U4 | CUD-covered savings appear only once commitments change |
| U6, U7 | API and scan cost |
| U9-U16 | Service-specific limits: Pub/Sub idle signals, Spanner autoscaling, Cloud Storage reads, Logging volumes, network SKU names, GKE requests, Dataflow batch jobs, Recommender freshness |

## Operations

- **Real-time minimum frequency.** Turning off the real-time collector stops estimates immediately; nothing backfills the gap.
- **Data changes.** Changing `project_daily_spend` (net cost definition, full refresh) requires retraining the daily model.
- **Image builds.** These need Cloud Build and the default compute service account (Compute Engine API on).
