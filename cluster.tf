data "oci_identity_availability_domains" "this" {
  compartment_id = var.tenancy_ocid
}

data "oci_containerengine_cluster_option" "oke" {
  cluster_option_id = "all"
}

data "oci_containerengine_node_pool_option" "oke" {
  node_pool_option_id = "all"
  compartment_id      = var.compartment_ocid
}

locals {
  availability_domains = data.oci_identity_availability_domains.this.availability_domains

  # Newest version OKE offers, unless pinned. The list comes back ascending.
  kubernetes_version = var.kubernetes_version != "" ? var.kubernetes_version : element(
    data.oci_containerengine_cluster_option.oke.kubernetes_versions,
    length(data.oci_containerengine_cluster_option.oke.kubernetes_versions) - 1,
  )

  # Oracle Linux 8, x86_64, matching this Kubernetes version. GPU and aarch64
  # images are excluded: NativeLink's published images are amd64-only and the
  # chart pins kubernetes.io/arch: amd64, so an Ampere node would never run a
  # worker pod.
  candidate_node_images = [
    for s in data.oci_containerengine_node_pool_option.oke.sources : s
    if can(regex("Oracle-Linux-8\\.", s.source_name))
    && can(regex(replace(trimprefix(local.kubernetes_version, "v"), ".", "\\."), s.source_name))
    && !can(regex("aarch64|GPU", s.source_name))
  ]

  # source_name embeds a build date, so a descending lexical sort is newest-first.
  node_images_by_name = { for s in local.candidate_node_images : s.source_name => s.image_id }
  newest_node_image   = length(local.node_images_by_name) > 0 ? reverse(sort(keys(local.node_images_by_name)))[0] : ""

  node_image_ocid = var.node_image_ocid != "" ? var.node_image_ocid : lookup(local.node_images_by_name, local.newest_node_image, "")

  # Growing boot_volume_size_in_gbs allocates a larger block volume but does NOT
  # grow the root partition — Oracle Linux images ship a 50 GB root regardless,
  # and the extra space sits unallocated. Without oci-growfs the kubelet reports
  # ~38 GiB of ephemeral storage no matter what boot volume you paid for, and
  # worker pods requesting 20-30Gi go Pending or get evicted mid-build.
  node_cloud_init = base64encode(<<-EOT
    #!/bin/bash
    set -x
    /usr/libexec/oci-growfs -y || true
    curl --fail -H "Authorization: Bearer Oracle" -L0 \
      http://169.254.169.254/opc/v2/instance/metadata/oke_init_script \
      | base64 --decode >/var/run/oke-init.sh
    bash /var/run/oke-init.sh
  EOT
  )
}

resource "oci_containerengine_cluster" "this" {
  compartment_id     = var.compartment_ocid
  kubernetes_version = local.kubernetes_version
  name               = "${var.name_prefix}-oke"
  vcn_id             = oci_core_vcn.this.id
  type               = var.cluster_type
  freeform_tags      = var.freeform_tags

  lifecycle {
    precondition {
      condition     = local.node_image_ocid != ""
      error_message = "No Oracle Linux 8 x86_64 OKE image matches kubernetes_version ${local.kubernetes_version} in ${var.region}. Pin node_image_ocid, or pin kubernetes_version to a version with published images."
    }
  }

  # VCN-native pod networking. This is load-bearing for the "reach other VMs in
  # the tenancy" requirement: pods get real VCN IPs from the pod subnet and keep
  # them end to end. With the flannel overlay, pod traffic leaving the cluster is
  # source-NAT'd to the node IP and pod addresses are not routable from anywhere
  # else in the VCN.
  cluster_pod_network_options {
    cni_type = "OCI_VCN_IP_NATIVE"
  }

  endpoint_config {
    subnet_id            = oci_core_subnet.api.id
    is_public_ip_enabled = var.api_endpoint_is_public
    nsg_ids              = [oci_core_network_security_group.api.id]
  }

  options {
    service_lb_subnet_ids = [oci_core_subnet.lb.id]

    add_ons {
      is_kubernetes_dashboard_enabled = false
      is_tiller_enabled               = false
    }

    kubernetes_network_config {
      # Pod CIDR is unused under VCN-native networking (pods draw from the pod
      # SUBNET), but services still need a cluster-internal range.
      services_cidr = "10.96.0.0/16"
    }
  }
}

# ─────────────────────────────────────────────────────────────────────────────
# Node pools
# ─────────────────────────────────────────────────────────────────────────────

