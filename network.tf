# ─────────────────────────────────────────────────────────────────────────────
# VCN and gateways
# ─────────────────────────────────────────────────────────────────────────────

resource "oci_core_vcn" "this" {
  compartment_id = var.compartment_ocid
  cidr_blocks    = [var.vcn_cidr]
  display_name   = "${var.name_prefix}-vcn"
  dns_label      = replace(var.name_prefix, "-", "")
  freeform_tags  = var.freeform_tags
}

resource "oci_core_internet_gateway" "this" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.this.id
  display_name   = "${var.name_prefix}-igw"
  enabled        = true
  freeform_tags  = var.freeform_tags
}

resource "oci_core_nat_gateway" "this" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.this.id
  display_name   = "${var.name_prefix}-nat"
  freeform_tags  = var.freeform_tags
}

# The service gateway keeps traffic to OCI services (Object Storage included)
# on the Oracle backbone instead of egressing through the NAT gateway.
data "oci_core_services" "all" {
  filter {
    name   = "name"
    values = ["All .* Services In Oracle Services Network"]
    regex  = true
  }
}

resource "oci_core_service_gateway" "this" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.this.id
  display_name   = "${var.name_prefix}-sgw"
  freeform_tags  = var.freeform_tags

  services {
    service_id = data.oci_core_services.all.services[0]["id"]
  }
}

# ─────────────────────────────────────────────────────────────────────────────
# Route tables
# ─────────────────────────────────────────────────────────────────────────────

locals {
  # Routes toward machines outside this VCN. Only emitted when a DRG is supplied:
  # targets inside this same VCN are already reachable over the implicit local
  # route, and adding an explicit rule for them would be rejected.
  drg_routes = var.peer_drg_ocid == "" ? [] : var.reachable_vm_cidrs
}

resource "oci_core_route_table" "public" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.this.id
  display_name   = "${var.name_prefix}-rt-public"
  freeform_tags  = var.freeform_tags

  route_rules {
    destination       = "0.0.0.0/0"
    destination_type  = "CIDR_BLOCK"
    network_entity_id = oci_core_internet_gateway.this.id
  }

  dynamic "route_rules" {
    for_each = local.drg_routes
    content {
      destination       = route_rules.value
      destination_type  = "CIDR_BLOCK"
      network_entity_id = var.peer_drg_ocid
    }
  }
}

resource "oci_core_route_table" "private" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.this.id
  display_name   = "${var.name_prefix}-rt-private"
  freeform_tags  = var.freeform_tags

  route_rules {
    destination       = "0.0.0.0/0"
    destination_type  = "CIDR_BLOCK"
    network_entity_id = oci_core_nat_gateway.this.id
  }

  route_rules {
    destination       = data.oci_core_services.all.services[0]["cidr_block"]
    destination_type  = "SERVICE_CIDR_BLOCK"
    network_entity_id = oci_core_service_gateway.this.id
  }

  # Reaching VMs in a peered VCN or on-prem. More specific than 0.0.0.0/0, so
  # these win over the NAT default.
  dynamic "route_rules" {
    for_each = local.drg_routes
    content {
      destination       = route_rules.value
      destination_type  = "CIDR_BLOCK"
      network_entity_id = var.peer_drg_ocid
    }
  }
}

# ─────────────────────────────────────────────────────────────────────────────
# Subnets
#
# Security is expressed with NSGs rather than security lists: the pod subnet and
# node subnet carry different rules, and NSGs attach per-VNIC, which is what OKE
# actually wants for VCN-native pod networking.
# ─────────────────────────────────────────────────────────────────────────────

resource "oci_core_subnet" "api" {
  compartment_id             = var.compartment_ocid
  vcn_id                     = oci_core_vcn.this.id
  cidr_block                 = var.api_subnet_cidr
  display_name               = "${var.name_prefix}-subnet-api"
  dns_label                  = "api"
  prohibit_public_ip_on_vnic = !var.api_endpoint_is_public
  route_table_id             = var.api_endpoint_is_public ? oci_core_route_table.public.id : oci_core_route_table.private.id
  security_list_ids          = [oci_core_vcn.this.default_security_list_id]
  freeform_tags              = var.freeform_tags
}

resource "oci_core_subnet" "nodes" {
  compartment_id             = var.compartment_ocid
  vcn_id                     = oci_core_vcn.this.id
  cidr_block                 = var.node_subnet_cidr
  display_name               = "${var.name_prefix}-subnet-nodes"
  dns_label                  = "nodes"
  prohibit_public_ip_on_vnic = true
  route_table_id             = oci_core_route_table.private.id
  security_list_ids          = [oci_core_vcn.this.default_security_list_id]
  freeform_tags              = var.freeform_tags
}

