#!/usr/bin/env bash
#
# Post-install verification. Checks the things that fail SILENTLY — a NativeLink
# install can report "deployed" and still be useless, so each check here targets
# a specific way that happens rather than just counting Ready pods.
#
#   ./scripts/verify-deployment.sh [namespace]
#
# Requires KUBECONFIG to point at the cluster, or --context passed through
# KUBECTL_ARGS. Never relies on the current-context, which drifts between
# clusters. Optional env vars for Object Storage write verification (tier
# "full"); the oci CLI reads OCI_CLI_PROFILE and OCI_CLI_AUTH itself:
#   OCI_BUCKET=$(terraform output -json object_storage_bucket | jq -r .bucket) \
#   OCI_CLI_PROFILE=nativelink OCI_CLI_AUTH=security_token ./scripts/verify-deployment.sh

set -uo pipefail

NS="${1:-nativelink}"
# KUBECTL_ARGS is a space-separated list of extra kubectl flags, e.g.
# "--context my-cluster"; split it deliberately rather than relying on
# unquoted expansion.
extra_args=()
read -r -a extra_args <<<"${KUBECTL_ARGS:-}"
# ${arr[@]+"${arr[@]}"} expands to nothing for an empty array, which plain
# "${arr[@]}" does not under set -u on bash 3 and 4.
KUBECTL=(kubectl ${extra_args[@]+"${extra_args[@]}"} --namespace "$NS")

