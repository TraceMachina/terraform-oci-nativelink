locals {
  # ── Node sizing → pod sizing ──────────────────────────────────────────────
  #
  # An OCPU is two vCPUs on the AMD/Intel flex shapes, so Kubernetes sees twice
  # the ocpus number. Leave roughly a quarter of a node to the kubelet, the OKE
  # daemonsets and the CNI, then hand the rest to a single worker pod. Sizing the
  # request so only one fits per node is what pins workers one-to-a-node: the
  # chart exposes no per-spec affinity to do it directly.
  worker_vcpus = var.worker_pool.ocpus * 2

  worker_cpu_request = max(1, floor(local.worker_vcpus * 0.75))
  worker_cpu_limit   = max(1, local.worker_vcpus - 1)

  worker_memory_request = max(2, floor(var.worker_pool.memory_in_gbs * 0.6))
  worker_memory_limit   = max(3, floor(var.worker_pool.memory_in_gbs * 0.75))

  # A build tree lives in an emptyDir on the node root disk, and the worker's own
  # cache is capped at workers.casFsMaxBytes (20G).
  worker_ephemeral       = max(30, floor(var.worker_pool.boot_volume_gbs * 0.3))
  worker_ephemeral_limit = max(40, floor(var.worker_pool.boot_volume_gbs * 0.4))

  # Advertised capacity, in the chart's scale where 1000 == one core.
  worker_cpu_count = local.worker_cpu_request * 1000
  worker_memory_kb = local.worker_memory_request * 1000000
  worker_replicas  = var.worker_pool.size * var.worker_replicas_per_node
  worker_inflight  = max(1, min(local.worker_cpu_request, local.worker_memory_limit))

  # ── CAS volume budget ─────────────────────────────────────────────────────
  #
  # One PVC backs the AC slow store and both CAS filesystem tiers, so the
  # eviction budgets have to sum below the volume rather than to the chart's
  # defaults, which oversubscribe a 60Gi volume roughly fourfold.
  cas_fs_lower       = floor(var.cas_pvc_size_gbs * 0.65)
  cas_fs_lower_evict = max(1, floor(var.cas_pvc_size_gbs * 0.13))

  # With object storage behind it the upper tier is a write-through buffer, so it
  # can take the space the lower tier no longer needs. Without a PVC that buffer
  # lives in an emptyDir on the node root disk shared with every other pod on
  # the host, so it is budgeted from cas_local_cache_gbs instead of from a
  # volume this pod owns outright.
  cas_fs_upper = local.cas_pvc_enabled ? (
    local.is_full ? floor(var.cas_pvc_size_gbs * 0.7) : floor(var.cas_pvc_size_gbs * 0.1)
  ) : var.cas_local_cache_gbs
  cas_fs_upper_evict = max(1, floor(local.cas_fs_upper * 0.2))

  # Headroom over the tier's own budget for the temp path, in-flight multipart
  # buffers and anything else the pod writes to its root filesystem. The request
  # is what the scheduler reserves; the limit is what gets the pod evicted
  # rather than the node.
  cas_ephemeral_request = local.cas_fs_upper + 5
  cas_ephemeral_limit   = local.cas_fs_upper + 10

  # ── Load balancers ────────────────────────────────────────────────────────
  #
  # The CAS speaks gRPC. An OCI Network Load Balancer passes TCP through
  # untouched, so HTTP/2 survives; the L7 load balancer would terminate and
  # re-originate the connection, which gRPC does not survive.
  #
  # The chart's own CAS Service also carries the worker API (:50052), metrics
  # and admin ports, so it stays ClusterIP and a separate Service below exposes
  # only gRPC (and BEP on tier "full").
  cas_lb_annotations = {
    "oci.oraclecloud.com/load-balancer-type"                                = "nlb"
    "oci-network-load-balancer.oraclecloud.com/subnet"                      = oci_core_subnet.lb.id
    "oci-network-load-balancer.oraclecloud.com/oci-network-security-groups" = oci_core_network_security_group.lb.id
    "oci-network-load-balancer.oraclecloud.com/internal"                    = var.cas_load_balancer == "internal" ? "true" : "false"
    # is-preserve-source is NOT set: OCI only accepts it with
    # externalTrafficPolicy Local, and the Service keeps the default of Cluster
    # so any node can forward to the CAS. The CAS therefore sees node
    # addresses, not client ones. Session affinity is not set either (the OCI
    # cloud controller rejects it), so a resumable ByteStream upload that
    # breaks can resume on a different replica. If multi-replica CAS produces
    # "Received out of order data. Got N, expected 0", drop cas_replicas to 1.
  }

  ui_lb_annotations = var.ui_load_balancer == "none" ? "" : join("\n", [
    for k, v in {
      "service.beta.kubernetes.io/oci-load-balancer-internal"       = var.ui_load_balancer == "internal" ? "true" : "false"
      "service.beta.kubernetes.io/oci-load-balancer-shape"          = "flexible"
      "service.beta.kubernetes.io/oci-load-balancer-shape-flex-min" = "10"
      "service.beta.kubernetes.io/oci-load-balancer-shape-flex-max" = "100"
      "oci.oraclecloud.com/oci-network-security-groups"             = oci_core_network_security_group.lb.id
    } : format("        %s: %q", k, v)
  ])

  # Mirrors the chart's nativelink.fullname helper, which drops the chart name
  # when the release name already contains it. Computing it here rather than
  # hardcoding "nativelink-cas" keeps a renamed release working.
  chart_fullname      = length(regexall("nativelink", var.helm_release_name)) > 0 ? var.helm_release_name : "${var.helm_release_name}-nativelink"
  cas_service_name    = "${local.chart_fullname}-cas"
  cas_lb_service_name = "${local.cas_service_name}-lb"

  common_values = {
    max_action_timeout           = var.max_action_timeout
    max_action_executing_timeout = var.max_action_timeout + 300

    cas_service_name       = local.cas_service_name
    worker_image           = var.worker_image
    worker_replicas        = local.worker_replicas
    worker_cpu_request     = local.worker_cpu_request
    worker_cpu_limit       = local.worker_cpu_limit
    worker_memory_request  = local.worker_memory_request
    worker_memory_limit    = local.worker_memory_limit
    worker_ephemeral       = local.worker_ephemeral
    worker_ephemeral_limit = local.worker_ephemeral_limit
    worker_cpu_count       = local.worker_cpu_count
    worker_memory_kb       = local.worker_memory_kb
    worker_max_inflight    = local.worker_inflight

    cas_pvc_size       = var.cas_pvc_size_gbs
    cas_fs_upper       = local.cas_fs_upper
    cas_fs_upper_evict = local.cas_fs_upper_evict

    cas_service_type        = "ClusterIP"
    cas_service_annotations = ""
  }

  # ── Feature interactions ──────────────────────────────────────────────────
  #
  # A CAS filesystem tier lives on a ReadWriteOnce block volume, which exactly
  # one pod can mount. Horizontal scaling therefore forces the tier off and
  # leaves Redis (small blobs) and Object Storage (large ones) as the only
  # backing, which is what makes the replicas interchangeable.
  cas_pvc_enabled = !var.features.cas_hpa

  # The static-worker HPA is meaningless under the provisioner, which does its
  # own scaling from queue depth. Silently ignored rather than rejected so
  # flipping worker_mode does not also require editing features.
  worker_hpa_enabled = var.worker_mode == "static" && var.features.worker_hpa

  # Persistent workers are a scheduler-side declaration only since chart 1.2.1
  # (the worker-side block and its wrapper entrypoint were removed), so they
  # work with either worker mode; the provisioner pre-declares the same keys.
  persistent_workers_enabled = var.features.persistent_workers

  # OAuth2 needs a complete triple. Half-configured, the chart still puts an
  # oauth2-proxy in front of the UI, and it cannot complete a login.
  oauth2_enabled = alltrue([
    var.oauth2.issuer_url != "",
    var.oauth2.client_id != "",
    var.oauth2.client_secret != "",
  ])

  # ── Ingress hostnames ─────────────────────────────────────────────────────
  #
  # With no domain supplied, hostnames are derived from the ingress controller's
  # own load balancer address through sslip.io, which resolves an IP embedded in
  # the name with no DNS record of its own. That is what makes the ingress path
  # exercisable on a cluster nobody has delegated a zone to.
  ingress_lb_ip = try(
    data.kubernetes_service.ingress_nginx[0].status[0].load_balancer[0].ingress[0].ip,
    "",
  )

  ingress_base = var.ingress_domain != "" ? var.ingress_domain : (
    local.ingress_lb_ip != "" ? "${replace(local.ingress_lb_ip, ".", "-")}.sslip.io" : ""
  )

  # An ingress with an empty host matches every request that reaches the
  # controller, so it is switched off rather than rendered hostless.
  ingress_enabled = local.ingress_requested && local.ingress_base != ""

  # The same, known at plan time. Without ingress_domain the sslip.io host waits
  # on the controller's address, and resource counts cannot.
  ingress_requested = local.is_full && var.features.ingress && (var.ingress_domain != "" || var.cluster_addons.ingress_nginx)
  acme_requested    = local.ingress_requested && var.ingress_acme_email != ""

  # Certificates issued by Let's Encrypt rather than supplied. Pointless
  # without an ingress to put them on, so it follows ingress_enabled.
  acme_enabled     = local.ingress_enabled && var.ingress_acme_email != ""
  acme_issuer_name = "letsencrypt"

  # cert-manager writes the Secret itself, named by the Ingress it reads the
  # annotation from, so in ACME mode the module supplies the name and creates
  # nothing. A caller who set ingress_tls_secret_name keeps their name.
  ingress_tls_secret_name = local.acme_requested ? (
    var.ingress_tls_secret_name != "" ? var.ingress_tls_secret_name : "nativelink-ingress-tls"
  ) : var.ingress_tls_secret_name

  # The UI is a second Ingress object, and cert-manager derives one Certificate
  # per Ingress. Pointing both at one Secret makes the second issuance overwrite
  # the first, and whichever lost covers hosts the served certificate does not:
  # the UI host was missing from a cert-manager cert built off the CAS Ingress.
  # Issuing separately is the fix. A caller-supplied certificate is expected to
  # carry every host already, so it keeps sharing the one Secret.
  ui_tls_secret_name = local.acme_requested ? "${local.ingress_tls_secret_name}-ui" : local.ingress_tls_secret_name

  # Both templates are rendered on every plan, so the tier-specific inputs are
  # read through try(): the secrets and random values they name only exist when
  # tier is "full", and a bare index would fail the plan in the "mvp" case.
  full_values = templatefile("${path.module}/values/tier-full.yaml.tftpl", merge(local.common_values, {
    nativelink_image_tag = var.nativelink_image_tag

    feature_monitoring         = var.features.monitoring
    feature_dedup              = var.features.dedup
    feature_hints              = var.features.hints
    feature_hints_sync         = var.features.hints && var.features.hints_sync
    feature_bbbrowser          = var.features.bbbrowser
    feature_cas_hpa            = var.features.cas_hpa
    feature_worker_hpa         = local.worker_hpa_enabled
    feature_persistent_workers = local.persistent_workers_enabled
    feature_ingress            = local.ingress_enabled
    feature_oauth2             = local.oauth2_enabled

    cas_replicas     = local.cas_pvc_enabled ? 1 : var.cas_replicas
    cas_max_replicas = var.cas_max_replicas
    cas_pvc_enabled  = local.cas_pvc_enabled

    cas_ephemeral_request = local.cas_ephemeral_request
    cas_ephemeral_limit   = local.cas_ephemeral_limit

    worker_mode         = var.worker_mode
    worker_init_tag     = var.worker_init_tag
    worker_max_replicas = var.worker_max_replicas

    provisioner_mode        = var.provisioner_mode
    provisioner_min_workers = var.provisioner_workers.min
    provisioner_max_workers = var.provisioner_workers.max

    cas_host = local.ingress_enabled ? "cas.${local.ingress_base}" : ""
    bes_host = local.ingress_enabled ? "bes.${local.ingress_base}" : ""
    ui_host  = local.ingress_enabled ? "ui.${local.ingress_base}" : ""
    # Read through the Secret when this module owns it, so the release waits
    # for it rather than rendering an ingress that points at nothing yet.
    ingress_tls_secret = local.ingress_enabled ? try(kubernetes_secret.ingress_tls[0].metadata[0].name, local.ingress_tls_secret_name) : ""
    # Empty unless cert-manager is issuing. The chart puts it on both Ingress
    # objects, which is what tells cert-manager to fill the Secret above.
    ingress_acme_issuer = local.acme_enabled ? local.acme_issuer_name : ""
    ui_tls_secret       = local.ingress_enabled ? local.ui_tls_secret_name : ""

    oauth2_provider      = var.oauth2.provider
    oauth2_client_id     = var.oauth2.client_id
    oauth2_client_secret = var.oauth2.client_secret
    oauth2_issuer_url    = var.oauth2.issuer_url
    oauth2_user_claim    = var.oauth2.user_claim
    oauth2_redirect_url_base = var.oauth2.redirect_url_base != "" ? var.oauth2.redirect_url_base : (
      local.ingress_enabled ? "${local.ingress_tls_secret_name != "" ? "https" : "http"}://ui.${local.ingress_base}" : ""
    )
    oauth2_cookie_secret = var.oauth2.cookie_secret != "" ? var.oauth2.cookie_secret : try(random_password.oauth2_cookie[0].result, "")

    oci_namespace              = data.oci_objectstorage_namespace.this.namespace
    oci_region                 = var.region
    oci_bucket                 = local.bucket_name
    store_shards               = var.object_store_shards
    object_storage_secret_name = try(kubernetes_secret.object_storage[0].metadata[0].name, "")
    object_storage_env_secret  = try(kubernetes_secret.object_storage_env[0].metadata[0].name, "")
    ca_certs_secret_name       = try(kubernetes_secret.ca_certs[0].metadata[0].name, "")
    pull_secret_name           = try(kubernetes_secret.license_pull[0].metadata[0].name, "")
    api_secret_name            = try(kubernetes_secret.api[0].metadata[0].name, "")

    postgres_user           = local.postgres_user
    postgres_password       = try(random_password.postgres[0].result, "")
    postgres_admin_password = try(random_password.postgres_admin[0].result, "")

    redis_replicas       = var.redis_replicas
    redis_memory_request = var.redis_memory_gbs
    redis_memory_limit   = var.redis_memory_gbs + 2
    redis_maxmemory      = var.redis_memory_gbs - 1

    ui_service_type        = var.ui_load_balancer == "none" ? "ClusterIP" : "LoadBalancer"
    ui_service_annotations = local.ui_lb_annotations
  }))

  mvp_values = templatefile("${path.module}/values/tier-mvp.yaml.tftpl", merge(local.common_values, {
    cas_fs_lower       = local.cas_fs_lower
    cas_fs_lower_evict = local.cas_fs_lower_evict
  }))

  rendered_values = local.is_full ? local.full_values : local.mvp_values

  # Split an OCI chart ref into the repository and chart name the helm provider
  # expects. split/slice rather than dirname(), which is a filesystem-path
  # helper and is not specified to leave an "oci://" scheme intact.
  chart_is_oci     = startswith(var.chart_source, "oci://")
  chart_path_parts = split("/", var.chart_source)
  chart_name       = element(local.chart_path_parts, length(local.chart_path_parts) - 1)
  chart_repository = join("/", slice(local.chart_path_parts, 0, length(local.chart_path_parts) - 1))

  # Must not collide with the bep_etl Postgres schema ("nativelink"): Postgres
  # resolves unqualified names through `"$user", public`, so a role named
  # `nativelink` would shadow public.* with the ETL's tables and panic the
  # self-service API's Atlas migration.
  postgres_user = "nlapp"
}

