variable "oke_ocid" {
  description = "Existing OKE cluster OCID. Leave null to create a cluster."
  default     = null
}

locals {
  create_oke = var.oke_ocid == null
}

#----------------------------------------------------------------------------
# VARIABLES

locals {
  oke_shape = startswith(var.instance_shape, "VM.Standard.A") ? "VM.Standard.A1.Flex" : "VM.Standard3.Flex"
}

variable "node_pool_size" {
  type        = number
  default     = null
  description = "Initial OKE node pool size; defaults to node_pool_min_size. Autoscaler owns the size after creation."
}

# CIDR
locals {
  oke_cidr_nodepool     = "10.0.10.0/24"
  oke_cidr_loadbalancer = "10.0.20.0/24"
  oke_cidr_api          = "10.0.30.0/24"
  oke_cidr_pods         = "10.1.0.0/16"
  oke_cidr_services     = "10.2.0.0/16"
}

#----------------------------------------------------------------------------
# DATA

data "oci_containerengine_cluster_option" "starter_cluster_option" {
  cluster_option_id = "all"
}

data "oci_containerengine_node_pool_option" "starter_node_pool_option" {
  node_pool_option_id = "all"
}

data "oci_identity_availability_domain" "ad1" {
  compartment_id = var.tenancy_ocid
  ad_number      = 1
}

data "oci_core_images" "shape_specific_images" {
  #Required
  compartment_id = var.tenancy_ocid
  shape     = local.oke_shape
}

locals {
  oke_stable_versions = [
    for v in data.oci_containerengine_cluster_option.starter_cluster_option.kubernetes_versions : v
    if !endswith(v, ".0")
  ]
  oke_latest_stable_version=local.oke_stable_versions[length(local.oke_stable_versions)-1]
  k8s_version = replace(local.oke_latest_stable_version, "v", "")

  # Match Oracle Linux 9 OKE images for the exact Kubernetes version.
  oke_image_version_pattern = "-OKE-${replace(local.k8s_version, ".", "[.]")}-"
  oke_images_amd = [
    for s in data.oci_containerengine_node_pool_option.starter_node_pool_option.sources : s
      if !can(regex("aarch64|GPU", s.source_name))
      && can(regex(local.oke_image_version_pattern, s.source_name))
      && can(regex("^Oracle-Linux-9[.-]", s.source_name))
  ]
  oke_images_ampere = [
    for s in data.oci_containerengine_node_pool_option.starter_node_pool_option.sources : s
      if can(regex("aarch64", s.source_name)) && !can(regex("GPU", s.source_name))
      && can(regex(local.oke_image_version_pattern, s.source_name))
      && can(regex("^Oracle-Linux-9[.-]", s.source_name))
  ]
  oke_images = local.oke_shape == "VM.Standard.A1.Flex" ? local.oke_images_ampere : local.oke_images_amd

  # Pad the minor version so 9.10 sorts after 9.9, then sort by build name.
  oke_images_by_release = sort([
    for name in local.oke_images[*].source_name :
    format("%08d:%s", try(tonumber(regex("^Oracle-Linux-9[.]([0-9]+)-", name)[0]), 0), name)
  ])
  oke_latest_image_name = try(split(":", element(local.oke_images_by_release, -1))[1], null)
  oke_image_id = one([
    for s in local.oke_images : s.image_id
      if s.source_name == local.oke_latest_image_name
  ])

  # all_images = "${data.oci_core_images.shape_specific_images.images}"
  # all_sources = "${data.oci_containerengine_node_pool_option.starter_node_pool_option.sources}"
  # compartment_images = [for image in local.all_images : image.id if length(regexall("Oracle-Linux-[0-9]*.[0-9]*-20[0-9]*",image.display_name)) > 0 ]
  # oracle_linux_images = [for source in local.all_sources : source.image_id if length(regexall("Oracle-Linux-[0-9]*.[0-9]*-20[0-9]*",source.source_name)) > 0]
  # image_id = tolist(setintersection( toset(local.compartment_images), toset(local.oracle_linux_images)))[0]
  # image_id = data.oci_core_images.oraclelinux.images.0.id
}


