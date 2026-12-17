# Tier "mvp": the CAS and RBE scheduler on one system node and two build
# workers, one per worker node, with the CAS on an OCI block volume. Every image
# this tier runs is public; the license token is still needed to pull the chart.

module "nativelink" {
  source  = "TraceMachina/nativelink/oci"
  version = "~> 0.1"

  tenancy_ocid      = var.tenancy_ocid
  compartment_ocid  = var.compartment_ocid
  region            = var.region
  tier              = "mvp"
  api_allowed_cidrs = var.api_allowed_cidrs

  nativelink_license_token = var.nativelink_license_token

  # E4.Flex is AMD x86_64. Don't use VM.Standard.A1.Flex (Ampere, arm64): the
  # published worker images are amd64 only.
  system_pool = {
    shape           = "VM.Standard.E4.Flex"
    ocpus           = 2
    memory_in_gbs   = 32
    size            = 1
    boot_volume_gbs = 100
  }

  worker_pool = {
    shape           = "VM.Standard.E4.Flex"
    ocpus           = 4 # 8 vCPUs
    memory_in_gbs   = 32
    size            = 2
    boot_volume_gbs = 200
  }

  # Replace with an image carrying your toolchain. It must match the
  # container-image property your build client sends, byte for byte.
  worker_image = "docker.io/buildpack-deps:bookworm"

  # Existing compute instances the pods need to reach. Same VCN needs no
  # gateway; a different VCN also needs peer_drg_ocid.
  reachable_vm_cidrs = []

  # Private NLB: a VCN address, still limited to api_allowed_cidrs.
  cas_load_balancer = "internal"
}