pass=0 fail=0 warn=0
ok()   { printf '  \033[32mPASS\033[0m  %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; fail=$((fail+1)); }
note() { printf '  \033[33mWARN\033[0m  %s\n' "$1"; warn=$((warn+1)); }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$1"; }

hdr "Pods"
notready="$("${KUBECTL[@]}" get pods --no-headers 2>/dev/null \
  | awk '$3!="Running" && $3!="Completed" && $3!="Succeeded" {print $1" ("$3")"}')"
if [[ -z "$notready" ]]; then
  ok "every pod is Running or Completed"
else
  bad "pods not running:"; printf '        %s\n' $notready
fi

# Restarts are the signal that matters on a fresh install. CAS and the
# provisioner restarting a few times on a cold cluster is a known Redis DNS race
# and is benign (slow volume attach can stretch it to ~5); anything still
# climbing minutes later is not.
restarted=0
while read -r name restarts; do
  [[ -z "$name" ]] && continue
  (( restarts > 0 )) && restarted=1
  if   (( restarts == 0 )); then :
  elif (( restarts <= 5 )); then note "$name restarted ${restarts}x (cold-start Redis DNS race is expected here)"
  else bad "$name restarted ${restarts}x — not a cold-start race"
  fi
done < <("${KUBECTL[@]}" get pods --no-headers 2>/dev/null | awk '{print $1, $4}')
(( restarted == 0 )) && ok "no pod restarts"

hdr "CAS reachable over gRPC"
CAS_IP="$("${KUBECTL[@]}" get svc -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.loadBalancer.ingress[0].ip}{"\n"}{end}' 2>/dev/null | awk '/-cas-lb /{print $2}')"
if [[ -n "$CAS_IP" ]]; then
  ok "CAS load balancer has an address: $CAS_IP"
  if command -v grpcurl >/dev/null 2>&1; then
    if grpcurl -plaintext -max-time 10 "$CAS_IP:50051" list >/dev/null 2>&1; then
      ok "CAS answers gRPC reflection on :50051"
    else
      note "CAS did not answer gRPC reflection (reflection may be off; not conclusive)"
    fi
  fi
else
  bad "CAS load balancer has no external address"
fi

hdr "Object storage is actually being written"
# The single most valuable check here. A CAS with a bad CA bundle or wrong
# credentials looks completely healthy until the first large blob, because
# sub-threshold blobs go to Redis and never touch the bucket at all.
if command -v oci >/dev/null 2>&1 && [[ -n "${OCI_BUCKET:-}" ]]; then
  n="$(oci os object list --bucket-name "$OCI_BUCKET" --query 'length(data)' 2>/dev/null)"
  if [[ "${n:-0}" -gt 0 ]]; then
    ok "bucket $OCI_BUCKET holds $n objects"
  else
    note "bucket $OCI_BUCKET is empty — expected until a build above cas.lowerStoreSizeThresholdBytes (4M) runs"
  fi
else
  note "set OCI_BUCKET (and OCI_CLI_PROFILE / OCI_CLI_AUTH for a session profile) to check bucket writes"
fi

hdr "CAS store provider and Service"
# The oci provider is rendered from cas.oci.*; a full-tier release whose
# config still says aws is running a stale chart or values.
cascm="$("${KUBECTL[@]}" get cm -o name 2>/dev/null | grep -- '-cas-config$' | head -1)"
if [[ -n "$cascm" ]]; then
  cfg="$("${KUBECTL[@]}" get "$cascm" -o jsonpath='{.data.cas\.json}' 2>/dev/null)"
  oci_n="$(grep -c '"provider": "oci"' <<<"$cfg" || true)"
  aws_n="$(grep -c '"provider": "aws"' <<<"$cfg" || true)"
  if (( aws_n > 0 )); then
    bad "CAS config has $aws_n aws store block(s): the release is not rendering the oci provider"
  elif (( oci_n > 0 )); then
    ok "CAS config uses the oci provider ($oci_n store blocks)"
  else
    note "CAS config has no cloud object store (filesystem tier, expected for tier mvp)"
  fi
else
  bad "no -cas-config ConfigMap found"
fi
aff="$("${KUBECTL[@]}" get svc -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.name}={.spec.sessionAffinity}{"\n"}{end}' 2>/dev/null | grep -- '-cas-lb=' || true)"
if grep -q "ClientIP" <<<"$aff"; then
  bad "CAS Service sets sessionAffinity ClientIP; OCI's cloud-controller rejects it and the LB never gets an address"
elif [[ -n "$aff" ]]; then
  ok "CAS Service has no ClientIP affinity ($aff)"
fi

hdr "CAS log — the failures that do not crash the pod"
logs="$("${KUBECTL[@]}" logs -l app.kubernetes.io/component=cas --tail=400 --all-containers 2>/dev/null)"
for pat in "UnknownIssuer:certificate" "NoSuchBucket" "SignatureDoesNotMatch" "AccessDenied" "InvalidAccessKeyId"; do
  if grep -qi "$pat" <<<"$logs"; then
    bad "CAS log contains '$pat' — object storage is misconfigured"
  fi
done
grep -qi "UnknownIssuer\|NoSuchBucket\|SignatureDoesNotMatch\|AccessDenied\|InvalidAccessKeyId" <<<"$logs" \
  || ok "no TLS or object-storage credential errors in the CAS log"

hdr "Scheduler and workers"
wp="$("${KUBECTL[@]}" get deploy -o name 2>/dev/null | grep -c worker-provisioner)"
if (( wp > 0 )); then
  ok "worker-provisioner is deployed"
  plog="$("${KUBECTL[@]}" logs -l app.kubernetes.io/component=worker-provisioner --tail=200 2>/dev/null)"
  if grep -qi "password missing\|invalid configuration\|connection refused" <<<"$plog"; then
    bad "provisioner cannot reach Postgres or Redis"
  else
    ok "provisioner has no connection errors"
  fi
  # minWorkers 0 means an idle cluster legitimately has none.
  n="$("${KUBECTL[@]}" get pods -l app=nativelink-worker --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  note "provisioned workers right now: $n (0 is correct while nothing is queued)"
else
  n="$("${KUBECTL[@]}" get pods -l app.kubernetes.io/component=worker --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  (( n > 0 )) && ok "$n static worker pod(s)" || bad "no worker pods"
fi

hdr "Web stack"
# Tier "mvp" deploys no web stack at all; only complain when part of it exists.
webn="$("${KUBECTL[@]}" get deploy --no-headers 2>/dev/null | grep -c -- '-onprem' || true)"
if (( webn == 0 )); then
  note "no web stack deployed (tier mvp, or webOnPrem.enabled false)"
else
  for c in ui-onprem api-onprem etl-onprem; do
    d="$("${KUBECTL[@]}" get deploy --no-headers 2>/dev/null | awk -v c="$c" '$1 ~ c {print $1" "$2}')"
    [[ -n "$d" ]] && ok "$d" || bad "$c not found"
  done
fi

hdr "Monitoring"
# Captured first, not piped: with pipefail, grep -q closing the pipe early makes
# kubectl exit non-zero and the whole test read as "no CRD".
apires="$(kubectl ${extra_args[@]+"${extra_args[@]}"} api-resources 2>/dev/null || true)"
if grep -q '^servicemonitors' <<<"$apires"; then
  sm="$(kubectl ${extra_args[@]+"${extra_args[@]}"} get servicemonitors.monitoring.coreos.com -A --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  (( sm > 0 )) && ok "$sm ServiceMonitors registered" || bad "operator CRDs present but no ServiceMonitors rendered — features.monitoring off?"
else
  note "no ServiceMonitor CRD on this cluster (cluster_addons.monitoring off, or tier mvp)"
fi

hpa="$("${KUBECTL[@]}" get hpa --no-headers 2>/dev/null)"
if [[ -n "$hpa" ]]; then
  if grep -q "<unknown>" <<<"$hpa"; then
    bad "HPA targets read <unknown> — metrics-server is not serving metrics.k8s.io"
  else
    ok "HPA has live metrics: $(awk '{print $1}' <<<"$hpa" | tr '\n' ' ')"
  fi
else
  note "no HPA objects"
fi

printf '\n\033[1mSummary\033[0m  %d passed, %d failed, %d warnings\n' "$pass" "$fail" "$warn"
exit $(( fail > 0 ? 1 : 0 ))
