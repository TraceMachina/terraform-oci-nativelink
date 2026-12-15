provider "oci" {
  region = var.region

  # The provider defaults to API-key auth and won't pick up a CLI session token
  # on its own: a browser login (`oci session authenticate`) needs
  # auth = "SecurityToken" and the profile the session created.
  auth                = var.oci_auth
  config_file_profile = var.oci_config_profile
}

# OKE issues short-lived tokens through `oci ce cluster generate-token`, so no
# kubeconfig is read. Needs the OCI CLI, signed in the same way as the provider.
locals {
  oci_cli_auth = {
    SecurityToken     = ["--auth", "security_token", "--profile", var.oci_config_profile]
    ApiKey            = ["--profile", var.oci_config_profile]
    InstancePrincipal = ["--auth", "instance_principal"]
    ResourcePrincipal = ["--auth", "resource_principal"]
  }

  kube_exec = {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "oci"
    args = concat(
      ["ce", "cluster", "generate-token", "--cluster-id", module.nativelink.cluster_id, "--region", var.region],
      local.oci_cli_auth[var.oci_auth],
    )
  }
}

provider "kubernetes" {
  host                   = module.nativelink.cluster_endpoint
  cluster_ca_certificate = base64decode(module.nativelink.cluster_certificate_authority_data)

  exec {
    api_version = local.kube_exec.api_version
    command     = local.kube_exec.command
    args        = local.kube_exec.args
  }
}

provider "helm" {
  kubernetes {
    host                   = module.nativelink.cluster_endpoint
    cluster_ca_certificate = base64decode(module.nativelink.cluster_certificate_authority_data)

    exec {
      api_version = local.kube_exec.api_version
      command     = local.kube_exec.command
      args        = local.kube_exec.args
    }
  }
}
