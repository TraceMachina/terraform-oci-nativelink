# NativeLink on Oracle Kubernetes Engine: reference

How this module runs the NativeLink Enterprise chart (`1.10.2`, NativeLink
`v1.10.2`) on OCI Container Engine for Kubernetes, with pods able to reach
ordinary compute instances elsewhere in the same tenancy. It builds two tiers
off one variable:

| Tier                    | `tier`   | What you get                                                                                                                                      |
| ----------------------- | -------- | ------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1 — minimum viable pool | `"mvp"`  | CAS + RBE scheduler, **two build workers on two worker nodes**, filesystem CAS on an OCI block volume. Every image it runs is public.             |
| 2 — scaled              | `"full"` | Tier 1 plus the on-prem **Web UI**, self-service API, BEP ETL, Redis / Postgres / MongoDB, and **OCI Object Storage** as the durable CAS backend. |

```sh
cd examples/mvp
cp terraform.tfvars.example terraform.tfvars   # edit OCIDs, region, CIDRs
export TF_VAR_nativelink_license_token="..."
terraform init
terraform apply
```

Switch to `examples/full` (which adds the three extra inputs) to scale up.

---

## Object Storage

NativeLink has a native OCI Object Storage backend. It derives the path-style S3-compatibility endpoint

```
https://{namespace}.compat.objectstorage.{region}.oci.customer-oci.com
```

and signs with SigV4 using a Customer Secret Key; with no key in the config it
falls back to the default AWS credential chain, which reads `AWS_ACCESS_KEY_ID`
and `AWS_SECRET_ACCESS_KEY`.

The chart exposes that as `cas.cloudProvider: "oci"` with
`cas.oci.namespace`, `cas.oci.region`, `cas.oci.bucket`, `cas.oci.storeNumShards`
and `cas.oci.credentialsSecret`. All three of namespace/region/bucket are
required and `checks.yaml` fails the render without them, because the endpoint
host is built from them and a missing one is an unresolvable address rather
than a permission error. The chart exports `OCI_NAMESPACE` / `OCI_REGION` /
`OCI_BUCKET` to the CAS and to every worker, static or provisioned, so the same
rendered store config resolves everywhere.

### How tier 2 uses it

`values/tier-full.yaml.tftpl` sets the five keys from Terraform: the namespace
from `data.oci_objectstorage_namespace`, the bucket from `storage.tf`, and the
credentials Secret from the Customer Secret Key Terraform creates for
`object_storage_user_ocid` (keys `access-key-id` / `secret-access-key`).
Provisioned workers additionally get a second Secret with the same values under
the variable names, attached through `podTemplates.build.envFrom`, because a
plain `env` map cannot carry a credential.

Two things still have to come from outside the chart: `ca_bundle_file`, because
the chart's bundled roots are Amazon-only and OCI presents a DigiCert chain (a
CAS with the wrong bundle looks healthy until the first blob above
`lowerStoreSizeThresholdBytes` fails its TLS handshake), and the IAM user that
owns the Customer Secret Key (gotcha 6).

> **If you would rather not use Object Storage**, tier 1's filesystem store on a
> block volume is fully stock. The tradeoff is a single CAS pod with no HA
> scale-out: the PVC is `ReadWriteOnce`. Multi-replica CAS genuinely requires an
> object store plus Redis.

---

## Reaching non-OKE VMs in the same tenancy

This requirement drives the single biggest architectural choice in the module:
the cluster uses **VCN-native pod networking** (`OCI_VCN_IP_NATIVE`), not the
flannel overlay.

|                                       | Flannel overlay             | VCN-native (used here)                  |
| ------------------------------------- | --------------------------- | --------------------------------------- |
| Pod address                           | Overlay-private             | Real VCN IP from a dedicated pod subnet |
| Leaving the cluster                   | Source-NAT'd to the node IP | **Keeps the pod IP**                    |
| Routable from other VMs / peered VCNs | No                          | Yes                                     |

