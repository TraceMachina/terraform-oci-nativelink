# NativeLink Enterprise on Oracle Cloud (OKE)

A Terraform module that runs [NativeLink](https://nativelink.com) Enterprise,
a remote build cache and remote execution service, on OCI Container Engine for
Kubernetes. It creates:

- a VCN with API, node, pod and load balancer subnets, gateways and network
  security groups
- an OKE cluster with a system node pool and a build-worker node pool, using
  VCN-native pod networking
- an Object Storage bucket for the cache, with a Customer Secret Key (tier
  `full`)
- metrics-server, ingress-nginx and kube-prometheus-stack with Grafana,
  in both tiers (`cluster_addons` turns them off)
- the NativeLink Enterprise Helm chart

## Before you start

- Terraform 1.5 or later.
- The OCI CLI, signed in to the tenancy. OKE issues short-lived tokens, so
  Terraform's `kubernetes` and `helm` providers get theirs from
  `oci ce cluster generate-token`. The usage below signs in through the
  browser:

  ```sh
  oci session authenticate --profile-name nativelink --region us-ashburn-1
  ```

  A session lasts an hour; `oci session refresh --profile nativelink` extends
  it, up to 24 hours. To use an API key instead, drop `auth` from the `oci`
  provider and `"--auth", "security_token"` from the token command, and name
  the API key's profile.

- `kubectl`, to check the deployment and reach it.
- A NativeLink Enterprise license token. Both tiers need it to pull the chart,
  and tier `full` also pulls license-gated images with it.
- Capacity for the nodes. The defaults use `VM.Standard.E5.Flex`; a trial
  account reports its limits as `OUT_OF_HOST_CAPACITY` or `LimitExceeded`.

## Usage

Simple usage is as follows. The
[examples](https://github.com/TraceMachina/terraform-oci-nativelink/tree/main/examples)
folder has more.

```hcl
# Without this, Terraform reads `provider "oci"` below as hashicorp/oci, and
# the module's oracle/oci provider falls back to the DEFAULT profile.
terraform {
  required_providers {
    oci = {
      source  = "oracle/oci"
      version = "~> 6.0"
    }
  }
}

# The kubernetes and helm providers must point at the cluster the module
# creates, like the following. Both get a token from the OCI CLI, signed in
# with `oci session authenticate --profile-name nativelink`.
locals {
  region      = "us-ashburn-1"
  oci_profile = "nativelink"
}

provider "oci" {
  region              = local.region
  auth                = "SecurityToken"
  config_file_profile = local.oci_profile
}

provider "kubernetes" {
  host                   = module.nativelink.cluster_endpoint
  cluster_ca_certificate = base64decode(module.nativelink.cluster_certificate_authority_data)

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "oci"
    args        = ["ce", "cluster", "generate-token", "--cluster-id", module.nativelink.cluster_id, "--region", local.region, "--auth", "security_token", "--profile", local.oci_profile]
  }
}

provider "helm" {
  kubernetes {
    host                   = module.nativelink.cluster_endpoint
    cluster_ca_certificate = base64decode(module.nativelink.cluster_certificate_authority_data)

    exec {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "oci"
      args        = ["ce", "cluster", "generate-token", "--cluster-id", module.nativelink.cluster_id, "--region", local.region, "--auth", "security_token", "--profile", local.oci_profile]
    }
  }
}

module "nativelink" {
  source  = "TraceMachina/nativelink/oci"
  version = "~> 0.1"

  tenancy_ocid             = "ocid1.tenancy.oc1..REPLACE"
  compartment_ocid         = "ocid1.compartment.oc1..REPLACE"
  region                   = local.region
  tier                     = "mvp"
  api_allowed_cidrs        = var.api_allowed_cidrs
  nativelink_license_token = var.nativelink_license_token
}

variable "api_allowed_cidrs" {
  description = "Public CIDRs that may reach the cluster API: your IP as a /32, or your office or VPN egress range."
  type        = list(string)
}

variable "nativelink_license_token" {
  sensitive = true
}
```

To read the module's outputs from the shell, as the steps below do, export the
ones you need from your configuration too:

```hcl
output "kubeconfig_command" { value = module.nativelink.kubeconfig_command }
output "cas_endpoint_command" { value = module.nativelink.cas_endpoint_command }
output "bazel_flags" { value = module.nativelink.bazel_flags }
output "ui_endpoint_command" { value = module.nativelink.ui_endpoint_command }
output "object_storage_bucket" { value = module.nativelink.object_storage_bucket }
```

Then deploy. The first apply takes about 20 minutes:

```sh
export TF_VAR_nativelink_license_token="..."
# Your public IPv4 address, which https://ipinfo.io/ip also shows in a browser.
# Use your office or VPN egress range instead if you have one.
export TF_VAR_api_allowed_cidrs="[\"$(curl -4 -s https://ipinfo.io/ip)/32\"]"
terraform init
terraform apply
```

If your network leaves through more than one public address, list each of
them, or use the egress range. When the cluster API refuses the address in
use, Helm waits up to 15 minutes and then fails with `Kubernetes cluster
unreachable`; add the address and run `terraform apply` again.

Check that everything came up:

```sh
$(terraform output -raw kubeconfig_command) --profile nativelink --auth security_token
bash .terraform/modules/nativelink/scripts/verify-deployment.sh
```

The first command merges the cluster into `~/.kube/config`, even with
`KUBECONFIG` set (add `--file <path>` for another file), and makes it the
current context. It writes `--profile` and `--auth` into the kubeconfig too;
leave them out to use an API key in `DEFAULT`. In tier `full`, pass the
bucket and profile to the script as well, so it checks that the cache is
being written:

```sh
OCI_BUCKET=$(terraform output -json object_storage_bucket | jq -r .bucket) \
  OCI_CLI_PROFILE=nativelink OCI_CLI_AUTH=security_token \
  bash .terraform/modules/nativelink/scripts/verify-deployment.sh
```

If `terraform apply` or `terraform destroy` stops on a Kubernetes API error,
such as `the server is currently unable to handle the request` or `context
deadline exceeded`, run it again: it carries on from where it stopped.

## Point a build at it

The CAS load balancer is internal by default. From a machine in the VCN, or
one routed into it, `terraform output -raw cas_endpoint_command` prints a
command that returns its address. From anywhere else, forward the port through
the Kubernetes API:

```sh
kubectl -n nativelink port-forward svc/nativelink-cas 50051:50051
```

Then run a build against it:

```sh
bazel build //... \
  --remote_executor=grpc://localhost:50051 \
  --remote_cache=grpc://localhost:50051 \
  --remote_instance_name=main
```

In tier `full`, also forward `50081:50081`, which carries build events, and
add `--bes_backend=grpc://localhost:50081` and the `container-image` flag from
`bazel_flags`. The worker provisioner starts the image each action names, so
an action without one never runs. Tier `mvp` has no build-events port, and
kubectl refuses the whole port-forward if you name it.

`terraform output bazel_flags` prints the same flags with `CAS_IP` in place of
the address. Workers run `worker_image`, `docker.io/buildpack-deps:bookworm`
unless you set it, so replace it with an image that carries your toolchain.

To reach the CAS without a port-forward, set `cas_load_balancer = "public"`.
It still accepts only `api_allowed_cidrs`.

## Tiers

- **`mvp`:** the CAS and RBE scheduler, two build workers on two worker nodes,
  and the CAS on an OCI block volume.
- **`full`:** adds the Web UI, self-service API, BEP processing, Redis,
  Postgres and MongoDB, the worker provisioner, and Object Storage as the
  durable CAS.

For tier `full`, set `tier = "full"`, name the user the Object Storage key is
issued to, and give the module a full CA bundle. The chart's own bundle holds
Amazon roots only, and Object Storage presents a DigiCert chain:

```sh
curl -fsSL https://curl.se/ca/cacert.pem -o ca-certificates.crt
```

```hcl
  tier                     = "full"
  object_storage_user_ocid = "ocid1.user.oc1..REPLACE"
  ca_bundle_file           = "${path.root}/ca-certificates.crt"
```

Its `bazel_flags` also send build events (`--bes_backend`), link results in
the UI (`UI_IP`, from `ui_endpoint_command`) and name the worker image each
action runs in (`container-image`).

To move an `mvp` install to `full`, make the changes above, then replace the Helm
release (`nativelink` is the module block's name in the Usage example):

```sh
terraform apply -replace=module.nativelink.helm_release.nativelink
```

A plain `terraform apply` fails with `PASSWORDS ERROR`: the chart's MongoDB
creates its password only on a first install, and moving to `full` adds it to a
release that already exists. The replace uninstalls the release and installs it
again, so builds stop for a few minutes, the CAS load balancer can get a new
address, and the `mvp` cache is lost. The cluster and its nodes stay.

The [examples](https://github.com/TraceMachina/terraform-oci-nativelink/tree/main/examples)
show the tiers with explicit node shapes:
[`mvp`](https://github.com/TraceMachina/terraform-oci-nativelink/tree/main/examples/mvp),
[`full`](https://github.com/TraceMachina/terraform-oci-nativelink/tree/main/examples/full), and
[`production`](https://github.com/TraceMachina/terraform-oci-nativelink/tree/main/examples/production),
tier `full` sized for a real fleet with monitoring and ingress.

## Good to know

**Object Storage is reached through its S3-compatible API.** The CAS signs with
a Customer Secret Key, which OCI issues only to users, hence
`object_storage_user_ocid`. Any build can read that key, so make it a dedicated
user with access to this bucket only. OCI allows two such keys per user.

**Pods use VCN addresses.** With VCN-native pod networking, pod traffic leaves
from the pod subnet, not the node subnet, so anything NativeLink must reach
should allow the `pod_subnet_cidr` output. To reach instances in another VCN,
set `reachable_vm_cidrs` and `peer_drg_ocid`.

**Load balancers follow `api_allowed_cidrs` even when internal.** Their
network security groups admit only those ranges, so with it empty nothing
outside the cluster reaches them.

**Use x86_64 shapes.** The published worker images are amd64 only, so Ampere
shapes such as `VM.Standard.A1.Flex` would sit empty.

**Chart source.** To install from a chart you've already downloaded, set
`chart_source` to its directory or `.tgz`. The module is written against chart
**1.10.2** (NativeLink **v1.10.2**); `chart_version` selects another.

More: [`docs/CUSTOMIZING.md`](https://github.com/TraceMachina/terraform-oci-nativelink/blob/main/docs/CUSTOMIZING.md)
covers every input, and
[`ORACLE_TERRAFORM_REFERENCE.md`](https://github.com/TraceMachina/terraform-oci-nativelink/blob/main/ORACLE_TERRAFORM_REFERENCE.md)
the architecture and troubleshooting.
[`docs/BUCK2.md`](https://github.com/TraceMachina/terraform-oci-nativelink/blob/main/docs/BUCK2.md)
covers pointing Buck2 at the deployment.

## Removing it

`terraform destroy` removes everything the module created. In tier `full`,
empty the bucket first: OCI does not delete a bucket that still holds objects.

```sh
oci os object bulk-delete --force --profile nativelink --auth security_token \
  --bucket-name "$(terraform output -json object_storage_bucket | jq -r .bucket)"
```

## Contributing

This repository is a read-only mirror, published from NativeLink's own source
tree on each release. Pull requests here can't be merged, since the next sync
would overwrite them. To report a problem or suggest a change, open an issue.

## License

Apache 2.0. See [LICENSE](https://github.com/TraceMachina/terraform-oci-nativelink/blob/main/LICENSE).
The NativeLink Enterprise chart and images are licensed separately.
