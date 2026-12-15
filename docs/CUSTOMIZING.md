# Customizing the deployment

Everything the module builds is driven by its inputs. This page goes
through the inputs in the order you are likely to need them, says what each one
changes, and ends with the two escape hatches for anything the inputs do not
cover. The authoritative description of every variable, with its default, is
[`variables.tf`](../variables.tf).

Start from an example:

| Example               | What it builds                                                                                                                  |
| --------------------- | ------------------------------------------------------------------------------------------------------------------------------- |
| `examples/mvp`        | Cache and remote execution on a filesystem store, two static workers, public images only. The smallest thing that proves value. |
| `examples/full`       | Everything: object storage, Redis, Postgres, MongoDB, the web UI and API, BEP.                                                  |
| `examples/production` | The full tier sized for a real fleet, with the worker provisioner, and the capacity checks to run first.                        |

## 1. Tenancy and access

| Input                                        | Notes                                                                                                                                                                                                                                                                                                                        |
| -------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `tenancy_ocid`, `compartment_ocid`, `region` | Where everything lands. `region` must match the `oci` provider's and is also the SigV4 signing region for Object Storage. The module configures no providers: the examples set up `oci`, `kubernetes` and `helm`, including session-token auth.                                                                              |
| `api_allowed_cidrs`                          | Who may reach the Kubernetes API and the CAS, UI and ingress load balancers. Required, unless the API is private and all three are off; `["0.0.0.0/0"]` opens them to the internet. Your egress address: `curl -s https://checkip.amazonaws.com`.                                                                            |
| `nativelink_license_token`                   | Tier `"full"` only. It is the pull credential for the license-gated images (UI, API, ETL, provisioner, two CAS sidecars), not just for the chart artifact, so installing from a local chart path does not remove the need for it. Prefer `TF_VAR_nativelink_license_token` in the environment over writing it into the file. |
| `ca_bundle_file`                             | Tier `"full"` only. A full CA bundle (`curl -fsSL https://curl.se/ca/cacert.pem -o ca-certificates.crt`). The chart's bundled roots are Amazon-only and OCI Object Storage presents a DigiCert chain; without this, writes fail their TLS handshake, usually on the first large upload rather than at startup.               |
| `object_storage_user_ocid`                   | Tier `"full"` only. The IAM user that owns the Customer Secret Key the CAS uses for the bucket. Any build can read the key, so use a dedicated user with access to this bucket only.                                                                                                                                         |

## 2. Shape of the deployment

`tier` picks `"mvp"` or `"full"`. Within `"full"`, `features` turns individual
capabilities on and off so a failing deployment can be bisected without editing
templates:

| Feature              | What it adds                                                                                                                                                                                        | Depends on                                                |
| -------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------- |
| `monitoring`         | OTel collector, ServiceMonitors, PodMonitor, Redis exporter, Grafana dashboard                                                                                                                      | `cluster_addons.monitoring`                               |
| `dedup`              | Content-defined chunking for large blobs and the existence cache                                                                                                                                    | Object storage                                            |
| `hints`              | Origin events and historical resource hints                                                                                                                                                         |                                                           |
| `hints_sync`         | Hints refreshed from the on-prem API instead of values. Safe on a first install (the init container times out after 120 s); costs about two minutes of CAS start on a cluster with no build history | `hints`                                                   |
| `bbbrowser`          | Buildbarn browser for inspecting actions and outputs                                                                                                                                                |                                                           |
| `cas_hpa`            | Horizontal autoscaling for the CAS. Forces the CAS filesystem tier off, because a ReadWriteOnce block volume cannot back two replicas                                                               | Redis and object storage, `cluster_addons.metrics_server` |
| `worker_hpa`         | Horizontal autoscaling for static workers. Ignored under the provisioner                                                                                                                            | `worker_mode = "static"`                                  |
| `persistent_workers` | Declares Bazel's persistent-worker platform properties on the scheduler. Optional on NativeLink 1.6.6 and later; works with both worker modes                                                       |                                                           |
| `ingress`            | gRPC ingress for CAS and BES, HTTP ingress for the UI                                                                                                                                               | `cluster_addons.ingress_nginx`                            |