# Must be private and regional for VCN-native pod networking.
resource "oci_core_subnet" "pods" {
  compartment_id             = var.compartment_ocid
  vcn_id                     = oci_core_vcn.this.id
  cidr_block                 = var.pod_subnet_cidr
  display_name               = "${var.name_prefix}-subnet-pods"
  dns_label                  = "pods"
  prohibit_public_ip_on_vnic = true
  route_table_id             = oci_core_route_table.private.id
  security_list_ids          = [oci_core_vcn.this.default_security_list_id]
  freeform_tags              = var.freeform_tags
}

resource "oci_core_subnet" "lb" {
  compartment_id             = var.compartment_ocid
  vcn_id                     = oci_core_vcn.this.id
  cidr_block                 = var.lb_subnet_cidr
  display_name               = "${var.name_prefix}-subnet-lb"
  dns_label                  = "lb"
  prohibit_public_ip_on_vnic = false
  route_table_id             = oci_core_route_table.public.id
  security_list_ids          = [oci_core_vcn.this.default_security_list_id]
  freeform_tags              = var.freeform_tags
}

# ─────────────────────────────────────────────────────────────────────────────
# Network security groups
# ─────────────────────────────────────────────────────────────────────────────

resource "oci_core_network_security_group" "api" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.this.id
  display_name   = "${var.name_prefix}-nsg-api"
  freeform_tags  = var.freeform_tags
}

resource "oci_core_network_security_group" "nodes" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.this.id
  display_name   = "${var.name_prefix}-nsg-nodes"
  freeform_tags  = var.freeform_tags
}

resource "oci_core_network_security_group" "pods" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.this.id
  display_name   = "${var.name_prefix}-nsg-pods"
  freeform_tags  = var.freeform_tags
}

resource "oci_core_network_security_group" "lb" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.this.id
  display_name   = "${var.name_prefix}-nsg-lb"
  freeform_tags  = var.freeform_tags
}

# The ingress controller's load balancer only. Kept apart from the lb NSG so
# the ACME rule (port 80 from anywhere) never reaches the CAS or UI balancers.
resource "oci_core_network_security_group" "ingress_lb" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.this.id
  display_name   = "${var.name_prefix}-nsg-ingress-lb"
  freeform_tags  = var.freeform_tags
}

# Attach this NSG to the VNICs of the non-OKE VMs you want NativeLink to reach.
# It accepts traffic from the pod and node subnets on reachable_vm_ports. Its
# OCID is a module output.
resource "oci_core_network_security_group" "client_access" {
  compartment_id = var.compartment_ocid
  vcn_id         = oci_core_vcn.this.id
  display_name   = "${var.name_prefix}-nsg-client-access"
  freeform_tags  = var.freeform_tags
}

# ── API endpoint rules ─────────────────────────────────────────────────────

resource "oci_core_network_security_group_security_rule" "api_ingress_clients" {
  for_each                  = toset(var.api_allowed_cidrs)
  network_security_group_id = oci_core_network_security_group.api.id
  direction                 = "INGRESS"
  protocol                  = "6" # TCP
  source                    = each.value
  source_type               = "CIDR_BLOCK"
  description               = "kubectl / Terraform to the Kubernetes API"

  tcp_options {
    destination_port_range {
      min = 6443
      max = 6443
    }
  }
}

resource "oci_core_network_security_group_security_rule" "api_ingress" {
  for_each = {
    nodes_6443  = { cidr = var.node_subnet_cidr, port = 6443, desc = "worker nodes to API server" }
    nodes_12250 = { cidr = var.node_subnet_cidr, port = 12250, desc = "worker nodes to control plane" }
    pods_6443   = { cidr = var.pod_subnet_cidr, port = 6443, desc = "pods to API server" }
    pods_12250  = { cidr = var.pod_subnet_cidr, port = 12250, desc = "pods to control plane" }
  }

  network_security_group_id = oci_core_network_security_group.api.id
  direction                 = "INGRESS"
  protocol                  = "6"
  source                    = each.value.cidr
  source_type               = "CIDR_BLOCK"
  description               = each.value.desc

  tcp_options {
    destination_port_range {
      min = each.value.port
      max = each.value.port
    }
  }
}

resource "oci_core_network_security_group_security_rule" "api_ingress_icmp" {
  network_security_group_id = oci_core_network_security_group.api.id
  direction                 = "INGRESS"
  protocol                  = "1" # ICMP
  source                    = var.vcn_cidr
  source_type               = "CIDR_BLOCK"
  description               = "path MTU discovery"

  icmp_options {
    type = 3
    code = 4
  }
}

