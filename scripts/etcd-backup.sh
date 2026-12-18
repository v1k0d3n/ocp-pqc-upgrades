#!/usr/bin/env bash
# Takes an etcd backup on one control-plane node with OpenShift's own
# /usr/local/bin/cluster-backup.sh, into /home/core/assets/backup.
# Run before Step 4. It does not change cluster configuration.
#
# The backup contains every cluster secret. Copy it off the node to secure
# storage, and never into this repository.

# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
require_oc
N=$(control_plane_node)
[[ -n $N ]] || die "no control-plane node found"
say "Backing up etcd on ${N#node/} to /home/core/assets/backup ..."
oc debug "$N" -q -- chroot /host /usr/local/bin/cluster-backup.sh /home/core/assets/backup \
  || die "cluster-backup.sh failed"
say ""
say "Files on ${N#node/}:"
on_node "$N" 'ls -l /home/core/assets/backup'
