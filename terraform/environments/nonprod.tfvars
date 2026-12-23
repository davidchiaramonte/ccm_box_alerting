#############################################
# NON-PRODUCTION ENVIRONMENT VARIABLES (Box) #
#############################################
# Box's non-production deployment, if Box runs one. Same layout as prod.tfvars (see it for the notes on each
# setting). "TODO Box" marks values that are still open; Terraform rejects the placeholders.
# Box-specific: keep these values out of any open-source copy of this toolkit.
# Agents: this is a deployment file, not a generic template. For another organization, start from alert-test.tfvars.

environment            = "np"  # np for non-production
project_id             = "your-nonprod-project-id" # TODO Box: the project that hosts the non-production CCM toolkit
instance_id            = ""    # Same as that CCM toolkit deployment (blank for one billing export)
deletion_protection    = false # Non-production: terraform destroy may delete the datasets

# Email routing (used only with the "email" channel)
cc_emails              = "finops-nonprod-alerts@yourdomain.com" # TODO Box: distribution list, or "" while testing
smtp_user              = "noreply-finops@yourdomain.com"        # TODO Box: dedicated sender mailbox

# Billing export: one billing account, so the same export as production
raw_billing_project_id   = "box-prod-pcloud-dwh-global"
raw_billing_dataset_name = "gcp_billing"
raw_billing_table_name   = "gcp_billing_export_v1_00CAC5_15E646_D9FCCE"
manage_external_iam      = true # TODO Box: false if the deployer can't change IAM on box-prod-pcloud-dwh-global (dataset gcp_billing) and the metrics-scope project

# Gemini / recommendations
gemini_thinking_budget           = 128   # Caps Gemini 3.x thinking tokens so alert text is not truncated (-1 = dynamic)
enable_recommendations_in_alerts = false # true = add active Recommender recommendations to the alert prompt (needs CCM enable_recommendations)

# Utilization + right-sizing views (utilization/README.md)
enable_utilization                  = true
utilization_services                = ["bigtable", "spanner", "pubsub", "storage", "logging", "networking", "compute", "gke", "dataflow"]
utilization_include_recommendations = true                             # needs CCM enable_recommendations = true
utilization_metrics_projects        = ["your-metrics-scope-project"]   # TODO Box: a non-production metrics scope, or the production one
raw_billing_detailed_table_name     = "gcp_billing_export_resource_v1_00CAC5_15E646_D9FCCE"

# Real-time cost: off unless enabled (realtime_cost/README.md). Calibrated hours, as in prod.tfvars:
realtime_matured_hours = 24  # Box calibration (P0-2)
realtime_settled_hours = 36  # Box calibration (P0-2/P0-3)

# Daily trigger: the CCM pipeline calls anomaly_detection.sp_run_daily_alerting (post_pipeline_procedures in the CCM tfvars)
daily_alert_schedule = null
daily_alert_channels = ["slack_channel"] # TODO Box: non-production usually alerts a test channel only
