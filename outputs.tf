output "cluster_id" {
  description = "OCID of the OKE cluster."
  value       = oci_containerengine_cluster.this.id
}

output "cluster_endpoint" {
  description = "Kubernetes API endpoint, for the kubernetes and helm providers."
  value       = local.kubeconfig["clusters"][0]["cluster"]["server"]

  precondition {
    condition = length(var.api_allowed_cidrs) > 0 || !(
      var.api_endpoint_is_public
      || var.cas_load_balancer != "none"
      || (local.is_full && var.ui_load_balancer != "none")
      || var.cluster_addons.ingress_nginx
    )
    error_message = "Set api_allowed_cidrs to the ranges that may reach the Kubernetes API and the CAS, UI and ingress load balancers, e.g. your office or VPN egress. With it empty, nothing outside the cluster can reach them. [\"0.0.0.0/0\"] opens them to the internet."
  }

  precondition {
    condition     = !local.acme_requested || var.ingress_load_balancer == "public"
    error_message = "ingress_acme_email needs ingress_load_balancer = \"public\": Let's Encrypt has to reach the ingress on port 80."
  }
}

output "cluster_certificate_authority_data" {
  description = "Base64-encoded cluster CA certificate, for the kubernetes and helm providers."
  value       = local.kubeconfig["clusters"][0]["cluster"]["certificate-authority-data"]
}

output "kubeconfig_command" {
  description = "Merge credentials for this OKE cluster into ~/.kube/config (--file picks another file). Add --profile and --auth to use a profile other than DEFAULT; --with-auth-context writes them into the kubeconfig too."
  value = join(" ", [
    "oci ce cluster create-kubeconfig",
    "--cluster-id ${oci_containerengine_cluster.this.id}",
    "--region ${var.region}",
    "--token-version 2.0.0",
    "--kube-endpoint ${var.api_endpoint_is_public ? "PUBLIC_ENDPOINT" : "PRIVATE_ENDPOINT"}",
    "--with-auth-context",
  ])
}

output "vcn_id" {
  description = "OCID of the VCN."
  value       = oci_core_vcn.this.id
}

output "pod_subnet_cidr" {
  description = "Pod CIDR. Under VCN-native networking this — not the node CIDR — is the source address of traffic from NativeLink pods, so it is what any non-OKE VM's security rules must allow."
  value       = var.pod_subnet_cidr
}

output "node_subnet_cidr" {
  description = "Worker node CIDR."
  value       = var.node_subnet_cidr
}

output "nativelink_client_access_nsg_id" {
  description = <<-EOT
    NSG to attach to the VNICs of non-OKE VMs you want NativeLink pods to reach.
    It already permits ingress from the pod and node subnets on
    reachable_vm_ports.

    Attach it to an existing instance with:
      oci compute instance list-vnics --instance-id <ocid>
      oci network vnic update --vnic-id <vnic-ocid> --nsg-ids '["<this-ocid>"]'
  EOT
  value       = oci_core_network_security_group.client_access.id
}

output "cas_endpoint_command" {
  description = "Resolve the CAS address once the load balancer has provisioned."
  value       = var.cas_load_balancer == "none" ? "kubectl -n ${var.kubernetes_namespace} port-forward svc/${local.cas_service_name} 50051:50051" : "kubectl -n ${var.kubernetes_namespace} get svc ${local.cas_lb_service_name} -o jsonpath='{.status.loadBalancer.ingress[0].ip}'"
}

