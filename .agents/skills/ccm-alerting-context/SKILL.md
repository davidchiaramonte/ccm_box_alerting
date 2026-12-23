---
name: ccm-alerting-context
description: Explains how the CCM anomaly alerting toolkit works and why (daily ARIMA_PLUS anomaly detection, thresholds, Gemini explanations, channels, the daily trigger through the CCM hook, CUD alerts, real-time cost and alerts, utilization and right-sizing, IAM model, caveats). Use for questions about this repository's architecture, design decisions, tables or limitations, or before changing its code.
---

# CCM anomaly alerting toolkit: context

Answer from the references below. Cite the file and section, and say when something is a design choice and what the alternative was. Don't change anything from this skill.

| Reference | Covers |
| :--- | :--- |
| `references/architecture.md` | Components, the daily path step by step, the optional modules, datasets and tables, schedules |
| `references/decisions.md` | Design decisions and their reasons |
| `references/caveats.md` | Known limitations, with pointers to the full caveat tables |

Also useful:
- `README.md`: channels, the daily alert timing, CUD alerts and module overviews
- `realtime_cost/README.md`: real-time cost and alerts, with caveats R1-R9 and A1-A5
- `utilization/README.md`: per-service rules, settings, outputs and caveats
- `terraform/sql/`: the SQL itself; view headers carry their own caveats, for example C1 and C2 in `bqvw_cud_utilization_daily.sql`
- `deployment-profiles/*.md` (when present): one organization's values and decisions

**When changing code:**
- Net cost comes from the CCM toolkit's `vw_gcp_billing_export_daily_summary`; never redefine it here.
- Keep partition filters on the billing export.
- Retrain the ARIMA model after anything that changes `project_daily_spend`.
