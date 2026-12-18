#!/usr/bin/env bash
# shellcheck disable=SC2329  # file-wide: oc() is redefined per test and called through lib.sh
# Offline tests for scripts/lib.sh decision logic. No cluster: `oc` is a
# shell function returning canned output for each test. Runs in CI.

# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
PASSED=0 FAILED=0
ok()  { PASSED=$((PASSED + 1)); printf 'ok    %s\n' "$1"; }
bad() { FAILED=$((FAILED + 1)); printf 'FAIL  %s\n' "$1"; }
expect_rc() { # <name> <expected rc> <command...>
  local name=$1 want=$2 rc; shift 2
  "$@" >/dev/null 2>&1; rc=$?
  if [[ $rc == "$want" ]]; then ok "$name"; else bad "$name (exit $rc, want $want)"; fi
}
expect_out() { # <name> <expected output> <command...>
  local name=$1 want=$2 got; shift 2
  got=$("$@" 2>/dev/null)
  if [[ $got == "$want" ]]; then ok "$name"; else bad "$name (got '$got', want '$want')"; fi
}

# ------------------------------------------------------------ membership
expect_rc  "word_in: exact match"                0 word_in worker "master worker "
expect_rc  "word_in: worker is not worker-hp"    1 word_in worker "worker-hp "
expect_rc  "word_in: empty list"                 1 word_in worker ""

# ------------------------------------------------------------ oc failures
oc() { return 1; }
expect_rc  "oc_read: failure returns 3"                    3 oc_read get mcp
expect_rc  "pool_machines: read failure returns 3"         3 pool_machines worker
expect_rc  "kubeletconfigs_in_pools: read failure returns 3" 3 kubeletconfigs_in_pools worker
expect_rc  "affected_pools: read failure returns 3"        3 affected_pools worker
expect_rc  "cos_unstable: read failure returns 3"          3 cos_unstable
expect_rc  "pools_not_updated: read failure returns 3"     3 pools_not_updated
expect_rc  "cluster_stable_for: read failure is not stable" 1 cluster_stable_for 0
expect_rc  "ingress_settled: read failure keeps waiting"   1 ingress_settled default VersionTLS13

oc() { echo ""; }
expect_rc  "pool_machines: empty value returns 3"          3 pool_machines worker
expect_rc  "cos_unstable: empty list returns 3"            3 cos_unstable
oc() { echo "abc"; }
expect_rc  "pool_machines: non-numeric returns 3"          3 pool_machines worker
expect_rc  "pools_settled: no pools is a failure (2)"      2 pools_settled

# ------------------------------------------------------------ ClusterOperators
oc() { printf 'insights Available=True ClusterTransferAvailable=False Degraded=False Progressing=False\nfoo Available=True Degraded=True Progressing=False\n'; }
expect_out "cos_unstable: exact condition match only"      "foo" cos_unstable

# ------------------------------------------------------------ route_host
oc() { case "$*" in *spec.host*) echo "" ;; *status.ingress*) echo "canary.apps.example.com" ;; *) return 1 ;; esac; }
expect_out "route_host: falls back to the admitted host"   "canary.apps.example.com" route_host ns canary
oc() { case "$*" in *spec.host*) echo "a.apps.example.com" ;; *) return 1 ;; esac; }
expect_out "route_host: spec.host first"                   "a.apps.example.com" route_host ns a
oc() { return 1; }
expect_rc  "route_host: read failure returns 3"            3 route_host ns a

