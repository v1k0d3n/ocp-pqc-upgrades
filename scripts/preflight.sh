#!/usr/bin/env bash
# Read-only checks before any change. Changes nothing on the cluster.
#
# Prints a status for every step:
#   READY  safe to run with scripts/apply.sh <step>
#   DONE   already applied
#   SKIP   nothing to do (for example, a pool with no machines)
#   RISK   runs only with: scripts/apply.sh <step> --accept-risks
#          after you have checked every RISK line for that step
#   BLOCK  will not run; the reason says what to do
#
# Any failed read is a FAIL: no step may run on incomplete information.
# Exit code: 0 = no FAIL, 1 = at least one FAIL.
# With PREFLIGHT_OUT=<file>, also writes the results for apply.sh.

# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
cd "$REPO_ROOT" || exit 2

FAIL=0
pass() { printf '  PASS  %s\n' "$*"; }
info() { printf '  ----  %s\n' "$*"; }
warn() { printf '  WARN  %s\n' "$*"; }
fail() { printf '  FAIL  %s\n' "$*"; FAIL=1; }
rerr() { fail "could not read $*: no step may run on incomplete information"; }

# Per-step results (bash 3.2: no associative arrays).
# Final status: BLOCK if any block; else DONE/SKIP if recorded; else RISK if
# any risk; else READY.
# Read through eval in set_status/st and the PREFLIGHT_OUT writer.
# shellcheck disable=SC2034
B1="" B2="" B3="" B4=""      # block flag
# shellcheck disable=SC2034
K1="" K2="" K3="" K4=""      # risk flag
# shellcheck disable=SC2034
D1="" D2="" D3="" D4=""      # DONE or SKIP
# shellcheck disable=SC2034
R1="" R2="" R3="" R4=""      # reasons
PATCH_KC2="" PATCH_KC3=""
POOLS2="" POOLS3=""
set_status() { # <step> <BLOCK|RISK|DONE|SKIP> <reason>
  case $2 in
    BLOCK) eval "B$1=1" ;;
    RISK)  eval "K$1=1" ;;
    DONE|SKIP) eval "D$1=$2" ;;
  esac
  [[ -n ${3:-} ]] && eval "R$1=\"\${R$1}\${R$1:+ | }$2: \$3\""
  printf '  %-5s Step %s: %s\n' "$2" "$1" "${3:-}"
}
st() {
  local b k d
  b=$(eval "echo \$B$1"); k=$(eval "echo \$K$1"); d=$(eval "echo \$D$1")
  if [[ -n $b ]]; then echo BLOCK
  elif [[ -n $d ]]; then echo "$d"
  elif [[ -n $k ]]; then echo RISK
  else echo READY; fi
}

require_oc
load_params

hdr "Access"
for r in "patch apiservers.config.openshift.io" \
         "patch ingresscontrollers.operator.openshift.io -n openshift-ingress-operator" \
         "create kubeletconfigs.machineconfiguration.openshift.io" \
         "patch kubeletconfigs.machineconfiguration.openshift.io" \
         "create pods -n default"; do
  # shellcheck disable=SC2086
  if [[ $(oc auth can-i $r 2>/dev/null) == yes ]]; then pass "can $r"; else fail "cannot $r (cluster-admin required)"; fi
done
[[ $FAIL -eq 1 ]] && { echo; echo "PREFLIGHT FAILED"; exit 1; }

hdr "Cluster"
VERSION=$(oc_read get clusterversion version -o jsonpath='{.status.desired.version}') || rerr "cluster version"
PLATFORM=$(oc_read get infrastructure cluster -o jsonpath='{.status.platformStatus.type}') || rerr "infrastructure"
TOPO=$(oc_read get infrastructure cluster -o jsonpath='{.status.controlPlaneTopology}') || rerr "infrastructure"
CPL=$(oc_read get nodes -l node-role.kubernetes.io/control-plane -o name) || rerr "nodes"
CP_NODES=$(grep -c . <<<"$CPL")
info "version $VERSION, platform $PLATFORM, control plane $TOPO ($CP_NODES control-plane nodes)"
MANAGED=$(oc_read get ns openshift-backplane openshift-azure-operator --ignore-not-found -o name) || rerr "namespaces"
if [[ -n $MANAGED ]]; then
  warn "managed OpenShift detected (OSD/ROSA/ARO): the provider controls these settings"
  for s in 2 3 4; do set_status "$s" RISK "managed OpenShift: confirm with the provider first"; done
