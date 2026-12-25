#!/bin/sh
# early.sh: partman/early_command. Runs in the installer (busybox sh) before
# any disk is touched. It points the installer at the one disk this image was
# built for, found by its /dev/disk/by-id name (model and serial), and stops
# the machine if that disk isn't there, is the stick itself, or was already
# installed by this same image (a stick left in on reboot).
#
# PB_SETTINGS, PB_BYID_DIR, PB_MOUNTS and PB_TEST exist for the tests only.

SETTINGS="${PB_SETTINGS:-/pb/settings}"
BYID="${PB_BYID_DIR:-/dev/disk/by-id}"
MOUNTS="${PB_MOUNTS:-/proc/mounts}"
# shellcheck disable=SC1090
. "$SETTINGS"

stop() {
  msg="purrbrews-bootstrap installer stopped, nothing was written: $1"
  if [ -n "${PB_TEST:-}" ]; then echo "$msg" >&2; exit 1; fi
  for out in /dev/console /dev/tty1; do echo "$msg" > "$out" 2>/dev/null || true; done
  logger -t purrbrews "$msg" 2>/dev/null || true
  i=120
  while [ "$i" -gt 0 ]; do
    echo "Powering off in $i s. Remove the stick or rebuild it for this machine." > /dev/console 2>/dev/null || true
    sleep 10; i=$((i - 10))
  done
  poweroff -f
}

[ -n "${DISK_ID:-}" ] && [ -n "${BUILD_ID:-}" ] || stop "the image has no target disk in its settings."
link="$BYID/$DISK_ID"
[ -e "$link" ] || stop "the disk $DISK_ID is not in this machine. This image was made for another one."
dev="$(readlink -f "$link")"
[ -b "$dev" ] || [ -n "${PB_TEST:-}" ] || stop "$DISK_ID does not lead to a disk ($dev)."
case "$DISK_ID" in *-part[0-9]*) stop "$DISK_ID is a partition; the image needs a whole disk." ;; esac

# Never the medium the installer runs from.
media="$(awk '$2 == "/cdrom" { print $1 }' "$MOUNTS" 2>/dev/null)"
case "$media" in "$dev"*) stop "$DISK_ID is the installer stick itself." ;; esac

# Installed by this very image already: a stick still plugged in at reboot.
for part in "$dev"*; do
  [ -e "$part" ] || continue
  if blkid "$part" 2>/dev/null | grep "LABEL=\"pb-$BUILD_ID\"" >/dev/null; then
    stop "$DISK_ID was already installed by this stick. Remove it; to install again, build a new image."
  fi
done

if [ -n "${PB_TEST:-}" ]; then echo "target $dev"; exit 0; fi
debconf-set partman-auto/disk "$dev"
debconf-set grub-installer/bootdev "$dev"
logger -t purrbrews "installing onto $dev ($DISK_ID)" 2>/dev/null || true
