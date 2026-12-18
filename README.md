# OpenShift: enforce TLS 1.3 to prepare for post-quantum key exchange

Sets the `Modern` TLS security profile (TLS 1.3 only) on the parts of an
OpenShift cluster you control today, without a cluster upgrade:

| Step | Object | Surface |
|---|---|---|
| 1 | `IngressController` | Router: every edge and re-encrypt route |
| 2 | `KubeletConfig` (compute pool) | Kubelet on compute nodes |
| 3 | `KubeletConfig` (control-plane pool) | Kubelet on control-plane nodes |
| 4 | `APIServer` | kube-apiserver, kube-controller-manager, kube-scheduler, openshift-apiserver, oauth-apiserver, oauth-server, etcd, machine-config-operator, machine-config-server |

**Why TLS 1.3:** post-quantum hybrid key exchange (ML-KEM, for example
`X25519MLKEM768`) exists only in TLS 1.3. An endpoint that still accepts
TLS 1.2 lets any client fall back to classical key exchange. Encrypted traffic
recorded today can be decrypted later ("harvest now, decrypt later").

- If your components already offer ML-KEM, these steps remove the TLS 1.2 fallback.
- If they do not yet, these steps prepare them: ML-KEM arrives with the platform
  update, with no TLS 1.2 fallback left to remove.