resource "kubernetes_namespace" "this" {
  metadata {
    name = var.kubernetes_namespace
  }

  # Destroyed before the nodes, so its pods can still terminate.
  depends_on = [oci_containerengine_node_pool.system]

  # Tier "full" detaches block volumes on the way out; 5m is not enough.
  timeouts {
    delete = "15m"
  }
}

# The load balancer Bazel clients reach: gRPC, plus BEP on tier "full".
resource "kubernetes_service_v1" "cas_lb" {
  count = var.cas_load_balancer == "none" ? 0 : 1

  metadata {
    name        = local.cas_lb_service_name
    namespace   = kubernetes_namespace.this.metadata[0].name
    annotations = local.cas_lb_annotations
  }

  spec {
    type = "LoadBalancer"
    selector = {
      "app.kubernetes.io/component" = "cas"
      "app.kubernetes.io/name"      = "nativelink"
      "app.kubernetes.io/instance"  = var.helm_release_name
    }

    port {
      name        = "grpc"
      port        = 50051
      target_port = 50051
    }

    dynamic "port" {
      for_each = local.is_full ? [50081] : []
      content {
        name        = "bep"
        port        = port.value
        target_port = port.value
      }
    }
  }

  depends_on = [helm_release.nativelink]
}

# ─────────────────────────────────────────────────────────────────────────────
# Secrets (tier "full" only)
# ─────────────────────────────────────────────────────────────────────────────

