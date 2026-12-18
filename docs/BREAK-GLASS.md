# Break-glass recovery

Use this only when `scripts/rollback.sh` cannot run.

## Before you start Step 4

1. Take an etcd backup: `scripts/etcd-backup.sh`. Copy it off the node to secure storage.
2. Keep the installer's `auth/kubeconfig` (certificate-based, no OAuth needed) where you can use it.
3. Confirm SSH or console access to a control-plane node.
4. Save the break-glass command for your cluster:

   ```sh
   scripts/rollback.sh 4 --print-break-glass > break-glass-step4.txt
   ```

   This file is git-ignored. Keep it outside the cluster. `apply.sh 4` also
   writes it to `backups/<time>-step4/break-glass.txt`.

## Symptom: `oc` cannot reach the API after Step 4

1. **Wait 10 minutes.** The API restarts during the rollout. On a single-node
   cluster it is unavailable for several minutes at a time.
2. Try the installer kubeconfig: `oc --kubeconfig <install-dir>/auth/kubeconfig get co`.
   If this works, run `scripts/rollback.sh 4`.
3. If the API is still unreachable from outside, but your client cannot do
   TLS 1.3 (very old `oc`/`kubectl`, RHEL 7 host), use a current `oc` from a
   current host. Then run `scripts/rollback.sh 4`.
4. If nothing outside the cluster can reach the API, run the printed
   break-glass command on a control-plane node:

   ```sh
   ssh core@<control-plane-node>
   sudo -i
   export KUBECONFIG=/etc/kubernetes/static-pod-resources/kube-apiserver-certs/secrets/node-kubeconfigs/localhost-recovery.kubeconfig
   oc patch apiserver cluster --type=json -p '<PATCH from break-glass-step4.txt>'
   oc get co kube-apiserver -w
   ```

   If the profile was unset before Step 4, the patch is:
   `[{"op":"remove","path":"/spec/tlsSecurityProfile"}]`

5. If `localhost-recovery.kubeconfig` also fails, the kube-apiserver is not
   running on that node. Do not edit static pod manifests. Open a Red Hat
   support case (severity 1 for production) and reference your etcd backup.

## Symptom: a node does not return after a kubelet step

1. `oc get mcp` and `oc get nodes`. The Machine Config Operator updates one
   node at a time and stops when a node fails, so other nodes keep running.
2. Run `scripts/rollback.sh 2` (or `3`).
3. If the node stays `NotReady`, open a Red Hat support case.

## Symptom: routes fail after Step 1

The API is not affected by Step 1. Run `scripts/rollback.sh 1`.
