# Tier "full" sized for a real fleet, with the worker provisioner, monitoring
# and ingress. Two pools on VM.Standard.E5.Flex add up to 24 OCPUs: check the
# tenancy's compute limits and live capacity for the shape first.
#
#   oci limits value list --compartment-id <tenancy> --service-name compute \
#     --query "data[?name=='standard-e5-core-count']"
#
# On a trial (non pay-as-you-go) account, OCI reports the account limit as
# OUT_OF_HOST_CAPACITY in a capacity report and as LimitExceeded at launch.
#
# Fetch a full CA bundle before applying (see examples/full):
#   curl -fsSL https://curl.se/ca/cacert.pem -o ca-certificates.crt

module "nativelink" {
  source  = "TraceMachina/nativelink/oci"
  version = "~> 0.1"

  tenancy_ocid      = var.tenancy_ocid
  compartment_ocid  = var.compartment_ocid
  region            = var.region
  tier              = "full"
  name_prefix       = "nativelink"
  api_allowed_cidrs = var.api_allowed_cidrs

  # Tier "full" needs the token even with a local chart: it is also the pull
  # credential for the license-gated images.
  nativelink_license_token = var.nativelink_license_token
  ca_bundle_file           = "ca-certificates.crt"
  object_storage_user_ocid = var.object_storage_user_ocid

  # E5.Flex is AMD x86_64. Arm shapes would sit empty: the chart pins
  # kubernetes.io/arch: amd64.
  system_pool = {
    shape           = "VM.Standard.E5.Flex"
    ocpus           = 4
    memory_in_gbs   = 48
    size            = 3
    boot_volume_gbs = 100
  }

  worker_pool = {
    shape           = "VM.Standard.E5.Flex"
    ocpus           = 6
    memory_in_gbs   = 48
    size            = 2
    boot_volume_gbs = 200
  }

  worker_image = "docker.io/buildpack-deps:bookworm"

  # Each worker pod takes most of a node, so two nodes hold two at a time. The
  # headroom lets the provisioner queue replacements while a node cycles.
  worker_mode      = "provisioner"
  provisioner_mode = "active"
  provisioner_workers = {
    min = 0
    max = 4
  }

  # The only cap on action runtime when the client sends no per-action timeout.
  max_action_timeout = 3600

  features = {
    monitoring         = true
    dedup              = true
    hints              = true
    hints_sync         = true
    bbbrowser          = true
    cas_hpa            = true
    worker_hpa         = false
    persistent_workers = true
    ingress            = true
  }

  # Empty derives cas., bes. and ui. hostnames from the ingress load balancer's
  # address through sslip.io, with no DNS of your own. With ingress_acme_email
  # set, cert-manager issues Let's Encrypt certificates for them.
  ingress_domain          = ""
  ingress_tls_secret_name = "nativelink-ingress-tls"
  ingress_acme_email      = ""

  # Public load balancers, still limited to api_allowed_cidrs.
  cas_load_balancer     = "public"
  ui_load_balancer      = "public"
  ingress_load_balancer = "public"

  # The CAS HPA puts the CAS filesystem tier on an emptyDir of this size. Two
  # CAS replicas can share a node, so twice this must fit its boot volume.
  cas_local_cache_gbs = 20
  cas_replicas        = 2
  cas_max_replicas    = 4
}
