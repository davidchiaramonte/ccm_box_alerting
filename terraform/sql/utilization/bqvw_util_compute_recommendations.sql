/* =====================================================================================
   vw_util_compute_recommendations: Compute Engine recommendations
   -------------------------------------------------------------------------------------
   Recommender rows for Compute Engine (VM machine type, idle VMs / disks / IPs / images, MIG machine
   type, commitments) from vw_util_recommender, with each target resource's net cost from the detailed
   export. Empty when utilization_include_recommendations = false.
   ===================================================================================== */
SELECT * FROM `${dataset}.vw_util_recommender` WHERE service = 'compute'