#----------------------------------------------------------------------------
# SECURITY LISTS
# See: https://docs.oracle.com/en-us/iaas/Content/ContEng/Concepts/contengnetworkconfigexample.htm

resource "oci_core_security_list" "starter_seclist_lb" {
  count = local.create_oke ? 1 : 0
  compartment_id = local.lz_network_cmp_ocid
  vcn_id         = local.network_vcn.id
  display_name   = "${var.prefix}-seclist-lb"

  ingress_security_rules {
    protocol  = "6" // tcp
    source    = "0.0.0.0/0"
    stateless = false

    tcp_options {
      min = 443
      max = 443
    }
  }

  ingress_security_rules {
    protocol  = "6" // tcp
    source    = "0.0.0.0/0"
    stateless = false

    tcp_options {
      min = 80
      max = 80
    }
  }

  freeform_tags = local.freeform_tags
}

#----------------------------------------------------------------------------

resource "oci_core_security_list" "starter_seclist_node" {
  count = local.create_oke ? 1 : 0
  compartment_id = local.lz_network_cmp_ocid
  vcn_id         = local.network_vcn.id
  display_name   = "${var.prefix}-seclist-node"

  egress_security_rules {
    description      = "Allow pods on one worker node to communicate with pods on other worker nodes"
    destination      = local.oke_cidr_nodepool
    destination_type = "CIDR_BLOCK"
    protocol  = "all"
    stateless = "false"
  }

  egress_security_rules {
    description      = "Access to Kubernetes API Endpoint"
    destination      = local.oke_cidr_api
    destination_type = "CIDR_BLOCK"
    protocol  = "6"
    stateless = "false"
    tcp_options {
      min = "6443"
      max = "6443"
    }
  }
  egress_security_rules {
    description      = "Kubernetes worker to control plane communication"
    destination      = local.oke_cidr_api
    destination_type = "CIDR_BLOCK"
    protocol  = "6"
    stateless = "false"
    tcp_options {
      min = "12250"
      max = "12250"
    }
  }
  egress_security_rules {
    description      = "Path discovery"
    destination      = local.oke_cidr_api
    destination_type = "CIDR_BLOCK"
    icmp_options {
      code = "4"
      type = "3"
    }
    protocol  = "1"
    stateless = "false"
  }
  egress_security_rules {
    description      = "Allow nodes to communicate with OKE to ensure correct start-up and continued functioning"
    destination      = data.oci_core_services.all_services.services[0].cidr_block
    destination_type = "SERVICE_CIDR_BLOCK"
    protocol  = "6"
    stateless = "false"
    tcp_options {
      min = "443"
      max = "443"
    }
  }
  egress_security_rules {
    description      = "ICMP Access from Kubernetes Control Plane"
    destination      = "0.0.0.0/0"
    destination_type = "CIDR_BLOCK"
    icmp_options {
      code = "4"
      type = "3"
    }
    protocol  = "1"
    stateless = "false"
  }
  egress_security_rules {
    description      = "Worker Nodes access to Internet"
    destination      = "0.0.0.0/0"
    destination_type = "CIDR_BLOCK"
    protocol  = "all"
    stateless = "false"
  }

  ingress_security_rules {
    description = "Allow pods on one worker node to communicate with pods on other worker nodes"
    protocol    = "all"
    source      = local.oke_cidr_nodepool
    source_type = "CIDR_BLOCK"
    stateless   = "false"
  }

  ingress_security_rules {
    description = "Path discovery"
    icmp_options {
      code = "4"
      type = "3"
    }
    protocol    = "1"
    source      = local.oke_cidr_api
    source_type = "CIDR_BLOCK"
    stateless   = "false"
  }

  ingress_security_rules {
    description = "TCP access from Kubernetes Control Plane"
    protocol    = "6"
    source      = local.oke_cidr_api
    source_type = "CIDR_BLOCK"
    stateless   = "false"
  }

  ingress_security_rules {
    description = "Inbound SSH traffic to worker nodes"
    protocol    = "6"
    source      = "0.0.0.0/0"
    source_type = "CIDR_BLOCK"
    stateless   = "false"
    tcp_options {
      min = "22"
      max = "22"
    }
  }

  ingress_security_rules {
    description = "NodePort"
    protocol    = "6"
    source      = "0.0.0.0/0"
    source_type = "CIDR_BLOCK"
    stateless   = "false"
    tcp_options {
      min = "30000"
      max = "32767"
    }
  }  

  ingress_security_rules {
    description = "Allow load balancer to communicate with kube-proxy on worker nodes."
    protocol    = "6"
    source      = "0.0.0.0/0"
    source_type = "CIDR_BLOCK"
    stateless   = "false"
    tcp_options {
      min = "10256"
      max = "10256"
    }
  }  

  freeform_tags = local.freeform_tags
}

