# ─────────────────────────────────────────────────────────────────────────────
# Cluster addons
#
# These are prerequisites, not decoration. The NativeLink chart renders objects
# that simply do not exist on a bare OKE cluster:
#
#   cas.serviceMonitor / workers.podMonitor / redis.metrics.serviceMonitor
#       need monitoring.coreos.com CRDs. Without them Helm fails the release
#       with "no matches for kind ServiceMonitor".
#   cas.hpa / workers.specs[*].hpa
#       need metrics.k8s.io, which OKE does not install by default. The
#       HorizontalPodAutoscaler is created either way but reports
#       <unknown>/<target> forever and never scales.
#   ingress / webOnPrem.ui.ingress
#       need an IngressClass with a controller behind it.
#
# OKE ships the block-volume CSI driver, so no storage addon is needed; the
# chart's PVCs bind against the default "oci-bv" StorageClass.
# ─────────────────────────────────────────────────────────────────────────────

locals {
  addons = var.cluster_addons

  # Both ingress paths terminate on one controller. CAS speaks gRPC, so the
  # controller sits behind an OCI *network* load balancer: an NLB forwards TCP
  # untouched and HTTP/2 survives end to end. The L7 load balancer would
  # terminate the connection and re-originate it, which gRPC does not survive.
  ingress_nginx_values = yamlencode({
    controller = {
      service = {
        # Required by the is-preserve-source annotation below: OCI refuses that
        # annotation on a Service whose policy is Cluster. Local also gives the
        # controller real client addresses, which is what makes its access logs
        # and any per-source rules meaningful.
        externalTrafficPolicy = "Local"
        annotations = {
          "oci.oraclecloud.com/load-balancer-type"                                = "nlb"
          "oci-network-load-balancer.oraclecloud.com/subnet"                      = oci_core_subnet.lb.id
          "oci-network-load-balancer.oraclecloud.com/oci-network-security-groups" = oci_core_network_security_group.ingress_lb.id
          "oci-network-load-balancer.oraclecloud.com/internal"                    = var.ingress_load_balancer == "internal" ? "true" : "false"
          "oci-network-load-balancer.oraclecloud.com/is-preserve-source"          = "true"
        }
      }

      # A cache artifact is not a web form. The default 1m body cap rejects any
      # blob above it, and the default 60s read timeout kills long-running
      # Execute streams mid-build.
      config = {
        "proxy-body-size"           = "0"
        "proxy-read-timeout"        = "3600"
        "proxy-send-timeout"        = "3600"
        "grpc-read-timeout"         = "3600"
        "grpc-send-timeout"         = "3600"
        "use-http2"                 = "true"
        "allow-snippet-annotations" = "true"
        # Bazel sends its request metadata in a header with dots in its name,
        # which nginx drops by default; NativeLink then cannot tell which build
        # or target an action belongs to. It also passes names with underscores,
        # for every Ingress here: give other applications a controller of their own.
        "ignore-invalid-headers" = "false"
      }

      admissionWebhooks = { enabled = true }
      nodeSelector      = { "nativelink.com/pool" = "system" }
      resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { cpu = "1", memory = "1Gi" }
      }
    }
  })

  # Scrapes the chart's ServiceMonitors and PodMonitors. Deliberately modest:
  # this is an observability backend for a test bed, not a production TSDB.
  kube_prometheus_values = yamlencode({
    # The chart's monitors carry no `release` label, so the operator must be
    # told to select every monitor in the cluster rather than only its own.
    prometheus = {
      prometheusSpec = {
        serviceMonitorSelectorNilUsesHelmValues = false
        podMonitorSelectorNilUsesHelmValues     = false
        ruleSelectorNilUsesHelmValues           = false
        retention                               = "7d"
        nodeSelector                            = { "nativelink.com/pool" = "system" }
        resources = {
          requests = { cpu = "200m", memory = "1Gi" }
          limits   = { cpu = "1", memory = "2Gi" }
        }
        storageSpec = {
          volumeClaimTemplate = {
            spec = {
              storageClassName = "oci-bv"
              accessModes      = ["ReadWriteOnce"]
              resources        = { requests = { storage = "${var.prometheus_pvc_size_gbs}Gi" } }
            }
          }
        }
      }
    }

    grafana = {
      enabled       = var.cluster_addons.grafana
      adminPassword = try(random_password.grafana[0].result, "")
      nodeSelector  = { "nativelink.com/pool" = "system" }
      resources = {
        requests = { cpu = "50m", memory = "128Mi" }
        limits   = { cpu = "500m", memory = "512Mi" }
      }
    }

    # Node-level metrics are not what this cluster is being observed for, and
    # kube-state-metrics alone covers the pod-level view the NativeLink
    # dashboards use.
    nodeExporter = { enabled = false }
    alertmanager = { enabled = false }
    prometheusOperator = {
      nodeSelector = { "nativelink.com/pool" = "system" }
      resources = {
        requests = { cpu = "50m", memory = "128Mi" }
        limits   = { cpu = "500m", memory = "512Mi" }
      }
    }
  })
}