fi
if [[ $TOPO == External ]]; then
  for s in 2 3 4; do set_status "$s" BLOCK "hosted control plane: kubelet and control-plane TLS are set on the HostedCluster/NodePool, not here"; done
fi

hdr "Cluster health (every check must pass)"
if BAD=$(cos_unstable); then
  BAD=$(tr '\n' ' ' <<<"$BAD")
  if [[ -z ${BAD// /} ]]; then pass "all ClusterOperators Available, not Degraded, not Progressing"; else fail "ClusterOperators not stable: $BAD"; fi
else rerr "ClusterOperators"; fi
if NODES=$(oc_read get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}') && [[ -n ${NODES//[[:space:]]/} ]]; then
  NOTREADY=$(awk '$2 != "True" {print $1}' <<<"$NODES" | tr '\n' ' ')
  if [[ -z ${NOTREADY// /} ]]; then pass "all $(grep -c . <<<"$NODES") nodes Ready"; else fail "nodes not Ready: $NOTREADY"; fi
else rerr "nodes"; fi
if POOLS_ALL=$(all_pools) && [[ -n ${POOLS_ALL// /} ]]; then
  for p in $POOLS_ALL; do
    if n=$(pool_machines "$p"); then
      if pool_settled "$p" >/dev/null; then pass "MachineConfigPool $p updated ($n machines)"
      else fail "MachineConfigPool $p is updating, degraded or unreadable"; fi
    else rerr "MachineConfigPool $p"; fi
  done
elif [[ $TOPO != External ]]; then rerr "MachineConfigPools"; fi
if [[ $TOPO != External ]]; then
  if static_pods_settled -1; then pass "control-plane static pods at their latest revision"; else fail "a control-plane rollout is in progress (or the state is unreadable)"; fi
fi

hdr "Parameters (params/params.env)"
if ICN=$(oc_read get ingresscontroller "$INGRESS_CONTROLLER_NAME" -n openshift-ingress-operator --ignore-not-found -o name); then
  if [[ -n $ICN ]]; then pass "IngressController $INGRESS_CONTROLLER_NAME exists"
  else fail "IngressController $INGRESS_CONTROLLER_NAME not found (INGRESS_CONTROLLER_NAME)"; set_status 1 BLOCK "IngressController not found"; fi
else rerr "IngressController"; fi

# ------------------------------------------------------------------ step 1
hdr "Step 1: IngressController $INGRESS_CONTROLLER_NAME"
IC=(ingresscontroller "$INGRESS_CONTROLLER_NAME" -n openshift-ingress-operator)
if [[ $(st 1) != BLOCK ]]; then
  t=$(profile_type_of "${IC[@]}") || rerr "IngressController profile"
  m=$(ingress_min "$INGRESS_CONTROLLER_NAME") || rerr "IngressController status"
  info "current profile: ${t:-unset (follows APIServer)}; effective minimum: $m"
  [[ $t == Modern ]] && set_status 1 DONE "already Modern"
  REPLICAS=$(oc_read get deploy "router-$INGRESS_CONTROLLER_NAME" -n openshift-ingress -o jsonpath='{.spec.replicas}') || rerr "router deployment"
  [[ ${REPLICAS:-0} =~ ^[01]$ ]] && info "router has ${REPLICAS:-0} replica(s): expect a short ingress interruption during the rollout"
  if RT=$(oc_read get route -A -o jsonpath='{range .items[*]}{.spec.tls.termination}{"\n"}{end}'); then
    info "$(grep -c '^passthrough$' <<<"$RT") passthrough routes: not changed (the workload terminates TLS)"
  else rerr "routes"; fi
  info "re-encrypt backends: not changed (the router minimum applies to client-facing TLS only)"
  if PH=$(ingress_probe_host "$INGRESS_CONTROLLER_NAME"); then
    if [[ -n $PH ]]; then info "TLS check after the change uses route host $PH (edge/re-encrypt)"
    else info "no admitted edge or re-encrypt route on $INGRESS_CONTROLLER_NAME: no route to check after the change"; fi
  else rerr "routes"; fi
  NIC=$(oc_read get ingresscontroller -n openshift-ingress-operator -o name) || rerr "IngressControllers"
  [[ $(grep -c . <<<"$NIC") -gt 1 ]] && info "$(grep -c . <<<"$NIC") IngressControllers exist; this step changes only $INGRESS_CONTROLLER_NAME"
fi

# ------------------------------------------------------------- steps 2 + 3
if [[ $TOPO != External ]]; then
  KCL=$(oc_read get kubeletconfig -o jsonpath='{.items[*].metadata.name}') || rerr "KubeletConfigs"
  KC_TOTAL=$(wc -w <<<"$KCL" | tr -d ' ')
  for kc in $KCL; do
    c=$(kc_latest_condition "$kc") || { rerr "KubeletConfig $kc"; continue; }
    if [[ $c == Failure* ]]; then
      set_status 2 BLOCK "KubeletConfig $kc is failing: $c"
      set_status 3 BLOCK "KubeletConfig $kc is failing: $c"
    fi
  done
fi
# Drains: the MCO skips them on single-node clusters. Elsewhere a PDB that
# allows no disruption stalls the drain (the MCO retries without end and
# alerts after 1h). KubeVirt's own per-VM budgets are excluded: it migrates
# those VMs instead.
PDB_ZERO=""
if [[ $TOPO != External && $TOPO != SingleReplica ]]; then
  if PDBS=$(oc_read get pdb -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name} {.status.disruptionsAllowed} {.status.expectedPods}{"\n"}{end}'); then
    PDB_ZERO=$(awk '$2 == "0" && $3 + 0 > 0 && $1 !~ /\/kubevirt-disruption-budget-/ {printf "%s ", $1}' <<<"$PDBS")
  else rerr "PodDisruptionBudgets"; fi
fi
for s in 2 3; do
  [[ $TOPO == External ]] && break
  pool=$(step_pool "$s")
  ours=tls13-prep-$pool
  hdr "Step $s: kubelet, pool $pool"
  pool_exists "$pool"; rc=$?
  if [[ $rc -eq 3 ]]; then rerr "MachineConfigPool $pool"; continue; fi
  if [[ $rc -ne 0 ]]; then set_status "$s" BLOCK "MachineConfigPool $pool not found (check params.env)"; continue; fi

  affected=$(affected_pools "$pool" | tr '\n' ' ') || { rerr "pool inheritance"; continue; }
  machines=0 bad=0
  for p in $affected; do
    if n=$(pool_machines "$p"); then machines=$(( machines + n )); else bad=1; fi
  done
  [[ $bad -eq 1 ]] && { rerr "machine counts"; continue; }
  info "pools that receive this change: $affected($machines machines)"
  [[ $affected != "$pool " ]] && info "custom pools inherit $pool configuration: they roll out too"
  if [[ $machines -gt 0 ]]; then
    if [[ $TOPO == SingleReplica ]]; then
      info "single-node: the MCO does not drain; the node reboots and every workload on it stops and restarts, the API and console included"
    elif [[ -n $PDB_ZERO ]]; then
      set_status "$s" RISK "PodDisruptionBudgets allow 0 disruptions now: ${PDB_ZERO}. A drain waits for each pod they cover (the MCO retries without end, alert after 1h). Scale them up or schedule a window."
    fi
  fi
  paused=$(pool_paused "$pool") || { rerr "pool $pool"; continue; }
  [[ $paused == true ]] && set_status "$s" BLOCK "pool $pool is paused: the change would not roll out"
  pool_has_selector_label "$pool"; rc=$?
  [[ $rc -eq 3 ]] && { rerr "labels of pool $pool"; continue; }
  NOLABEL=""
  [[ $rc -ne 0 ]] && NOLABEL="MachineConfigPool $pool lacks the label pools.operator.machineconfiguration.openshift.io/$pool, so a KubeletConfig from this repository would select no pool. Add it (no rollout), then rerun the preflight: oc label mcp $pool pools.operator.machineconfiguration.openshift.io/$pool="

  # shellcheck disable=SC2086
  owners=$(kubeletconfigs_in_pools $affected | tr '\n' ' ') || { rerr "KubeletConfig machine configs"; continue; }
  others=""
  for k in $owners; do [[ $k == "$ours" ]] || others+="$k "; done
  ours_exists=$(oc_read get kubeletconfig "$ours" --ignore-not-found -o name) || { rerr "KubeletConfig $ours"; continue; }
  ours_t=""
  [[ -n $ours_exists ]] && { ours_t=$(profile_type_of kubeletconfig "$ours") || { rerr "KubeletConfig $ours"; continue; }; }
  # shellcheck disable=SC2086
  set -- $others

  if [[ -n $ours_exists ]]; then
    if [[ $# -gt 0 ]]; then
      set_status "$s" BLOCK "KubeletConfig $ours and also $others affect $affected: which one wins is unclear. Resolve manually (README: Existing KubeletConfig)."
    elif [[ $ours_t == Modern ]] && word_in "$ours" "$owners"; then
      set_status "$s" DONE "KubeletConfig $ours is Modern and rendered into $affected"
    elif [[ -n $NOLABEL ]]; then
      set_status "$s" BLOCK "$NOLABEL"
    elif [[ $ours_t == Modern ]]; then
      set_status "$s" BLOCK "KubeletConfig $ours exists but is not rendered into pool $pool: check oc get kubeletconfig $ours -o yaml"
    else
      eval "POOLS$s=\"\$affected\""
      info "KubeletConfig $ours exists with profile '${ours_t:-unset}': will set Modern"
    fi
  elif [[ $machines -eq 0 ]]; then
    set_status "$s" SKIP "no machines in: $affected"
  elif [[ $# -eq 0 ]]; then
    [[ $KC_TOTAL -ge 10 ]] && set_status "$s" BLOCK "10 KubeletConfigs exist: the MCO creates no machine config for an 11th"
    [[ -n $NOLABEL ]] && set_status "$s" BLOCK "$NOLABEL"
    eval "POOLS$s=\"\$affected\""
    info "will create KubeletConfig $ours"
  elif [[ $# -eq 1 ]]; then
    k=$1
    kpools=$(pools_of_kubeletconfig "$k" | tr '\n' ' ') || { rerr "pools of KubeletConfig $k"; continue; }
    kt=$(profile_type_of kubeletconfig "$k") || { rerr "KubeletConfig $k"; continue; }
    if ! word_in "$pool" "$kpools"; then
      set_status "$s" BLOCK "pool(s) $kpools have their own KubeletConfig $k and also inherit pool $pool. A pool applies only one kubelet machine config (the last by name), so a KubeletConfig for $pool could replace the settings of $k there. Resolve manually (README: Existing KubeletConfig)."
    elif [[ $kt == Modern ]]; then
      set_status "$s" DONE "existing KubeletConfig $k is Modern and is the only one on $affected"
    else
      eval "PATCH_KC$s=\$k; POOLS$s=\"\$kpools\""
      set_status "$s" BLOCK "KubeletConfig $k already targets pool $pool (pools: $kpools). The MCO does not merge KubeletConfigs: a new one would override $k. Use: scripts/apply.sh $s --patch-existing $k"
      g=$(gitops_managers kubeletconfig "$k" | tr '\n' ' ') || { rerr "KubeletConfig $k managers"; continue; }
      [[ -n ${g// /} ]] && set_status "$s" RISK "KubeletConfig $k is managed by: $g. It may revert the change: make it at its source."
    fi
  else
    set_status "$s" BLOCK "several KubeletConfigs affect $affected: $others. Resolve manually (README: Existing KubeletConfig)."
  fi
done

# ------------------------------------------------------------------ step 4
hdr "Step 4: control plane (APIServer)"
t=$(profile_type_of apiserver cluster) || rerr "APIServer"
m=$(kas_min) || rerr "kube-apiserver config"
info "current profile: ${t:-unset (Intermediate)}; kube-apiserver minimum: $m"
[[ $t == Modern ]] && set_status 4 DONE "already Modern"
if [[ $TOPO != External ]]; then
  case $PLATFORM in
    AWS) info "AWS: API load balancer is an NLB; AWS documents that NLB HTTPS health checks pass TLS 1.3-only targets" ;;
    Azure|GCP|IBMCloud|PowerVS|AlibabaCloud)
      set_status 4 RISK "$PLATFORM API load balancer uses HTTPS health checks; the provider does not document TLS 1.3 support for them. If they fail, the API is unreachable through the load balancer. Test on a non-production $PLATFORM cluster first." ;;
    BareMetal|VSphere|OpenStack|Nutanix|Ovirt)
      lp=$(tr '[:upper:]' '[:lower:]' <<<"$PLATFORM")
      lbt=$(oc_read get infrastructure cluster -o jsonpath="{.status.platformStatus.$lp.loadBalancer.type}") || rerr "load balancer type"
      if [[ $lbt == UserManaged ]]; then
        set_status 4 RISK "user-managed API load balancer: if it health-checks 6443 or 22623 over HTTPS, confirm it supports TLS 1.3"
      else
        info "$PLATFORM: built-in API load balancer"
      fi ;;
    *)
      if [[ $CP_NODES -gt 1 ]]; then
        set_status 4 RISK "external API load balancer: if it health-checks 6443 or 22623 over HTTPS, confirm it supports TLS 1.3"
      else
        info "single control-plane node: no API load balancer"
      fi ;;
  esac
  for s in 2 3; do
    if [[ $(st "$s") != DONE && $(st "$s") != SKIP ]]; then
      set_status 4 RISK "Step $s is not done: kubelets on pool $(step_pool "$s") follow the APIServer profile when theirs is unset, so Step 4 also changes their TLS. Do Step $s first to keep the changes separate, or accept."
    fi
  done
  # The MCO renders some node files from the APIServer TLS profile (on 4.22:
  # the CRI-O metrics proxy static pod, and kubelet.conf unless a KubeletConfig
  # pins it). Step 4 changes them, so each pool listed here is drained and
  # rebooted, one node at a time. Detected from the rendered configs.
  for p in $POOLS_ALL; do
    n=$(pool_machines "$p") || { rerr "pool $p"; continue; }
    [[ $n -gt 0 ]] || continue
    f=$(pool_files_below_tls13 "$p") || { rerr "rendered config of pool $p"; continue; }
    if [[ -z $f ]]; then
      pass "pool $p: no node file carries a TLS minimum below 1.3, no reboot expected"
      continue
    fi
    f=$(awk '{printf "%s%s", (NR > 1 ? ", " : ""), $1}' <<<"$f")
    if [[ $TOPO == SingleReplica ]]; then
      set_status 4 RISK "Step 4 reboots the node (pool $p): these node files follow the APIServer TLS profile and change: $f. The whole cluster is down while it reboots."
    else
      set_status 4 RISK "Step 4 drains and reboots the $n machines of pool $p, one at a time: these node files follow the APIServer TLS profile and change: $f.${PDB_ZERO:+ PodDisruptionBudgets that allow 0 disruptions now will stall the drain: $PDB_ZERO}"
    fi
  done
  IDP=$(oc_read get oauth cluster -o jsonpath='{.spec.identityProviders[*].type}') || rerr "OAuth"
  info "identity providers (${IDP:-none}): not affected; the OAuth server's connections to them do not use the cluster TLS profile"
  if CPN=$(control_plane_node) && [[ -n $CPN ]]; then
    # Single quotes on purpose: this script runs on the node, not here.
    # shellcheck disable=SC2016
    NODE_FACTS=$(on_node "$CPN" '
      [ -s /etc/kubernetes/static-pod-resources/kube-apiserver-certs/secrets/node-kubeconfigs/localhost-recovery.kubeconfig ] && echo RECOVERY=yes || echo RECOVERY=no
      b=$(find /home/core/assets/backup -maxdepth 1 -name "snapshot_*.db" -mmin -1440 2>/dev/null | head -1)
      [ -n "$b" ] && echo BACKUP=yes || echo BACKUP=no
      echo OPENSSL=$(openssl version | awk "{print \$2}")')
    if grep -q RECOVERY=yes <<<"$NODE_FACTS"; then pass "break-glass kubeconfig present on ${CPN#node/} (docs/BREAK-GLASS.md)"
    else set_status 4 RISK "break-glass kubeconfig not confirmed on ${CPN#node/}"; fi
    if grep -q BACKUP=yes <<<"$NODE_FACTS"; then pass "etcd backup from the last 24h on ${CPN#node/}"
    else set_status 4 RISK "no etcd backup from the last 24h in /home/core/assets/backup on ${CPN#node/}. Run scripts/etcd-backup.sh (or accept if you back up elsewhere)."; fi
    o=$(sed -n 's/^OPENSSL=//p' <<<"$NODE_FACTS")
    info "node OpenSSL ${o:-unknown} (3.5+ lets verify.sh test ML-KEM)"
  else
    set_status 4 RISK "no control-plane node found to check backups and break-glass access"
  fi
fi

# ------------------------------------------------------------- all steps
hdr "Field ownership and server-side dry run"
for s in 1 4; do
  [[ $(st "$s") == DONE || $(st "$s") == SKIP || $(st "$s") == BLOCK ]] && continue
  case $s in 1) obj=("${IC[@]}") ;; 4) obj=(apiserver cluster) ;; esac
  if g=$(gitops_managers "${obj[@]}"); then
    g=$(tr '\n' ' ' <<<"$g")
    [[ -n ${g// /} ]] && set_status "$s" RISK "${obj[0]} ${obj[1]} is managed by: $g. It may revert the change: make it at the source."
  else rerr "${obj[0]} managers"; fi
done
for s in 1 2 3 4; do
  [[ $(st "$s") == DONE || $(st "$s") == SKIP ]] && continue
  [[ $TOPO == External && $s != 1 ]] && continue
  k=$(eval "echo \${PATCH_KC$s:-}")
  if [[ -n $k ]]; then
    if out=$(oc patch kubeletconfig "$k" --type=json --dry-run=server \
        -p "[{\"op\":\"add\",\"path\":\"/spec/tlsSecurityProfile\",\"value\":$MODERN_JSON}]" 2>&1); then
      pass "Step $s (--patch-existing $k): dry run accepted"
    else set_status "$s" BLOCK "dry run of patching $k failed: $out"; fi
    continue
  fi
  if out=$(oc apply -k "$(step_dir "$s")" --server-side --field-manager="$FIELD_MANAGER" --dry-run=server 2>&1); then
    pass "Step $s: dry run accepted"
  elif grep -q -i conflict <<<"$out"; then
    set_status "$s" BLOCK "the TLS profile is already set by another field manager. After checking nothing will set it back: scripts/apply.sh $s --take-ownership ($out)"
  else
    set_status "$s" BLOCK "dry run failed: $out"
  fi
done

hdr "Summary"
if [[ $FAIL -ne 0 ]]; then
  for s in 1 2 3 4; do eval "B$s=1"; eval "R$s=\"\${R$s}\${R$s:+ | }BLOCK: preflight has FAIL items\""; done
fi
for s in 1 2 3 4; do printf '  STEP %s  %s\n' "$s" "$(st "$s")"; done
if [[ -n ${PREFLIGHT_OUT:-} ]]; then
  {
    printf 'PF_FAIL=%q\n' "$FAIL"
    for s in 1 2 3 4; do
      printf 'PF_S%s=%q\nPF_R%s=%q\n' "$s" "$(st "$s")" "$s" "$(eval "echo \"\$R$s\"")"
    done
    printf 'PF_PATCH_KC2=%q\nPF_PATCH_KC3=%q\nPF_POOLS2=%q\nPF_POOLS3=%q\n' "$PATCH_KC2" "$PATCH_KC3" "$POOLS2" "$POOLS3"
  } > "$PREFLIGHT_OUT"
fi
echo
if [[ $FAIL -eq 0 ]]; then echo "PREFLIGHT OK"; else echo "PREFLIGHT FAILED: fix every FAIL above. No step may run."; fi
exit $FAIL
