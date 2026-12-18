# Shared helpers for preflight.sh, apply.sh, rollback.sh and verify.sh.
# Sourced, not run. Compatible with bash 3.2 (macOS default).
#
# Rule: every read that a safety decision depends on goes through oc_read
# and returns 3 when oc fails. A failed read never looks like "nothing found".
# shellcheck shell=bash

set -uo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FIELD_MANAGER=tls13-prep
BACKUP_ROOT="$REPO_ROOT/backups"
# Used by the scripts that source this file.
# shellcheck disable=SC2034
MODERN_JSON='{"type":"Modern","modern":{}}'

say()  { printf '%s\n' "$*"; }
hdr()  { printf '\n== %s ==\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
now()  { date +%s; }
ts()   { date -u +%H:%M:%SZ; }
is_num() { [[ ${1:-} =~ ^[0-9]+$ ]]; }

# oc_read <oc args...>: prints stdout; returns 3 (and reports) when oc fails.
oc_read() {
  local out rc
  out=$(oc "$@" 2>/dev/null); rc=$?
  if [[ $rc -ne 0 ]]; then
    printf 'READ ERROR (exit %s): oc %s\n' "$rc" "$*" >&2
    return 3
  fi
  printf '%s\n' "$out"
}

require_oc() {
  command -v oc >/dev/null || die "oc not found in PATH"
  oc whoami >/dev/null 2>&1 || die "not logged in to a cluster (run: oc login)"
}
cluster_id() { oc_read get clusterversion version -o jsonpath='{.spec.clusterID}'; }

# ---------------------------------------------------------------- params
param() { sed -n "s/^$1=//p" "$REPO_ROOT/params/params.env" | tail -1 | tr -d '[:space:]'; }

load_params() {
  [[ -f $REPO_ROOT/params/params.env ]] || die "params/params.env not found"
  INGRESS_CONTROLLER_NAME=$(param INGRESS_CONTROLLER_NAME)
  WORKER_POOL=$(param WORKER_POOL)
  CONTROL_PLANE_POOL=$(param CONTROL_PLANE_POOL)
  local v
  for v in "$INGRESS_CONTROLLER_NAME" "$WORKER_POOL" "$CONTROL_PLANE_POOL"; do
    [[ $v =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
      || die "params/params.env: '$v' is not a valid Kubernetes name"
  done
  [[ $WORKER_POOL != "$CONTROL_PLANE_POOL" ]] || die "params/params.env: WORKER_POOL and CONTROL_PLANE_POOL must differ"
}

step_dir() {
  case $1 in
    1) echo steps/1-ingress ;;
    2) echo steps/2-kubelet-workers ;;
    3) echo steps/3-kubelet-control-plane ;;
    4) echo steps/4-control-plane ;;
    *) return 1 ;;
  esac
}
step_pool() { case $1 in 2) echo "$WORKER_POOL" ;; 3) echo "$CONTROL_PLANE_POOL" ;; esac; }

# word_in <word> <space-separated list>: exact membership.
word_in() { local w; for w in $2; do [[ $w == "$1" ]] && return 0; done; return 1; }

# ---------------------------------------------------------------- objects
# Profile as JSON / its type. Empty output = unset. Returns 3 on read error.
# Pass --ignore-not-found for objects that may legitimately not exist.
profile_of()      { oc_read get "$@" -o jsonpath='{.spec.tlsSecurityProfile}'; }
profile_type_of() { oc_read get "$@" -o jsonpath='{.spec.tlsSecurityProfile.type}'; }

ingress_min() {
  oc_read get ingresscontroller "$1" -n openshift-ingress-operator -o jsonpath='{.status.tlsProfile.minTLSVersion}'
}
kas_min() { oc_read get kubeapiserver cluster -o jsonpath='{.spec.observedConfig.servingInfo.minTLSVersion}'; }
kas_revision() { oc_read get kubeapiserver cluster -o jsonpath='{.status.latestAvailableRevision}'; }

# Field managers (other than ours) of the object; returns 3 on read error.
foreign_managers() {
  local m
  m=$(oc_read get "$@" -o jsonpath='{range .metadata.managedFields[*]}{.manager}{"\n"}{end}') || return 3
  sort -u <<<"$m" | grep -v -x -e "$FIELD_MANAGER" -e '' || true
}
# Managers that indicate the object is reconciled from elsewhere.
gitops_managers() {
  local m
  m=$(foreign_managers "$@") || return 3
  grep -i -E 'argocd|gitops|flux|kustomize-controller|helm-controller|config-policy|governance' <<<"$m" || true
}

