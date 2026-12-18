# OpenShift: enforce TLS 1.3 to prepare for post-quantum key exchange

Sets the `Modern` TLS security profile (TLS 1.3 only) on the parts of an
OpenShift cluster you control today, without a cluster upgrade:

| Step | Object | Surface |
|---|---|---|
| 1 | `IngressController` | Router: client side of every edge and re-encrypt route |
| 2 | `KubeletConfig`, compute pool | Kubelet on compute nodes |
| 3 | `KubeletConfig`, control-plane pool | Kubelet on control-plane nodes |
| 4 | `APIServer` | kube-apiserver, kube-controller-manager, kube-scheduler, openshift-apiserver, oauth-apiserver, oauth-server, etcd, machine-config-operator, machine-config-server |

**Why TLS 1.3:** post-quantum hybrid key exchange (ML-KEM, for example
`X25519MLKEM768`) exists only in TLS 1.3. An endpoint that still accepts
TLS 1.2 lets any client fall back to classical key exchange. Traffic
recorded today can be decrypted later ("harvest now, decrypt later").

- If your components already offer ML-KEM, these steps remove the TLS 1.2 fallback.
- If they do not yet, these steps prepare them: ML-KEM arrives with the platform
  update, with no TLS 1.2 fallback left to remove.

**Not covered here** (see [What remains](#what-remains)): passthrough routes,
workloads, operators with their own TLS stacks, certificate signatures (ML-DSA),
node crypto policy, FIPS mode.

## Safety model

- `scripts/preflight.sh` reads the live cluster and gives every step a status.
  It changes nothing.
- `scripts/apply.sh <step>` refuses to run unless the preflight allows it. It
  asks you to type a confirmation, then backs up the exact current state,
  applies, waits with time limits, and verifies with real TLS handshakes.
- `scripts/rollback.sh <step>` restores the exact backed-up state. It refuses
  to run against a different cluster.
- Nothing rolls back by itself. On a failure, `apply.sh` stops and prints the
  rollback command. A second change during a failing rollout can make things
  worse, so you decide.
- [docs/BREAK-GLASS.md](docs/BREAK-GLASS.md) covers recovery when the API is
  unreachable.

| Status | Meaning |
|---|---|
| `READY` | `apply.sh` will run it |
| `DONE` | Already applied |
| `SKIP` | Nothing to do (for example, a pool with no machines) |
| `RISK` | Runs only with `--accept-risks`, after you have checked every RISK line |
| `BLOCK` | Will not run. The reason says what to do |

## Requirements

- Self-managed OpenShift 4. Tested on 4.22.
- Managed OpenShift (ROSA, ARO, OSD): the preflight marks Steps 2–4 `RISK`.
  Ask the provider first.
- Hosted control planes: only Step 1 applies. The preflight blocks the rest.
- `cluster-admin`, `oc`, `bash` (3.2 or later). No other tools.
- A maintenance window for Steps 2–4.

| Step | Disruption |
|---|---|
| 1 | Router pods redeploy. One router replica: short ingress interruption |
| 2, 3 | Each node in the pool is drained and **rebooted**, one at a time |
| 4 | Control plane rolls out, then **every node is drained and rebooted**, one at a time per pool. Rolling back Step 4 does the same again |

---

## Prepare

### P1. Get the repository

```sh
git clone https://github.com/v1k0d3n/openshift-upgrade-tls-1.3.git
cd openshift-upgrade-tls-1.3
```

### P2. Set your values

Edit `params/params.env`. The defaults fit a standard install.

| Variable | Default | Set it to |
|---|---|---|
| `INGRESS_CONTROLLER_NAME` | `default` | The IngressController to harden |
| `WORKER_POOL` | `worker` | Your compute MachineConfigPool |
| `CONTROL_PLANE_POOL` | `master` | Your control-plane MachineConfigPool |

Custom pools:

- Pools that inherit from `worker` (the usual `infra`, `gpu` and similar
  pools) receive Step 2 too. The preflight lists every affected pool.
- To run a kubelet step on one custom pool alone, set `WORKER_POOL` to it.
  To harden another IngressController (sharding), set
  `INGRESS_CONTROLLER_NAME` and run Step 1 again.
- A KubeletConfig from this repository selects its pool by the label
  `pools.operator.machineconfiguration.openshift.io/<pool>`. The MCO sets it
  only on `master` and `worker`. The preflight blocks a custom pool without
  it and prints the `oc label` command to add it (labeling causes no rollout).
- Hosted control planes (HyperShift): the preflight blocks Steps 2-4. Set the
  profile on the `HostedCluster` and in the `NodePool` configuration instead.

### P3. Log in

Use a `cluster-admin` login. Keep the installer's `auth/kubeconfig` ready as a
fallback: it uses certificates, not OAuth.

```sh
oc login ...
```

### P4. Run the preflight

```sh
scripts/preflight.sh
```

It must end with `PREFLIGHT OK`. Fix every `FAIL`, then read each step's status.

The preflight checks:

- access, ClusterOperators, nodes, MachineConfigPools, control-plane revisions
- your parameters against real objects
- current TLS profiles and who manages them (GitOps or policy controllers revert changes)
- KubeletConfigs that a new one would override, including custom pools that inherit the compute pool
- API load balancer health checks, by platform
- etcd backup and break-glass kubeconfig on a control-plane node
- a server-side dry run of every step

### P5. Record a baseline

```sh
scripts/verify.sh
```

```
ENDPOINT                 STEP  TLS1.2      HYBRID               RESULT
ingress                  1     accepted    X25519MLKEM768       ACTION: TLS 1.2 still accepted
kubelet-worker           2     accepted    X25519MLKEM768       ACTION: TLS 1.2 still accepted
kubelet-master           3     accepted    X25519MLKEM768       ACTION: TLS 1.2 still accepted
api                      4     accepted    X25519MLKEM768       ACTION: TLS 1.2 still accepted
oauth                    4     accepted    X25519MLKEM768       ACTION: TLS 1.2 still accepted
etcd                     4     accepted    X25519MLKEM768       ACTION: TLS 1.2 still accepted
...
```

Exit code 1 is expected here: it means at least one endpoint still accepts
TLS 1.2. Exit code 0 means every endpoint answered and rejected TLS 1.2.

`HYBRID` shows `-` when a component does not offer ML-KEM yet. That is
expected on older releases. These steps still apply.

For a cluster-wide view, including endpoints this repository does not change,
install the
[OpenShift Console Cryptography Plugin](https://github.com/v1k0d3n/openshift-console-crypto-plugin).
Its live scan lists every service and route that still accepts TLS 1.2.

### P6. Check your clients

After Step 1, clients of edge and re-encrypt routes need TLS 1.3. After
Step 4, clients of the API server and OAuth need TLS 1.3.

These **cannot** do TLS 1.3:

- RHEL 7 / CentOS 7 system tools (OpenSSL 1.0.2): `curl`, Python, Ansible run there
- Anything built against OpenSSL older than 1.1.1
- Java 8 older than 8u261
- Windows 10 and Windows Server 2019 or earlier (Schannel): .NET, PowerShell
- Go programs built with Go 1.12 or older
- Load balancers that run HTTPS health checks or re-encrypt to the cluster,
  TLS-inspecting proxies and firewalls, monitoring, backup and SIEM agents

No cluster log records which TLS version a client used. Test from each
client host instead. `OK` means that host's TLS library can do TLS 1.3:

```sh
# API (works now: the cluster already offers TLS 1.3)
echo | openssl s_client -connect "$(oc whoami --show-server | sed 's#^https://##')" -tls1_3 2>/dev/null \
  | grep -q 'TLSv1\.3' && echo OK || echo FAIL

# A route: replace the host
echo | openssl s_client -connect app.apps.example.com:443 -tls1_3 2>/dev/null \
  | grep -q 'TLSv1\.3' && echo OK || echo FAIL
```

Do not use `curl --tlsv1.3` for this test: the macOS system curl rejects that
option ("not built in"), although it negotiates TLS 1.3 by default.

This tests the host's OpenSSL. An application with its own TLS stack
(Java, .NET, Go, Node.js) must be checked against the list above.
Upgrade or replace every client that fails before you continue.

---

## Apply

One step at a time, in order. `apply.sh` reruns the preflight before every step.

For every step:

```sh
scripts/apply.sh <step> --dry-run     # server-side validation, no change
scripts/apply.sh <step>               # confirm, backup, apply, wait, verify
```

`apply.sh` ends with `STEP <n> COMPLETE` or `STEP <n> DID NOT COMPLETE`.
On the second, read the message and decide whether to run the printed
rollback command.

Wait limits in minutes, overridable: `WAIT_INGRESS_MIN` (30),
`WAIT_POOL_MIN` (60 + 20 per machine), `WAIT_CONTROL_PLANE_MIN` (90).

### Step 1. Ingress

```sh
scripts/apply.sh 1
```

Changes only the client-facing side of the router. Passthrough routes and
router-to-backend (re-encrypt) connections are not changed.

More IngressControllers: set `INGRESS_CONTROLLER_NAME`, run Step 1 again.

### Step 2. Kubelet, compute nodes

```sh
scripts/apply.sh 2
```

`SKIP` when the pool has no machines (single-node and compact clusters).
`BLOCK` with `--patch-existing`: see [Existing KubeletConfig](#existing-kubeletconfig).

### Step 3. Kubelet, control-plane nodes

```sh
scripts/apply.sh 3
```

Same rules as Step 2.

### Step 4. Control plane

Step 4 reboots nodes even after Steps 2 and 3. The MCO renders some node
files from the `APIServer` TLS profile. On 4.22 one is the CRI-O metrics proxy
static pod (`/etc/kubernetes/manifests/criometricsproxy.yaml`), in every pool.
When the profile changes, every node is drained and rebooted, one at a time per
pool. The preflight reads each pool's rendered config and lists every pool and
file that will change. Plan Step 4 like a node update.

Do Steps 2 and 3 first anyway: a kubelet without its own profile follows the
`APIServer` profile, so this keeps the kubelet change separate.

1. Run P6 again for API and OAuth clients: CI systems, automation,
   monitoring, and everyone's `oc` and `kubectl`.
2. Take an etcd backup. Copy it off the node to secure storage:

   ```sh
   scripts/etcd-backup.sh
   ```

3. Save the break-glass command for your cluster (git-ignored file). Keep a
   copy outside the cluster:

   ```sh
   scripts/rollback.sh 4 --print-break-glass > break-glass-step4.txt
   ```

   `apply.sh 4` also writes it to `backups/<time>-step4/break-glass.txt`.

4. Confirm SSH or console access to a control-plane node.
5. Run the preflight. Read every `RISK` line under Step 4: it names each pool
   that will reboot. Then apply:

   ```sh
   scripts/apply.sh 4 --dry-run
   scripts/apply.sh 4 --accept-risks
   ```

---

## Verify

```sh
scripts/verify.sh
```

| RESULT | Meaning | Action |
|---|---|---|
| `READY (TLS 1.3 only, PQ hybrid)` | Done | None |
| `TLS 1.3 only, no PQ hybrid yet` | Prepared. The component's TLS library does not offer ML-KEM yet | Plan the platform update with Red Hat |
| `ACTION: ...TLS 1.2 ...` | The step for that endpoint is not applied or not rolled out | Check that step |
| `UNREACHABLE` / `UNKNOWN` | No connection, or an unexpected handshake result | Investigate before continuing |
| `UNREACHABLE` | Not reachable from the test node | Check the address or network policy |

The script tests the hybrid groups `X25519MLKEM768`, `SecP256r1MLKEM768`
(FIPS mode) and `SecP384r1MLKEM1024`, if the node's OpenSSL supports ML-KEM.

---

## Roll back

Undo in reverse order: 4, then 3 and 2, then 1.

```sh
scripts/rollback.sh <step> --dry-run     # server-side validation, no change
scripts/rollback.sh <step>               # confirm, restore, wait
```

- It uses the newest backup of that step that was actually applied, or `--backup backups/<dir>`.
- A profile that was unset before is removed. A profile that was set before
  is restored to its exact previous value.
- A KubeletConfig that `apply.sh` created is deleted. An existing one that
  `--patch-existing` changed gets its previous value back.
- Kubelet rollbacks reboot the pool's nodes again.

API unreachable: [docs/BREAK-GLASS.md](docs/BREAK-GLASS.md).

### Manual rollback

Without a backup (for example, a change made by hand), return a surface to
the platform default (`Intermediate`, TLS 1.2+) by removing the field:

```sh
oc patch ingresscontroller/<name> -n openshift-ingress-operator --type=json \
  -p '[{"op":"remove","path":"/spec/tlsSecurityProfile"}]'
oc patch apiserver cluster --type=json \
  -p '[{"op":"remove","path":"/spec/tlsSecurityProfile"}]'
oc delete kubeletconfig tls13-prep-<pool>
```

---

## Existing KubeletConfig

The Machine Config Operator does not merge KubeletConfigs that target the
same pool: the newest one overrides the older ones. A new KubeletConfig
would drop the existing one's settings.

The preflight finds these from the live MachineConfigs and blocks the step.

**One existing KubeletConfig on that pool:** add the profile to it:

```sh
scripts/apply.sh <2|3> --patch-existing <name>
```

The backup records its previous value. `rollback.sh` restores it.

If that KubeletConfig is managed by GitOps or a policy (the preflight warns),
make the change in its source instead. Otherwise it is reverted.

**Several KubeletConfigs, or a custom pool with its own KubeletConfig:** the
preflight blocks the step. Add the profile to each KubeletConfig by hand,
one at a time, waiting for each pool to finish. Or ask Red Hat support.

## Taking over a profile set by someone else

If the TLS profile field was set by another tool or by hand, the server-side
dry run reports a field-manager conflict and the preflight blocks the step.
After you confirm that nothing will set it back:

```sh
scripts/apply.sh <step> --take-ownership
```

The backup records the previous value. `rollback.sh` restores it.

---

## What remains

These are outside the supported TLS profile settings. Use the crypto
dashboard to find them. Take each one to its owner, or open a case with Red Hat.

| Dashboard finding | Why this repository does not change it | Next action |
|---|---|---|
| Passthrough route or "end-to-end workload TLS" accepts TLS 1.2 | The workload terminates TLS, not the router | Set a TLS 1.3 minimum in the workload's own server config |
| Operator or component endpoint accepts TLS 1.2 after Step 4 | It ships its own TLS stack and ignores the cluster profile | Check the operator's own TLS settings. Otherwise, Red Hat support case |
| Node shows ML-KEM not available | The node OS TLS library is too old | Cluster upgrade. Plan it with Red Hat |
| Certificates: 0 ML-DSA | Platform CAs and certificates are classical. No supported switch exists | No action. Track Red Hat guidance |
| FIPS mode | Set at install time only | No action. Hybrid groups use NIST curves in FIPS mode |

Do not change the RHCOS system crypto policy or FIPS mode as part of this work.

---

## What was verified, and how

| Claim | Source |
|---|---|
| `Modern` is supported for the APIServer, IngressController and KubeletConfig | OpenShift 4.22 docs (`openshift/openshift-docs`, branch `enterprise-4.22`) |
| The APIServer profile propagates to the components listed in Step 4 | Same docs |
| Kubelet changes reboot nodes one at a time | Same docs |
| The MCO does not merge KubeletConfigs for a pool | Same docs |
| The router minimum applies only to client-facing TLS | `haproxy-config.template` in the 4.22 router image: `SSL_MIN_VERSION` sets only `ssl-default-bind-options` |
| Identity provider connections ignore the cluster profile | `openshift/oauth-server` and `openshift/library-go` source: outbound IdP and LDAP clients use a default `tls.Config` |
| AWS API load balancer health checks pass TLS 1.3-only targets | AWS NLB target group health check documentation |
| Azure and GCP health check TLS 1.3 support | Not documented by the providers: hence `RISK` |
| Step 4 reboots every node, even with kubelets pinned | Live 4.22 single-node test: the machine-config daemon logged `files:true` and rebooted. The only changed file was `/etc/kubernetes/manifests/criometricsproxy.yaml` (`--tls-min-version` follows the `APIServer` profile; template `01-<pool>-kubelet`). The MCO kubelet controller also re-renders every kubelet machine config on any `APIServer` change (`kubelet_config_controller.go`, release-4.22) |
| A failed cluster read never lets a step run | `scripts/test-lib.sh` (offline) and fault injection: each failed read turns the preflight into FAIL and blocks every step |
| TLS 1.2 counts as rejected only on a `protocol version` alert | `scripts/test-lib.sh`; checked against a TLS 1.3-only endpoint, an open endpoint, a closed port and an unknown name |

## Repository layout

```
params/params.env             your values (the only file you edit)
base/                         partial objects: the TLS profile field only
steps/<n>-<surface>/          one kustomization per step
scripts/preflight.sh          read-only checks, step statuses, server-side dry run
scripts/apply.sh              gated apply: confirm, backup, apply, wait, verify
scripts/rollback.sh           exact restore from backup
scripts/verify.sh             real handshakes: TLS 1.2 and ML-KEM hybrid
scripts/etcd-backup.sh        etcd backup with OpenShift's cluster-backup.sh
scripts/lib.sh                shared functions
scripts/test-build.sh         offline render test (CI)
scripts/test-lib.sh           offline tests of the safety logic (CI)
scripts/check-public-safe.sh  secret and environment-detail scan (CI, pre-commit)
docs/BREAK-GLASS.md           recovery when the API is unreachable
backups/                      written by apply.sh; git-ignored
```

The kustomizations also work with plain `oc apply -k steps/<n> --server-side`,
but then you get no gate, no backup and no wait. Use `apply.sh`.

## Contributing

This repository is public. Never commit secrets, hostnames, IP addresses,
names or other details from any environment. Use `example.com` and the
documentation IP ranges (`192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24`).

```sh
git config core.hooksPath .githooks                       # scan on every commit
echo "my-lab-domain.internal" >> .public-safe-denylist   # local only, git-ignored
scripts/check-public-safe.sh
scripts/test-build.sh
scripts/test-lib.sh
```

## License

Apache-2.0
