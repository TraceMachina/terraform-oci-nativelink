output "kubeconfig_command" {
  description = "Writes a kubeconfig for the cluster."
  value       = module.nativelink.kubeconfig_command
}

output "cas_endpoint_command" {
  description = "Prints the CAS address once its load balancer is up."
  value       = module.nativelink.cas_endpoint_command
}

output "bazel_flags" {
  description = "Bazel flags for remote caching and execution."
  value       = module.nativelink.bazel_flags
}

output "feature_summary" {
  description = "What this deployment runs."
  value       = module.nativelink.feature_summary
}

output "ui_endpoint_command" {
  description = "Prints the Web UI address once its load balancer is up."
  value       = module.nativelink.ui_endpoint_command
}

output "object_storage_bucket" {
  description = "The CAS bucket and its S3-compatible endpoint."
  value       = module.nativelink.object_storage_bucket
}

output "kubernetes_namespace" {
  description = "Namespace the release is installed into. Read by scripts/configure-buck2.sh."
  value       = module.nativelink.kubernetes_namespace
}

output "buck2_container_image" {
  description = "The container_image value for buck2-test/platforms/defs.bzl."
  value       = module.nativelink.buck2_container_image
}