The consequence that bites people: **the source address of traffic from a
NativeLink pod is the pod subnet CIDR, not the node subnet CIDR.** A security
rule on the target VM written only for the node CIDR silently drops every
pod-originated connection. The module's `client_access` NSG allows both.

### Wiring it up

```hcl
reachable_vm_cidrs = ["10.30.5.0/24"]
reachable_vm_ports = [
  { min = 22,   max = 22,   description = "SSH" },
  { min = 5432, max = 5432, description = "PostgreSQL" },
]
```

That opens egress from the pod and node subnets. The receiving side needs an
NSG too, which the module creates and exports:

```sh
terraform output nativelink_client_access_nsg_id

# attach it to an existing instance
oci compute instance list-vnics --instance-id <instance-ocid>
oci network vnic update --vnic-id <vnic-ocid> --nsg-ids '["<nsg-ocid>"]'
```

### Where the target VM lives

| Location                   | What's needed                                                                                                                                  |
| -------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------- |
| Same VCN, different subnet | Nothing extra — the implicit local route covers it. Just the NSG rules.                                                                        |
| Different VCN, same region | A Local Peering Gateway or a DRG. Set `peer_drg_ocid`; the module adds routes for `reachable_vm_cidrs` to the private and public route tables. |
| Different region           | Remote peering over a DRG. Same `peer_drg_ocid`.                                                                                               |
| On-prem                    | FastConnect or Site-to-Site VPN on a DRG. Same `peer_drg_ocid`.                                                                                |

In every non-local case the **peer side's** route table must also carry a route
back to `pod_subnet_cidr`, or you get one-way traffic. That side is outside this
module — it's usually someone else's VCN.

### Pod subnet sizing

Each node reserves `max_pods_per_node` addresses from the pod subnet whether or
not the pods exist, so size for peak pod slots, not running pods. The ceiling is
`MIN((VNICs - 1) × 31, 256)` for the shape. The default `/19` (8190 usable) is
comfortable; a `/24` would run out at eight nodes.

---

## OCI-specific gotchas

These are the things that make a chart tuned for EKS/AKS/GKE misbehave on OKE.
The module handles each; they're listed so the handling isn't mysterious.

### 1. Ampere shapes will never run a worker

`values.yaml` pins `kubernetes.io/arch: amd64` with the note that NativeLink's
public images aren't ARM64-compatible. `VM.Standard.A1.Flex` — the cheapest OCI
shape and the one in the Always Free tier — is Ampere/arm64. Worker pods
scheduled onto it stay `Pending` forever. Use `VM.Standard.E4.Flex` /
`E5.Flex` (AMD x86_64).

Also note **1 OCPU = 2 vCPUs** on those shapes. Kubernetes reports vCPUs, so a
4-OCPU node shows up as 8 CPUs — which is what the module's pod sizing assumes.

### 2. Block Volume has a 50 GB floor

`oci-bv` (the default OKE StorageClass, CSI provisioner
`blockvolume.csi.oraclecloud.com`) rounds any smaller request up. The chart's own
examples ask for 30Gi and quietly get 50Gi. Every PVC this module creates is
≥ 50Gi so the plan matches reality.

### 3. A bigger boot volume does not mean a bigger root filesystem

Setting `boot_volume_size_in_gbs` allocates the larger volume, but the Oracle
Linux image's root partition stays at 50 GB and the rest sits unallocated. The
kubelet then advertises ~38 GiB of ephemeral storage no matter what you paid
for, and worker pods requesting 20–30Gi go `Pending` or get evicted mid-build.

The node pools ship cloud-init that runs `oci-growfs -y` before the OKE join
script. This matters here specifically because NativeLink build trees are
`emptyDir` on the node root disk.

### 4. gRPC needs a Network Load Balancer, not the L7 one

