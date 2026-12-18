#!/usr/bin/env bash
# Tests real TLS handshakes against each hardened surface.
# Runs openssl inside one debug pod on a control-plane node (the node's own
# OpenSSL, so no image is pulled besides the standard debug image).
# Changes nothing on the cluster.
#
# For each endpoint:
#   TLS1.2  accepted / rejected   (rejected is the goal)
#   HYBRID  the post-quantum hybrid group negotiated over TLS 1.3, or "-"
#
# Usage: scripts/verify.sh

set -uo pipefail
command -v oc >/dev/null || { echo "oc not found in PATH."; exit 2; }

NODE=$(oc get nodes -l node-role.kubernetes.io/control-plane -o name 2>/dev/null | head -1)
TOPO=$(oc get infrastructure cluster -o jsonpath='{.status.controlPlaneTopology}')
[[ -z $NODE ]] && NODE=$(oc get nodes -o name | head -1)
IP=$(oc get "$NODE" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' | awk '{print $1}')

API=$(oc get infrastructure cluster -o jsonpath='{.status.apiServerInternalURI}' | sed 's#^https://##')
INGRESS_HOST=$(oc get route canary -n openshift-ingress-canary -o jsonpath='{.spec.host}' 2>/dev/null)
[[ -z $INGRESS_HOST ]] && INGRESS_HOST=$(oc get route console -n openshift-console -o jsonpath='{.spec.host}' 2>/dev/null)
OAUTH_HOST=$(oc get route oauth-openshift -n openshift-authentication -o jsonpath='{.spec.host}' 2>/dev/null)

TARGETS="api=$API"
[[ -n $INGRESS_HOST ]] && TARGETS+=" ingress=$INGRESS_HOST:443"
[[ -n $OAUTH_HOST ]] && TARGETS+=" oauth=$OAUTH_HOST:443"
TARGETS+=" kubelet=$IP:10250"
if [[ $TOPO != External ]]; then
  TARGETS+=" etcd=$IP:2379 kube-controller-manager=$IP:10257 kube-scheduler=$IP:10259"
fi

# Runs on the node. $TARGETS is expanded here; \$ escapes run on the node.
REMOTE=$(cat <<EOF
v=\$(openssl version | awk '{print \$2}')
case \$v in 3.[5-9]*|[4-9]*) PQ=1 ;; *) PQ=0 ;; esac
echo "node OpenSSL \$v"
[ \$PQ = 1 ] || echo "node OpenSSL < 3.5: hybrid group cannot be tested from this node"
printf '%-24s %-9s %-22s %s\n' ENDPOINT TLS1.2 HYBRID RESULT
for t in $TARGETS; do
  name=\${t%%=*}; addr=\${t#*=}
  o12=\$(timeout 10 openssl s_client -connect "\$addr" -tls1_2 </dev/null 2>&1)
  if echo "\$o12" | grep -qE 'refused|resolve|timed out|No route' || [ -z "\$o12" ]; then
    printf '%-24s %-9s %-22s %s\n' "\$name" - - UNREACHABLE; continue
  fi
  if echo "\$o12" | grep -q 'Cipher is ' && ! echo "\$o12" | grep -q 'Cipher is (NONE)'; then t12=accepted; else t12=rejected; fi
  hy=-
  if [ \$PQ = 1 ]; then
    for g in X25519MLKEM768 SecP256r1MLKEM768 SecP384r1MLKEM1024; do
      if timeout 10 openssl s_client -connect "\$addr" -tls1_3 -groups \$g </dev/null 2>&1 | grep -q "Negotiated TLS1.3 group: \$g"; then hy=\$g; break; fi
    done
  fi
  if [ \$t12 = rejected ] && [ \$hy != - ]; then r="READY (TLS 1.3 only, PQ hybrid)"
  elif [ \$t12 = rejected ]; then r="TLS 1.3 only, no PQ hybrid yet (needs platform update)"
  elif [ \$hy != - ]; then r="ACTION: PQ hybrid offered but TLS 1.2 still accepted"
  else r="ACTION: TLS 1.2 accepted, no PQ hybrid"; fi
  printf '%-24s %-9s %-22s %s\n' "\$name" "\$t12" "\$hy" "\$r"
done
EOF
)

echo "Testing from ${NODE#node/} (takes about a minute)..."
oc debug "$NODE" -q -- chroot /host bash -c "$REMOTE" 2>&1 | grep -v -E '^(Starting|Removing|To use host binaries)'
echo
echo "Covers the surfaces this repository changes. For every other endpoint"
echo "(operators, passthrough routes, workloads) use the crypto dashboard live scan."