resource "oci_core_network_security_group_security_rule" "api_egress_oci" {
  network_security_group_id = oci_core_network_security_group.api.id
  direction                 = "EGRESS"
  protocol                  = "6"
  destination               = data.oci_core_services.all.services[0]["cidr_block"]
  destination_type          = "SERVICE_CIDR_BLOCK"
  description               = "API endpoint to OKE control plane"
}

resource "oci_core_network_security_group_security_rule" "api_egress_cluster" {
  for_each = {
    nodes = var.node_subnet_cidr
    pods  = var.pod_subnet_cidr
  }

  network_security_group_id = oci_core_network_security_group.api.id
  direction                 = "EGRESS"
  protocol                  = "all"
  destination               = each.value
  destination_type          = "CIDR_BLOCK"
  description               = "API endpoint to ${each.key}"
}

# ── Worker node rules ──────────────────────────────────────────────────────

resource "oci_core_network_security_group_security_rule" "nodes_ingress_intra" {
  for_each = {
    nodes = var.node_subnet_cidr
    pods  = var.pod_subnet_cidr
    api   = var.api_subnet_cidr
  }

  network_security_group_id = oci_core_network_security_group.nodes.id
  direction                 = "INGRESS"
  protocol                  = "all"
  source                    = each.value
  source_type               = "CIDR_BLOCK"
  description               = "from ${each.key}"
}

resource "oci_core_network_security_group_security_rule" "nodes_ingress_lb" {
  for_each = {
    nodeport  = { min = 30000, max = 32767, desc = "NodePort range from load balancers" }
    kubeproxy = { min = 10256, max = 10256, desc = "kube-proxy health check from load balancers" }
  }

  network_security_group_id = oci_core_network_security_group.nodes.id
  direction                 = "INGRESS"
  protocol                  = "6"
  source                    = var.lb_subnet_cidr
  source_type               = "CIDR_BLOCK"
  description               = each.value.desc

  tcp_options {
    destination_port_range {
      min = each.value.min
      max = each.value.max
    }
  }
}

# The ingress controller's Service uses externalTrafficPolicy Local, so its
# NLB targets NodePorts on the nodes (health-checked on healthCheckNodePort)
# and, with is-preserve-source, delivers the client's own address rather than
# one from the load-balancer subnet. The rule above therefore never matches a
# real client, and the first hop is dropped before kube-proxy can forward it to
# the controller pod (whose own rule is pods_ingress_controller). Scoped to the
# client allowlist, the same boundary lb_ingress already enforces at the NLB.
resource "oci_core_network_security_group_security_rule" "nodes_ingress_clients" {
  for_each = toset(var.api_allowed_cidrs)

  network_security_group_id = oci_core_network_security_group.nodes.id
  direction                 = "INGRESS"
  protocol                  = "6"
  source                    = each.value
  source_type               = "CIDR_BLOCK"
  description               = "NodePort range from allowlisted clients (source-preserving NLB)"

  tcp_options {
    destination_port_range {
      min = 30000
      max = 32767
    }
  }
}

# Let's Encrypt answers the HTTP-01 challenge from addresses it deliberately
# does not publish, so port 80 cannot be narrowed to an allowlist while ACME is
# in use. Only port 80 opens, and only to the ingress controller: 443 and the
# gRPC ports stay on api_allowed_cidrs, and the controller serves nothing on 80
# but the challenge path and a redirect to https.
resource "oci_core_network_security_group_security_rule" "nodes_ingress_acme" {
  count = local.acme_requested ? 1 : 0

  network_security_group_id = oci_core_network_security_group.nodes.id
  direction                 = "INGRESS"
  protocol                  = "6"
  source                    = "0.0.0.0/0"
  source_type               = "CIDR_BLOCK"
  description               = "NodePort range for the ACME HTTP-01 challenge"

  tcp_options {
    destination_port_range {
      min = 30000
      max = 32767
    }
  }
}

resource "oci_core_network_security_group_security_rule" "pods_ingress_acme" {
  count = local.acme_requested ? 1 : 0

  network_security_group_id = oci_core_network_security_group.pods.id
  direction                 = "INGRESS"
  protocol                  = "6"
  source                    = "0.0.0.0/0"
  source_type               = "CIDR_BLOCK"
  description               = "ingress controller 80 for the ACME HTTP-01 challenge"

  tcp_options {
    destination_port_range {
      min = 80
      max = 80
    }
  }
}

