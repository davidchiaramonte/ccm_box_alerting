/* =====================================================================================
   vw_util_recommendations: right-sizing recommendations for every enabled service, one row
   per resource x rule, in one shape for dashboards (Tableau)
   -------------------------------------------------------------------------------------
   source = MONITORING (rules on Cloud Monitoring utilization, priced from the billing export),
   BILLING (rules on the detailed billing export only) or RECOMMENDER (Google Cloud Recommender
   recommendations from the CCM toolkit's export, via vw_util_recommender, for compute, gke,
   storage and dataflow when utilization_include_recommendations = true).
   category = COST (est_monthly_savings = estimated net saving per month), PERFORMANCE (more
   capacity needed; est_monthly_savings < 0 = extra cost, or NULL), HYGIENE (unused or wasteful but
   no measurable cost, e.g. an idle Pub/Sub topic) or REVIEW (worth a look, no saving estimated,
   e.g. inter-zone traffic). Thresholds live in util_settings.
   ===================================================================================== */
%{ for i, s in services ~}
%{ if i > 0 ~}
UNION ALL
%{ endif ~}
SELECT * FROM `${dataset}.vw_util_${s}_recommendations`
%{ endfor ~}
