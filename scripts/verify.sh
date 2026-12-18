#!/usr/bin/env bash
# Tests real TLS handshakes against each surface this repository changes.
# Runs openssl inside one debug pod on a control-plane node, using the
# node's own OpenSSL. Changes nothing on the cluster.
#
# For each endpoint:
#   TLS1.2  accepted | rejected | unreachable | unknown   (rejected is the goal)
#   HYBRID  post-quantum hybrid group negotiated over TLS 1.3, or "-"
#
# Exit code: 0 = every endpoint answered and rejected TLS 1.2,
#            1 = otherwise (accepted, unknown, unreachable, or no results).

# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
require_oc
load_params

TOPO=$(oc_read get infrastructure cluster -o jsonpath='{.status.controlPlaneTopology}') || die "could not read infrastructure"
NODE=$(control_plane_node) || die "could not read nodes"
[[ -n $NODE ]] || { NODE=$(oc_read get nodes -o name | head -1) || die "could not read nodes"; }
[[ -n $NODE ]] || die "no node to test from"

API=$(oc_read get infrastructure cluster -o jsonpath='{.status.apiServerInternalURI}') || die "could not read infrastructure"
API=${API#https://}
INGRESS_HOST=$(route_host openshift-ingress-canary canary) || INGRESS_HOST=""
[[ -z $INGRESS_HOST ]] && { INGRESS_HOST=$(route_host openshift-console console) || INGRESS_HOST=""; }
OAUTH_HOST=$(route_host openshift-authentication oauth-openshift) || OAUTH_HOST=""

# name=address=step
TARGETS=""
[[ -n $INGRESS_HOST ]] && TARGETS+=" ingress=$INGRESS_HOST:443=1"
WN=$(pool_node "$WORKER_POOL") || WN=""
[[ -n $WN ]] && { WIP=$(node_ip "$WN") || WIP=""; [[ -n $WIP ]] && TARGETS+=" kubelet-$WORKER_POOL=$WIP:10250=2"; }
if [[ $TOPO != External ]]; then
  CN=$(pool_node "$CONTROL_PLANE_POOL") || CN=""
  [[ -z $CN ]] && CN=$NODE
  CIP=$(node_ip "$CN") || die "could not read control-plane node address"
  TARGETS+=" kubelet-$CONTROL_PLANE_POOL=$CIP:10250=3 api=$API=4"
  [[ -n $OAUTH_HOST ]] && TARGETS+=" oauth=$OAUTH_HOST:443=4"
  TARGETS+=" etcd=$CIP:2379=4 kube-controller-manager=$CIP:10257=4 kube-scheduler=$CIP:10259=4"
fi

read -r -d '' REMOTE <<'EOF'
PQ=0
openssl list -kem-algorithms 2>/dev/null | grep -qi mlkem && PQ=1
echo "node $(openssl version | awk '{print $1, $2}')"
[ $PQ = 1 ] || echo "node OpenSSL has no ML-KEM: hybrid groups are not tested"
printf '%-24s %-5s %-11s %-20s %s\n' ENDPOINT STEP TLS1.2 HYBRID RESULT
for t in $TARGETS; do
  name=${t%%=*}; rest=${t#*=}; addr=${rest%=*}; step=${rest##*=}
  classify
  hy=-
  if [ $PQ = 1 ] && [ $c != unreachable ]; then
    for g in X25519MLKEM768 SecP256r1MLKEM768 SecP384r1MLKEM1024; do
      if timeout 10 openssl s_client -connect "$addr" -tls1_3 -groups $g </dev/null 2>&1 | grep -q "Negotiated TLS1.3 group: $g"; then hy=$g; break; fi
    done
  fi
  case $c in
    rejected) if [ $hy != - ]; then r="READY (TLS 1.3 only, PQ hybrid)"; else r="TLS 1.3 only, no PQ hybrid yet"; fi ;;
    accepted) r="ACTION: TLS 1.2 still accepted" ;;
    unreachable) r="UNREACHABLE" ;;
    *) r="UNKNOWN: unexpected handshake result" ;;
  esac
  printf '%-24s %-5s %-11s %-20s %s\n' "$name" "$step" "$c" "$hy" "$r"
done
echo VERIFY-END
EOF
# Prepend the shared classifier as a function. No ${var/pat/rep}: bash 5.2+
# expands "&" in the replacement, which corrupts the 2>&1 and && in it.
REMOTE="classify() {
$TLS12_CLASSIFY
}
$REMOTE"

say "Testing from ${NODE#node/} (about a minute)..."
OUT=$(on_node "$NODE" "TARGETS='$TARGETS'
$REMOTE")
say "${OUT/VERIFY-END/}"
say "Covers the surfaces this repository changes. For every other endpoint"
say "(operators, passthrough routes, workloads) use the crypto dashboard live scan."

grep -q '^VERIFY-END$' <<<"$OUT" || { say "ERROR: the test did not run to completion"; exit 1; }
ROWS=$(grep -E '^[a-z][-a-z0-9]* +[0-9/]+ +(accepted|rejected|unreachable|unknown) ' <<<"$OUT")
[[ -n $ROWS ]] || { say "ERROR: no results"; exit 1; }
if grep -q -E ' (accepted|unreachable|unknown) ' <<<"$ROWS"; then exit 1; fi
exit 0