# S3-compatible credentials for OCI Object Storage, named by
# cas.oci.credentialsSecret. The chart projects these keys into
# AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY, which is what the OCI store's
# default credential chain reads.
resource "kubernetes_secret" "object_storage" {
  count = local.is_full ? 1 : 0

  metadata {
    name      = "${var.name_prefix}-object-storage"
    namespace = kubernetes_namespace.this.metadata[0].name
  }

  data = {
    "access-key-id"     = oci_identity_customer_secret_key.cas[0].id
    "secret-access-key" = oci_identity_customer_secret_key.cas[0].key
  }
}

# Same credentials as above, keyed for `envFrom: secretRef`, which projects
# each key VERBATIM as an environment variable name. The CAS gets its copy
# through the chart's own secretKeyRef mapping (access-key-id ->
# AWS_ACCESS_KEY_ID); provisioner-created workers have no such mapping and can
# only take a whole secret, so the key names have to be the variable names.
resource "kubernetes_secret" "object_storage_env" {
  count = local.is_full ? 1 : 0

  metadata {
    name      = "${var.name_prefix}-object-storage-env"
    namespace = kubernetes_namespace.this.metadata[0].name
  }

  data = {
    AWS_ACCESS_KEY_ID     = oci_identity_customer_secret_key.cas[0].id
    AWS_SECRET_ACCESS_KEY = oci_identity_customer_secret_key.cas[0].key
  }
}

