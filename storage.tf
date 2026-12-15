# ─────────────────────────────────────────────────────────────────────────────
# OCI Object Storage as the durable CAS backend (tier = "full").
#
# NativeLink v1.6.7 — the appVersion of chart 1.2.1 — ships a first-class OCI
# Object Storage backend (`nativelink-store/src/oci_store.rs`, wired into
# default_store_factory). It talks to the S3-compatibility endpoint
#
#   https://{namespace}.compat.objectstorage.{region}.oci.customer-oci.com
#
# in path style, signing with SigV4 using a Customer Secret Key.
#
# Chart 1.2.1 renders it natively: values/tier-full.yaml.tftpl sets
# cas.cloudProvider "oci" with cas.oci.{namespace,region,bucket,storeNumShards,
# credentialsSecret} from the resources below. (1.2.0 needed a post-renderer.)
# ─────────────────────────────────────────────────────────────────────────────

locals {
  is_full     = var.tier == "full"
  bucket_name = var.bucket_name != "" ? var.bucket_name : "${var.name_prefix}-cas"
}

data "oci_objectstorage_namespace" "this" {
  compartment_id = var.compartment_ocid
}

resource "oci_objectstorage_bucket" "cas" {
  count = local.is_full ? 1 : 0

  compartment_id = var.compartment_ocid
  namespace      = data.oci_objectstorage_namespace.this.namespace
  name           = local.bucket_name
  access_type    = "NoPublicAccess"
  storage_tier   = "Standard"
  versioning     = "Disabled"
  freeform_tags  = var.freeform_tags

  lifecycle {
    precondition {
      condition     = var.object_storage_user_ocid != ""
      error_message = "tier = \"full\" needs object_storage_user_ocid: an IAM user to mint a Customer Secret Key for. Instance and workload principals cannot hold Customer Secret Keys, which are what the S3-compatibility API requires."
    }
  }
}

# The S3-compatible Access Key / Secret Key pair. `key` is returned exactly once,
# at creation, and lands in Terraform state — keep state in an encrypted backend.
resource "oci_identity_customer_secret_key" "cas" {
  count = local.is_full ? 1 : 0

  display_name = "${var.name_prefix}-cas-s3"
  user_id      = var.object_storage_user_ocid
}