`worker_mode` is `"provisioner"` (the Rust worker provisioner creates and drains
worker pods from queue demand, scaling from zero) or `"static"` (a fixed
Deployment). Not both.

## 3. Nodes and sizing

`system_pool` and `worker_pool` set the shape, OCPU count, memory, node count
and boot volume of the two node pools. Keep them AMD or Intel x86_64
(`VM.Standard.E5.Flex`, `E4.Flex`): NativeLink's published images are amd64 and
the chart pins `kubernetes.io/arch: amd64`, so Ampere (`A1.Flex`) nodes sit
empty.

Pod sizing is derived from the node sizing in `nativelink.tf` so that exactly
one worker pod fits per worker node; you normally change the pools, not the pod
math. Two inputs adjust it directly:

| Input                                     | Effect                                                                                                                                                                                                                                                                        |
| ----------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `worker_replicas_per_node`                | Static mode: worker pods per worker node.                                                                                                                                                                                                                                     |
| `provisioner_workers.{min,max}`           | Provisioner mode: floor and ceiling of the pool. `max` above the node count lets the provisioner queue replacements during a node cycle, at the cost of a Pending pod while it waits. `min = 1` keeps one worker warm; see gotcha 10 in the reference for when you want that. |
| `cas_pvc_size_gbs`, `cas_local_cache_gbs` | The CAS filesystem tier: on a block volume when the HPA is off, on the node disk when it is on. The eviction budgets are derived from these so the tier can never oversubscribe its volume.                                                                                   |
| `cas_replicas`, `cas_max_replicas`        | CAS replica count and the HPA ceiling. Above 1 needs Redis and object storage.                                                                                                                                                                                                |
| `redis_replicas`, `redis_memory_gbs`      | Redis sizing; `maxmemory` tracks the memory request.                                                                                                                                                                                                                          |
| `max_action_timeout`                      | The only cap on action runtime when the client sends none (Buck2 does not). One value for every worker; see `docs/BUCK2.md`.                                                                                                                                                  |

## 4. Toolchain image

`worker_image` is the container every build action executes in. It must be
linux/amd64, contain your toolchain, and be **registry-qualified**
(`docker.io/...`, `ghcr.io/...`, your registry): OKE nodes run cri-o with
short-name enforcement, which refuses `buildpack-deps:bookworm` with an
`ImageInspectError` rather than resolving it. The same string is advertised as
the `container-image` platform property and compared byte for byte, so the
client must send exactly this value (see `docs/BUCK2.md`).

Under the provisioner the pool uses `imageFromDemand`: each action's own image
is launched, so a fleet can serve several toolchains at once.

## 5. Reaching the cluster

| Input                                 | Notes                                                                                                                                                                                                        |
| ------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `cas_load_balancer`                   | `"public"`, `"internal"` or `"none"`. The CAS gets an OCI **Network** Load Balancer: gRPC needs TCP pass-through, and the L7 balancer breaks HTTP/2.                                                         |
| `ui_load_balancer`                    | Same choice for the web UI, on a flexible L7 load balancer.                                                                                                                                                  |
| `ingress_load_balancer`               | `"internal"` or `"public"` for the ingress controller's network load balancer, which serves the `cas.`, `bes.` and `ui.` hosts.                                                                              |
| `ingress_domain`                      | With `features.ingress`, the base domain for `cas.`, `bes.` and `ui.` hosts. Empty derives names from the ingress controller's address via `sslip.io`, which needs no DNS record and is fine for evaluation. |
| `reachable_vm_cidrs`, `peer_drg_ocid` | Let pods reach compute instances elsewhere in the tenancy. Pods carry VCN addresses, so the _pod_ subnet is what a target's security rules must admit.                                                       |
| `oauth2`                              | Puts oauth2-proxy in front of the UI. Supply the whole triple (issuer, client id, client secret) or leave it off: half-configured, the proxy locks the dashboard rather than securing it.                    |

Session affinity on the CAS Service is deliberately never set: OCI's cloud
controller rejects a LoadBalancer with affinity and the Service never gets an
address. The consequence for resumable uploads is explained in the reference.

