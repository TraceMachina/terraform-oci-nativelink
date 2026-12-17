# ─────────────────────────────────────────────────────────────────────────────
# Tenancy / identity
# ─────────────────────────────────────────────────────────────────────────────

variable "tenancy_ocid" {
  description = "OCID of the tenancy (the 'Oracle account')."
  type        = string
}

variable "compartment_ocid" {
  description = "OCID of the compartment that holds the VCN, OKE cluster and bucket."
  type        = string
}

variable "region" {
  description = "OCI region identifier, e.g. us-ashburn-1. Must match the oci provider's region. Also used as the SigV4 signing region for the Object Storage S3-compatibility endpoint."
  type        = string
}

# ─────────────────────────────────────────────────────────────────────────────
# Tier selection
# ─────────────────────────────────────────────────────────────────────────────

variable "tier" {
  description = <<-EOT
    Which deployment to build.

      "mvp"  — CAS + RBE scheduler on a filesystem store, one worker pool of two
               nodes. No object storage, no UI, no Redis/Postgres/Mongo. Runs
               entirely on public images; a license token is still needed to
               pull the chart itself unless chart_source is a local path.

      "full" — Everything in "mvp" plus the on-prem Web UI, self-service API,
               BEP ETL, Redis/Postgres/MongoDB, and OCI Object Storage as the
               durable CAS backend. Requires nativelink_license_token and
               ca_bundle_file.
  EOT
  type        = string
  default     = "mvp"

  validation {
    condition     = contains(["mvp", "full"], var.tier)
    error_message = "tier must be \"mvp\" or \"full\"."
  }
}

# ─────────────────────────────────────────────────────────────────────────────
# Naming
# ─────────────────────────────────────────────────────────────────────────────

variable "name_prefix" {
  description = "Prefix applied to every created resource name."
  type        = string
  default     = "nativelink"
}

variable "kubernetes_namespace" {
  description = "Namespace the NativeLink release is installed into."
  type        = string
  default     = "nativelink"
}

variable "helm_release_name" {
  description = "Helm release name. Becomes the prefix of every in-cluster object (e.g. <release>-cas)."
  type        = string
  default     = "nativelink"
}

# ─────────────────────────────────────────────────────────────────────────────
# Networking
# ─────────────────────────────────────────────────────────────────────────────

variable "vcn_cidr" {
  description = "CIDR block for the VCN. Must not overlap any VCN or on-prem network you intend to reach."
  type        = string
  default     = "10.20.0.0/16"
}

variable "api_subnet_cidr" {
  description = "Kubernetes API endpoint subnet. OKE requires at least a /30; /28 leaves room."
  type        = string
  default     = "10.20.0.0/28"
}

variable "node_subnet_cidr" {
  description = "Worker node subnet (private)."
  type        = string
  default     = "10.20.1.0/24"
}

variable "pod_subnet_cidr" {
  description = <<-EOT
    Pod subnet (private, regional) for VCN-native pod networking. Every pod takes
    a real VCN IP from this range, so size it for peak pod count, not node count:
    a node reserves up to max_pods_per_node addresses whether or not they are in
    use. /19 = 8190 usable addresses.
  EOT
  type        = string
  default     = "10.20.32.0/19"
}

variable "lb_subnet_cidr" {
  description = "Subnet for OCI load balancers fronting cluster Services."
  type        = string
  default     = "10.20.2.0/24"
}

variable "api_endpoint_is_public" {
  description = "Expose the Kubernetes API endpoint publicly. Keep true for a laptop-driven `terraform apply`; set false once you have a bastion or VPN and restrict api_allowed_cidrs."
  type        = bool
  default     = true
}

variable "api_allowed_cidrs" {
  description = "CIDRs allowed to reach the Kubernetes API on 6443 and the CAS, UI and ingress load balancers, e.g. your office or VPN egress range. Required unless all of those are off; [\"0.0.0.0/0\"] opens them to the internet and has to be asked for."
  type        = list(string)
  default     = []
}

# ── Reaching non-OKE VMs in the same tenancy ────────────────────────────────

