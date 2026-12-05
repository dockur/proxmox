#!/usr/bin/env bash
set -Eeuo pipefail

# Docker gives the container its own /dev tmpfs, so the loop device nodes
# present on the host are not available. LXC containers on directory storage
# need them for losetup.

[ -e /dev/loop-control ] || mknod -m 0660 /dev/loop-control c 10 237

for i in $(seq 0 15); do
  [ -e "/dev/loop$i" ] || mknod -m 0660 "/dev/loop$i" b 7 "$i"
done