resource "kubernetes_secret" "ca_certs" {
  count = local.is_full ? 1 : 0

  metadata {
    name      = "${var.name_prefix}-ca-certs"
    namespace = kubernetes_namespace.this.metadata[0].name
  }

  data = {
    "ca-certificates.crt" = file(var.ca_bundle_file)
  }

  lifecycle {
    precondition {
      condition     = var.ca_bundle_file != ""
      error_message = "tier = \"full\" needs ca_bundle_file. The chart's bundled ca-certs Secret carries Amazon roots only; OCI Object Storage presents a DigiCert chain, so CAS writes fail the TLS handshake without a full bundle. Fetch one with: curl -fsSL https://curl.se/ca/cacert.pem -o ca-certificates.crt"
    }
  }
}

# The ingress certificate, when the caller hands one over rather than pointing
# at a Secret something else maintains. Creating it here keeps a deployment
# reproducible from one apply; it does not renew anything, so a short-lived
# certificate belongs with cert-manager instead.
resource "kubernetes_secret" "ingress_tls" {
  count = local.ingress_requested && !local.acme_requested && var.ingress_tls_secret_name != "" && var.ingress_tls_cert_pem != "" ? 1 : 0

  type = "kubernetes.io/tls"

  metadata {
    name      = var.ingress_tls_secret_name
    namespace = kubernetes_namespace.this.metadata[0].name
  }

  data = {
    "tls.crt" = var.ingress_tls_cert_pem
    "tls.key" = var.ingress_tls_key_pem
  }

  lifecycle {
    precondition {
      condition     = var.ingress_tls_cert_pem == "" || var.ingress_tls_key_pem != ""
      error_message = "ingress_tls_cert_pem needs ingress_tls_key_pem: a kubernetes.io/tls Secret carries both, and the ingress controller serves no certificate without the key."
    }
  }
}