resource "random_password" "grafana" {
  count   = local.addons.monitoring && local.addons.grafana ? 1 : 0
  length  = 20
  special = false
}

# ── metrics-server ───────────────────────────────────────────────────────────

resource "helm_release" "metrics_server" {
  count = local.addons.metrics_server ? 1 : 0

  name             = "metrics-server"
  namespace        = "kube-system"
  repository       = "https://kubernetes-sigs.github.io/metrics-server/"
  chart            = "metrics-server"
  version          = var.addon_versions.metrics_server
  create_namespace = false

  timeout = 600
  wait    = true

  values = [yamlencode({
    args         = ["--kubelet-insecure-tls"]
    nodeSelector = { "nativelink.com/pool" = "system" }
    resources = {
      requests = { cpu = "50m", memory = "128Mi" }
      limits   = { cpu = "200m", memory = "256Mi" }
    }
  })]

  depends_on = [
    oci_containerengine_node_pool.system,
    oci_containerengine_node_pool.workers,
  ]
}

# ── kube-prometheus-stack ────────────────────────────────────────────────────

resource "kubernetes_namespace" "monitoring" {
  count = local.addons.monitoring ? 1 : 0

  metadata {
    name = "monitoring"
  }

  depends_on = [oci_containerengine_node_pool.system]
}

resource "helm_release" "kube_prometheus_stack" {
  count = local.addons.monitoring ? 1 : 0

  name       = "kube-prometheus-stack"
  namespace  = kubernetes_namespace.monitoring[0].metadata[0].name
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-prometheus-stack"
  version    = var.addon_versions.kube_prometheus_stack

  values = [local.kube_prometheus_values]

  # The CRDs are large enough that the default 300s apply routinely times out
  # on a cold cluster.
  timeout = 1200
  wait    = true

  depends_on = [
    oci_containerengine_node_pool.system,
    oci_containerengine_node_pool.workers,
  ]
}

# ── ingress-nginx ────────────────────────────────────────────────────────────

resource "helm_release" "ingress_nginx" {
  count = local.addons.ingress_nginx ? 1 : 0

  name             = "ingress-nginx"
  namespace        = "ingress-nginx"
  repository       = "https://kubernetes.github.io/ingress-nginx"
  chart            = "ingress-nginx"
  version          = var.addon_versions.ingress_nginx
  create_namespace = true

  values = [local.ingress_nginx_values]

  timeout = 900
  wait    = true

  depends_on = [
    oci_containerengine_node_pool.system,
    oci_containerengine_node_pool.workers,
  ]
}

# ─────────────────────────────────────────────────────────────────────────────
# Certificates for the ingress hosts
#
# Only when ingress_acme_email is set. Without it the module either takes a
# certificate the caller supplies (ingress_tls_cert_pem) or serves plaintext,
# and neither installs cert-manager.
# ─────────────────────────────────────────────────────────────────────────────

resource "helm_release" "cert_manager" {
  count = local.acme_requested ? 1 : 0

  name             = "cert-manager"
  namespace        = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = var.addon_versions.cert_manager
  create_namespace = true

  # The CRDs come from the chart rather than a separate kubectl apply, so an
  # uninstall takes them with it and the issuer below has something to be.
  set {
    name  = "crds.enabled"
    value = "true"
  }

  set {
    name  = "nodeSelector.nativelink\\.com/pool"
    value = "system"
  }

  timeout = 600
  wait    = true

  depends_on = [
    oci_containerengine_node_pool.system,
    helm_release.ingress_nginx,
  ]
}

resource "helm_release" "acme_issuer" {
  count = local.acme_requested ? 1 : 0

  name      = local.acme_issuer_name
  namespace = "cert-manager"
  chart     = "${path.module}/charts/acme-issuer"

  set {
    name  = "email"
    value = var.ingress_acme_email
  }

  set {
    name  = "server"
    value = var.ingress_acme_staging ? "https://acme-staging-v02.api.letsencrypt.org/directory" : "https://acme-v02.api.letsencrypt.org/directory"
  }

  # cert-manager's webhook refuses admission until it is serving, and the
  # release above only waits for the Deployment. Retrying here is cheaper than
  # a failed apply an operator has to rerun.
  timeout = 300
  wait    = true

  depends_on = [helm_release.cert_manager]
}