The CAS speaks gRPC on `:50051`, the worker API on `:50052`, BEP on `:50081`.
The OCI L7 Load Balancer terminates and re-originates connections, which HTTP/2
does not survive. The module uses a **Network Load Balancer** (L4 passthrough)
via `oci.oraclecloud.com/load-balancer-type: "nlb"`. The UI, being plain HTTP,
uses the L7 balancer.

### 5. The bundled CA bundle can't validate OCI

The chart installs a `ca-certs` Secret containing **Amazon and Starfield roots
only**. OCI Object Storage presents a DigiCert chain, so with the stock bundle
every CAS write fails the TLS handshake with `UnknownIssuer` — and often not
until a large multipart upload begins, so a fresh install looks healthy right up
until it's used in anger. Tier 2 requires `ca_bundle_file`:

```sh
curl -fsSL https://curl.se/ca/cacert.pem -o ca-certificates.crt
```

### 6. Customer Secret Keys need a real IAM user

The S3-compatibility API authenticates with a Customer Secret Key, which can
only be issued to an IAM **user** — not an instance principal, dynamic group, or
workload identity. So unlike IRSA on EKS there is no keyless path here; a static
credential pair is the only option, and it lands in Terraform state. Keep state
in an encrypted backend. Grant the user only what it needs:

```
allow group <grp> to manage objects in compartment <c> where target.bucket.name='nativelink-cas'
allow group <grp> to read buckets in compartment <c> where target.bucket.name='nativelink-cas'
```

### 7. The CAS eviction budget oversubscribes its own volume

One PVC (`/tmp/nativelink/data`) backs the AC slow store and both CAS filesystem
tiers. The chart's defaults sum to ~251 GB against a default 60Gi volume —
roughly fourfold oversubscribed, so the disk fills instead of evicting. The
module derives all three budgets from `cas_pvc_size_gbs` to land around 70%.

### 8. Two Postgres names must not collide

`bepEtl.postgresSchema` has to be `nativelink` for a working dashboard (the
on-prem API reads `nativelink.build_data` hardcoded and doesn't honor
`BEP_SCHEMA`). But Postgres resolves unqualified names via `"$user", public`, so
a role _also_ named `nativelink` shadows `public.*` with the ETL's tables and
panics the self-service API's Atlas migration. The module uses the role `nlapp`.

---

## Architecture

```
                        ┌─────────────── VCN 10.20.0.0/16 ───────────────┐
                        │                                                 │
 Bazel client ──────────┼──▶ NLB (private) ──▶ CAS pod  :50051 CAS/AC     │
 (--remote_cache,       │    lb subnet         (system   :50052 worker API│
  --remote_executor,    │    10.20.2.0/24       pool)    :50081 BEP       │
  --bes_backend)        │                          │                      │
                        │                          ▼                      │
                        │                    scheduler ──▶ worker pods    │
                        │                                  (worker pool,  │
                        │                                   1 per node)   │
                        │                                                 │
                        │  pod subnet 10.20.32.0/19 — real VCN IPs        │
                        │        │                                        │
                        └────────┼────────────────────────────────────────┘
                                 │  pod IP preserved (no SNAT)
                                 ▼
                    other VMs in the tenancy  ◀── client_access NSG
                    (same VCN, or peered via DRG)
```

Tier 2 adds, on the system pool: Web UI → self-service API → Postgres/MongoDB,
and CAS → Redis (AC, scheduler state, BEP stream) → BEP ETL → Postgres, with
CAS blobs ≥ 4 MB going to the Object Storage bucket.

### Module layout

```
./
├── versions.tf     provider pins (helm 2.x — 3.x changed the block syntax)
├── variables.tf    all inputs
├── network.tf      VCN, 4 subnets, gateways, route tables, 6 NSGs
├── cluster.tf      OKE cluster + system/worker node pools, growfs cloud-init
├── storage.tf      bucket + Customer Secret Key (tier "full")
├── main.tf         sizing math, Secrets, helm_release
├── outputs.tf      endpoints, NSG OCID, Bazel flags
├── values/         tier-mvp / tier-full Helm values templates
└── examples/       root configurations, with the providers' OKE exec auth
```