#----------------------------------------------------------------------------

resource oci_core_security_list starter_seclist_api {
  count = local.create_oke ? 1 : 0
  compartment_id = local.lz_network_cmp_ocid
  vcn_id         = local.network_vcn.id
  display_name   = "${var.prefix}-seclist-api"

  egress_security_rules {
    description      = "Allow Kubernetes Control Plane to communicate with OKE"
    destination      = data.oci_core_services.all_services.services[0].cidr_block
    destination_type = "SERVICE_CIDR_BLOCK"
    protocol  = "6"
    stateless = "false"
    tcp_options {
      max = "443"
      min = "443"
    }
  }
  egress_security_rules {
    description      = "All traffic to worker nodes"
    destination      = local.oke_cidr_nodepool
    destination_type = "CIDR_BLOCK"
    protocol  = "6"
    stateless = "false"
  }
  egress_security_rules {
    description      = "Path discovery"
    destination      = local.oke_cidr_nodepool
    destination_type = "CIDR_BLOCK"
    icmp_options {
      code = "4"
      type = "3"
    }
    protocol  = "1"
    stateless = "false"
  }

  ingress_security_rules {
    description = "External access to Kubernetes API endpoint"
    protocol    = "6"
    source      = "0.0.0.0/0"
    source_type = "CIDR_BLOCK"
    stateless   = "false"
    tcp_options {
      max = "6443"
      min = "6443"
    }
  }

  ingress_security_rules {
    description = "Kubernetes worker to control plane communication"
    protocol    = "6"
    source      = local.oke_cidr_nodepool
    source_type = "CIDR_BLOCK"
    stateless   = "false"
    tcp_options {
      max = "12250"
      min = "12250"
    }
  }

  ingress_security_rules {
    description = "Path discovery"
    icmp_options {
      code = "4"
      type = "3"
    }
    protocol    = "1"
    source      = local.oke_cidr_nodepool
    source_type = "CIDR_BLOCK"
    stateless   = "false"
  }

  freeform_tags = local.freeform_tags
}

#----------------------------------------------------------------------------
# SUBNETS

resource "oci_core_subnet" "starter_nodepool_subnet" {
  count = local.create_oke ? 1 : 0
  #Required
  availability_domain = data.oci_identity_availability_domain.ad1.name
  cidr_block          = local.oke_cidr_nodepool
  compartment_id      = local.lz_network_cmp_ocid
  vcn_id              = local.network_vcn.id

  # Provider code tries to maintain compatibility with old versions.
  # security_list_ids = [oci_core_security_list.starter_seclist_node[0].id,local.network_vcn.default_security_list_id,oci_core_security_list.starter_security_list.id]
  security_list_ids = [oci_core_security_list.starter_seclist_node[0].id,local.network_vcn.default_security_list_id]
  display_name      = "${var.prefix}-oke-nodepool-subnet"
  route_table_id    = local.network_vcn.default_route_table_id

  freeform_tags = local.freeform_tags
}

