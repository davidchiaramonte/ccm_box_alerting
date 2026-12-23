# Agent guide: CCM anomaly alerting toolkit

This file is for AI coding agents (Claude Code, Antigravity, Codex, Cursor, Gemini CLI, Copilot and others). People should start with `README.md`.

## What this repository is

An add-on to the Cloud Cost Management (CCM) toolkit, deployed **after** it and **in the same project**:

- **Daily anomaly alerts.** A BigQuery ML `ARIMA_PLUS` model per project, trained monthly on the CCM toolkit's `project_daily_spend`. Daily detection, Gemini explanations, and alerts by email, Slack DM and a FinOps Slack channel.
- **Optional modules, all off by default:**
  - CUD under-utilization alerts
  - real-time cost (5-minute estimates)
  - real-time alerts
  - utilization and right-sizing views for nine services
- **Terraform in `terraform/`** for all of it. It builds two container images with Cloud Build.

## Skills

The skills are in `.agents/skills/<name>/SKILL.md`. If your tool doesn't load skills automatically, read the matching `SKILL.md` before acting.

| Skill | Use it to |
| :--- | :--- |
| `ccm-alerting-deploy` | Deploy, upgrade, enable or disable modules, configure channels; prepare tfvars or a CI handoff |
| `ccm-alerting-verify` | Check a deployment's health (read-only) |
| `ccm-alerting-troubleshoot` | Fix missing, wrong or duplicate alerts, delivery, scheduled query, Cloud Run, Cloud Build, Terraform or collector problems |
| `ccm-alerting-context` | Explain how it works and why; read it before changing code |

The CCM toolkit has its own skills (`ccm-core-*`) in its repository. Deploy it first.

## Deployment profiles

`deployment-profiles/*.md`, when present, record one organization's known values, decisions and open items. If one exists, ask the user whether it applies. Treat its values as proposals to confirm, never as approval to act.

## Safety rules (always)

1. **Confirm first.** Before running anything against Google Cloud, confirm the gcloud account, the target project and the environment with the user.
2. **Read-only is fine after that.** Describe, list, get, dry runs, `terraform plan`, and the skills' `preflight.py` and `verify.py` don't need approval. One exception: with a GCS backend, `terraform init` or `plan` on a new state prefix writes an empty state object and takes a lock, so say so first.
3. **Nothing changes without an explicit yes.** That covers `terraform apply`, `terraform destroy` and `terraform import`; gcloud or bq commands that create, update, delete, enable or grant; queries that write (including edits to the settings tables); manual runs of scheduled queries; calling `sp_run_daily_alerting`, which sends real alerts; and `git push`. Show the deployment summary and the Terraform plan first, as the deploy skill describes.
4. **Never use `-auto-approve`.** If a plan destroys or replaces a dataset, table, model or service account, stop and ask about that item on its own.
5. **IAM outside the target project needs its own yes.** That means grants on the billing export dataset or the metrics projects. If the user can't make them, set `manage_external_iam = false` and list the grants for their administrator.
6. **Never ask for, print or store secret values.** That includes Slack tokens, webhook URLs and SMTP passwords. The user adds secret versions in their own terminal with the commands in the deploy skill.
7. **Never commit secrets or state.** No `*.tfstate`, `*.tfplan`, `*.preflight.json`, `*.verify.json` or secrets. A saved plan holds a copy of the state: never write `terraform show -json` of a plan for an existing deployment to a file, and delete plan files once they're applied.
8. **Keep organization-specific values out of generic files.** README, `variables.tf` defaults, SQL, app code and skills stay generic. Those values belong in `terraform/environments/<env>.tfvars` and `deployment-profiles/`.

## Repository map

| Path | What it holds |
| :--- | :--- |
| `terraform/` | Terraform root: `alerting.tf`, `cloud_run.tf`, `bigquery*.tf`, `iam.tf`, `slack.tf`, `cud_utilization.tf`, `realtime_cost.tf`, `utilization.tf`, `variables.tf`, `environments/*.tfvars` |
| `terraform/sql/` | SQL for views, procedures and scheduled queries: `anomaly_detection/`, `realtime_cost/`, `utilization/`; plus union templates for several CCM instances |
| `app/` | Cloud Run alert service: Gemini, email, Slack |
| `realtime_cost/` | Collector image (real-time and utilization) and its README |
| `utilization/` | Utilization README and the Bigtable acceptance query |
| `tools/` | `gen_variable_reference.py`, `sync_skill_pointers.py`, `agent_gcp.py` (helpers for the skills' scripts) |

## When you edit this repository

- After changing `terraform/variables.tf`, run `python3 tools/gen_variable_reference.py` (`--check` reports drift).
- After adding or renaming a skill, run `python3 tools/sync_skill_pointers.py`.
- Net cost comes from the CCM toolkit's `vw_gcp_billing_export_daily_summary`; never redefine it here.
- Changes to `app/` or `realtime_cost/collector/` rebuild their images on the next apply.
