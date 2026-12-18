#!/usr/bin/env bash
# Offline test: every step renders, substitutes params, and never emits the
# params ConfigMap. Needs kubectl or oc. No cluster access.
set -euo pipefail
cd "$(dirname "$0")/.."
K=${KUSTOMIZE:-$(command -v oc >/dev/null && echo "oc kustomize" || echo "kubectl kustomize")}
fail() { echo "FAIL: $*"; exit 1; }

for d in steps/*/; do
  out=$($K "$d")
  grep -q 'kind: ConfigMap' <<<"$out" && fail "$d emits the params ConfigMap"
  grep -q 'type: Modern' <<<"$out" || fail "$d does not set the Modern profile"
  echo "ok  $d"
done

# Substitution: build a copy with non-default params.
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
cp -R params base steps "$TMP"/
cat > "$TMP/params/params.env" <<P
INGRESS_CONTROLLER_NAME=sharded
WORKER_POOL=infra-gpu
CONTROL_PLANE_POOL=master
P
$K "$TMP/steps/1-ingress" | grep -q 'name: sharded' || fail "ingress name not substituted"
w=$($K "$TMP/steps/2-kubelet-workers")
grep -q 'name: tls13-prep-infra-gpu' <<<"$w" || fail "kubelet name not substituted"
grep -q 'key: pools.operator.machineconfiguration.openshift.io/infra-gpu' <<<"$w" || fail "pool selector not substituted"
echo "ok  params substitution"
