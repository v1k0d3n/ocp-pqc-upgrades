#!/usr/bin/env bash
# Read-only checks before changing any TLS profile.
# Changes nothing on the cluster. Run from the repository root.
#
# Exit code: 0 = no FAIL, 1 = at least one FAIL.
# BLOCK lines name a step to replace with README 'Existing KubeletConfig'.

set -uo pipefail

FAIL=0
pass() { printf '  PASS  %s\n' "$*"; }
warn() { printf '  WARN  %s\n' "$*"; }
fail() { printf '  FAIL  %s\n' "$*"; FAIL=1; }
info() { printf '  ----  %s\n' "$*"; }
BLOCKED=""
block() { printf '  BLOCK %s\n' "$*"; BLOCKED+="$1 "; }
hdr()  { printf '\n== %s ==\n' "$*"; }

param() { sed -n "s/^$1=//p" params/params.env | tail -1; }

[[ -f params/params.env ]] || { echo "Run from the repository root."; exit 2; }
command -v oc >/dev/null || { echo "oc not found in PATH."; exit 2; }

INGRESS=$(param INGRESS_CONTROLLER_NAME)
WORKER_POOL=$(param WORKER_POOL)
CP_POOL=$(param CONTROL_PLANE_POOL)

hdr "Access"
if oc whoami >/dev/null 2>&1; then pass "logged in"; else fail "not logged in (run: oc login)"; exit 1; fi
for r in "patch apiservers.config.openshift.io" \
         "patch ingresscontrollers.operator.openshift.io -n openshift-ingress-operator" \
         "create kubeletconfigs.machineconfiguration.openshift.io"; do
  # shellcheck disable=SC2086
  if [[ $(oc auth can-i $r 2>/dev/null) == yes ]]; then pass "can $r"; else fail "cannot $r (cluster-admin required)"; fi
done

hdr "Cluster"
info "version: $(oc get clusterversion version -o jsonpath='{.status.desired.version}')"
TOPO=$(oc get infrastructure cluster -o jsonpath='{.status.controlPlaneTopology}')
info "platform: $(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.type}'), control plane topology: $TOPO"
if [[ $TOPO == External ]]; then
  warn "hosted control plane: Steps 3 and 4 are managed by the hosting cluster or provider. Do Steps 1 and 2 only."
fi

hdr "Cluster health (do not start on an unhealthy cluster)"
BAD=$(oc get co -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .status.conditions[*]}{.type}={.status}{" "}{end}{"\n"}{end}' \
  | awk '{for (i = 2; i <= NF; i++) if ($i == "Available=False" || $i == "Degraded=True" || $i == "Progressing=True") {print $1; next}}')
if [[ -z $BAD ]]; then pass "all ClusterOperators Available, not Degraded, not Progressing"; else fail "ClusterOperators not stable: $(echo "$BAD" | tr '\n' ' ')"; fi

while read -r name updated degraded paused count; do
  [[ -z $name ]] && continue
  if [[ $updated != True || $degraded == True ]]; then fail "MachineConfigPool $name: Updated=$updated Degraded=$degraded"
  elif [[ $paused == true ]]; then warn "MachineConfigPool $name is paused: kubelet changes will not roll out until unpaused"
  else pass "MachineConfigPool $name updated ($count machines)"; fi