resource "oci_core_subnet" "starter_lb_subnet" {
  count = local.create_oke ? 1 : 0
  #Required
  cidr_block          = local.oke_cidr_loadbalancer
  compartment_id      = local.lz_network_cmp_ocid
  vcn_id              = local.network_vcn.id

  # Provider code tries to maintain compatibility with old versions.
  # security_list_ids = [local.network_vcn.default_security_list_id, oci_core_security_list.starter_security_list.id]
  security_list_ids = [local.network_vcn.default_security_list_id,oci_core_security_list.starter_seclist_lb[0].id]
  display_name      = "${var.prefix}-oke-lb-subnet"
  route_table_id    = local.network_vcn.default_route_table_id


  freeform_tags     = local.freeform_tags
}

resource "oci_core_subnet" "starter_api_subnet" {
  count = local.create_oke ? 1 : 0
  #Required
  cidr_block          = local.oke_cidr_api
  compartment_id      = local.lz_network_cmp_ocid
  vcn_id              = local.network_vcn.id

  # Provider code tries to maintain compatibility with old versions.
  # security_list_ids = [oci_core_security_list.starter_seclist_api[0].id,local.network_vcn.default_security_list_id,oci_core_security_list.starter_security_list.id]
  security_list_ids = [oci_core_security_list.starter_seclist_api[0].id,local.network_vcn.default_security_list_id]
  display_name      = "${var.prefix}-oke-api-subnet"
  route_table_id    = local.network_vcn.default_route_table_id


  freeform_tags     = local.freeform_tags
}

/*
resource "oci_core_subnet" "starter_pod_subnet" {
  count = local.create_oke ? 1 : 0
  #Required
  cidr_block          = "10.0.40.0/24"
  compartment_id      = local.lz_network_cmp_ocid
  vcn_id              = local.network_vcn.id

  # Provider code tries to maintain compatibility with old versions.
  security_list_ids = [local.network_vcn.default_security_list_id, oci_core_security_list.starter_security_list.id]
  display_name      = "${var.prefix}-oke-pod-subnet"
  route_table_id    = local.network_vcn.default_route_table_id
  freeform_tags     = local.freeform_tags
}
*/

#----------------------------------------------------------------------------
# CLUSTER

resource "oci_containerengine_cluster" "starter_oke" {
  count = local.create_oke ? 1 : 0
  #Required
  compartment_id     = local.lz_app_cmp_ocid
  kubernetes_version = local.oke_latest_stable_version
  name               = "${var.prefix}-oke"
  vcn_id             = local.network_vcn.id
  type               = "ENHANCED_CLUSTER"

  #Optional
  endpoint_config {
    subnet_id             = oci_core_subnet.starter_api_subnet[0].id
    is_public_ip_enabled  = "true"
  }

  options {
    service_lb_subnet_ids = [oci_core_subnet.starter_lb_subnet[0].id]
    #Optional
    add_ons {
      #Optional
      is_kubernetes_dashboard_enabled = "true"
      is_tiller_enabled               = "true"
    }

    admission_controller_options {
      #Optional
      is_pod_security_policy_enabled = false
    }

    kubernetes_network_config {
      #Optional
      pods_cidr     = local.oke_cidr_pods
      services_cidr = local.oke_cidr_services
    }

    # cluster_pod_network_options {
    #     cni_type = "OCI_VCN_IP_NATIVE"
    # }
  }

  depends_on = [ oci_identity_policy.starter_oke_policy ]

  freeform_tags = local.freeform_tags
}

#----------------------------------------------------------------------------
# NODE POOL