# Runs the CAS + RBE scheduler, and in tier "full" the UI, self-service API,
# BEP ETL, Redis, Postgres and MongoDB.
resource "oci_containerengine_node_pool" "system" {
  cluster_id         = oci_containerengine_cluster.this.id
  compartment_id     = var.compartment_ocid
  kubernetes_version = local.kubernetes_version
  name               = "${var.name_prefix}-system"
  node_shape         = var.system_pool.shape
  freeform_tags      = var.freeform_tags

  initial_node_labels {
    key   = "nativelink.com/pool"
    value = "system"
  }

  node_shape_config {
    ocpus         = var.system_pool.ocpus
    memory_in_gbs = var.system_pool.memory_in_gbs
  }

  node_source_details {
    source_type             = "IMAGE"
    image_id                = local.node_image_ocid
    boot_volume_size_in_gbs = var.system_pool.boot_volume_gbs
  }

  node_metadata = {
    user_data = local.node_cloud_init
  }

  node_config_details {
    size    = var.system_pool.size
    nsg_ids = [oci_core_network_security_group.nodes.id]

    dynamic "placement_configs" {
      for_each = local.availability_domains
      content {
        availability_domain = placement_configs.value.name
        subnet_id           = oci_core_subnet.nodes.id
      }
    }

    node_pool_pod_network_option_details {
      cni_type          = "OCI_VCN_IP_NATIVE"
      pod_subnet_ids    = [oci_core_subnet.pods.id]
      max_pods_per_node = var.max_pods_per_node
      pod_nsg_ids       = [oci_core_network_security_group.pods.id]
    }
  }

  # The rules are separate resources, so without this a destroy removes them
  # while in-cluster resources still need the API and the nodes.
  depends_on = [
    oci_core_network_security_group_security_rule.api_ingress_clients,
    oci_core_network_security_group_security_rule.api_ingress,
    oci_core_network_security_group_security_rule.api_ingress_icmp,
    oci_core_network_security_group_security_rule.api_egress_cluster,
    oci_core_network_security_group_security_rule.api_egress_oci,
    oci_core_network_security_group_security_rule.nodes_ingress_intra,
    oci_core_network_security_group_security_rule.nodes_ingress_icmp,
    oci_core_network_security_group_security_rule.nodes_egress_all,
    oci_core_network_security_group_security_rule.pods_ingress,
    oci_core_network_security_group_security_rule.pods_egress_all,
  ]
}

# The two worker nodes of the minimum viable pool.
resource "oci_containerengine_node_pool" "workers" {
  cluster_id         = oci_containerengine_cluster.this.id
  compartment_id     = var.compartment_ocid
  kubernetes_version = local.kubernetes_version
  name               = "${var.name_prefix}-workers"
  node_shape         = var.worker_pool.shape
  freeform_tags      = var.freeform_tags

  initial_node_labels {
    key   = "nativelink.com/pool"
    value = "worker"
  }

  node_shape_config {
    ocpus         = var.worker_pool.ocpus
    memory_in_gbs = var.worker_pool.memory_in_gbs
  }

  node_source_details {
    source_type             = "IMAGE"
    image_id                = local.node_image_ocid
    boot_volume_size_in_gbs = var.worker_pool.boot_volume_gbs
  }

  node_metadata = {
    user_data = local.node_cloud_init
  }

  node_config_details {
    size    = var.worker_pool.size
    nsg_ids = [oci_core_network_security_group.nodes.id]

    dynamic "placement_configs" {
      for_each = local.availability_domains
      content {
        availability_domain = placement_configs.value.name
        subnet_id           = oci_core_subnet.nodes.id
      }
    }

    node_pool_pod_network_option_details {
      cni_type          = "OCI_VCN_IP_NATIVE"
      pod_subnet_ids    = [oci_core_subnet.pods.id]
      max_pods_per_node = var.max_pods_per_node
      pod_nsg_ids       = [oci_core_network_security_group.pods.id]
    }
  }

  # The rules are separate resources, so without this a destroy removes them
  # while in-cluster resources still need the API and the nodes.
  depends_on = [
    oci_core_network_security_group_security_rule.api_ingress_clients,
    oci_core_network_security_group_security_rule.api_ingress,
    oci_core_network_security_group_security_rule.api_ingress_icmp,
    oci_core_network_security_group_security_rule.api_egress_cluster,
    oci_core_network_security_group_security_rule.api_egress_oci,
    oci_core_network_security_group_security_rule.nodes_ingress_intra,
    oci_core_network_security_group_security_rule.nodes_ingress_icmp,
    oci_core_network_security_group_security_rule.nodes_egress_all,
    oci_core_network_security_group_security_rule.pods_ingress,
    oci_core_network_security_group_security_rule.pods_egress_all,
  ]
}

data "oci_containerengine_cluster_kube_config" "this" {
  cluster_id    = oci_containerengine_cluster.this.id
  token_version = "2.0.0"
}

locals {
  kubeconfig = yamldecode(data.oci_containerengine_cluster_kube_config.this.content)
}