# The license token doubles as the image pull credential for the gated UI, API
# and ETL images.
resource "kubernetes_secret" "license_pull" {
  count = local.is_full ? 1 : 0

  metadata {
    name      = "nativelink-license-pull"
    namespace = kubernetes_namespace.this.metadata[0].name
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        "helm.nativelink.dev" = {
          username = "license"
          password = var.nativelink_license_token
          auth     = base64encode("license:${var.nativelink_license_token}")
        }
      }
    })
  }

  lifecycle {
    precondition {
      condition     = var.nativelink_license_token != ""
      error_message = "tier = \"full\" needs nativelink_license_token: the UI, self-service API and BEP ETL images are license-gated behind helm.nativelink.dev."
    }
  }
}

# APP_ENC_KEY encrypts API keys the self-service API stores. 32 hex characters.
resource "random_id" "app_enc_key" {
  count       = local.is_full ? 1 : 0
  byte_length = 16
}

resource "kubernetes_secret" "api" {
  count = local.is_full ? 1 : 0

  metadata {
    name      = "${var.name_prefix}-api-secrets"
    namespace = kubernetes_namespace.this.metadata[0].name
  }

  data = {
    APP_ENC_KEY = random_id.app_enc_key[0].hex
  }
}

resource "random_password" "postgres" {
  count   = local.is_full ? 1 : 0
  length  = 24
  special = false
}