resource "oci_containerengine_node_pool" "starter_node_pool" {
  count = local.create_oke ? 1 : 0
  #Required
  cluster_id         = oci_containerengine_cluster.starter_oke[0].id
  compartment_id     = local.lz_app_cmp_ocid
  kubernetes_version = local.oke_latest_stable_version
  name               = "${var.prefix}-pool"
  node_shape         = local.oke_shape
  node_shape_config {
    memory_in_gbs = "32"
    ocpus = var.node_pool_ocpus
  }

  node_source_details {
    #Required
    image_id    = local.oke_image_id
    source_type = "IMAGE"
    # boot_volume_size_in_gbs = 200
  }

  # Expand the image's root filesystem before OKE starts scheduling workloads.
  # A larger boot volume alone leaves the image's original ~36 GB filesystem.
  node_metadata = {
    user_data = base64encode(<<-EOT
      #!/bin/bash
      set -euo pipefail
      curl --fail --retry 5 -H "Authorization: Bearer Oracle" -L0 http://169.254.169.254/opc/v2/instance/metadata/oke_init_script | base64 --decode >/var/run/oke-init.sh
      /usr/libexec/oci-growfs -y
      bash /var/run/oke-init.sh
    EOT
    )
  }

  node_config_details {
    freeform_tags = local.freeform_tags

    #Required
    placement_configs {
      #Required
      availability_domain = data.oci_identity_availability_domain.ad1.name
      subnet_id           = oci_core_subnet.starter_nodepool_subnet[0].id
      #optional
      fault_domains = ["FAULT-DOMAIN-1", "FAULT-DOMAIN-3"]
    }
    size = coalesce(var.node_pool_size, var.node_pool_min_size)

    # node_pool_pod_network_option_details {
    #   cni_type = "OCI_VCN_IP_NATIVE"
    #   pod_subnet_ids = [ oci_core_subnet.starter_pod_subnet.id ]
    # }
  }

  # Opt in to replacing existing nodes when changing shape/image settings.
  node_pool_cycling_details {
    is_node_cycling_enabled = var.node_pool_cycling_enabled
    maximum_surge          = "1"
    maximum_unavailable    = "0"
  }

  node_eviction_node_pool_settings {
    eviction_grace_duration             = "PT30M"
    is_force_delete_after_grace_duration = false
  }

  lifecycle {
    # The autoscaler, rather than subsequent Terraform applies, owns this value.
    ignore_changes = [node_config_details[0].size]

    precondition {
      condition     = length(local.oke_images) > 0
      error_message = "No Oracle Linux 9 OKE image is available for ${local.oke_latest_stable_version} and worker shape ${local.oke_shape}."
    }

    precondition {
      condition = (
        var.node_pool_max_size >= var.node_pool_min_size &&
        coalesce(var.node_pool_size, var.node_pool_min_size) >= var.node_pool_min_size &&
        coalesce(var.node_pool_size, var.node_pool_min_size) <= var.node_pool_max_size &&
        floor(coalesce(var.node_pool_size, var.node_pool_min_size)) == coalesce(var.node_pool_size, var.node_pool_min_size)
      )
      error_message = "Initial node_pool_size must be an integer between node_pool_min_size and node_pool_max_size, and max must be at least min."
    }
  }

  ssh_public_key      = local.ssh_public_key

  freeform_tags = local.freeform_tags
}

#----------------------------------------------------------------------------
# ADDONS 

/*
# Database Operator
# resource oci_containerengine_addon starter_oke_addon_dboperator {
  addon_name                       = "OracleDatabaseOperator"
  cluster_id                       = oci_containerengine_cluster.starter_oke[0].id
  remove_addon_resources_on_delete = "true"
}
*/

# WebLogic Operator
resource oci_containerengine_addon starter_oke_addon_wlsoperator {
  count = local.create_oke ? 1 : 0
  addon_name                       = "WeblogicKubernetesOperator"
  cluster_id                       = oci_containerengine_cluster.starter_oke[0].id
  remove_addon_resources_on_delete = "true"
}

# CertManager
resource oci_containerengine_addon starter_oke_addon_certmanager {
  count = local.create_oke ? 1 : 0
  addon_name                       = "CertManager"
  cluster_id                       = oci_containerengine_cluster.starter_oke[0].id
  remove_addon_resources_on_delete = "true"
}

#----------------------------------------------------------------------------
# Policy

