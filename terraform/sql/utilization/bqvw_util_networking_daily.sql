/* =====================================================================================
   vw_util_networking_daily: network cost per day from the detailed billing export (no metrics)
   -------------------------------------------------------------------------------------
   Rows: the Networking service plus the network SKUs of Compute Engine and Cloud Storage (data
   transfer, egress, load balancing, NAT, external IP addresses, ...), which util_resource_cost_daily
   attributes to 'networking' when that service is enabled (so they are not counted under storage).
   egress_class groups SKUs by the SKU description:
     INTRA_ZONE, INTER_ZONE, INTER_REGION, INTERNET, GOOGLE_SERVICES, HYBRID (Interconnect, VPN,
     carrier / direct peering), STORAGE_REPLICATION and STORAGE_MULTI_REGION (Cloud Storage data
     transfer), INGRESS (usually free), LOAD_BALANCING, NAT, CLOUD_ARMOR, PSC (Private Service
     Connect), CDN, IP_ADDRESS, NETWORK_SERVICES (Network Intelligence Center, Service Directory,
     ...), OTHER_DATA_TRANSFER, OTHER.
   usage_gib: usage in GiB for SKUs priced per gibibyte / tebibyte, else NULL. resource_name /
   resource_kind: the VM, bucket, forwarding rule, ... named by resource.global_name (NULL for some
   SKUs, e.g. load balancer minimums). Net cost = cost + all credits except promotions.
   ===================================================================================== */
WITH c AS (
  SELECT *, LOWER(IFNULL(sku_description, '')) AS d
  FROM `${dataset}.util_resource_cost_daily`
  WHERE service = 'networking'
)
SELECT
  c.usage_date AS ds,
  c.project_id, p.environment, p.owner_email, p.department_name,
  c.service_description AS billing_service,
  c.region, c.zone,
  CASE
    WHEN REGEXP_CONTAINS(c.d, r'cloud armor|security polic') THEN 'CLOUD_ARMOR'
    WHEN REGEXP_CONTAINS(c.d, r'\bnat\b') THEN 'NAT'
    WHEN REGEXP_CONTAINS(c.d, r'private service connect|\bpsc\b') THEN 'PSC'
    WHEN REGEXP_CONTAINS(c.d, r'load balanc|forwarding rule') THEN 'LOAD_BALANCING'
    WHEN REGEXP_CONTAINS(c.d, r'interconnect|\bvpn\b|carrier peering|direct peering') THEN 'HYBRID'
    WHEN REGEXP_CONTAINS(c.d, r'\bcdn\b|cache fill') THEN 'CDN'
    WHEN REGEXP_CONTAINS(c.d, r'external ip|static ip|ip charge|ip address') THEN 'IP_ADDRESS'
    WHEN REGEXP_CONTAINS(c.d, r'network intelligence|service directory|firewall|packet mirroring|cloud ids') THEN 'NETWORK_SERVICES'
    WHEN REGEXP_CONTAINS(c.d, r'data transfer in\b|\bingress\b') THEN 'INGRESS'
    WHEN REGEXP_CONTAINS(c.d, r'google services|google egress') THEN 'GOOGLE_SERVICES'
    WHEN REGEXP_CONTAINS(c.d, r'internet|download') THEN 'INTERNET'
    WHEN REGEXP_CONTAINS(c.d, r'inter[- ]?zone') THEN 'INTER_ZONE'
    WHEN REGEXP_CONTAINS(c.d, r'intra[- ]?zone') THEN 'INTRA_ZONE'
    WHEN c.service_description = 'Cloud Storage' AND REGEXP_CONTAINS(c.d, r'replication') THEN 'STORAGE_REPLICATION'
    WHEN c.service_description = 'Cloud Storage' AND REGEXP_CONTAINS(c.d, r'multi-region') THEN 'STORAGE_MULTI_REGION'
    WHEN REGEXP_CONTAINS(c.d, r'inter[- ]?region|between .+ and |from .+ to |within ') THEN 'INTER_REGION'
    WHEN REGEXP_CONTAINS(c.d, r'egress|data transfer') THEN 'OTHER_DATA_TRANSFER'
    ELSE 'OTHER' END AS egress_class,
  c.sku_description, c.pricing_unit,
  REGEXP_EXTRACT(c.resource_global_name, r'/([A-Za-z]+)/[^/]+$') AS resource_kind,
  c.resource_name, c.resource_global_name,
  CASE c.pricing_unit WHEN 'gibibyte' THEN c.usage_amount WHEN 'tebibyte' THEN c.usage_amount * 1024 END AS usage_gib,
  c.usage_amount, c.gross_cost, c.net_cost, c.cud_credits
FROM c
LEFT JOIN `${dataset}.vw_util_projects` AS p ON p.project_id = c.project_id