resource "oci_core_network_security_group_security_rule" "ingress_lb_acme" {
  count = local.acme_requested ? 1 : 0

  network_security_group_id = oci_core_network_security_group.ingress_lb.id
  direction                 = "INGRESS"
  protocol                  = "6"
  source                    = "0.0.0.0/0"
  source_type               = "CIDR_BLOCK"
  description               = "HTTP / ACME HTTP-01 challenge"

  tcp_options {
    destination_port_range {
      min = 80
      max = 80
    }
  }
}

resource "oci_core_network_security_group_security_rule" "nodes_ingress_icmp" {
  network_security_group_id = oci_core_network_security_group.nodes.id
  direction                 = "INGRESS"
  protocol                  = "1"
  source                    = "0.0.0.0/0"
  source_type               = "CIDR_BLOCK"
  description               = "path MTU discovery"

  icmp_options {
    type = 3
    code = 4
  }
}

resource "oci_core_network_security_group_security_rule" "nodes_egress_all" {
  network_security_group_id = oci_core_network_security_group.nodes.id
  direction                 = "EGRESS"
  protocol                  = "all"
  destination               = "0.0.0.0/0"
  destination_type          = "CIDR_BLOCK"
  description               = "node egress: image pulls, OKE control plane, OCI services"
}

# ── Pod rules ──────────────────────────────────────────────────────────────

resource "oci_core_network_security_group_security_rule" "pods_ingress" {
  for_each = {
    pods  = var.pod_subnet_cidr
    nodes = var.node_subnet_cidr
    api   = var.api_subnet_cidr
  }

  network_security_group_id = oci_core_network_security_group.pods.id
  direction                 = "INGRESS"
  protocol                  = "all"
  source                    = each.value
  source_type               = "CIDR_BLOCK"
  description               = "from ${each.key}"
}

# The ingress controller listens on 80/443, below the 1024 floor of the rule
# that follows, and its NLB preserves the client address (addons.tf), so a
# request reaches the controller pod from the client's own IP rather than from
# the load-balancer subnet. Either alone drops it: without this rule every
# cas./bes./ui. ingress host times out from outside the VCN, and the NLB's own
# health checks to 80/443 fail too. Sources are the client allowlist (for the
# preserved addresses) plus the load-balancer subnet (for the health checks).
resource "oci_core_network_security_group_security_rule" "pods_ingress_controller" {
  for_each = {
    for pair in setproduct(concat(var.api_allowed_cidrs, [var.lb_subnet_cidr]), [80, 443]) :
    "${pair[0]}-${pair[1]}" => { cidr = pair[0], port = pair[1] }
  }

  network_security_group_id = oci_core_network_security_group.pods.id
  direction                 = "INGRESS"
  protocol                  = "6"
  source                    = each.value.cidr
  source_type               = "CIDR_BLOCK"
  description               = "ingress controller ${each.value.port}"

  tcp_options {
    destination_port_range {
      min = each.value.port
      max = each.value.port
    }
  }
}

# Bazel clients reach :50051 / :50081, and the UI its HTTP port, through load
# balancers whose backends are pod IPs.
resource "oci_core_network_security_group_security_rule" "pods_ingress_lb" {
  network_security_group_id = oci_core_network_security_group.pods.id
  direction                 = "INGRESS"
  protocol                  = "6"
  source                    = var.lb_subnet_cidr
  source_type               = "CIDR_BLOCK"
  description               = "load balancer to CAS/RBE/BEP and UI pods"

  tcp_options {
    destination_port_range {
      min = 1024
      max = 65535
    }
  }
}

resource "oci_core_network_security_group_security_rule" "pods_egress_all" {
  network_security_group_id = oci_core_network_security_group.pods.id
  direction                 = "EGRESS"
  protocol                  = "all"
  destination               = "0.0.0.0/0"
  destination_type          = "CIDR_BLOCK"
  description               = "pod egress: OCI Object Storage, registries, control plane"
}

# ── Reaching non-OKE VMs ───────────────────────────────────────────────────
#
# pods_egress_all above already permits this on the OKE side. These rules are
# the explicit, auditable statement of intent — and they are what you keep if you
# ever tighten pods_egress_all to something narrower than 0.0.0.0/0.