resource "random_password" "postgres_admin" {
  count   = local.is_full ? 1 : 0
  length  = 24
  special = false
}

# ─────────────────────────────────────────────────────────────────────────────
# Release
# ─────────────────────────────────────────────────────────────────────────────

resource "helm_release" "nativelink" {
  name      = var.helm_release_name
  namespace = kubernetes_namespace.this.metadata[0].name

  # For an OCI ref the provider wants the registry and the chart name split
  # apart, so "oci://helm.nativelink.dev/nativelink" becomes
  # repository "oci://helm.nativelink.dev" + chart "nativelink". A local path is
  # passed through untouched and carries no repository or credentials.
  repository = local.chart_is_oci ? local.chart_repository : null
  chart      = local.chart_is_oci ? local.chart_name : var.chart_source
  version    = local.chart_is_oci ? var.chart_version : null

  # The chart artifact is license-gated. Authenticating here means the Terraform
  # host does not need a prior `helm registry login`.
  repository_username = local.chart_is_oci ? "license" : null
  repository_password = local.chart_is_oci ? var.nativelink_license_token : null

  # extra_values goes last so it wins the merge.
  values = compact([local.rendered_values, var.extra_values])

  lifecycle {
    precondition {
      condition     = !local.oauth2_enabled || var.oauth2.redirect_url_base != "" || local.ingress_enabled
      error_message = "oauth2 needs the UI's external URL: set oauth2.redirect_url_base, or turn on ingress so it is derived from the ui. host."
    }

    precondition {
      condition     = !local.chart_is_oci || var.nativelink_license_token != ""
      error_message = "chart_source points at the license-gated registry (${var.chart_source}), so nativelink_license_token is required — even for tier \"mvp\", whose images are public but whose CHART is not. Either supply the token, or set chart_source to a local chart directory or .tgz."
    }
  }

  # Postgres, Redis and MongoDB all have to come up before the API and ETL stop
  # crash-looping, and the chart runs migration Jobs as install hooks.
  timeout = 1800
  wait    = true

  # No post-renderer. Chart 1.2.0 needed postrender/oci-cas-store.sh to rewrite
  # the aws store blocks into oci ones; 1.2.1 renders cas.cloudProvider "oci"
  # natively from cas.oci.*, so the release is stock Helm again.

  # The addons are not merely nice-to-have ordering: the chart renders
  # ServiceMonitor and PodMonitor objects, and Helm fails the whole release with
  # "no matches for kind ServiceMonitor" if the operator CRDs are not already
  # established when this release is applied.
  depends_on = [
    oci_containerengine_node_pool.system,
    oci_containerengine_node_pool.workers,
    helm_release.kube_prometheus_stack,
    helm_release.metrics_server,
    helm_release.ingress_nginx,
  ]
}

# The controller's address is only knowable after its Service has been
# reconciled, so this is read at apply time rather than plan time.
data "kubernetes_service" "ingress_nginx" {
  count = var.features.ingress && var.cluster_addons.ingress_nginx ? 1 : 0

  metadata {
    name      = "ingress-nginx-controller"
    namespace = "ingress-nginx"
  }

  depends_on = [helm_release.ingress_nginx]
}

# oauth2-proxy builds an AES-256 cipher from this, so it must be exactly 32
# characters. random_password with special=false gives 32 alphanumerics.
resource "random_password" "oauth2_cookie" {
  count   = local.oauth2_enabled && var.oauth2.cookie_secret == "" ? 1 : 0
  length  = 32
  special = false
}
