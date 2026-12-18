#!/usr/bin/env bash
# Applies one step, safely:
#   1. runs the preflight and refuses unless the step is allowed
#   2. shows the change and asks you to type a confirmation
#   3. backs up the exact current state to backups/ (git-ignored)
#   4. applies it and waits for the rollout, with time limits
#   5. checks the result with real TLS handshakes
# On any failure it stops and prints the rollback command. It never
# rolls back by itself: a second change during a failing rollout can make
# things worse, so that decision stays with you.
#
# Usage: scripts/apply.sh <1|2|3|4> [options]
#   --dry-run              server-side dry run only: no backup, no change
#   --accept-risks         allow a step whose preflight status is RISK
#   --take-ownership       take over a TLS profile set by another field manager
#                          (only when the preflight reports that conflict)
#   --patch-existing NAME  steps 2/3: add the profile to existing KubeletConfig NAME
#                          (only the one the preflight names)
#   --yes                  do not ask for the typed confirmation
#
# Wait limits (minutes), override with environment variables:
#   WAIT_INGRESS_MIN=30  WAIT_POOL_MIN=<60 + 20 per machine>  WAIT_CONTROL_PLANE_MIN=<90 + 20 per machine>

# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
cd "$REPO_ROOT" || exit 2

STEP=${1:-}
[[ $STEP =~ ^[1-4]$ ]] || die "usage: scripts/apply.sh <1|2|3|4> [--dry-run] [--accept-risks] [--take-ownership] [--patch-existing NAME] [--yes]"
shift
DRY=0 ACCEPT=0 TAKE=0 PATCH_KC="" ASSUME_YES=0
while [[ $# -gt 0 ]]; do
  case $1 in
    --dry-run) DRY=1 ;;
    --accept-risks) ACCEPT=1 ;;
    --take-ownership) TAKE=1 ;;
    --patch-existing) PATCH_KC=${2:-}; [[ -n $PATCH_KC ]] || die "--patch-existing needs a name"; shift ;;
    --yes) ASSUME_YES=1 ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done
[[ -n $PATCH_KC && $STEP != 2 && $STEP != 3 ]] && die "--patch-existing is for steps 2 and 3"
[[ -n $PATCH_KC && $TAKE -eq 1 ]] && die "--patch-existing and --take-ownership cannot be combined"

require_oc
load_params

# ------------------------------------------------------------ 1. preflight
PF=$(mktemp); trap 'rm -f "$PF"' EXIT
PREFLIGHT_OUT=$PF "$REPO_ROOT/scripts/preflight.sh" || die "preflight failed: fix every FAIL first"
# shellcheck disable=SC1090
source "$PF"
STATUS=$(eval "echo \$PF_S$STEP"); REASONS=$(eval "echo \"\$PF_R$STEP\"")
EXPECTED_KC=$(eval "echo \${PF_PATCH_KC$STEP:-}")
NBLOCK=$(grep -o 'BLOCK:' <<<"$REASONS" | wc -l | tr -d ' ')
show_reasons() { say "  ${REASONS//| /
  }"; }