# ------------------------------------------------------------ ingress_probe_host
ROUTES=""
oc() { printf '%b' "$ROUTES"; }
ROUTES='openshift-ingress-canary/canary passthrough default=canary.apps.example.com=True \nopenshift-console/console reencrypt default=console.apps.example.com=True \napp/a edge default=a.apps.example.com=True \n'
expect_out "ingress_probe_host: console preferred, canary (passthrough) skipped" "console.apps.example.com" ingress_probe_host default
ROUTES='openshift-ingress-canary/canary passthrough default=canary.apps.example.com=True \napp/b edge default=b.apps.example.com=False \napp/a edge default=a.apps.example.com=True \n'
expect_out "ingress_probe_host: only admitted edge/re-encrypt"   "a.apps.example.com" ingress_probe_host default
ROUTES='app/a edge default=a.apps.example.com=True sharded=a.shard.example.com=True \n'
expect_out "ingress_probe_host: host of the named IngressController" "a.shard.example.com" ingress_probe_host sharded
ROUTES='openshift-ingress-canary/canary passthrough default=canary.apps.example.com=True \napp/c  default=c.apps.example.com=True \n'
expect_out "ingress_probe_host: none (passthrough and plain HTTP only)" "" ingress_probe_host default
oc() { return 1; }
expect_rc  "ingress_probe_host: read failure returns 3"          3 ingress_probe_host default

# ------------------------------------------------------------ pool selector label
oc() { echo '{"machineconfiguration.openshift.io/mco-built-in":"","pools.operator.machineconfiguration.openshift.io/worker":""}'; }
expect_rc  "pool_has_selector_label: built-in worker"            0 pool_has_selector_label worker
oc() { echo '{"machineconfiguration.openshift.io/role":"infra"}'; }
expect_rc  "pool_has_selector_label: custom pool without it"     1 pool_has_selector_label infra
oc() { echo '{"pools.operator.machineconfiguration.openshift.io/worker-hp":""}'; }
expect_rc  "pool_has_selector_label: worker is not worker-hp"    1 pool_has_selector_label worker
oc() { return 1; }
expect_rc  "pool_has_selector_label: read failure returns 3"     3 pool_has_selector_label infra

# ------------------------------------------------------------ pool_files_below_tls13
MCFILES=""
oc() { case "$*" in *spec.configuration.name*) echo rendered-x ;; "get mc rendered-x"*) printf '%s\n' "$MCFILES" ;; *) return 1 ;; esac; }
MCFILES='/etc/kubernetes/manifests/criometricsproxy.yaml||data:,args%3A%0A%20%20-%20--tls-min-version%3DVersionTLS12%0A
/etc/kubernetes/kubelet.conf||data:text/plain;charset=utf-8;base64,a2luZDogS3ViZWxldENvbmZpZ3VyYXRpb24KdGxzTWluVmVyc2lvbjogVmVyc2lvblRMUzEyCg==
/etc/x||data:,hello%0A'
expect_out "files below 1.3: URL-encoded and base64 found" "$(printf '/etc/kubernetes/manifests/criometricsproxy.yaml TLS12\n/etc/kubernetes/kubelet.conf TLS12')" pool_files_below_tls13 master
MCFILES='/etc/kubernetes/manifests/criometricsproxy.yaml||data:,args%3A%0A%20%20-%20--tls-min-version%3DVersionTLS13%0A
/etc/kubernetes/kubelet.conf||data:text/plain;charset=utf-8;base64,a2luZDogS3ViZWxldENvbmZpZ3VyYXRpb24KdGxzTWluVmVyc2lvbjogVmVyc2lvblRMUzEzCg=='
expect_out "files below 1.3: none after Modern"           "" pool_files_below_tls13 master
MCFILES='/etc/y||data:text/plain,minTLSVersion%3A%20VersionTLS11%0A'
expect_out "files below 1.3: data:<type>, URL-encoded"    "/etc/y TLS11" pool_files_below_tls13 master
MCFILES=''
expect_rc  "files below 1.3: empty rendered config is an error" 3 pool_files_below_tls13 master
oc() { return 1; }
expect_rc  "files below 1.3: read failure returns 3"      3 pool_files_below_tls13 master