---

## Tier 1: minimum viable pool

One system node runs the CAS and RBE scheduler. Two worker nodes each run one
NativeLink worker.

**Workers are pinned one per node by resource request, not by affinity** — the
chart exposes no per-spec `affinity`, so the module sizes each worker pod at 75%
of a node's vCPU (6 of 8) and 60% of its memory, which makes a second pod
unschedulable. Change `worker_pool` and the sizing follows; set
`worker_replicas_per_node` above 1 to deliberately stack them.

Rendered from `examples/mvp` (4-OCPU, 32 GB worker nodes):

|                 | Value                                                              |
| --------------- | ------------------------------------------------------------------ |
| Worker replicas | 2 (`worker_pool.size × worker_replicas_per_node`)                  |
| Per worker      | requests 6 CPU / 19Gi / 60Gi ephemeral; limits 7 CPU / 24Gi / 80Gi |
| Advertised      | `cpuCount: 6000`, `memoryKb: 19000000`, `ISA: x86-64`              |
| CAS             | 1 replica, `filesystem`, 200Gi `oci-bv` PVC                        |
| Exposure        | private NLB on `:50051`                                            |

Also set: `preferSpot: false` (the chart's default adds a nodeAffinity preference
for `eks.amazonaws.com/capacityType=SPOT`, a label no OKE node carries) and
`serviceAccount.annotations: {}` (the chart default carries an
`eks.amazonaws.com/role-arn` placeholder).

Point a build at it:

```sh
CAS=$(kubectl -n nativelink get svc nativelink-cas-lb \
        -o jsonpath='{.status.loadBalancer.ingress[0].ip}')

bazel build //... \
  --remote_cache=grpc://$CAS:50051 \
  --remote_executor=grpc://$CAS:50051 \
  --remote_instance_name=main
```

`--remote_instance_name=main` matters: the chart registers both `main` and the
empty instance name, but the platform properties your Bazel toolchain sends
(`container-image`, `cpu_count`, `memory_kb`, `OSFamily`, `ISA`) must match what
the workers advertise or actions queue forever without an error.

## Tier 2: UI and object storage

Adds the dashboard and swaps the CAS's durable tier to a bucket.

|                    | Value                                                             |
| ------------------ | ----------------------------------------------------------------- |
| CAS store          | `oci` provider, 10 shards under `cas/{0..9}/`, AC under `ac/`     |
| Redis              | 2 sentinel replicas, 6Gi each, **persistence on** (50Gi `oci-bv`) |
| Postgres / MongoDB | 50Gi `oci-bv` each                                                |
| Blob routing       | < 4 MB → Redis; ≥ 4 MB → Object Storage                           |
| UI                 | 2 replicas behind a private L7 load balancer                      |

Redis persistence is enabled here even though the chart defaults it off: Redis
holds the entire AC and every CAS blob under `lowerStoreSizeThresholdBytes`, so
a restart otherwise drops them along with any BEP events the ETL hasn't consumed.

Extra Bazel flag for build history to reach the dashboard:

```sh
  --bes_backend=grpc://$CAS:50081
```

The system pool must be bigger for tier 2 — Redis alone requests 12Gi across two
replicas. `examples/full` uses 2 × (4 OCPU / 64 GB); the single 32 GB system
node of `examples/mvp` will leave pods `Pending`.

---

## Verifying the deployment

Work through these in order after the first apply. Roughly the chart's
step-1-through-7 path, adapted to OKE.

