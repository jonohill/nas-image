#!/usr/bin/env bash
# A module that does not load means the kmod and kernel disagree; roll back.
# No zpool commands: they block while an import is stuck on a hung disk.
set -euo pipefail

modprobe zfs
echo "ZFS module loaded."