# Doc: https://docs.oracle.com/en-us/iaas/Content/ContEng/Tasks/contengsettingupnativeingresscontroller-addon-prereqs.htm#contengsettingupnativeingresscontroller-addon-permissions
resource "oci_identity_policy" "starter_oke_policy" {
    count          = local.create_oke ? 1 : 0    
    provider       = oci.home    
    name           = "${var.prefix}-oke-policy-${random_string.id.result}"
    description    = "${var.prefix}-oke-policy"
    compartment_id = local.lz_app_cmp_ocid
    statements = [
        "allow any-user to manage load-balancers in compartment id ${local.lz_app_cmp_ocid}",   
        "allow any-user to use virtual-network-family in compartment id ${local.lz_app_cmp_ocid}",
        "allow any-user to manage cabundles in compartment id ${local.lz_app_cmp_ocid}",
        "allow any-user to manage cabundle-associations in compartment id ${local.lz_app_cmp_ocid}",
        "allow any-user to manage leaf-certificates in compartment id ${local.lz_app_cmp_ocid}",
        "allow any-user to read leaf-certificate-bundles in compartment id ${local.lz_app_cmp_ocid}",
        "allow any-user to manage leaf-certificate-versions in compartment id ${local.lz_app_cmp_ocid}",
        "allow any-user to manage certificate-associations in compartment id ${local.lz_app_cmp_ocid}",
        "allow any-user to read certificate-authorities in compartment id ${local.lz_app_cmp_ocid}",
        "allow any-user to manage certificate-authority-associations in compartment id ${local.lz_app_cmp_ocid}",
        "allow any-user to read certificate-authority-bundles in compartment id ${local.lz_app_cmp_ocid}",
        "allow any-user to read public-ips in compartment id ${local.lz_app_cmp_ocid}",
        "allow any-user to manage floating-ips in compartment id ${local.lz_app_cmp_ocid}",
        "allow any-user to manage waf-family in compartment id ${local.lz_app_cmp_ocid}",
        "allow any-user to read cluster-family in compartment id ${local.lz_app_cmp_ocid}",
        "allow any-user to use tag-namespaces in compartment id ${local.lz_app_cmp_ocid}",
        # "allow any-user to manage object-family in compartment id ${local.lz_serv_cmp_ocid}",
        # "allow any-user to use generative-ai-family in compartment id ${local.lz_app_cmp_ocid}",
        # "allow any-user to use ai-service-speech-family in compartment id ${local.lz_app_cmp_ocid}",
        # "allow any-user to use ai-service-language-family in compartment id ${local.lz_app_cmp_ocid}"
     ]
    freeform_tags = local.freeform_tags
}

resource "oci_identity_policy" "starter_oke_bastion_policy" {
    count          = local.create_oke ? 1 : 0    
    provider       = oci.home    
    name           = "${var.prefix}-oke-bastion-policy-${random_string.id.result}"
    description    = "${var.prefix}-oke-bastion-policy"
    compartment_id = local.lz_app_cmp_ocid
    statements = [
        # Test_suite and home_region!=deployed_region
        "allow any-user to manage repos in compartment id ${local.lz_serv_cmp_ocid} where request.principal.id='${data.oci_core_instance.starter_bastion.id}'",
        # OCIR Auto-Refresh      
        "allow any-user to use clusters in compartment id ${local.lz_app_cmp_ocid} where all {request.principal.id = '${data.oci_core_instance.starter_bastion.id}', target.cluster.id = '${local.local_oke_ocid}'}"
     ]
    freeform_tags = local.freeform_tags
}

#----------------------------------------------------------------------------
# LOCALS

locals {
  local_oke_ocid = local.create_oke ? oci_containerengine_cluster.starter_oke[0].id : var.oke_ocid
  local_oke_lb_subnet_ocid = local.create_oke ? oci_core_subnet.starter_lb_subnet[0].id : null
}

output "oke_ocid" {
  value = local.local_oke_ocid
}


#----------------------------------------------------------------------------
# AUTOSCALER

variable "node_pool_cycling_enabled" {
  type        = bool
  default     = false
  nullable    = false
  description = "Temporarily enable to replace existing workers after pool shape/image changes; leave false for future-node-only updates."
}

