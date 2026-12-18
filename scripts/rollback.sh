#!/usr/bin/env bash
# Restores the exact state saved by scripts/apply.sh for one step.
#   - TLS profile set before   -> that exact value is put back
#   - TLS profile unset before -> the field is removed
#   - KubeletConfig created by apply.sh -> it is deleted
# Uses only backups from the cluster you are logged in to.
#
# Undo in reverse order: 4, then 3 and 2, then 1.
#
# Usage: scripts/rollback.sh <1|2|3|4> [--backup DIR] [--dry-run] [--yes]
#        scripts/rollback.sh 4 --print-break-glass [--backup DIR]
#   --backup DIR          backup to restore (default: newest applied backup
#                         of that step for this cluster)
#   --dry-run             server-side dry run only: nothing changes
#   --print-break-glass   print the node-level restore command for when the
#                         API is unreachable through normal access. With
#                         --backup it needs no API access.

# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
cd "$REPO_ROOT" || exit 2

STEP=${1:-}
[[ $STEP =~ ^[1-4]$ ]] || die "usage: scripts/rollback.sh <1|2|3|4> [--backup DIR] [--dry-run] [--yes] [--print-break-glass]"
shift
BK="" DRY=0 ASSUME_YES=0 BREAKGLASS=0
while [[ $# -gt 0 ]]; do
  case $1 in
    --backup) BK=${2:-}; [[ -n $BK ]] || die "--backup needs a directory"; shift ;;
    --dry-run) DRY=1 ;;
    --yes) ASSUME_YES=1 ;;
    --print-break-glass) BREAKGLASS=1 ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done
[[ $BREAKGLASS -eq 1 && $STEP != 4 ]] && die "--print-break-glass is for step 4 (steps 1-3 do not affect API access)"