# Host of a route: spec.host, or the admitted host in status (the ingress
# canary route sets only the latter). Empty if the route does not exist.
route_host() { # <namespace> <name>
  local h
  h=$(oc_read get route "$2" -n "$1" --ignore-not-found -o jsonpath='{.spec.host}') || return 3
  [[ -z $h ]] && { h=$(oc_read get route "$2" -n "$1" --ignore-not-found -o jsonpath='{.status.ingress[0].host}') || return 3; }
  echo "$h"
}

# A host whose TLS this IngressController terminates: an admitted edge or
# re-encrypt route (the console route first). Passthrough routes are skipped:
# their TLS belongs to the workload (on 4.22 the ingress canary is one).
# Empty if there is none.
ingress_probe_host() { # <ingresscontroller>
  local out
  out=$(oc_read get route -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" "}{.spec.tls.termination}{" "}{range .status.ingress[*]}{.routerName}={.host}={.conditions[?(@.type=="Admitted")].status}{" "}{end}{"\n"}{end}') || return 3
  awk -v ic="$1" '
    $2 == "edge" || $2 == "reencrypt" {
      for (i = 3; i <= NF; i++) {
        n = split($i, a, "=")
        if (n == 3 && a[1] == ic && a[3] == "True" && a[2] != "") {
          if ($1 == "openshift-console/console") { print a[2]; found = 1; exit }
          if (first == "") first = a[2]
        }
      }
    }
    END { if (!found && first != "") print first }' <<<"$out"
}

# ---------------------------------------------------------------- pools
all_pools()     { oc_read get mcp -o jsonpath='{.items[*].metadata.name}'; }
pool_exists()   { local n; n=$(oc_read get mcp "$1" --ignore-not-found -o name) || return 3; [[ -n $n ]]; }
# Files in a pool's current rendered config that carry a TLS minimum below
# 1.3, as "path TLS1x" lines. The MCO renders some node files from the
# APIServer profile (on 4.22 the CRI-O metrics proxy static pod, and
# kubelet.conf unless a KubeletConfig pins it). When Step 4 changes that
# profile these files change, and the node is drained and rebooted.
# Returns 3 on a read or decode error.
pool_files_below_tls13() { # $1 pool
  local r out path comp src body m
  local re='(tls-min-version(=|%3[Dd])|tlsMinVersion(:|%3[Aa])( |%20)*|minTLSVersion(:|%3[Aa])( |%20)*)VersionTLS1[0-2]'
  r=$(pool_rendered "$1") || return 3
  [[ -n $r ]] || return 3
  out=$(oc_read get mc "$r" -o jsonpath='{range .spec.config.storage.files[*]}{.path}{"|"}{.contents.compression}{"|"}{.contents.source}{"\n"}{end}') || return 3
  [[ -n $out ]] || return 3
  while IFS='|' read -r path comp src; do
    case $src in
      data:*\;base64,*)
        if [[ $comp == gzip ]]; then
          body=$(printf '%s' "${src#*base64,}" | base64 -d 2>/dev/null | gunzip 2>/dev/null) || return 3
        else
          body=$(printf '%s' "${src#*base64,}" | base64 -d 2>/dev/null) || return 3
        fi
        m=$(printf '%s' "$body" | grep -o -E "$re" | head -1) ;;
      # URL-encoded (data:, or data:<type>,): the version token needs no decoding
      data:*) m=$(printf '%s' "$src" | grep -o -E "$re" | head -1) ;;
      *) continue ;;
    esac
    [[ -n $m ]] && printf '%s TLS%s\n' "$path" "${m##*VersionTLS}"
  done <<<"$out"
  return 0
}

# The KubeletConfig in base/kubelet selects its pool by this label. The MCO
# sets it on the built-in master and worker pools only; a custom pool has it
# only if its creator added it.
pool_has_selector_label() { # $1 pool: 0 yes, 1 no, 3 read error
  local l
  l=$(oc_read get mcp "$1" -o jsonpath='{.metadata.labels}') || return 3
  [[ $l == *"\"pools.operator.machineconfiguration.openshift.io/$1\":"* ]]
}
pool_paused()   { oc_read get mcp "$1" -o jsonpath='{.spec.paused}'; }
pool_rendered() { oc_read get mcp "$1" -o jsonpath='{.spec.configuration.name}'; }
pool_sources()  { oc_read get mcp "$1" -o jsonpath='{range .spec.configuration.source[*]}{.name}{"\n"}{end}'; }
# Machine count; returns 3 unless the API returns a number.
pool_machines() {
  local n
  n=$(oc_read get mcp "$1" -o jsonpath='{.status.machineCount}') || return 3
  is_num "$n" || { printf 'READ ERROR: pool %s machineCount is "%s"\n' "$1" "$n" >&2; return 3; }
  echo "$n"
}