variable "node_pool_min_size" {
  type        = number
  default     = 2
  nullable    = false
  description = "Minimum worker nodes maintained by the OKE Cluster Autoscaler."

  validation {
    condition     = var.node_pool_min_size >= 2 && floor(var.node_pool_min_size) == var.node_pool_min_size
    error_message = "node_pool_min_size must be an integer of at least 2."
  }
}

variable "node_pool_max_size" {
  type        = number
  default     = 5
  nullable    = false
  description = "Maximum worker nodes allowed by the OKE Cluster Autoscaler."

  validation {
    condition     = var.node_pool_max_size >= 2 && floor(var.node_pool_max_size) == var.node_pool_max_size
    error_message = "node_pool_max_size must be an integer of at least 2."
  }
}

variable "node_pool_ocpus" {
  type        = number
  default     = 2
  nullable    = false
  description = "OCPUs per worker node (2 OCPUs = 4 vCPUs on VM.Standard3.Flex); memory remains 32 GB."

  validation {
    condition     = var.node_pool_ocpus >= 1 && var.node_pool_ocpus <= 32 && floor(var.node_pool_ocpus) == var.node_pool_ocpus
    error_message = "node_pool_ocpus must be an integer from 1 to 32."
  }
}

locals {
  autoscaler_principal = local.create_oke ? "where all {request.principal.type = 'workload', request.principal.namespace = 'kube-system', request.principal.service_account = 'cluster-autoscaler', request.principal.cluster_id = '${oci_containerengine_cluster.starter_oke[0].id}'}" : null
}

# Keep this separate from starter_oke_policy: that policy precedes cluster creation.
resource "oci_identity_policy" "oke_autoscaler" {
  count          = local.create_oke ? 1 : 0
  provider       = oci.home
  compartment_id = local.lz_app_cmp_ocid
  name           = "${var.prefix}-oke-autoscaler-${random_string.id.result}"
  description    = "Allow this cluster's autoscaler workload to manage worker nodes"
  statements = [for permission in [
    "manage cluster-node-pools",
    "manage instance-family",
    "use subnets",
    "use vnics",
    "inspect compartments",
    "read virtual-network-family",
  ] : "Allow any-user to ${permission} in compartment id ${local.lz_app_cmp_ocid} ${local.autoscaler_principal}"]
  freeform_tags = local.freeform_tags
}

# Landing zones can place the node network in a different compartment.
resource "oci_identity_policy" "oke_autoscaler_network" {
  count          = local.create_oke && local.lz_network_cmp_ocid != local.lz_app_cmp_ocid ? 1 : 0
  provider       = oci.home
  compartment_id = local.lz_network_cmp_ocid
  name           = "${var.prefix}-oke-autoscaler-network-${random_string.id.result}"
  description    = "Allow this cluster's autoscaler workload to attach worker networking"
  statements = [for permission in [
    "use subnets",
    "use vnics",
    "read virtual-network-family",
    "inspect compartments",
  ] : "Allow any-user to ${permission} in compartment id ${local.lz_network_cmp_ocid} ${local.autoscaler_principal}"]
  freeform_tags = local.freeform_tags
}

resource "oci_containerengine_addon" "starter_oke_addon_autoscaler" {
  count                            = local.create_oke ? 1 : 0
  addon_name                       = "ClusterAutoscaler"
  cluster_id                       = oci_containerengine_cluster.starter_oke[0].id
  remove_addon_resources_on_delete = true

  configurations {
    key   = "nodes"
    value = "${var.node_pool_min_size}:${var.node_pool_max_size}:${oci_containerengine_node_pool.starter_node_pool[0].id}"
  }
  configurations {
    key   = "authType"
    value = "workload"
  }
  configurations {
    key   = "numOfReplicas"
    value = "2"
  }
  configurations {
    key   = "enforceNodeGroupMinSize"
    value = "true"
  }
  configurations {
    key   = "maxNodeProvisionTime"
    value = "25m"
  }

  depends_on = [
    oci_identity_policy.oke_autoscaler,
    oci_identity_policy.oke_autoscaler_network,
  ]
}