variable "reachable_vm_cidrs" {
  description = <<-EOT
    CIDRs of machines NativeLink pods must reach that are NOT part of this OKE
    cluster — existing compute instances, a database VM, an internal artifact
    mirror, a license server. Egress from the pod and node subnets is opened to
    each of these.

    If a CIDR lives in ANOTHER VCN, also set peer_drg_ocid (or attach a local
    peering gateway) so the traffic has a route, and attach
    `nativelink_client_access_nsg_id` (an output of this module) to the target
    VMs' VNICs so their side accepts it.

    Leave empty to open no extra egress.
  EOT
  type        = list(string)
  default     = []
}

variable "reachable_vm_ports" {
  description = "TCP destination ports opened toward reachable_vm_cidrs, and accepted by the client-access NSG. Defaults cover SSH, HTTP, HTTPS and Postgres."
  type = list(object({
    min         = number
    max         = number
    description = string
  }))
  default = [
    { min = 22, max = 22, description = "SSH" },
    { min = 80, max = 80, description = "HTTP" },
    { min = 443, max = 443, description = "HTTPS" },
    { min = 5432, max = 5432, description = "PostgreSQL" },
  ]
}

variable "peer_drg_ocid" {
  description = <<-EOT
    OCID of an existing Dynamic Routing Gateway to route reachable_vm_cidrs
    through. Set this when the target VMs live in a DIFFERENT VCN (or on-prem
    over FastConnect/VPN). Leave empty when they are in this same VCN — local
    traffic already routes without a gateway.
  EOT
  type        = string
  default     = ""
}

# ─────────────────────────────────────────────────────────────────────────────
# Cluster + node pools
# ─────────────────────────────────────────────────────────────────────────────

variable "kubernetes_version" {
  description = "Kubernetes version, e.g. \"v1.31.1\". Empty selects the newest version OKE offers in this region. The chart requires >= 1.27."
  type        = string
  default     = ""
}

variable "cluster_type" {
  description = <<-EOT
    "ENHANCED_CLUSTER" or "BASIC_CLUSTER". Enhanced adds managed add-ons, node
    cycling and workload identity, and bills a per-cluster hourly SKU on top of
    the node compute. Basic clusters carry no cluster charge and still support
    VCN-native pod networking, which is all this module strictly requires.
  EOT
  type        = string
  default     = "ENHANCED_CLUSTER"

  validation {
    condition     = contains(["ENHANCED_CLUSTER", "BASIC_CLUSTER"], var.cluster_type)
    error_message = "cluster_type must be ENHANCED_CLUSTER or BASIC_CLUSTER."
  }
}

variable "node_image_ocid" {
  description = "Override the worker node image. Empty auto-selects the newest Oracle Linux 8 x86_64 OKE image matching kubernetes_version."
  type        = string
  default     = ""
}