# Pools that receive MachineConfigs generated for pool $1: the pool itself
# plus custom pools that inherit its configuration (they include 00-<pool>).
affected_pools() {
  local target=$1 pools p src
  pools=$(all_pools) || return 3
  echo "$target"
  for p in $pools; do
    [[ $p == "$target" ]] && continue
    src=$(pool_sources "$p") || return 3
    if grep -q -x -- "00-$target" <<<"$src"; then echo "$p"; fi
  done
  return 0
}

# "mc-name kubeletconfig-name" for every MachineConfig owned by a KubeletConfig.
kubelet_mc_owners() {
  local all
  all=$(oc_read get mc -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.ownerReferences[?(@.kind=="KubeletConfig")].name}{"\n"}{end}') || return 3
  awk 'NF > 1 {print $1, $2}' <<<"$all"
}

# Every KubeletConfig (ours included) whose generated MachineConfig is in
# any of the given pools, read from live MachineConfig owner references.
kubeletconfigs_in_pools() {
  local owners p src mc out=""
  owners=$(kubelet_mc_owners) || return 3
  for p in "$@"; do
    src=$(pool_sources "$p") || return 3
    for mc in $src; do
      out+=$(awk -v m="$mc" '$1 == m {print $2}' <<<"$owners")$'\n'
    done
  done
  grep -v '^$' <<<"$out" | sort -u || true
}

# Pools whose rendered config contains a MachineConfig of KubeletConfig $1.
pools_of_kubeletconfig() {
  local kc=$1 owners mcs pools p src m
  owners=$(kubelet_mc_owners) || return 3
  mcs=$(awk -v k="$kc" '$2 == k {print $1}' <<<"$owners")
  pools=$(all_pools) || return 3
  for p in $pools; do
    src=$(pool_sources "$p") || return 3
    for m in $mcs; do
      if grep -q -x -- "$m" <<<"$src"; then echo "$p"; break; fi
    done
  done
  return 0
}

kc_latest_condition() { oc_read get kubeletconfig "$1" -o jsonpath='{.status.conditions[-1:].type}{" "}{.status.conditions[-1:].message}'; }

