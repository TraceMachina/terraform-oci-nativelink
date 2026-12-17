# Tier "full": everything in "mvp", plus the Web UI, self-service API, BEP ETL,
# Redis, Postgres and MongoDB, and OCI Object Storage as the CAS backend.
#
# The chart's bundled CA certificates are Amazon roots only, and OCI Object
# Storage presents a DigiCert chain, so fetch a full bundle before applying:
#   curl -fsSL https://curl.se/ca/cacert.pem -o ca-certificates.crt

module "nativelink" {
  source  = "TraceMachina/nativelink/oci"
  version = "~> 0.1"

  tenancy_ocid      = var.tenancy_ocid
  compartment_ocid  = var.compartment_ocid
  region            = var.region
  tier              = "full"
  api_allowed_cidrs = var.api_allowed_cidrs

  nativelink_license_token = var.nativelink_license_token
  ca_bundle_file           = "ca-certificates.crt"

  # Must be a user: Customer Secret Keys, the S3-compatible key pair the CAS
  # uses, can only be issued to users.
  object_storage_user_ocid = var.object_storage_user_ocid
  bucket_name              = "nativelink-cas"

  # Room for Redis, Postgres, MongoDB, the UI, API and ETL. Two nodes let the
  # Redis replicas spread out.
  system_pool = {
    shape           = "VM.Standard.E4.Flex"
    ocpus           = 4 # 8 vCPUs
    memory_in_gbs   = 64
    size            = 2
    boot_volume_gbs = 150
  }

  worker_pool = {
    shape           = "VM.Standard.E4.Flex"
    ocpus           = 4
    memory_in_gbs   = 32
    size            = 2
    boot_volume_gbs = 200
  }

  worker_image = "docker.io/buildpack-deps:bookworm"

  cas_load_balancer = "internal"
  # The UI has no login of its own unless OAuth2 is configured: keep it
  # internal, or put an identity proxy in front.
  ui_load_balancer = "internal"
}