variable "system_pool" {
  description = <<-EOT
    Node pool that runs the CAS/scheduler and (tier \"full\") the UI, API, ETL,
    Redis, Postgres and MongoDB.

    Shape MUST be x86_64. NativeLink's published worker images are amd64-only,
    and the chart pins kubernetes.io/arch: amd64 — Ampere A1 (VM.Standard.A1.Flex)
    nodes will never schedule these pods.
  EOT
  type = object({
    shape           = string
    ocpus           = number
    memory_in_gbs   = number
    size            = number
    boot_volume_gbs = number
  })
  default = {
    shape           = "VM.Standard.E5.Flex"
    ocpus           = 2 # 1 OCPU = 2 vCPUs on AMD; Kubernetes sees 4 CPUs
    memory_in_gbs   = 32
    size            = 3
    boot_volume_gbs = 100
  }
}

variable "worker_pool" {
  description = <<-EOT
    Node pool that runs NativeLink build workers. Defaults to the two worker
    nodes of the minimum viable pool.

    boot_volume_gbs must comfortably exceed (nodes' worker pods x their
    ephemeral-storage request), because a worker's build tree is emptyDir backed
    by the node root disk. See the oci-growfs note in cluster.tf.
  EOT
  type = object({
    shape           = string
    ocpus           = number
    memory_in_gbs   = number
    size            = number
    boot_volume_gbs = number
  })
  default = {
    shape           = "VM.Standard.E5.Flex"
    ocpus           = 3 # 6 vCPUs
    memory_in_gbs   = 32
    size            = 2
    boot_volume_gbs = 200
  }
}

variable "max_pods_per_node" {
  description = "Pod IPs reserved per node from the pod subnet. Capped by MIN((VNICs-1)*31, 256) for the shape."
  type        = number
  default     = 31
}

# ─────────────────────────────────────────────────────────────────────────────
# NativeLink chart
# ─────────────────────────────────────────────────────────────────────────────

variable "chart_version" {
  description = "Version of the NativeLink enterprise Helm chart. This module is written against 1.10.2. Ignored when chart_source is a local path, where Chart.yaml decides."
  type        = string
  default     = "1.10.2"
}

variable "extra_values" {
  description = <<-EOT
    Extra Helm values, as a YAML document, merged OVER the values this module
    renders (Helm's later-file-wins merge). Use it to set any chart key the
    module has no variable for, without editing values/*.tftpl:

      extra_values = <<-YAML
        cas:
          logLevel: debug
        workers:
          extraPlatformProperties:
            team: platform
      YAML

    Maps merge key by key; lists (workers.specs, workerProvisioner.pools)
    replace the whole list. A key the chart retired still fails the render,
    so this cannot resurrect removed settings.
  EOT
  type        = string
  default     = ""
}

variable "chart_source" {
  description = <<-EOT
    Where to install the chart from. Either:

      - an OCI registry ref, the default, e.g. "oci://helm.nativelink.dev/nativelink".
        The chart artifact is license-gated, so this needs
        nativelink_license_token even for tier "mvp", whose IMAGES are all
        public. Terraform authenticates the pull directly; no separate
        `helm registry login` is required.

      - a local path to an unpacked chart directory or a packaged .tgz that
        you've already pulled.
  EOT
  type        = string
  default     = "oci://helm.nativelink.dev/nativelink"
}

variable "worker_image" {
  description = "Toolchain image build actions execute inside. Must be linux/amd64, contain your build toolchain, and be registry-qualified (docker.io/...): OKE nodes run cri-o with short-name-mode enforcing, which refuses an unqualified name with ImageInspectError. The same string is advertised as the container-image platform property, so clients must send it byte for byte."
  type        = string
  default     = "docker.io/buildpack-deps:bookworm"
}

variable "worker_replicas_per_node" {
  description = "NativeLink worker pods per worker node. The chart's worker Deployment gets size(worker_pool) * this many replicas."
  type        = number
  default     = 1
}

variable "cas_pvc_size_gbs" {
  description = <<-EOT
    Size of the CAS block volume. OCI Block Volume has a 50 GB MINIMUM — anything
    smaller is silently rounded up, so a 30Gi request from the chart's own
    examples becomes a 50Gi volume.

    This one volume backs every filesystem tier the CAS uses (AC slow store, CAS
    upper tier, CAS lower tier). The chart's default eviction budgets sum to
    ~251 GB against a 60Gi default volume; values/*.tftpl resize them to fit.
  EOT
  type        = number
  default     = 200
}

variable "nativelink_license_token" {
  description = <<-EOT
    NativeLink enterprise license token. One credential, two jobs:

      - pulling the CHART from the license-gated registry, which is why it is
        required at BOTH tiers whenever chart_source is an oci:// ref;
      - pulling the license-gated UI, self-service API and BEP ETL IMAGES, which
        only tier "full" deploys.

    Tier "mvp" needs it for the chart alone — every image that tier runs is
    public. Point chart_source at a local chart directory or .tgz to drop the
    requirement entirely at that tier.
  EOT
  type        = string
  default     = ""
  sensitive   = true
}

variable "ca_bundle_file" {
  description = <<-EOT
    Path to a full PEM CA bundle. REQUIRED when tier = "full".

    The chart ships a `ca-certs` Secret containing Amazon and Starfield roots
    ONLY. OCI Object Storage presents a DigiCert chain, so with the bundled
    certs every CAS write fails the TLS handshake with UnknownIssuer — often not
    until a large multipart upload starts, so the cache looks healthy first.

    Produce one with:
      curl -fsSL https://curl.se/ca/cacert.pem -o ca-certificates.crt
    or copy /etc/ssl/certs/ca-certificates.crt out of any distro image.
  EOT
  type        = string
  default     = ""
}

variable "bucket_name" {
  description = "OCI Object Storage bucket backing the CAS when tier = \"full\". Empty derives \"<name_prefix>-cas\"."
  type        = string
  default     = ""
}

variable "object_storage_user_ocid" {
  description = <<-EOT
    OCID of the IAM user a Customer Secret Key (S3-compatible Access Key /
    Secret Key pair) is minted for when tier = "full". The CAS signs Object
    Storage requests with it.

    This must be a real IAM user — Customer Secret Keys cannot be issued to
    instance or workload principals. Any build can read the key: workers get it
    as environment variables and run whatever the build asks. So use a
    dedicated user whose only access is this bucket, e.g.

      allow group <grp> to manage objects in compartment <c> where target.bucket.name='<bucket>'
  EOT
  type        = string
  default     = ""
}

variable "nativelink_image_tag" {
  description = <<-EOT
    Overrides the NativeLink CAS/worker image tag. Empty uses the chart
    appVersion, which is v1.10.2 for chart 1.10.2 and is what you want.

    Do not pin below v1.6.5. The chart defaults cas.bep.keyTtlSeconds to 86400,
    but `key_ttl_s` only reached NativeLink in v1.6.5, and RedisSpec does not
    deny unknown fields — so on an older image the setting is accepted and
    ignored, BEP keys never expire, and Redis grows without bound whenever the
    ETL falls behind.
  EOT
  type        = string
  default     = ""
}

variable "object_store_shards" {
  description = "Number of key prefixes the CAS spreads objects across in the bucket, to avoid per-prefix request limits."
  type        = number
  default     = 10
}

variable "cas_load_balancer" {
  description = <<-EOT
    How Bazel clients reach the CAS on :50051 (and BEP on :50081).

      "internal" — OCI Network Load Balancer with a private VCN address.
                   Reachable from api_allowed_cidrs routed into the VCN, not
                   the internet.
      "public"   — Network Load Balancer with a public address.
      "none"     — ClusterIP only; reach it with kubectl port-forward.

    A Network Load Balancer is used rather than the L7 load balancer because it
    passes TCP through untouched. The L7 balancer terminates and re-originates
    the connection, which gRPC does not survive.
  EOT
  type        = string
  default     = "internal"

  validation {
    condition     = contains(["internal", "public", "none"], var.cas_load_balancer)
    error_message = "cas_load_balancer must be internal, public or none."
  }
}

variable "ui_load_balancer" {
  description = <<-EOT
    How the on-prem Web UI is exposed when tier = "full". Same options as
    cas_load_balancer, but backed by the L7 load balancer since the UI is plain
    HTTP.

    The UI carries no authentication of its own — the chart expects the network
    boundary to be the security boundary. Keep this "internal" unless you are
    putting a real identity proxy in front of it.
  EOT
  type        = string
  default     = "internal"

  validation {
    condition     = contains(["internal", "public", "none"], var.ui_load_balancer)
    error_message = "ui_load_balancer must be internal, public or none."
  }
}

variable "redis_replicas" {
  description = "Redis replica count. Sentinel needs at least 2 for a quorum of 2."
  type        = number
  default     = 2
}

variable "redis_memory_gbs" {
  description = "Memory request per Redis replica, in GiB. Redis maxmemory is set one GiB below this and the pod limit two above."
  type        = number
  default     = 6
}

variable "freeform_tags" {
  description = "Freeform tags applied to created OCI resources."
  type        = map(string)
  default = {
    managed_by = "terraform"
    stack      = "nativelink"
  }
}

# ─────────────────────────────────────────────────────────────────────────────
# Cluster addons
# ─────────────────────────────────────────────────────────────────────────────

variable "cluster_addons" {
  description = <<-EOT
    Prerequisites the NativeLink chart's optional features depend on. Turning a
    chart feature on without its addon does not fail loudly — it produces an
    object nothing reconciles:

      monitoring     -> monitoring.coreos.com CRDs + Prometheus. Required by
                        cas.serviceMonitor, workers.podMonitor and
                        redis.metrics.serviceMonitor. Helm fails the release
                        outright if the CRDs are absent.
      metrics_server -> metrics.k8s.io. Required by cas.hpa and
                        workers.specs[*].hpa, which otherwise sit at
                        <unknown>/<target> and never scale.
      ingress_nginx  -> an IngressClass for `ingress` and webOnPrem.ui.ingress.
      grafana        -> dashboards; pairs with the chart's enableGrafanaDashboard.
  EOT
  type = object({
    monitoring     = bool
    metrics_server = bool
    ingress_nginx  = bool
    grafana        = bool
  })
  default = {
    monitoring     = true
    metrics_server = true
    ingress_nginx  = true
    grafana        = true
  }
}

variable "addon_versions" {
  description = "Pinned addon chart versions. Left pinned rather than floating so a re-apply months from now installs what was tested."
  type = object({
    metrics_server        = string
    kube_prometheus_stack = string
    ingress_nginx         = string
    cert_manager          = string
  })
  default = {
    metrics_server        = "3.13.0"
    kube_prometheus_stack = "91.4.0"
    ingress_nginx         = "4.15.1"
    cert_manager          = "1.16.2"
  }
}

variable "prometheus_pvc_size_gbs" {
  description = "Prometheus TSDB volume. Counts against the tenancy's block-storage quota alongside the CAS, Postgres and MongoDB volumes."
  type        = number
  default     = 50
}

# ─────────────────────────────────────────────────────────────────────────────
# NativeLink feature surface
# ─────────────────────────────────────────────────────────────────────────────

variable "features" {
  description = <<-EOT
    Optional NativeLink chart features. All but hints_sync and worker_hpa
    default on, so a plain `apply` stands up the full surface; each is
    separately switchable so a failing deployment can be bisected without
    editing the values template.

      monitoring         OTel collector, ServiceMonitors, PodMonitor, Redis
                         exporter, Grafana dashboard. Needs cluster_addons.monitoring.
      dedup              Content-defined chunking for large blobs + the
                         existence cache in front of Object Storage.
      hints              Origin events plus historical resource hints. Static
                         mode only unless hints_sync is also set.
      hints_sync         Refresh those hints from the on-prem API instead of
                         values.yaml. Safe on a first install since chart
                         1.2.1: the init container gives up after
                         cas.rbe.historicalResources.sync.initTimeoutS (120s)
                         with an empty hints file and the sidecar keeps
                         polling, where 1.2.0 blocked CAS startup forever on a
                         cluster with no builds yet. Off by default only
                         because a brand-new cluster has nothing to sync.
      bbbrowser          Buildbarn browser for inspecting actions and outputs.
      cas_hpa            Horizontal autoscaling for the CAS. Forces the CAS
                         filesystem tier off: a ReadWriteOnce block volume
                         cannot back more than one replica.
      worker_hpa         Horizontal autoscaling for static worker specs. Ignored
                         when worker_mode is "provisioner", which does its own
                         scaling. Needs cluster_addons.metrics_server.
      persistent_workers Bazel remote persistent workers. Scheduler-side
                         declaration of the four platform properties they use
                         (cas.rbe.persistentWorkers.enabled); the worker needs
                         nothing and both worker modes work. Optional on
                         NativeLink 1.6.6+, kept on for an explicit contract.
      ingress            gRPC ingress for CAS/BES and an HTTP ingress for the
                         UI. Needs cluster_addons.ingress_nginx.
  EOT
  type = object({
    monitoring         = bool
    dedup              = bool
    hints              = bool
    hints_sync         = bool
    bbbrowser          = bool
    cas_hpa            = bool
    worker_hpa         = bool
    persistent_workers = bool
    ingress            = bool
  })
  default = {
    monitoring         = true
    dedup              = true
    hints              = true
    hints_sync         = false
    bbbrowser          = true
    cas_hpa            = true
    worker_hpa         = false
    persistent_workers = true
    ingress            = true
  }
}

variable "worker_mode" {
  description = <<-EOT
    How worker pods are created.

      "provisioner" — the Rust worker-provisioner creates and drains pods from
                      the pool definitions, scaling from zero on queue demand.
                      The default.
      "static"      — a fixed-replica worker Deployment. Fewer moving parts:
                      no provisioner Postgres database, no scheduler index
                      reads. Useful for isolating a problem to the data path.

    Not both. Static specs and the provisioner each create worker pods, and the
    scheduler would double-count the resulting capacity.
  EOT
  type        = string
  default     = "provisioner"

  validation {
    condition     = contains(["static", "provisioner"], var.worker_mode)
    error_message = "worker_mode must be \"static\" or \"provisioner\"."
  }
}

variable "provisioner_mode" {
  description = <<-EOT
    "active"  — the provisioner creates and drains worker pods.
    "shadow"  — it logs the decisions it would have taken without acting.

    Shadow is NOT a safe superset of active: its decision log feeds back into
    its own next tick, so a shadow run drifts from what an active run would
    have done the longer it runs.
  EOT
  type        = string
  default     = "active"

  validation {
    condition     = contains(["active", "shadow"], var.provisioner_mode)
    error_message = "provisioner_mode must be \"active\" or \"shadow\"."
  }
}

variable "provisioner_workers" {
  description = "Worker count bounds for the provisioner's build pool. maxWorkers must fit the worker node pool: each worker pod is sized to occupy most of one node."
  type = object({
    min = number
    max = number
  })
  default = {
    min = 0
    max = 4
  }
}

variable "worker_init_tag" {
  description = "Tag of nativelink-worker-init. Must match the chart's NativeLink appVersion (v1.10.2 for chart 1.10.2): the init container copies the worker binary that the pod then runs. Bump this with chart_version, it does not follow appVersion on its own."
  type        = string
  default     = "v1.10.2"
}

variable "cas_replicas" {
  description = "CAS replicas. Above 1 requires Redis plus a cloud object store, both of which tier \"full\" configures."
  type        = number
  default     = 2
}

variable "cas_max_replicas" {
  description = "Upper bound for the CAS HPA."
  type        = number
  default     = 4
}

variable "worker_max_replicas" {
  description = "Upper bound for the static worker HPA. Only used when worker_mode is \"static\" and features.worker_hpa is true."
  type        = number
  default     = 4
}

variable "max_action_timeout" {
  description = <<-EOT
    Ceiling on a single action's runtime, in seconds.

    The chart renders ONE worker ConfigMap and reads this value for every worker
    it creates, so a short interactive cap and a long batch cap cannot coexist —
    see docs/BUCK2.md. It is also the effective timeout for any client that
    sends no per-action timeout of its own, which includes Buck2: REAPI's
    Action.timeout is optional and Buck2 never populates it.
  EOT
  type        = number
  default     = 3600
}

variable "ingress_tls_secret_name" {
  description = <<-EOT
    Name of a kubernetes.io/tls Secret, in the NativeLink namespace, holding a
    certificate for the cas., bes. and ui. ingress hosts. Empty serves the
    ingress in plaintext.

    Supply ingress_tls_cert_pem and ingress_tls_key_pem alongside it and this
    module creates the Secret under that name. Leave them empty and the Secret
    is expected to exist already, which is where cert-manager or anything else
    that issues and renews certificates fits: this module never renews one.

    Needed for a developer outside the cluster to report Buck2 builds over
    grpcs://. buck2-report verifies the chain, so a certificate from an
    internal CA works only where that CA is already in the client's trust
    store; otherwise it reports over grpc:// instead.
  EOT
  type        = string
  default     = ""
}

variable "ingress_load_balancer" {
  description = <<-EOT
    Where the ingress controller's network load balancer, which serves the
    cas., bes. and ui. hosts, gets its address: "internal" (a private VCN
    address) or "public". Clients still need to be in api_allowed_cidrs.
    ingress_acme_email needs "public", so Let's Encrypt can reach port 80.
  EOT
  type        = string
  default     = "internal"

  validation {
    condition     = contains(["internal", "public"], var.ingress_load_balancer)
    error_message = "ingress_load_balancer must be internal or public."
  }
}

variable "ingress_acme_email" {
  description = <<-EOT
    Contact address for Let's Encrypt. Setting it installs cert-manager and a
    ClusterIssuer, and the ingress hosts get a publicly trusted certificate
    issued and renewed for them; ingress_tls_secret_name is then the Secret
    cert-manager writes, and the PEM variables below are not used.

    The HTTP-01 challenge is answered on port 80 by the ingress controller, so
    enabling this opens port 80 to 0.0.0.0/0 on the ingress load balancer and
    the nodes, and needs ingress_load_balancer = "public".
    Let's Encrypt validates from addresses it does not publish, so an allowlist
    cannot be narrowed to it. Everything else stays on the allowlist, and port
    80 serves only the challenge path plus a redirect.

    The hostnames must also resolve publicly. ingress_domain does that with real
    DNS; left empty, the sslip.io names resolve on their own and work here.
  EOT
  type        = string
  default     = ""
}

variable "ingress_acme_staging" {
  description = <<-EOT
    Issue from Let's Encrypt's staging CA instead of production. Staging
    certificates are NOT publicly trusted, so a browser still warns, but the
    rate limits are far looser: use it while getting DNS, NSG rules and the
    challenge path working, then flip this off for the real certificate.
  EOT
  type        = bool
  default     = false
}

variable "ingress_tls_cert_pem" {
  description = <<-EOT
    PEM certificate chain for ingress_tls_secret_name, leaf first. Set this
    with ingress_tls_key_pem to have the module create the Secret; leave both
    empty when something else owns it.
  EOT
  type        = string
  default     = ""
}

variable "ingress_tls_key_pem" {
  description = "PEM private key matching ingress_tls_cert_pem."
  type        = string
  default     = ""
  sensitive   = true
}

variable "ingress_domain" {
  description = <<-EOT
    Base domain for the CAS, BES and UI ingress hostnames, e.g. "nl.example.com"
    produces cas.nl.example.com. You must point DNS at the ingress controller's
    load balancer yourself.

    Left empty, hostnames are derived from the controller's own IP through
    sslip.io (cas.10-1-2-3.sslip.io), which resolves without any DNS record and
    is what makes features.ingress testable on a throwaway cluster.
  EOT
  type        = string
  default     = ""
}

variable "oauth2" {
  description = <<-EOT
    OIDC single sign-on for the web UI. Disabled unless issuer_url, client_id and
    client_secret are all set: an oauth2-proxy in front of the UI with no usable
    issuer cannot complete a login, so enabling it half-configured locks the
    dashboard rather than securing it.

    redirect_url_base is the UI's external URL, where the identity provider
    sends people back after login. Left empty, it is derived from the ingress
    ui. host; without ingress it must be set. For Microsoft Entra ID, set
    user_claim = "oid".

    cookie_secret must be exactly 32 characters — oauth2-proxy builds an AES-256
    cipher from it and the chart rejects any other length. Left empty, Terraform
    generates one; rotating it signs everyone out.
  EOT
  type = object({
    issuer_url        = string
    client_id         = string
    client_secret     = string
    provider          = string
    user_claim        = optional(string, "")
    redirect_url_base = optional(string, "")
    cookie_secret     = string
  })
  default = {
    issuer_url        = ""
    client_id         = ""
    client_secret     = ""
    provider          = "OIDC"
    user_claim        = ""
    redirect_url_base = ""
    cookie_secret     = ""
  }
  sensitive = true
}

variable "cas_local_cache_gbs" {
  description = <<-EOT
    Budget for the CAS filesystem tier when it has no PVC of its own — i.e.
    whenever features.cas_hpa forces the volume off and the tier falls back to
    an emptyDir on the node root disk.

    Multiply by the CAS replicas that can land on one node before comparing
    against system_pool.boot_volume_gbs. The chart's own default here is 50 GB,
    which is sized for a dedicated volume and will fill a shared node disk.
  EOT
  type        = number
  default     = 20
}