done < <(oc get mcp -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Updated")].status}{" "}{.status.conditions[?(@.type=="Degraded")].status}{" "}{.spec.paused}{" "}{.status.machineCount}{"\n"}{end}')

hdr "params/params.env"
if oc get ingresscontroller "$INGRESS" -n openshift-ingress-operator >/dev/null 2>&1; then
  pass "IngressController '$INGRESS' exists"
else
  fail "IngressController '$INGRESS' not found (set INGRESS_CONTROLLER_NAME)"
fi
for p in "$WORKER_POOL" "$CP_POOL"; do
  if oc get mcp "$p" >/dev/null 2>&1; then
    pass "MachineConfigPool '$p' exists ($(oc get mcp "$p" -o jsonpath='{.status.machineCount}') machines)"
  else
    fail "MachineConfigPool '$p' not found (set WORKER_POOL / CONTROL_PLANE_POOL)"
  fi
done

hdr "Current TLS profiles (unset = inherits; platform default is Intermediate = TLS 1.2+)"
show() { local v; v=$(oc get "$@" -o jsonpath='{.spec.tlsSecurityProfile.type}' 2>/dev/null); echo "${v:-unset}"; }
info "APIServer cluster: $(show apiserver cluster)"
info "kube-apiserver effective minimum: $(oc get kubeapiserver cluster -o jsonpath='{.spec.observedConfig.servingInfo.minTLSVersion}' 2>/dev/null)"
while read -r ic min; do
  [[ -z $ic ]] && continue
  info "IngressController $ic: $(show ingresscontroller "$ic" -n openshift-ingress-operator) (effective minimum: ${min:-unknown})"
done < <(oc get ingresscontroller -n openshift-ingress-operator -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.tlsProfile.minTLSVersion}{"\n"}{end}')
NIC=$(oc get ingresscontroller -n openshift-ingress-operator -o name | wc -l | tr -d ' ')
[[ $NIC -gt 1 ]] && warn "$NIC IngressControllers found: repeat Step 1 for each one you want hardened"

hdr "Existing KubeletConfigs (the MCO does not merge them: the newest overrides older ones per pool)"
FOUND_KC=0
while read -r kc; do
  [[ -z $kc || $kc == tls13-prep-* ]] && continue
  FOUND_KC=1
  if [[ -n $(oc get kubeletconfig "$kc" -o jsonpath='{.spec.machineConfigPoolSelector.matchExpressions}') ]]; then
    warn "KubeletConfig $kc uses matchExpressions: check by hand whether it targets $WORKER_POOL or $CP_POOL"
    continue
  fi
  SEL=$(oc get kubeletconfig "$kc" -o go-template='{{range $k, $v := .spec.machineConfigPoolSelector.matchLabels}}{{$k}}={{$v}},{{end}}')
  SEL=${SEL%,}
  POOLS=$( [[ -n $SEL ]] && oc get mcp -l "$SEL" -o jsonpath='{.items[*].metadata.name}' )
  TLS=$(oc get kubeletconfig "$kc" -o jsonpath='{.spec.tlsSecurityProfile.type}')
  for p in $POOLS; do
    if [[ $p == "$WORKER_POOL" || $p == "$CP_POOL" ]]; then
      if [[ $p == "$WORKER_POOL" ]]; then step=Step-2; else step=Step-3; fi
      block "$step" "KubeletConfig $kc targets pool $p (tls=${TLS:-unset}). Do not run $step: it would override that KubeletConfig. Use README 'Existing KubeletConfig'."
    else
      info "KubeletConfig $kc targets pool $p (not in params)"
    fi
  done
  [[ -z $POOLS ]] && info "KubeletConfig $kc targets no pool"
done < <(oc get kubeletconfig -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
[[ $FOUND_KC -eq 0 ]] && pass "none besides tls13-prep"

hdr "Routes"
PT=$(oc get route -A -o jsonpath='{range .items[*]}{.spec.tls.termination}{"\n"}{end}' | grep -c '^passthrough$')
info "passthrough routes: $PT (Step 1 does not change these: the workload terminates TLS)"

hdr "Node TLS library (needed by scripts/verify.sh for ML-KEM checks)"
NODE=$(oc get nodes -l node-role.kubernetes.io/control-plane -o name 2>/dev/null | head -1)
[[ -z $NODE ]] && NODE=$(oc get nodes -o name | head -1)
info "node OS: $(oc get "$NODE" -o jsonpath='{.status.nodeInfo.osImage}')"

hdr "Server-side dry run of every step (validates against your API, changes nothing)"
for d in steps/*/; do
  if out=$(oc apply -k "$d" --server-side --field-manager=tls13-prep --dry-run=server 2>&1); then
    pass "${d%/}"
  else
    fail "${d%/}: $out"
  fi
done

echo
[[ -n $BLOCKED ]] && echo "Skip: ${BLOCKED}(use README 'Existing KubeletConfig' for those pools)"
if [[ $FAIL -eq 0 ]]; then echo "PREFLIGHT OK"; else echo "PREFLIGHT FAILED: fix every FAIL above before continuing."; fi
exit $FAIL
