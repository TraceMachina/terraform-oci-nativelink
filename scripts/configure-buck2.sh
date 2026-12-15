#!/usr/bin/env bash
#
# Point buck2-test at a live deployment, reading the endpoints from Terraform
# rather than having them pasted in by hand.
#
#   ./scripts/configure-buck2.sh [path-to-terraform-dir]
#
# The directory defaults to the current one: run it from the root you apply,
# such as examples/full.
#
# Rewrites buck2-test/.buckconfig (the CAS address) and
# buck2-test/platforms/defs.bzl (the container image). Both are idempotent.

set -euo pipefail

TF_DIR="${1:-.}"
BUCK_DIR="$(dirname "$0")/../buck2-test"

cd "$TF_DIR"
NS="$(terraform output -raw kubernetes_namespace 2>/dev/null || echo nativelink)"
IMAGE="$(terraform output -raw buck2_container_image)"
cd - >/dev/null

# The CAS address is only knowable from the cluster, not from Terraform state:
# the load balancer's IP is assigned by OCI after the Service is reconciled.
CAS_IP="$(kubectl ${KUBECTL_ARGS:-} -n "$NS" get svc \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.loadBalancer.ingress[0].ip}{"\n"}{end}' \
  | awk '/-cas-lb /{print $2}' | head -1)"

if [[ -z "$CAS_IP" ]]; then
  echo "error: the CAS Service has no external address yet." >&2
  echo "  kubectl -n $NS get svc -w   # wait for EXTERNAL-IP" >&2
  exit 1
fi

echo "CAS endpoint      : grpc://$CAS_IP:50051"
echo "container image   : $IMAGE"

# Replace the whole address line rather than substituting a CAS_HOST token, so
# re-running against a rebuilt cluster works too — the placeholder is gone after
# the first run.
python3 - "$BUCK_DIR/.buckconfig" "$CAS_IP" <<'PY'
import re, sys
path, ip = sys.argv[1], sys.argv[2]
s = open(path).read()
for key in ("engine_address", "action_cache_address", "cas_address"):
    s = re.sub(rf"^{key}(\s*)=.*$", lambda m: f"{key}{m.group(1)}= grpc://{ip}:50051",
               s, flags=re.M)
open(path, "w").write(s)
PY

python3 - "$BUCK_DIR/platforms/defs.bzl" "$IMAGE" <<'PY'
import re, sys
path, image = sys.argv[1], sys.argv[2]
s = open(path).read()
# NativeLink matches container-image EXACTLY against the worker's advertised
# docker_image, so this has to be the value Terraform reports, not an
# approximation of it.
s2, n = re.subn(r'("container_image": attrs\.string\(default = )"[^"]*"',
                lambda m: m.group(1) + f'"{image}"', s)
# n counts matches, not changes: re-running with the value already correct is a
# no-op and must not look like a failure to find the attribute.
assert n == 1, "container_image default not found in defs.bzl"
open(path, "w").write(s2)
PY

echo
echo "buck2-test configured. Smoke test:"
echo "  cd buck2-test && buck2 build //src:hello"