# ------------------------------------------------------------ pool_node
oc() { printf 'n1 rendered-worker-hp-0a1b2c\nn2 rendered-worker-9f8e7d\nn3 rendered-master-123abc\n'; }
expect_out "pool_node: worker is not worker-hp"            "node/n2" pool_node worker
expect_out "pool_node: worker-hp"                          "node/n1" pool_node worker-hp
expect_out "pool_node: no node for an empty pool"          "" pool_node infra

# ------------------------------------------------------------ KubeletConfig ownership
oc() {
  case "$*" in
    "get mc -o"*) printf '99-worker-generated-kubelet kc-workers\n99-worker-hp-generated-kubelet kc-hp\n00-worker \n' ;;
    "get mcp -o jsonpath={.items[*].metadata.name}") echo "master worker worker-hp" ;;
    "get mcp worker -o"*) printf '00-worker\n99-worker-generated-kubelet\n' ;;
    "get mcp worker-hp -o"*) printf '00-worker\n99-worker-generated-kubelet\n99-worker-hp-generated-kubelet\n' ;;
    "get mcp master -o"*) printf '00-master\n' ;;
    *) return 1 ;;
  esac
}
expect_out "affected_pools: custom pool inherits worker"   "$(printf 'worker\nworker-hp')" affected_pools worker
expect_out "kubeletconfigs_in_pools: both owners found"    "$(printf 'kc-hp\nkc-workers')" kubeletconfigs_in_pools worker worker-hp
expect_out "pools_of_kubeletconfig: kc-hp only in worker-hp" "worker-hp" pools_of_kubeletconfig kc-hp

# ------------------------------------------------------------ ingress_settled
ING_DEPLOY="" ING_PODS=""
oc() {
  case "$*" in
    *"Degraded"*) echo False ;;
    *"tlsProfile.minTLSVersion"*) echo VersionTLS13 ;;
    "get deploy"*) echo "$ING_DEPLOY" ;;
    "get pods"*) printf '%b' "$ING_PODS" ;;
    *) return 1 ;;
  esac
}
ING_DEPLOY="5 5 2 2 2 2"; ING_PODS='|True\n|True\n'
expect_rc  "ingress_settled: complete rollout"             0 ingress_settled default VersionTLS13
ING_DEPLOY="5 5 2 3 2 2"; ING_PODS='|True\n|True\n|False\n'
expect_rc  "ingress_settled: surge in progress"            1 ingress_settled default VersionTLS13
ING_DEPLOY="5 5 2 2 2 2"; ING_PODS='2026-01-01T00:00:00Z|True\n|True\n'
expect_rc  "ingress_settled: terminating pod"              1 ingress_settled default VersionTLS13
ING_DEPLOY="5 5 2 2 2 2 1"; ING_PODS='|True\n|True\n'
expect_rc  "ingress_settled: unavailable replicas"         1 ingress_settled default VersionTLS13
ING_DEPLOY="6 5 2 2 2 2"; ING_PODS='|True\n|True\n'
expect_rc  "ingress_settled: generation not observed"      1 ingress_settled default VersionTLS13
expect_rc  "ingress_settled: wrong minimum"                1 ingress_settled default VersionTLS12

# ------------------------------------------------------------ static_pods_settled
REV=10 TOKS="10:0 "
oc() {
  case "$*" in
    *latestAvailableRevision*) echo "$REV" ;;
    *nodeStatuses*) echo "$TOKS" ;;
    *) return 1 ;;
  esac
}
expect_rc  "static_pods_settled: revision not advanced"    1 static_pods_settled 10
expect_rc  "static_pods_settled: advanced and settled"     0 static_pods_settled 9
TOKS="9:10 "
expect_rc  "static_pods_settled: node still on old revision" 1 static_pods_settled 9
TOKS=""
expect_rc  "static_pods_settled: no node statuses"         1 static_pods_settled 9