### Certificates for the ingress hosts

| Input                                         | Notes                                                                                                                                                                                                                                                                                                                                                               |
| --------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ingress_acme_email`                          | Installs cert-manager and issues Let's Encrypt certificates for the `cas.`, `bes.` and `ui.` hosts, renewed automatically. Opens port 80 to `0.0.0.0/0` for the HTTP-01 challenge, which cannot be narrowed because Let's Encrypt does not publish its validator addresses. Needs `ingress_load_balancer = "public"`. Everything else stays on `api_allowed_cidrs`. |
| `ingress_acme_staging`                        | Issues from Let's Encrypt's staging CA, which is not publicly trusted but has far looser rate limits. Use it while working out DNS and security rules.                                                                                                                                                                                                              |
| `ingress_tls_secret_name`                     | The Secret the ingress serves. With ACME the module names it and cert-manager fills it; without, name a Secret you or something like an internal cert-manager maintains.                                                                                                                                                                                            |
| `ingress_tls_cert_pem`, `ingress_tls_key_pem` | A certificate you already have. The module creates the Secret from them. Not used in ACME mode.                                                                                                                                                                                                                                                                     |

This matters beyond the browser warning: `buck2-report` verifies the chain
against each build machine's own trust store, so a publicly trusted certificate
is what lets an engineer report over `grpcs://` with nothing installed locally.

The UI is a second Ingress object and gets its own certificate. cert-manager
derives one Certificate per Ingress, so sharing one Secret between them leaves
whichever issued last covering only its own hosts.

## 6. Chart source and version

`chart_source` defaults to the published chart, `oci://helm.nativelink.dev/nativelink`,
with `chart_version` selecting the release. The chart artifact is license-gated,
so `nativelink_license_token` is required at both tiers when pulling from the
registry; Terraform authenticates the pull itself, and no `helm registry login`
is needed on the host. To install a chart you've already pulled (for example,
into an air-gapped network), point `chart_source` at its directory or `.tgz`.

The module is written against chart **1.8.6**. `nativelink_image_tag` should
stay empty, which uses the chart's appVersion (v1.9.4). `worker_init_tag` must
match that appVersion, so bump it whenever you change `chart_version`.

## 7. When the inputs are not enough

**`extra_values`** merges a YAML document over the values the module renders,
Helm-style (later wins), so any chart key can be set without touching the
templates:

```hcl
extra_values = <<-YAML
  cas:
    logLevel: debug
  workers:
    extraPlatformProperties:
      team: platform
YAML
```

Maps merge key by key. Lists (`workers.specs`, `workerProvisioner.pools`)
replace the whole list, so a list override must be complete. A key the chart
retired still fails the render; this cannot resurrect a removed setting.

**Editing `values/tier-*.yaml.tftpl`** is the second escape hatch, for changes
you want in every environment. The templates are plain Helm values with
Terraform interpolation; keep the comments, they record why each non-default
value is what it is. After editing, render and check before applying:

```sh
cd examples/full   # the configuration you deploy from, applied at least once
terraform plan -out=tfplan
terraform show -json tfplan | jq -r '.planned_values.root_module.child_modules[].resources[]
  | select(.address == "module.nativelink.helm_release.nativelink") | .values.values[0]' > values.yaml
helm template nativelink oci://helm.nativelink.dev/nativelink --version 1.8.6 -f values.yaml > /dev/null
rm tfplan values.yaml   # both hold the release's passwords
```

Run it after the first apply: before that, the generated passwords are unknown
and the plan has no values to show.

## 8. Checking the result

After `terraform apply`, run `scripts/verify-deployment.sh <namespace>` with
`KUBECONFIG` pointing at the cluster (the `kubeconfig_command` output prints how
to create one; add `--profile` and `--auth` to its `exec` block if you use a
session token). With `OCI_BUCKET` set, it also confirms that large blobs are
really reaching Object Storage, which is the failure that otherwise looks
healthy until the first big upload.

`scripts/configure-buck2.sh` points the `buck2-test/` project at the cluster's
CAS address and toolchain image, and `docs/BUCK2.md` explains what the client
has to get right.