```sh
kubectl -n nativelink get pods -o wide          # everything Running, and check
                                                # workers landed on distinct nodes

# 1. The CAS parsed its config and is serving. A config error crash-loops here,
#    which is where a wrong cas.oci.* value or CA bundle would surface.
kubectl -n nativelink logs deploy/nativelink-cas | head -50

# 2. The scheduler actually sees the workers. If this is empty, the platform
#    properties don't match and actions will queue silently.
kubectl -n nativelink logs deploy/nativelink-cas | grep -i "worker"

# 3. The root filesystem actually grew (gotcha 3).
kubectl get nodes -o json \
  | jq -r '.items[] | "\(.metadata.name) \(.status.allocatable["ephemeral-storage"])"'

# 4. The load balancer provisioned.
kubectl -n nativelink get svc nativelink-cas-lb
```

Tier 2 only:

```sh
# 5. Objects are actually landing in the bucket — this is the real proof the
#    oci store, the Customer Secret Key and the CA bundle work end to end.
oci os object list --bucket-name nativelink-cas --prefix cas/ --limit 5

# 6. BEP events reached Postgres after a build with --bes_backend.
kubectl -n nativelink exec -it nativelink-postgresql-0 -- \
  psql -U nlapp -d nativelink -c 'select count(*) from nativelink.build_data;'
```

### When it doesn't work

| Symptom                                                         | Cause                                                                                                                                                                                                                                                                                  |
| --------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| CAS crash-loops on startup with a config parse error            | The rendered config carries a field NativeLink rejects, usually from a `nativelink_image_tag` or `worker_init_tag` that doesn't match the chart's appVersion. Diff `kubectl get cm nativelink-cas-config -o yaml` against `helm template` of the same values, and leave the tag empty. |
| CAS healthy, every write fails `UnknownIssuer`                  | `ca_bundle_file` missing or not a full bundle (gotcha 5).                                                                                                                                                                                                                              |
| CAS healthy, writes fail `NoSuchBucket`                         | `cas.oci.bucket` or `cas.oci.namespace` does not name the bucket Terraform created; check `terraform output` against the CAS pod's `OCI_BUCKET` / `OCI_NAMESPACE` env.                                                                                                                 |
| Actions queue forever, no error                                 | Platform property mismatch. Compare the worker's advertised `container-image` / `cpu_count` / `memory_kb` against what your Bazel platform sends.                                                                                                                                      |
| Worker pods `Pending`                                           | Ampere nodes (gotcha 1), or ephemeral-storage requests exceeding an ungrown root filesystem (gotcha 3).                                                                                                                                                                                |
| Both workers on one node                                        | Worker pod requests too small relative to the node.                                                                                                                                                                                                                                    |
| Pods can't reach a tenancy VM                                   | Target's security rules allow the node CIDR but not the pod CIDR — that's the VCN-native SNAT difference. Check `terraform output pod_subnet_cidr`.                                                                                                                                    |
| Dashboard 500s, `relation nativelink.build_data does not exist` | `bepEtl.postgresSchema` isn't `nativelink` (gotcha 8).                                                                                                                                                                                                                                 |
| `bazel test` fails `OUT_OF_RANGE ... limit is 4194304 bytes`    | A test's stdout exceeded the gRPC message cap; both tiers set `maxDecodingMessageSize: 64mb`, so raise it further.                                                                                                                                                                     |

---

## Prerequisites

| Tool                   | Why                                                                                                                |
| ---------------------- | ------------------------------------------------------------------------------------------------------------------ |
| Terraform ≥ 1.5        | The module                                                                                                         |
| OCI CLI, authenticated | Both the `kubernetes` and `helm` providers shell out to `oci ce cluster generate-token` for OKE's short-lived auth |
| `kubectl` ≥ 1.27       | Verification                                                                                                       |

Tenancy-side, before the first apply:

1. A compartment, and IAM policy to manage VCNs, OKE clusters, instances,
   block volumes, load balancers and (tier 2) buckets in it.
2. Service limits for the shapes you chose — flex shape quota is per-shape and
   per-AD, and a fresh tenancy often has none for E5.
3. A NativeLink license token — see below.
4. Tier 2 only: an IAM user for the Customer Secret Key, and a CA bundle file.

### Where the chart comes from