hdr "Step $STEP gate"
case $STATUS in
  DONE|SKIP)
    say "Step $STEP is $STATUS. Nothing to do."; exit 0 ;;
  READY|RISK)
    [[ -n $PATCH_KC ]] && die "--patch-existing is only for a step the preflight blocks because of an existing KubeletConfig"
    [[ $TAKE -eq 1 ]] && die "--take-ownership is only for a step the preflight blocks because of a field-manager conflict"
    if [[ $STATUS == RISK ]]; then
      [[ $ACCEPT -eq 1 ]] || { say "Step $STEP has RISK items. Check each one, then rerun with --accept-risks:"; show_reasons; exit 1; }
      say "Accepted risks:"; show_reasons
    fi ;;
  BLOCK)
    if [[ $NBLOCK -eq 1 && -n $PATCH_KC && -n $EXPECTED_KC && $PATCH_KC == "$EXPECTED_KC" && $REASONS == *"--patch-existing $EXPECTED_KC"* ]]; then
      say "Blocked only by existing KubeletConfig $PATCH_KC: proceeding in --patch-existing mode."
    elif [[ $NBLOCK -eq 1 && $TAKE -eq 1 && -z $PATCH_KC && $REASONS == *"--take-ownership"* ]]; then
      say "Blocked only by field ownership: proceeding with --take-ownership."
    else
      say "Step $STEP is blocked:"; show_reasons
      [[ -n $PATCH_KC && $PATCH_KC != "$EXPECTED_KC" ]] && say "(--patch-existing $PATCH_KC does not match the KubeletConfig the preflight found: ${EXPECTED_KC:-none})"
      exit 1
    fi
    if grep -q 'RISK:' <<<"$REASONS"; then
      [[ $ACCEPT -eq 1 ]] || { say "This step also has RISK items. Check each one, then rerun with --accept-risks:"; show_reasons; exit 1; }
      say "Accepted risks:"; show_reasons
    fi ;;
  *) die "unexpected preflight status '$STATUS'" ;;
esac

# ------------------------------------------------------------ 2. what changes
MODE=ssa
POOLS="" KC=""
case $STEP in
  1) OBJ=(ingresscontroller "$INGRESS_CONTROLLER_NAME" -n openshift-ingress-operator) ;;
  4) OBJ=(apiserver cluster) ;;
  2|3)
    if [[ -n $PATCH_KC ]]; then MODE="patch"; KC=$PATCH_KC; else KC=tls13-prep-$(step_pool "$STEP"); fi
    POOLS=$(eval "echo \$PF_POOLS$STEP")
    OBJ=(kubeletconfig "$KC") ;;
esac
POOLS_WITH_MACHINES=""
for p in $POOLS; do
  n=$(pool_machines "$p") || die "could not read pool $p"
  [[ $n -gt 0 ]] && POOLS_WITH_MACHINES+="$p "
done
if [[ $STEP == 2 || $STEP == 3 ]] && [[ -z ${POOLS_WITH_MACHINES// /} ]]; then
  die "no pool with machines to update (preflight pools: '${POOLS}'). Refusing to run."
fi

hdr "Change"
if [[ $MODE == patch ]]; then
  cur=$(profile_of "${OBJ[@]}") || die "could not read ${OBJ[*]}"
  say "Add tlsSecurityProfile Modern to existing KubeletConfig $KC (pools: $POOLS)."
  say "Current value: ${cur:-unset}"
else
  oc diff -k "$(step_dir "$STEP")" --server-side --field-manager="$FIELD_MANAGER" 2>&1 \
    | grep -E '^[+-] ' | grep -v -E 'generation:|resourceVersion:|managedFields|manager:|operation:|time:|fieldsType:|fieldsV1:|f:|apiVersion: (operator|config|machineconfiguration)' || true
fi

hdr "Impact"
case $STEP in
  1) say "Router pods for $INGRESS_CONTROLLER_NAME redeploy. Clients of edge and re-encrypt routes need TLS 1.3." ;;
  2|3) say "Pools $POOLS_WITH_MACHINES: every node is drained and rebooted, one at a time (single-node: rebooted without a drain; the whole cluster is down meanwhile)." ;;
  4) say "kube-apiserver, kube-controller-manager, kube-scheduler, openshift-apiserver, OAuth and etcd roll out."
     say "Then every pool the preflight lists under Step 4 is drained and rebooted, one node at a time (single-node: one reboot)."
     say "Every client of the API and OAuth needs TLS 1.3. On a single-node cluster the API is unavailable for periods." ;;
esac
say "Undo: scripts/rollback.sh $STEP   (break-glass: docs/BREAK-GLASS.md)"

