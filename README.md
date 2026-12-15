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
- the NativeLink Enterprise Helm chart

## Usage

```hcl
module "nativelink" {
  source  = "TraceMachina/nativelink/oci"
  version = "~> 0.1"

  tenancy_ocid             = var.tenancy_ocid
  compartment_ocid         = var.compartment_ocid
  region                   = "us-ashburn-1"
  tier                     = "mvp"
  api_allowed_cidrs        = ["203.0.113.0/24"]
  nativelink_license_token = var.nativelink_license_token
}
```

The module doesn't configure providers. Configure `oci` for the same region,
and point `kubernetes` and `helm` at the cluster through the module's
`cluster_id`, `cluster_endpoint` and `cluster_certificate_authority_data`
outputs. The examples show the full setup, including session-token auth:

| Example                                      | What it deploys                                                                                         |
| -------------------------------------------- | ------------------------------------------------------------------------------------------------------- |
| [`examples/mvp`](examples/mvp)               | The cache and scheduler, plus two build workers. Every image it runs is public.                         |
| [`examples/full`](examples/full)             | Adds the Web UI, self-service API, build event processing, Redis, Postgres, MongoDB and Object Storage. |
| [`examples/production`](examples/production) | Tier `full` sized for a real fleet, with the worker provisioner, monitoring and ingress.                |

To run one:

```sh
cd examples/mvp
cp terraform.tfvars.example terraform.tfvars   # set OCIDs, region and CIDRs
export TF_VAR_nativelink_license_token="..."
oci session authenticate                       # or set oci_auth = "ApiKey"
terraform init
terraform apply
$(terraform output -raw kubeconfig_command)
../../scripts/verify-deployment.sh
```

## Requirements

- Terraform 1.5 or later, and the OCI CLI on the machine that runs it: OKE
  issues short-lived tokens, so the examples' `kubernetes` and `helm`
  providers authenticate with `oci ce cluster generate-token`.
- A NativeLink Enterprise license token. The chart at
  `oci://helm.nativelink.dev/nativelink` needs it at both tiers, and tier
  `full` also uses it to pull the license-gated images. To install a chart
  you've already pulled (for example, into an air-gapped network), set
  `chart_source` to its directory or `.tgz`.
- Tier `full` also needs `object_storage_user_ocid` and a full CA bundle in
  `ca_bundle_file` (see below).
- Written against chart **1.8.6** (NativeLink **v1.9.4**).

## Tiers

- **`mvp`:** the CAS and RBE scheduler, two build workers on two worker nodes,
  and the CAS on an OCI block volume.
- **`full`:** adds the Web UI, self-service API, BEP processing, Redis,
  Postgres and MongoDB, and Object Storage as the durable CAS.

## Good to know

**Object Storage is reached through its S3-compatible API.** The CAS signs with
a Customer Secret Key, which OCI issues only to users, hence
`object_storage_user_ocid`. Any build can read that key, so make it a dedicated
user with access to this bucket only. The chart's bundled CA certificates are
Amazon roots only and OCI presents a DigiCert chain, so tier `full` needs a
full bundle: `curl -fsSL https://curl.se/ca/cacert.pem -o ca-certificates.crt`.

**Pods use VCN addresses.** With VCN-native pod networking, pod traffic leaves
from the pod subnet, not the node subnet, so anything NativeLink must reach
should allow the `pod_subnet_cidr` output. To reach instances in another VCN,
set `reachable_vm_cidrs` and `peer_drg_ocid`.

**Use x86_64 shapes.** The published worker images are amd64 only, so Ampere
shapes such as `VM.Standard.A1.Flex` would sit empty.

**Check capacity first.** A trial account reports its limits as
`OUT_OF_HOST_CAPACITY` or `LimitExceeded`; see
[`examples/production`](examples/production/main.tf).

More: [`docs/CUSTOMIZING.md`](docs/CUSTOMIZING.md) covers every input, and
[`ORACLE_TERRAFORM_REFERENCE.md`](ORACLE_TERRAFORM_REFERENCE.md) the
architecture and troubleshooting. [`buck2-test/`](buck2-test/) is a small Buck2
project that drives a remote build through the deployment
([`docs/BUCK2.md`](docs/BUCK2.md), [`docs/BUCK2-CLIENT-SETUP.md`](docs/BUCK2-CLIENT-SETUP.md)).

## Contributing

This repository is a read-only mirror, published from NativeLink's own source
tree on each release. Pull requests here can't be merged, since the next sync
would overwrite them. To report a problem or suggest a change, open an issue.

## License

Apache 2.0. See [LICENSE](LICENSE). The NativeLink Enterprise chart and images
are licensed separately.