output "bazel_flags" {
  description = "Flags pointing Bazel at this deployment. Substitute the CAS load balancer address for CAS_IP (and the UI's for UI_IP in tier \"full\"). In tier \"full\" with worker_mode = \"provisioner\" every action must name a container-image: the worker provisioner launches that image, and an action without one is never run."
  value = local.is_full ? join(" ", [
    "--remote_cache=grpc://CAS_IP:50051",
    "--remote_executor=grpc://CAS_IP:50051",
    "--remote_instance_name=main",
    "--bes_backend=grpc://CAS_IP:50081",
    "--bes_results_url=http://UI_IP/a/onprem/build",
    # Workers take their image from each action; with none, nothing runs it.
    "--remote_default_exec_properties=container-image=${var.worker_image}",
    ]) : join(" ", [
    "--remote_cache=grpc://CAS_IP:50051",
    "--remote_executor=grpc://CAS_IP:50051",
    "--remote_instance_name=main",
  ])
}

output "object_storage_bucket" {
  description = "Bucket backing the CAS, and the S3-compatibility endpoint NativeLink derives for it."
  value = local.is_full ? {
    namespace = data.oci_objectstorage_namespace.this.namespace
    bucket    = local.bucket_name
    endpoint  = "https://${data.oci_objectstorage_namespace.this.namespace}.compat.objectstorage.${var.region}.oci.customer-oci.com"
  } : null
}

output "ui_endpoint_command" {
  description = "Resolve the Web UI address (tier \"full\")."
  value       = local.is_full ? (var.ui_load_balancer == "none" ? "kubectl -n ${var.kubernetes_namespace} port-forward svc/${local.chart_fullname}-ui-onprem 8080:80" : "kubectl -n ${var.kubernetes_namespace} get svc ${local.chart_fullname}-ui-onprem -o jsonpath='{.status.loadBalancer.ingress[0].ip}'") : null
}

output "buck2_client_config" {
  description = <<-EOT
    The [buck2_re_client] block for buck2-test/.buckconfig. Substitute the CAS
    load balancer address for CAS_IP — resolve it with cas_endpoint_command.

    The chart registers each CAS service twice, under instance_name "main" and
    under "", so leaving instance_name empty is correct and matches what Buck2
    sends by default.
  EOT
  value       = <<-EOT
    [buck2_re_client]
    engine_address       = grpc://CAS_IP:50051
    action_cache_address = grpc://CAS_IP:50051
    cas_address          = grpc://CAS_IP:50051
    instance_name        =
    tls                  = false
    cas_ttl_secs         = 604800
  EOT
}

output "buck2_container_image" {
  description = <<-EOT
    The value buck2-test/platforms/defs.bzl must carry as container_image.

    The worker advertises the platform property `container-image` with the value
    of worker_image UNCHANGED, and the scheduler compares the action's property
    against it byte for byte. So this is worker_image verbatim — no "docker://"
    scheme, no normalisation. A mismatch is not an error: the action queues
    forever with no worker selected and nothing logged on either side.
  EOT
  value       = var.worker_image
}

output "feature_summary" {
  description = "Which optional features this deployment actually turned on, after the mutual exclusions were resolved."
  value = {
    tier               = var.tier
    worker_mode        = local.is_full ? var.worker_mode : "static"
    provisioner_mode   = local.is_full && var.worker_mode == "provisioner" ? var.provisioner_mode : "n/a"
    monitoring         = local.is_full ? var.features.monitoring : false
    dedup              = local.is_full ? var.features.dedup : false
    hints              = local.is_full ? var.features.hints : false
    bbbrowser          = local.is_full ? var.features.bbbrowser : false
    cas_hpa            = local.is_full ? var.features.cas_hpa : false
    cas_filesystem_pvc = local.is_full ? local.cas_pvc_enabled : true
    worker_hpa         = local.is_full ? local.worker_hpa_enabled : false
    persistent_workers = local.is_full ? local.persistent_workers_enabled : false
    ingress            = local.is_full ? local.ingress_enabled : false
    # Derived from the sensitive oauth2 variable, but is only ever a boolean.
    oauth2             = local.is_full ? nonsensitive(local.oauth2_enabled) : false
    max_action_timeout = var.max_action_timeout
  }
}

output "kubernetes_namespace" {
  description = "Namespace the release is installed into. Read by scripts/configure-buck2.sh."
  value       = var.kubernetes_namespace
}