load_backup() { # $1 dir
  local d=$1
  [[ $d == /* ]] || d="$REPO_ROOT/$d"
  [[ -f $d/state.env ]] || die "$d/state.env not found"
  # shellcheck disable=SC1091
  source "$d/state.env" || die "cannot read $d/state.env"
  [[ ${BK_STEP:-} == "$STEP" ]] || die "backup $d is for step ${BK_STEP:-?}, not $STEP"
  [[ -f $d/applied ]] || say "WARNING: $d is not marked applied: apply.sh never changed the cluster with it."
  BK=$d
}

make_patch() { # uses PREV
  if [[ -n $PREV ]]; then
    PATCH="[{\"op\":\"add\",\"path\":\"/spec/tlsSecurityProfile\",\"value\":$PREV}]"
  else
    PATCH='[{"op":"remove","path":"/spec/tlsSecurityProfile"}]'
  fi
}

# ------------------------------------------------------------ break-glass
if [[ $BREAKGLASS -eq 1 ]]; then
  if [[ -n $BK ]]; then
    load_backup "$BK"
    PREV=$BK_PREV_PROFILE
    SRC="backup ${BK#"$REPO_ROOT"/} (cluster $BK_CLUSTER_ID, taken ${BK_TIME:-?})"
  else
    require_oc
    CID=$(cluster_id) || die "could not read the cluster ID; pass --backup DIR"
    LIVE_T=$(profile_type_of apiserver cluster) || die "could not read the APIServer; pass --backup DIR"
    if [[ $LIVE_T != Modern ]]; then
      PREV=$(profile_of apiserver cluster) || die "could not read the APIServer; pass --backup DIR"
      SRC="live APIServer profile before Step 4 (cluster $CID, read $(date -u +%Y-%m-%dT%H:%M:%SZ))"
    else
      d=$(latest_backup 4 "$CID")
      [[ -n $d ]] || die "Step 4 is applied but no Step 4 backup exists for cluster $CID. Use the manual rollback in README."
      load_backup "$d"
      PREV=$BK_PREV_PROFILE
      SRC="backup ${BK#"$REPO_ROOT"/} (cluster $BK_CLUSTER_ID, taken ${BK_TIME:-?})"
    fi
  fi
  make_patch
  cat <<EOF
Break-glass restore of the APIServer TLS profile
Source: $SRC
Restores: ${PREV:-unset (field removed: platform default Intermediate)}

Run on a control-plane node (SSH as core, or the platform console):

  sudo -i
  export KUBECONFIG=/etc/kubernetes/static-pod-resources/kube-apiserver-certs/secrets/node-kubeconfigs/localhost-recovery.kubeconfig
  oc patch apiserver cluster --type=json -p '$PATCH'
  oc get co kube-apiserver -w

See docs/BREAK-GLASS.md.
EOF
  exit 0
fi

# ------------------------------------------------------------ normal rollback
require_oc
load_params
CID=$(cluster_id) || die "could not read the cluster ID"
[[ -n $CID ]] || die "empty cluster ID"
if [[ -z $BK ]]; then
  d=$(latest_backup "$STEP" "$CID")
  [[ -n $d ]] || die "no applied backup of step $STEP for cluster $CID in backups/. Use the manual rollback in README."
  BK=$d
fi
load_backup "$BK"
[[ $BK_CLUSTER_ID == "$CID" ]] || die "backup is from cluster $BK_CLUSTER_ID; you are logged in to $CID"
PREV=$BK_PREV_PROFILE
make_patch

NS_ARGS=()
[[ -n ${BK_NAMESPACE:-} ]] && NS_ARGS=(-n "$BK_NAMESPACE")
OBJ=("$BK_KIND" "$BK_NAME" ${NS_ARGS[@]+"${NS_ARGS[@]}"})

hdr "Rollback step $STEP from ${BK#"$REPO_ROOT"/} (taken ${BK_TIME:-?})"
EXISTS=$(oc_read get "${OBJ[@]}" --ignore-not-found -o name) || die "could not read ${OBJ[*]}"
ACTION=""
if [[ ($STEP == 2 || $STEP == 3) && $BK_MODE == ssa && $BK_EXISTED == 0 ]]; then
  if [[ -n $EXISTS ]]; then ACTION=delete; say "Delete KubeletConfig $BK_NAME (created by apply.sh)."; fi
else
  [[ -n $EXISTS ]] || die "${OBJ[*]} not found"
  CUR=$(profile_of "${OBJ[@]}") || die "could not read ${OBJ[*]}"
  if [[ $CUR != "$PREV" ]]; then
    ACTION="patch"
    say "${OBJ[0]} ${OBJ[1]}: tlsSecurityProfile ${CUR:-unset} -> ${PREV:-unset (removed)}"
  fi
fi
[[ -n $ACTION ]] || { say "Already at the backed-up state. Nothing to do."; exit 0; }

POOLS=${BK_POOLS:-}
if [[ ($STEP == 2 || $STEP == 3) && -z ${POOLS// /} ]]; then
  die "backup lists no pools to wait for: refusing to roll back blind. Use the manual rollback in README."
fi

do_rollback() { # $1 = --dry-run=server or empty
  if [[ $ACTION == delete ]]; then
    oc delete "${OBJ[@]}" ${1:+"$1"}
  else
    oc patch "${OBJ[@]}" --type=json -p "$PATCH" ${1:+"$1"}
  fi
}
if [[ $DRY -eq 1 ]]; then
  do_rollback --dry-run=server || die "server rejected the rollback"
  say "Dry run OK. Nothing was changed."
  exit 0
fi

case $STEP in
  1) say "Router pods redeploy." ;;
  2|3) say "Pools $POOLS roll out again: every node is drained and rebooted, one at a time (single-node: rebooted without a drain; the whole cluster is down meanwhile)." ;;
  4) say "The control plane rolls out again, then every node is drained and rebooted, one at a time (single-node: one reboot)." ;;
esac
confirm "rollback step $STEP"

RENDERED_BEFORE=""
for p in $POOLS; do r=$(pool_rendered "$p") || die "could not read pool $p"; RENDERED_BEFORE+="$p=$r "; done
KAS_REV_BEFORE=0
if [[ $STEP == 4 ]]; then KAS_REV_BEFORE=$(kas_revision) || die "could not read the kube-apiserver revision"; fi

do_rollback "" || die "oc reported an error. Check the object before retrying: oc get ${OBJ[*]} -o yaml"
say "[$(ts)] rollback applied"

case $STEP in
  1)
    if [[ -n ${BK_PREV_INGRESS_MIN:-} ]]; then
      wait_until $(( ${WAIT_INGRESS_MIN:-30} * 60 )) 10 "router back to $BK_PREV_INGRESS_MIN" \
        ingress_settled "$BK_NAME" "$BK_PREV_INGRESS_MIN" \
        || die "router did not settle on $BK_PREV_INGRESS_MIN. If the APIServer profile changed since the backup, this is expected: oc get ingresscontroller $BK_NAME -n openshift-ingress-operator -o yaml"
    fi ;;
  2|3)
    n=0
    for p in $POOLS; do m=$(pool_machines "$p") || m=0; n=$(( n + m )); done
    for p in $POOLS; do
      prev=$(tr ' ' '\n' <<<"$RENDERED_BEFORE" | sed -n "s/^$p=//p")
      wait_until 900 10 "new rendered config for pool $p" pool_rendered_changed "$p" "$prev" || die "pool $p did not re-render"
    done
    # shellcheck disable=SC2086
    wait_until $(( ${WAIT_POOL_MIN:-$(( 60 + 20 * n ))} * 60 )) 30 "pools $POOLS updated" \
      pools_settled $POOLS || die "pool rollout did not complete: oc get mcp" ;;
  4)
    # The control plane rolls out, then every pool whose node files follow the
    # APIServer TLS profile re-renders and reboots one node at a time.
    m_all=0
    for p in $(all_pools 2>/dev/null); do m=$(pool_machines "$p" 2>/dev/null) || m=0; m_all=$(( m_all + m )); done
    lim=$(( ${WAIT_CONTROL_PLANE_MIN:-$(( 90 + 20 * m_all ))} * 60 ))
    wait_until 1200 15 "kube-apiserver observes $BK_PREV_KAS_MIN" kas_observes "$BK_PREV_KAS_MIN" || die "kube-apiserver did not pick up the restored profile"
    wait_until "$lim" 30 "control-plane static pods on the new revision" static_pods_settled "$KAS_REV_BEFORE" || die "control-plane rollout did not complete"
    STABLE_SINCE=0
    wait_until "$lim" 30 "cluster stable for 5 minutes" cluster_stable_for 300 || die "cluster did not stabilize: oc get co" ;;
esac

hdr "Check"
if [[ $ACTION == delete ]]; then
  left=$(oc_read get "${OBJ[@]}" --ignore-not-found -o name) || die "could not read ${OBJ[*]}"
  [[ -z $left ]] || die "KubeletConfig $BK_NAME still exists"
  say "  PASS  KubeletConfig $BK_NAME removed"
else
  NOW=$(profile_of "${OBJ[@]}") || die "could not read ${OBJ[*]}"
  [[ $NOW == "$PREV" ]] || die "profile is '$NOW', expected '${PREV:-unset}'"
  say "  PASS  profile is back to ${PREV:-unset}"
fi
echo
say "ROLLBACK OF STEP $STEP COMPLETE."