apply_change() { # $1 = --dry-run=server or empty
  if [[ $MODE == patch ]]; then
    oc patch kubeletconfig "$KC" --type=json ${1:+"$1"} \
      -p "[{\"op\":\"add\",\"path\":\"/spec/tlsSecurityProfile\",\"value\":$MODERN_JSON}]"
  else
    local force=()
    [[ $TAKE -eq 1 ]] && force=(--force-conflicts)
    oc apply -k "$(step_dir "$STEP")" --server-side --field-manager="$FIELD_MANAGER" ${force[@]+"${force[@]}"} ${1:+"$1"}
  fi
}
if [[ $DRY -eq 1 ]]; then
  hdr "Dry run"
  apply_change --dry-run=server || die "server rejected the change"
  say "Dry run OK. Nothing was changed and no backup was written."
  exit 0
fi

# ------------------------------------------------------------ 3. confirm + backup
confirm "apply step $STEP"

CLUSTER_ID=$(cluster_id) || die "could not read the cluster ID"
[[ -n $CLUSTER_ID ]] || die "empty cluster ID"
EXISTS=$(oc_read get "${OBJ[@]}" --ignore-not-found -o name) || die "could not read ${OBJ[*]}: refusing to continue without a reliable backup"
PREV_PROFILE=""
OBJ_EXISTED=0
if [[ -n $EXISTS ]]; then
  OBJ_EXISTED=1
  PREV_PROFILE=$(profile_of "${OBJ[@]}") || die "could not read the current profile of ${OBJ[*]}"
elif [[ $STEP == 1 || $STEP == 4 || $MODE == patch ]]; then
  die "${OBJ[*]} does not exist"
fi
PREV_INGRESS_MIN="" PREV_KAS_MIN=""
[[ $STEP == 1 ]] && { PREV_INGRESS_MIN=$(ingress_min "$INGRESS_CONTROLLER_NAME") || die "could not read ingress status"; }
[[ $STEP == 4 ]] && { PREV_KAS_MIN=$(kas_min) || die "could not read kube-apiserver config"; }

BK="$BACKUP_ROOT/$(date -u +%Y%m%dT%H%M%SZ)-step$STEP"
mkdir -p "$BK" || die "cannot create $BK"
{
  printf 'BK_STEP=%q\nBK_MODE=%q\nBK_CLUSTER_ID=%q\nBK_TIME=%q\n' "$STEP" "$MODE" "$CLUSTER_ID" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'BK_KIND=%q\nBK_NAME=%q\nBK_NAMESPACE=%q\n' "${OBJ[0]}" "${OBJ[1]}" "$([[ $STEP == 1 ]] && echo openshift-ingress-operator)"
  printf 'BK_EXISTED=%q\nBK_PREV_PROFILE=%q\n' "$OBJ_EXISTED" "$PREV_PROFILE"
  printf 'BK_POOLS=%q\nBK_PREV_INGRESS_MIN=%q\nBK_PREV_KAS_MIN=%q\n' "$POOLS_WITH_MACHINES" "$PREV_INGRESS_MIN" "$PREV_KAS_MIN"
} > "$BK/state.env" || die "cannot write $BK/state.env"
# Prove the backup reads back exactly.
# A separate shell reads it, so nothing in the file can change this script's state.
READBACK=$(bash -c 'source "$1" && printf "%s|%s" "$BK_PREV_PROFILE" "$BK_CLUSTER_ID"' _ "$BK/state.env") \
  || die "backup does not read back: $BK/state.env"
[[ $READBACK == "$PREV_PROFILE|$CLUSTER_ID" ]] || die "backup does not read back correctly: $BK/state.env"
[[ $OBJ_EXISTED -eq 1 ]] && oc get "${OBJ[@]}" -o yaml > "$BK/object-before.yaml" 2>/dev/null
oc get mcp -o yaml > "$BK/machineconfigpools-before.yaml" 2>/dev/null
oc get kubeletconfig -o yaml > "$BK/kubeletconfigs-before.yaml" 2>/dev/null
if [[ $STEP == 4 ]]; then
  "$REPO_ROOT/scripts/rollback.sh" 4 --backup "$BK" --print-break-glass > "$BK/break-glass.txt" 2>/dev/null
