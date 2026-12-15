variable "tenancy_ocid" {
  description = "OCID of the tenancy."
  type        = string
}

variable "compartment_ocid" {
  description = "OCID of the compartment for the VCN, cluster and bucket. A tenancy with no sub-compartments uses the tenancy OCID."
  type        = string
}

variable "region" {
  description = "OCI region, e.g. us-ashburn-1."
  type        = string
}

variable "oci_auth" {
  description = "How the oci provider and CLI sign in: SecurityToken (`oci session authenticate`), ApiKey, InstancePrincipal or ResourcePrincipal."
  type        = string
  default     = "SecurityToken"

  validation {
    condition     = contains(["SecurityToken", "ApiKey", "InstancePrincipal", "ResourcePrincipal"], var.oci_auth)
    error_message = "oci_auth must be one of SecurityToken, ApiKey, InstancePrincipal, ResourcePrincipal."
  }
}

variable "oci_config_profile" {
  description = "Profile in ~/.oci/config. Ignored for the principal modes."
  type        = string
  default     = "DEFAULT"
}

variable "api_allowed_cidrs" {
  description = "CIDRs allowed to reach the Kubernetes API and the CAS load balancer, e.g. your office or VPN egress."
  type        = list(string)
}

variable "nativelink_license_token" {
  description = "NativeLink Enterprise license token. Pass it through TF_VAR_nativelink_license_token."
  type        = string
  sensitive   = true
}

variable "object_storage_user_ocid" {
  description = "OCID of the user that owns the Customer Secret Key the CAS uses for Object Storage."
  type        = string
}