# ------------------------------------------------------------ TLS classifier
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
printf '#!/bin/sh\nshift\nexec "$@"\n' > "$TMP/timeout"
# Literal script text for the fake openssl.
# shellcheck disable=SC2016
printf '#!/bin/sh\nprintf "%%b" "$FAKE_OUT"\nexit ${FAKE_RC:-0}\n' > "$TMP/openssl"
chmod +x "$TMP/timeout" "$TMP/openssl"
classify() { PATH="$TMP:$PATH" FAKE_OUT=$1 FAKE_RC=${2:-0} sh -c "addr=x:443
$TLS12_CLASSIFY
echo \$c"; }
expect_out "classify: TLS 1.2 session"         accepted    classify 'CONNECTED\nNew, TLSv1.2, Cipher is ECDHE-RSA-AES128-GCM-SHA256\n'
expect_out "classify: client-cert failure after TLS 1.2 negotiated" accepted classify 'error: alert number 40\nNew, TLSv1.2, Cipher is ECDHE-RSA-AES128-GCM-SHA256\n' 1
expect_out "classify: protocol_version alert"  rejected    classify 'error:0A00042E:SSL routines:ssl3_read_bytes:tlsv1 alert protocol version\nNew, (NONE), Cipher is (NONE)\n' 1
expect_out "classify: DNS failure"             unreachable classify 'BIO_lookup_ex:system lib:Name or service not known\nconnect:errno=0\n' 1
expect_out "classify: connection refused"      unreachable classify 'connect:errno=111 Connection refused\n' 1
expect_out "classify: timeout"                 unreachable classify '' 124
expect_out "classify: connection reset"        unknown     classify 'write:errno=104 Connection reset by peer\nNew, (NONE), Cipher is (NONE)\n' 1
expect_out "classify: no output"               unknown     classify '' 1
# The same snippet wrapped as a function, as verify.sh sends it to the node.
classify_fn() { PATH="$TMP:$PATH" FAKE_OUT=$1 FAKE_RC=${2:-0} sh -c "classify() {
$TLS12_CLASSIFY
}
addr=x:443; classify; echo \$c"; }
expect_out "classify as function: accepted"    accepted    classify_fn 'New, TLSv1.2, Cipher is ECDHE-RSA-AES128-GCM-SHA256\n'
expect_out "classify as function: rejected"    rejected    classify_fn 'tlsv1 alert protocol version\nNew, (NONE), Cipher is (NONE)\n' 1

# ------------------------------------------------------------ latest_backup
BACKUP_ROOT=$TMP/backups
mk() { mkdir -p "$BACKUP_ROOT/$1"; printf 'BK_CLUSTER_ID=%s\n' "$2" > "$BACKUP_ROOT/$1/state.env"; [[ ${3:-} == applied ]] && touch "$BACKUP_ROOT/$1/applied"; }
mk 20260101T000000Z-step4 cluster-a applied
mk 20260102T000000Z-step4 cluster-b applied
mk 20260103T000000Z-step4 cluster-a
expect_out "latest_backup: newest applied for this cluster" "$BACKUP_ROOT/20260101T000000Z-step4" latest_backup 4 cluster-a
expect_out "latest_backup: other cluster"                   "$BACKUP_ROOT/20260102T000000Z-step4" latest_backup 4 cluster-b
expect_out "latest_backup: none"                            "" latest_backup 4 cluster-c

# ------------------------------------------------------------ backup round trip
PROFILE='{"type":"Custom","custom":{"ciphers":["ECDHE-RSA-AES128-GCM-SHA256"],"minTLSVersion":"VersionTLS12"}}'
printf 'BK_PREV_PROFILE=%q\n' "$PROFILE" > "$TMP/rt.env"
got=$(/bin/bash -c "source '$TMP/rt.env'; printf '%s' \"\$BK_PREV_PROFILE\"")
if [[ $got == "$PROFILE" ]]; then ok "backup: profile JSON survives printf %q and source"; else bad "backup round trip: $got"; fi

echo
echo "$PASSED passed, $FAILED failed"
[[ $FAILED -eq 0 ]]