**Not covered here** (see [What remains](#what-remains)): passthrough routes,
workloads, operators with their own TLS stacks, certificate signatures (ML-DSA),
node crypto policy, FIPS mode.

## Requirements

- Self-managed OpenShift 4. Tested on 4.22. `scripts/preflight.sh` validates
  every step against your cluster's API before you change anything.
- Managed OpenShift (ROSA, ARO, OSD) or hosted control planes: Steps 3 and 4
  are controlled by the provider. Ask the provider first.
- `cluster-admin`, `oc`, `bash`. No other tools.
- A maintenance window for Steps 2–4: nodes reboot and the control plane
  rolls out.

## Disruption and rollback

| Step | What happens | Single-node cluster | Rollback |
|---|---|---|---|
| 1 | Router pods redeploy, one at a time | Brief ingress interruption | [R1](#rollback) |
| 2, 3 | Pool updates: each node is drained and **rebooted**, one at a time | The only node reboots | [R2](#rollback) |
| 4 | Control-plane components roll out | API unavailable for periods | [R4](#rollback) |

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

Load them into your shell (every later command uses them):

```sh
set -a; source params/params.env; set +a
```

### P3. Run the preflight

```sh
oc login ...            # as cluster-admin
scripts/preflight.sh
```

Do not continue until it prints `PREFLIGHT OK`. A `BLOCK` line names a step to
replace with [Existing KubeletConfig](#existing-kubeletconfig). It reads only, and checks:

- access, cluster health, MachineConfigPool state
- that your parameters match real objects
- current TLS profiles
- existing KubeletConfigs that Steps 2/3 would override
- passthrough route count
- a server-side dry run of every step

### P4. Record a baseline

```sh
scripts/verify.sh
```

Example output, before hardening:

```
ENDPOINT                 TLS1.2    HYBRID                 RESULT
api                      accepted  X25519MLKEM768         ACTION: PQ hybrid offered but TLS 1.2 still accepted
ingress                  accepted  X25519MLKEM768         ACTION: PQ hybrid offered but TLS 1.2 still accepted
kubelet                  accepted  X25519MLKEM768         ACTION: PQ hybrid offered but TLS 1.2 still accepted
```

`HYBRID` shows `-` when the component does not offer ML-KEM yet. That is
expected on older releases. These steps still apply.

For a cluster-wide view, including the endpoints this repository does not
change, install the
[OpenShift Console Cryptography Plugin](https://github.com/v1k0d3n/openshift-console-crypto-plugin)
(follow its README). Its live scan lists every service and route that still
accepts TLS 1.2.

### P5. Check your clients

After Step 1, clients of routes need TLS 1.3. After Step 4, clients of the
API server and OAuth need TLS 1.3.

Clients that **cannot** do TLS 1.3:

- RHEL 7 / CentOS 7 system tools (OpenSSL 1.0.2): `curl`, Python, Ansible run there
- Anything built against OpenSSL older than 1.1.1
- Java 8 older than 8u261
- Windows 10 and Windows Server 2019 or earlier (Schannel): .NET, PowerShell
- Go programs built with Go 1.12 or older
- Load balancers that run HTTPS health checks or re-encrypt to the cluster,
  TLS-inspecting proxies and firewalls, monitoring, backup and SIEM agents

Test each client host against the endpoint it uses. Success means it is ready:

```sh
curl -sS -o /dev/null --tlsv1.3 https://<route-or-api-host>
```

Replace or upgrade any client that fails before you continue.

---

## Apply

Apply one step at a time. Verify each step before you start the next one.
Every step uses server-side apply: it sets only the TLS profile field and
leaves the rest of each object unchanged.

### Step 1. Ingress

```sh
oc diff  -k steps/1-ingress --server-side --field-manager=tls13-prep
oc apply -k steps/1-ingress --server-side --field-manager=tls13-prep

until [ "$(oc get ingresscontroller/$INGRESS_CONTROLLER_NAME -n openshift-ingress-operator \
  -o jsonpath='{.status.tlsProfile.minTLSVersion}')" = VersionTLS13 ]; do sleep 5; done
oc -n openshift-ingress rollout status deployment/router-$INGRESS_CONTROLLER_NAME
```

Check: `scripts/verify.sh` shows `ingress` and `oauth` with `TLS1.2 rejected`.

More IngressControllers: change `INGRESS_CONTROLLER_NAME`, reload P2, repeat Step 1.

### Step 2. Kubelet, compute nodes

Skip this step if the preflight shows `0 machines` for `$WORKER_POOL`
(single-node and compact clusters).

If the preflight shows `BLOCK` for this step, do
[Existing KubeletConfig](#existing-kubeletconfig) instead.

```sh
oc diff  -k steps/2-kubelet-workers --server-side --field-manager=tls13-prep
oc apply -k steps/2-kubelet-workers --server-side --field-manager=tls13-prep

oc wait mcp/$WORKER_POOL --for=condition=Updating=True --timeout=10m
oc wait mcp/$WORKER_POOL --for=condition=Updated=True  --timeout=180m
```

Check: `oc get mcp $WORKER_POOL` shows `UPDATED True`, `DEGRADED False`.

### Step 3. Kubelet, control-plane nodes

If the preflight shows `BLOCK` for this step, do
[Existing KubeletConfig](#existing-kubeletconfig) instead.

```sh
oc diff  -k steps/3-kubelet-control-plane --server-side --field-manager=tls13-prep
oc apply -k steps/3-kubelet-control-plane --server-side --field-manager=tls13-prep

oc wait mcp/$CONTROL_PLANE_POOL --for=condition=Updating=True --timeout=10m
oc wait mcp/$CONTROL_PLANE_POOL --for=condition=Updated=True  --timeout=180m
```

Check: `scripts/verify.sh` shows `kubelet` with `TLS1.2 rejected`.

Steps 2 and 3 set the kubelet profile explicitly. Step 4 then does not start
an unplanned node rollout. (The 4.22 API says an unset kubelet profile
follows the `APIServer` profile.)

### Step 4. Control plane

Run P5 again for API and OAuth clients first: CI systems, automation,
monitoring, and anyone's `oc`/`kubectl`.

```sh
oc diff  -k steps/4-control-plane --server-side --field-manager=tls13-prep
oc apply -k steps/4-control-plane --server-side --field-manager=tls13-prep

sleep 120
oc adm wait-for-stable-cluster --minimum-stable-period=5m
oc get kubeapiserver cluster -o jsonpath='{.spec.observedConfig.servingInfo.minTLSVersion}{"\n"}'
```

Expected: `VersionTLS13`. If a MachineConfigPool starts updating, let it finish
(`oc get mcp`).

---

## Verify

```sh
scripts/verify.sh
```

| RESULT | Meaning | Action |
|---|---|---|
| `READY (TLS 1.3 only, PQ hybrid)` | Done | None |
| `TLS 1.3 only, no PQ hybrid yet` | Prepared. The component's TLS library does not offer ML-KEM yet | Plan the platform update with Red Hat |
| `ACTION: ...TLS 1.2 accepted` | Step not applied, or not rolled out yet | Re-check that step |
| `UNREACHABLE` | Endpoint not reachable from the test node | Check the address or network policy |

The script tests the hybrid groups `X25519MLKEM768`, `SecP256r1MLKEM768`
(used in FIPS mode) and `SecP384r1MLKEM1024`. It needs OpenSSL 3.5 or later
on the node. Older nodes report only the TLS 1.2 result.

---

## What remains

These are outside the supported TLS profile settings. Use the crypto dashboard
to find them. Take each one to its owner, or open a case with Red Hat.

| Dashboard finding | Why this repository does not change it | Next action |
|---|---|---|
| Passthrough route or "end-to-end workload TLS" still accepts TLS 1.2 | The workload terminates TLS, not the router | Set TLS 1.3 minimum in the workload's own server config |
| Operator or component endpoint still accepts TLS 1.2 after Step 4 | It ships its own TLS stack and ignores the cluster profile | Check the operator's own TLS settings. Otherwise, Red Hat support case |
| Node shows ML-KEM not available | Node OS TLS library is too old | Cluster upgrade. Plan it with Red Hat |
| Certificates: 0 ML-DSA | Platform CAs and certificates are classical. No supported switch exists | No action. Track Red Hat guidance |
| FIPS mode | Set at install time only | No action here. Hybrid groups use NIST curves in FIPS mode |

Do not change the RHCOS system crypto policy or FIPS mode as part of this work.

---

## Existing KubeletConfig

The Machine Config Operator does not merge KubeletConfigs that target the same
pool: the newest one overrides the older ones. Applying Step 2 or 3 on a pool
that already has a KubeletConfig would drop that KubeletConfig's settings.
The preflight shows `BLOCK` for the step when this applies.

For that pool, skip the step and add the profile to the existing KubeletConfig:

```sh
oc patch kubeletconfig <name> --type=merge \
  -p '{"spec":{"tlsSecurityProfile":{"type":"Modern","modern":{}}}}'
```

Then run the two `oc wait mcp/...` commands from that step.

## Rollback

Undo in reverse order: R4, then R3/R2, then R1.

**R4. Control plane**

```sh
oc patch apiserver cluster --type=json \
  -p '[{"op":"remove","path":"/spec/tlsSecurityProfile"}]'
sleep 120 && oc adm wait-for-stable-cluster --minimum-stable-period=5m
```

**R2 / R3. Kubelet** (nodes reboot again)

```sh
oc delete kubeletconfig tls13-prep-$WORKER_POOL         # R2
oc delete kubeletconfig tls13-prep-$CONTROL_PLANE_POOL  # R3
oc wait mcp --all --for=condition=Updated=True --timeout=180m
```

For an [existing KubeletConfig](#existing-kubeletconfig), remove the field instead:

```sh
oc patch kubeletconfig <name> --type=json \
  -p '[{"op":"remove","path":"/spec/tlsSecurityProfile"}]'
```

**R1. Ingress**

```sh
oc patch ingresscontroller/$INGRESS_CONTROLLER_NAME -n openshift-ingress-operator --type=json \
  -p '[{"op":"remove","path":"/spec/tlsSecurityProfile"}]'
```

Removing the field returns each surface to the platform default (`Intermediate`, TLS 1.2+).

## Repository layout

```
params/params.env       your values (the only file you edit)
base/                   partial objects: TLS profile field only
steps/<n>-<surface>/    one kustomization per step, run in order
scripts/preflight.sh    read-only checks and server-side dry run
scripts/verify.sh       real handshakes: TLS 1.2 and ML-KEM hybrid
scripts/test-build.sh   offline render test (CI)
scripts/check-public-safe.sh   secret and environment-detail scan (CI, pre-commit)
```

## Contributing

This repository is public. Never commit secrets, hostnames, IP addresses,
names or other details from any environment. Use `example.com` and the
documentation IP ranges (`192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24`).

```sh
git config core.hooksPath .githooks       # scan on every commit
echo "my-lab-domain.internal" >> .public-safe-denylist   # local only, git-ignored
scripts/check-public-safe.sh
scripts/test-build.sh
```

## License

Apache-2.0
