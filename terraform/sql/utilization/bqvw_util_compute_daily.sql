/* =====================================================================================
   vw_util_compute_daily: Compute Engine cost per day and resource (billing only), for dashboards
   -------------------------------------------------------------------------------------
   Rows: Compute Engine SKUs in util_resource_cost_daily under the compute service, i.e. VMs, disks,
   snapshots, images, licenses and commitment fees outside GKE (GKE node VMs and their disks are under
   gke when that service is enabled; network SKUs under networking). One row per day x resource x SKU.
     resource_kind  VM, DISK, SNAPSHOT (incl. the snapshot recycle bin), IMAGE, MACHINE_IMAGE, RESERVATION, OTHER, or NONE
                    (commitment fees, ...) from resource.global_name
     usage_type     CORE, RAM, GPU, LOCAL_SSD, DISK, SNAPSHOT, IMAGE, LICENSE, COMMITMENT_FEE, OTHER
     machine_family E2, N2, N2D, C3, ... for CORE / RAM rows (COMPUTE_OPTIMIZED = C2, MEMORY_OPTIMIZED =
                    M1 / M2, CUSTOM = N1 custom)
     pricing        SPOT (spot / preemptible), SOLE_TENANCY or STANDARD
   vcpu_hours / ram_gib_hours come from the CORE / RAM usage. Net cost = cost + all credits except
   promotions; cud_credits = resource CUD credits and fee offsets; spend_cud_usage = billed under a
   spend-based CUD. Right-sizing for VMs comes from Recommender (vw_util_compute_recommendations).
   ===================================================================================== */
WITH c AS (
  SELECT *, LOWER(IFNULL(sku_description, '')) AS d
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service = 'compute'
),
t AS (
  SELECT
    c.*,
    CASE
      WHEN STARTS_WITH(c.d, 'commitment') THEN 'COMMITMENT_FEE'
      WHEN REGEXP_CONTAINS(c.d, r'licen') THEN 'LICENSE'
      WHEN REGEXP_CONTAINS(c.d, r'gpu|nvidia|\btpu\b') THEN 'GPU'
      WHEN REGEXP_CONTAINS(c.d, r'\bcore\b|vcpu') THEN 'CORE'
      WHEN REGEXP_CONTAINS(c.d, r'\bram\b|memory') THEN 'RAM'
      WHEN REGEXP_CONTAINS(c.d, r'local ssd') THEN 'LOCAL_SSD'
      WHEN REGEXP_CONTAINS(c.d, r'snapshot') THEN 'SNAPSHOT'
      WHEN REGEXP_CONTAINS(c.d, r'\bimage\b') THEN 'IMAGE'
      WHEN REGEXP_CONTAINS(c.d, r'\bpd\b|capacity|hyperdisk|disk|iops|throughput') THEN 'DISK'
      ELSE 'OTHER' END AS usage_type,
    CASE REGEXP_EXTRACT(c.resource_global_name, r'/([A-Za-z_]+)/[^/]+$')
      WHEN 'instances' THEN 'VM'
      WHEN 'disk' THEN 'DISK' WHEN 'disks' THEN 'DISK'
      WHEN 'snapshot' THEN 'SNAPSHOT' WHEN 'snapshots' THEN 'SNAPSHOT' WHEN 'recoverable_snapshot' THEN 'SNAPSHOT'
      WHEN 'image' THEN 'IMAGE' WHEN 'images' THEN 'IMAGE'
      WHEN 'machineImages' THEN 'MACHINE_IMAGE'
      WHEN 'reservations' THEN 'RESERVATION'
      ELSE IF(c.resource_global_name IS NULL OR c.resource_global_name = '', 'NONE', 'OTHER') END AS resource_kind
  FROM c
)
SELECT
  t.usage_date AS ds,
  t.project_id, p.environment, p.owner_email, p.department_name,
  t.region, t.zone,
  t.resource_kind,
  REGEXP_EXTRACT(IFNULL(t.resource_name, t.resource_global_name), r'([^/]+)$') AS resource_name,
  t.resource_global_name,
  t.usage_type,
  IF(t.usage_type IN ('CORE', 'RAM'),
     COALESCE(REGEXP_EXTRACT(t.sku_description, r'^(?:Spot Preemptible |Preemptible )?([A-Z][A-Z0-9]{1,3}) '),
              CASE WHEN REGEXP_CONTAINS(t.d, r'compute optimized') THEN 'COMPUTE_OPTIMIZED'
                   WHEN REGEXP_CONTAINS(t.d, r'memory-optimized|memory optimized') THEN 'MEMORY_OPTIMIZED'
                   WHEN REGEXP_CONTAINS(t.d, r'custom') THEN 'CUSTOM' END),
     NULL) AS machine_family,
  CASE WHEN REGEXP_CONTAINS(t.d, r'spot|preemptible') THEN 'SPOT'
       WHEN REGEXP_CONTAINS(t.d, r'sole tenancy') THEN 'SOLE_TENANCY'
       ELSE 'STANDARD' END AS pricing,
  t.sku_description, t.pricing_unit,
  IF(t.usage_type = 'CORE', t.usage_amount, NULL) AS vcpu_hours,
  IF(t.usage_type = 'RAM', t.usage_amount, NULL) AS ram_gib_hours,
  t.usage_amount, t.gross_cost, t.net_cost, t.cud_credits, t.spend_cud_usage
FROM t
LEFT JOIN `${dataset}.vw_util_projects` AS p ON p.project_id = t.project_id