fi
say "Backup written: ${BK#"$REPO_ROOT"/}"
say "Previous profile: ${PREV_PROFILE:-unset}"

# ------------------------------------------------------------ 4. apply + wait
fail_out() {
  say ""
  say "STEP $STEP DID NOT COMPLETE: $1"
  say "Nothing was rolled back automatically."
  say "Inspect: oc get co; oc get mcp; oc get nodes"
  say "Undo:    scripts/rollback.sh $STEP --backup ${BK#"$REPO_ROOT"/}"
  [[ $STEP == 4 ]] && say "Break-glass (API unreachable): ${BK#"$REPO_ROOT"/}/break-glass.txt and docs/BREAK-GLASS.md"
  exit 1
}

RENDERED_BEFORE=""
for p in $POOLS_WITH_MACHINES; do
  r=$(pool_rendered "$p") || die "could not read pool $p"
  RENDERED_BEFORE+="$p=$r "
done
KAS_REV_BEFORE=0
if [[ $STEP == 4 ]]; then KAS_REV_BEFORE=$(kas_revision) || die "could not read the kube-apiserver revision"; fi
# Step 4: pools with node files that follow the APIServer TLS profile are
# re-rendered and rebooted. Record them so the wait covers each one.
REBOOT_POOLS=""
if [[ $STEP == 4 ]]; then
  for p in $(all_pools) ; do
    n=$(pool_machines "$p") || die "could not read pool $p"
    [[ $n -gt 0 ]] || continue
    f=$(pool_files_below_tls13 "$p") || die "could not read the rendered config of pool $p"
    if [[ -n $f ]]; then
      r=$(pool_rendered "$p") || die "could not read pool $p"
      REBOOT_POOLS+="$p "; RENDERED_BEFORE+="$p=$r "
    fi
  done
  [[ -n $REBOOT_POOLS ]] && say "Pools that will reboot: $REBOOT_POOLS"
fi

hdr "Apply"
if ! apply_change ""; then
  # The request may have reached the server even though oc reported an error.
  now_profile=$(profile_of "${OBJ[@]}" --ignore-not-found 2>/dev/null); rc=$?
  if [[ $rc -eq 0 && $now_profile == "$PREV_PROFILE" ]] && { [[ $OBJ_EXISTED -eq 1 ]] || [[ -z $(oc get "${OBJ[@]}" --ignore-not-found -o name 2>/dev/null) ]]; }; then
    die "the server rejected the change; the object is unchanged. Backup kept (not marked applied): ${BK#"$REPO_ROOT"/}"
  fi
  touch "$BK/applied"
  fail_out "oc reported an error, but the object may have changed (now: '${now_profile:-unknown}')"
fi
touch "$BK/applied"
say "[$(ts)] applied"