# ---------------------------------------------------------------- nodes
control_plane_node() {
  local n
  n=$(oc_read get nodes -l node-role.kubernetes.io/control-plane -o name) || return 3
  if [[ -z $n ]]; then n=$(oc_read get nodes -l node-role.kubernetes.io/master -o name) || return 3; fi
  head -1 <<<"$n"
}
# A node of pool $1: its current rendered config is exactly rendered-<pool>-<hash>.
# (Role labels are not reliable: a single-node cluster's node has the worker
# label but belongs to the master pool.)
pool_node() {
  local all
  all=$(oc_read get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.annotations.machineconfiguration\.openshift\.io/currentConfig}{"\n"}{end}') || return 3
  awk -v p="$1" '$2 ~ ("^rendered-" p "-[0-9a-f]+$") {print "node/" $1; exit}' <<<"$all"
}
node_ip() { local a; a=$(oc_read get "$1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}') || return 3; awk '{print $1}' <<<"$a"; }

# Runs a bash script on a node's host (oc debug + chroot).
on_node() {
  oc debug "$1" -q -- chroot /host bash -c "$2" 2>&1 \
    | grep -v -E '^(Starting pod|Removing debug pod|To use host binaries|Temporary namespace)'
}

# Remote snippet: classifies a TLS 1.2 handshake to $addr.
#   accepted    a TLS 1.2 session was negotiated
#   rejected    the server answered with a protocol_version alert
#   unreachable no TCP/DNS path
#   unknown     anything else (counts as a failure)
# shellcheck disable=SC2016
TLS12_CLASSIFY='o=$(timeout 10 openssl s_client -connect "$addr" -tls1_2 </dev/null 2>&1); rc=$?
if [ $rc = 124 ]; then c=unreachable
elif echo "$o" | grep -q "Cipher is " && ! echo "$o" | grep -q "Cipher is (NONE)"; then c=accepted
elif echo "$o" | grep -qi "alert protocol version"; then c=rejected
elif echo "$o" | grep -qiE "refused|Name or service not known|resolve|No route|unreachable|timed out|connect:errno"; then c=unreachable
else c=unknown; fi'

tls12_from_node() { # <node> <host:port>
  on_node "$1" "addr='$2'
$TLS12_CLASSIFY
echo \$c" | tail -1
}

# ---------------------------------------------------------------- waiting
# wait_until <seconds> <interval> <description> <command...>
# The command returns 0 = done, 2 = stop now (failure), anything else = keep waiting.
wait_until() {
  local limit=$1 interval=$2 desc=$3 end rc
  shift 3
  end=$(( $(now) + limit ))
  say "[$(ts)] waiting (max $((limit / 60))m): $desc"
  while :; do
    "$@"; rc=$?
    [[ $rc -eq 0 ]] && { say "[$(ts)] done: $desc"; return 0; }
    [[ $rc -eq 2 ]] && { say "[$(ts)] STOPPED: $desc"; return 2; }
    if (( $(now) >= end )); then say "[$(ts)] TIMEOUT: $desc"; return 1; fi
    sleep "$interval"
  done
}

# Ingress: operator reports the expected minimum and the router rollout is
# complete: exactly <replicas> pods exist, all new, all Ready, none terminating.
ingress_settled() { # $1 ingresscontroller, $2 expected minTLSVersion
  local ic=$1 want=$2 degraded min line gen ogen rep cur upd avail unavail pods
  degraded=$(oc_read get ingresscontroller "$ic" -n openshift-ingress-operator \
    -o jsonpath='{.status.conditions[?(@.type=="Degraded")].status}' 2>/dev/null) || return 1
  [[ $degraded == True ]] && { say "  IngressController $ic is Degraded"; return 2; }
  min=$(ingress_min "$ic" 2>/dev/null) || return 1
  [[ $min == "$want" ]] || return 1
  line=$(oc_read get deploy "router-$ic" -n openshift-ingress \
    -o jsonpath='{.metadata.generation} {.status.observedGeneration} {.spec.replicas} {.status.replicas} {.status.updatedReplicas} {.status.availableReplicas} {.status.unavailableReplicas}' 2>/dev/null) || return 1
  read -r gen ogen rep cur upd avail unavail <<<"$line"
  is_num "${gen:-}" && is_num "${rep:-}" || return 1
  [[ $gen == "${ogen:-}" && ${cur:-} == "$rep" && ${upd:-} == "$rep" && ${avail:-} == "$rep" ]] || return 1
  [[ -z ${unavail:-} || ${unavail:-} == 0 ]] || return 1
  pods=$(oc_read get pods -n openshift-ingress \
    -l ingresscontroller.operator.openshift.io/deployment-ingresscontroller="$ic" \
    -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null) || return 1
  [[ $(grep -c . <<<"$pods") == "$rep" ]] || return 1
  [[ $(grep -c -x '|True' <<<"$pods") == "$rep" ]] || return 1
  return 0
}

# Pool phase 1: a new rendered config replaced $2 (fails fast on KubeletConfig errors).
pool_rendered_changed() { # $1 pool, $2 previous rendered name, $3 kubeletconfig (optional)
  local cond r
  if [[ -n ${3:-} ]]; then
    cond=$(kc_latest_condition "$3" 2>/dev/null) || return 1
    [[ $cond == Failure* ]] && { say "  KubeletConfig $3: $cond"; return 2; }
  fi
  r=$(pool_rendered "$1" 2>/dev/null) || return 1
  [[ -n $r && $r != "$2" ]]
}

# Pool phase 2: every machine runs the new rendered config.
pool_settled() { # $1 pool
  local line spec status updated degraded m u
  line=$(oc_read get mcp "$1" -o jsonpath='{.spec.configuration.name} {.status.configuration.name} {.status.conditions[?(@.type=="Updated")].status} {.status.conditions[?(@.type=="Degraded")].status} {.status.machineCount} {.status.updatedMachineCount}' 2>/dev/null) \
    || { say "  [$(ts)] pool $1: API not readable"; return 1; }
  read -r spec status updated degraded m u <<<"$line"
  [[ ${degraded:-} == True ]] && { say "  MachineConfigPool $1 is Degraded"; return 2; }
  say "  [$(ts)] pool $1: ${u:-?}/${m:-?} machines updated"
  [[ -n ${spec:-} && $spec == "${status:-}" && ${updated:-} == True ]] && is_num "${m:-}" && [[ ${u:-x} == "$m" ]]
}

pools_settled() { # at least one pool required
  [[ $# -gt 0 ]] || { say "  no pools given"; return 2; }
  local p rc=0
  for p in "$@"; do
    pool_settled "$p"
    case $? in 0) ;; 2) return 2 ;; *) rc=1 ;; esac
  done
  return $rc
}

# Control plane: kube-apiserver observes the expected minimum.
kas_observes() { local m; m=$(kas_min 2>/dev/null) || return 1; [[ $m == "$1" ]]; }

# Static-pod operators: every node runs the latest revision, and
# kube-apiserver's latest revision is newer than $1 (the pre-change value).
static_pods_settled() {
  local before=$1 r latest tok cur tgt toks
  latest=$(kas_revision 2>/dev/null) || return 1
  is_num "$latest" && [[ $latest -gt $before ]] || return 1
  for r in kubeapiserver etcd kubecontrollermanager kubescheduler; do
    latest=$(oc_read get "$r" cluster -o jsonpath='{.status.latestAvailableRevision}' 2>/dev/null) || return 1
    is_num "$latest" || return 1
    toks=$(oc_read get "$r" cluster -o jsonpath='{range .status.nodeStatuses[*]}{.currentRevision}:{.targetRevision}{" "}{end}' 2>/dev/null) || return 1
    [[ -n ${toks// /} ]] || return 1
    for tok in $toks; do
      cur=${tok%%:*}; tgt=${tok#*:}
      [[ $cur == "$latest" ]] || return 1
      [[ -z $tgt || $tgt == 0 || $tgt == "$latest" ]] || return 1
    done
  done
  return 0
}

# ClusterOperators that are not Available / are Degraded / are Progressing.
# Returns 3 on read error.
cos_unstable() {
  local all
  all=$(oc_read get co -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .status.conditions[*]}{.type}={.status}{" "}{end}{"\n"}{end}') || return 3
  [[ -n ${all//[[:space:]]/} ]] || { printf 'READ ERROR: no ClusterOperators returned\n' >&2; return 3; }
  awk '{for (i = 2; i <= NF; i++) if ($i == "Available=False" || $i == "Degraded=True" || $i == "Progressing=True") {print $1; next}}' <<<"$all"
}

# MachineConfigPools not Updated. Returns 3 on read error.
pools_not_updated() {
  local all
  all=$(oc_read get mcp -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Updated")].status}{"\n"}{end}') || return 3
  [[ -n ${all//[[:space:]]/} ]] || return 3
  awk '$2 != "True" {print $1}' <<<"$all"
}

STABLE_SINCE=0
# Cluster stable for $1 seconds in a row. Any read error resets the timer.
cluster_stable_for() {
  local need=$1 bad pools_bad
  if ! bad=$(cos_unstable 2>/dev/null) || ! pools_bad=$(pools_not_updated 2>/dev/null); then
    say "  [$(ts)] API not readable (expected during control-plane rollouts)"
    STABLE_SINCE=0; return 1
  fi
  bad=$(tr '\n' ' ' <<<"$bad"); pools_bad=$(tr '\n' ' ' <<<"$pools_bad")
  if [[ -n ${bad// /} || -n ${pools_bad// /} ]]; then
    say "  [$(ts)] not stable yet: ${bad:+operators: $bad}${pools_bad:+pools updating: $pools_bad}"
    STABLE_SINCE=0; return 1
  fi
  [[ $STABLE_SINCE -eq 0 ]] && STABLE_SINCE=$(now)
  (( $(now) - STABLE_SINCE >= need ))
}

# ---------------------------------------------------------------- backups
# Newest applied backup of step $1 for cluster $2. Prints nothing if none.
latest_backup() {
  local d id
  # shellcheck disable=SC2012
  for d in $(ls -d "$BACKUP_ROOT"/*-step"$1" 2>/dev/null | sort -r); do
    [[ -f $d/applied && -f $d/state.env ]] || continue
    id=$(sed -n 's/^BK_CLUSTER_ID=//p' "$d/state.env")
    if [[ $id == "$2" ]]; then echo "$d"; return 0; fi
  done
  return 0
}

# ---------------------------------------------------------------- confirm
confirm() { # $1 = phrase the user must type
  [[ ${ASSUME_YES:-0} == 1 ]] && return 0
  local reply
  printf '\nType "%s" to continue, anything else aborts: ' "$1"
  read -r reply
  [[ $reply == "$1" ]] || die "aborted (nothing changed by this confirmation step)"
}