resource "oci_core_network_security_group_security_rule" "pods_egress_vms" {
  for_each = {
    for pair in setproduct(var.reachable_vm_cidrs, var.reachable_vm_ports) :
    "${pair[0]}-${pair[1].min}-${pair[1].max}" => { cidr = pair[0], ports = pair[1] }
  }

  network_security_group_id = oci_core_network_security_group.pods.id
  direction                 = "EGRESS"
  protocol                  = "6"
  destination               = each.value.cidr
  destination_type          = "CIDR_BLOCK"
  description               = "pods to non-OKE VM (${each.value.ports.description})"

  tcp_options {
    destination_port_range {
      min = each.value.ports.min
      max = each.value.ports.max
    }
  }
}

# The receiving side. Attach this NSG to the target VMs' VNICs.
#
# With VCN-native pod networking a pod keeps its own IP when it talks to a VM —
# there is no source NAT to the node address — so the source of this traffic is
# the POD subnet, not the node subnet. A rule written only for the node CIDR
# silently drops every pod-originated connection. Both are allowed here.
resource "oci_core_network_security_group_security_rule" "client_access_ingress" {
  for_each = {
    for pair in setproduct(["pods", "nodes"], var.reachable_vm_ports) :
    "${pair[0]}-${pair[1].min}-${pair[1].max}" => {
      cidr  = pair[0] == "pods" ? var.pod_subnet_cidr : var.node_subnet_cidr
      ports = pair[1]
    }
  }

  network_security_group_id = oci_core_network_security_group.client_access.id
  direction                 = "INGRESS"
  protocol                  = "6"
  source                    = each.value.cidr
  source_type               = "CIDR_BLOCK"
  description               = "NativeLink ${split("-", each.key)[0]} to this VM (${each.value.ports.description})"

  tcp_options {
    destination_port_range {
      min = each.value.ports.min
      max = each.value.ports.max
    }
  }
}

resource "oci_core_network_security_group_security_rule" "client_access_egress" {
  count = length(var.reachable_vm_ports) > 0 ? 1 : 0

  network_security_group_id = oci_core_network_security_group.client_access.id
  direction                 = "EGRESS"
  protocol                  = "all"
  destination               = var.vcn_cidr
  destination_type          = "CIDR_BLOCK"
  description               = "replies back into the NativeLink VCN"
}

# ── Load balancer rules ────────────────────────────────────────────────────

resource "oci_core_network_security_group_security_rule" "lb_ingress" {
  for_each = {
    for pair in setproduct(var.api_allowed_cidrs, [
      { port = 80, desc = "HTTP / UI" },
      { port = 443, desc = "HTTPS / UI" },
      { port = 50051, desc = "CAS gRPC" },
      { port = 50081, desc = "BEP gRPC" },
    ]) : "${pair[0]}-${pair[1].port}" => { cidr = pair[0], svc = pair[1] }
  }

  network_security_group_id = oci_core_network_security_group.lb.id
  direction                 = "INGRESS"
  protocol                  = "6"
  source                    = each.value.cidr
  source_type               = "CIDR_BLOCK"
  description               = each.value.svc.desc

  tcp_options {
    destination_port_range {
      min = each.value.svc.port
      max = each.value.svc.port
    }
  }
}

resource "oci_core_network_security_group_security_rule" "lb_egress" {
  for_each = {
    nodes = var.node_subnet_cidr
    pods  = var.pod_subnet_cidr
  }

  network_security_group_id = oci_core_network_security_group.lb.id
  direction                 = "EGRESS"
  protocol                  = "all"
  destination               = each.value
  destination_type          = "CIDR_BLOCK"
  description               = "load balancer to ${each.key}"
}

# ── Ingress load balancer rules ────────────────────────────────────────────

resource "oci_core_network_security_group_security_rule" "ingress_lb_ingress" {
  for_each = {
    for pair in setproduct(var.api_allowed_cidrs, [80, 443]) :
    "${pair[0]}-${pair[1]}" => { cidr = pair[0], port = pair[1] }
  }

  network_security_group_id = oci_core_network_security_group.ingress_lb.id
  direction                 = "INGRESS"
  protocol                  = "6"
  source                    = each.value.cidr
  source_type               = "CIDR_BLOCK"
  description               = "cas., bes. and ui. ingress hosts"

  tcp_options {
    destination_port_range {
      min = each.value.port
      max = each.value.port
    }
  }
}

resource "oci_core_network_security_group_security_rule" "ingress_lb_egress" {
  for_each = {
    nodes = var.node_subnet_cidr
    pods  = var.pod_subnet_cidr
  }

  network_security_group_id = oci_core_network_security_group.ingress_lb.id
  direction                 = "EGRESS"
  protocol                  = "all"
  destination               = each.value
  destination_type          = "CIDR_BLOCK"
  description               = "ingress load balancer to ${each.key}"
}