`chart_source` defaults to `oci://helm.nativelink.dev/nativelink`, and
`chart_version` to `1.10.2`. Terraform authenticates that pull itself with
`nativelink_license_token`, so the Terraform host needs no prior
`helm registry login` and no local `helm` binary.

The token is therefore required at **both** tiers, which is worth stating
plainly because it cuts across the usual "tier 1 is free" intuition: the chart
_artifact_ is license-gated even though every _image_ tier 1 runs is public.
Only tier 2 additionally uses the token as an in-cluster image pull secret, for
the gated UI, self-service API and BEP ETL images.

To install a chart you've already pulled with your token, point `chart_source`
at it on the Terraform host — an unpacked directory or a packaged `.tgz`:

```hcl
chart_source = "/path/to/nativelink-1.10.2.tgz"
```

`chart_version` is ignored in that case, and the pull credentials are omitted.

---

## Cost and scaling notes

- `cluster_type` defaults to `ENHANCED_CLUSTER`, which bills a per-cluster hourly
  SKU. `BASIC_CLUSTER` carries no cluster charge and still supports VCN-native
  pod networking, which is all this module strictly needs.
- Tier 1's block volumes: 1 × 200Gi CAS + 50Gi Prometheus
  (`cluster_addons.monitoring`) + node boot volumes. Tier 2 adds 2 × 50Gi
  Redis + 50Gi Postgres + 50Gi MongoDB, and drops the CAS volume while
  `features.cas_hpa` is on.
- The worker pool is a fixed-size node pool. The chart also ships a queue-aware
  **worker provisioner** (`workers.workerProvisioner`) that scales worker pods
  from zero against the scheduler queue; it needs Redis, so it's a tier-2
  option. Pair it with the OCI cluster autoscaler to scale nodes underneath.
  Bazel persistent workers work under it: `cas.rbe.persistentWorkers.enabled`
  declares them on the scheduler, and the provisioner pre-declares the same
  platform properties so a per-action `persistentWorkerKey` still claims a
  pool.
- Horizontal CAS scaling (`cas.hpa`) needs Redis _and_ an object store, so it is
  a tier-2 option only. It also requires dropping the `ReadWriteOnce` PVC.

## References

The chart ships its own documentation. Pull and unpack it to read along:

```sh
helm registry login helm.nativelink.dev -u license -p "$LICENSE_TOKEN"
helm pull oci://helm.nativelink.dev/nativelink --version 1.10.2 --untar
```

- `nativelink/values.yaml` — the source of truth for every setting this module
  drives, and heavily commented
- `nativelink/docs/onprem/README.md` — on-prem install guide
- `nativelink/docs/onprem/registry.md` — the license-gated image flow
- `nativelink/docs/onprem/resource-sizing.md` — action-level worker sizing

External:

- NativeLink OCI store: [`oci_store.rs`](https://github.com/TraceMachina/nativelink/blob/v1.10.2/nativelink-store/src/oci_store.rs), [`stores.rs`](https://github.com/TraceMachina/nativelink/blob/v1.10.2/nativelink-config/src/stores.rs)
- [OCI VCN-Native Pod Networking](https://docs.oracle.com/en-us/iaas/Content/ContEng/Concepts/contengpodnetworking_topic-OCI_CNI_plugin.htm)
- [OKE network configuration examples](https://docs.oracle.com/en-us/iaas/Content/ContEng/Concepts/contengnetworkconfigexample.htm)
- [OKE load balancer annotations](https://github.com/oracle/oci-cloud-controller-manager/blob/master/docs/load-balancer-annotations.md)
- [Provisioning PVCs on Block Volume](https://docs.oracle.com/en-us/iaas/Content/ContEng/Tasks/contengcreatingpersistentvolumeclaim_topic-Provisioning_PVCs_on_BV.htm)
- [Extending the root partition of worker nodes](https://docs.oracle.com/en-us/iaas/Content/ContEng/Tasks/contengextendingrootpartitionmanually.htm)
