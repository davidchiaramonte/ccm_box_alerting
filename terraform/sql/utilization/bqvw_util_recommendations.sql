/* =====================================================================================
   vw_util_recommendations: right-sizing recommendations for every enabled service, one row
   per resource x rule, in one shape for dashboards (Tableau)
   -------------------------------------------------------------------------------------
   source = MONITORING (rules on Cloud Monitoring utilization) or RECOMMENDER (Google Cloud
   Recommender export, later phase). category = COST (est_monthly_savings > 0) or PERFORMANCE
   (est_monthly_savings < 0 = extra cost, or NULL). Thresholds live in util_settings.
   ===================================================================================== */
%{ for i, s in services ~}
%{ if i > 0 ~}
UNION ALL
%{ endif ~}
SELECT * FROM `${dataset}.vw_util_${s}_recommendations`
%{ endfor ~}