case $STEP in
  1)
    wait_until $(( ${WAIT_INGRESS_MIN:-30} * 60 )) 10 "router for $INGRESS_CONTROLLER_NAME on TLS 1.3" \
      ingress_settled "$INGRESS_CONTROLLER_NAME" VersionTLS13 || fail_out "ingress rollout" ;;
  2|3)
    n=0
    for p in $POOLS_WITH_MACHINES; do m=$(pool_machines "$p") || m=0; n=$(( n + m )); done
    for p in $POOLS_WITH_MACHINES; do
      prev=$(tr ' ' '\n' <<<"$RENDERED_BEFORE" | sed -n "s/^$p=//p")
      wait_until 900 10 "new rendered config for pool $p" pool_rendered_changed "$p" "$prev" "$KC" \
        || fail_out "pool $p did not get a new rendered config (check: oc get kubeletconfig $KC -o yaml)"
    done
    # shellcheck disable=SC2086
    wait_until $(( ${WAIT_POOL_MIN:-$(( 60 + 20 * n ))} * 60 )) 30 "pools $POOLS_WITH_MACHINES updated" \
      pools_settled $POOLS_WITH_MACHINES || fail_out "pool rollout" ;;
  4)
    # The control plane rolls out, then every pool whose node files follow the
    # APIServer TLS profile re-renders and reboots one node at a time.
    m_all=0
    for p in $(all_pools 2>/dev/null); do m=$(pool_machines "$p" 2>/dev/null) || m=0; m_all=$(( m_all + m )); done
    lim=$(( ${WAIT_CONTROL_PLANE_MIN:-$(( 90 + 20 * m_all ))} * 60 ))
    wait_until 1200 15 "kube-apiserver observes TLS 1.3" kas_observes VersionTLS13 || fail_out "kube-apiserver did not pick up the profile"
    wait_until "$lim" 30 "control-plane static pods on the new revision" static_pods_settled "$KAS_REV_BEFORE" || fail_out "control-plane rollout"
    for p in $REBOOT_POOLS; do
      prev=$(tr ' ' '\n' <<<"$RENDERED_BEFORE" | sed -n "s/^$p=//p")
      wait_until 900 10 "new rendered config for pool $p" pool_rendered_changed "$p" "$prev" \
        || fail_out "pool $p did not get a new rendered config"
    done
    if [[ -n $REBOOT_POOLS ]]; then
      # shellcheck disable=SC2086
      wait_until "$lim" 30 "pools $REBOOT_POOLS rebooted onto the new config" pools_settled $REBOOT_POOLS || fail_out "pool rollout"
    fi
    STABLE_SINCE=0
    wait_until "$lim" 30 "cluster stable for 5 minutes" cluster_stable_for 300 || fail_out "cluster did not stabilize" ;;
esac

# ------------------------------------------------------------ 5. verify
hdr "Verify"
OK=1
t=$(profile_type_of "${OBJ[@]}") || t="(unreadable)"
if [[ $t == Modern ]]; then say "  PASS  ${OBJ[0]} ${OBJ[1]} profile is Modern (not reverted)"
else say "  FAIL  ${OBJ[0]} ${OBJ[1]} profile is '${t:-unset}'"; OK=0; fi
CPN=$(control_plane_node) || CPN=""
[[ -n $CPN ]] || { say "  FAIL  no control-plane node to test from"; OK=0; }
targets=""
case $STEP in
  1) host=$(ingress_probe_host "$INGRESS_CONTROLLER_NAME" 2>/dev/null) || host=""
     targets=${host:+"$host:443"} ;;
  2|3) for p in $POOLS_WITH_MACHINES; do
         nd=$(pool_node "$p") || nd=""
         if [[ -n $nd ]]; then ip=$(node_ip "$nd") || ip=""; [[ -n $ip ]] && targets+="$ip:10250 "; fi
       done ;;
  4) a=$(oc_read get infrastructure cluster -o jsonpath='{.status.apiServerInternalURI}') || a=""
     targets=${a#https://} ;;
esac
if [[ -z ${targets// /} ]]; then
  say "  ----  no handshake target for this step: run scripts/verify.sh"
elif [[ -n $CPN ]]; then
  for a in $targets; do
    r=$(tls12_from_node "$CPN" "$a")
    if [[ $r == rejected ]]; then say "  PASS  TLS 1.2 rejected (protocol_version alert) by $a"
    else say "  FAIL  TLS 1.2 result '$r' at $a (expected: rejected)"; OK=0; fi
  done
fi
[[ $OK -eq 1 ]] || fail_out "verification failed"
echo
say "STEP $STEP COMPLETE. Backup: ${BK#"$REPO_ROOT"/}"
