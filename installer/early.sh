#!/bin/sh
# early.sh: partman/early_command. Runs in the installer (busybox sh) before
# any disk is touched. It points the installer at the one disk this image was
# built for, found by its /dev/disk/by-id name (model and serial), and stops
# the machine if that disk isn't there, is the stick itself, or was already
# installed by this same image (a stick left in on reboot).
#
# When the disk isn't there it lists the disks that are, so an image built with
# a placeholder (--disk unknown) doubles as a safe way to find the right name.
#
# PB_SETTINGS, PB_BYID_DIR, PB_SYS_BLOCK, PB_MOUNTS and PB_TEST exist for the
# tests only.

SETTINGS="${PB_SETTINGS:-/pb/settings}"
BYID="${PB_BYID_DIR:-/dev/disk/by-id}"
MOUNTS="${PB_MOUNTS:-/proc/mounts}"
SYSBLOCK="${PB_SYS_BLOCK:-/sys/block}"
# shellcheck disable=SC1090
. "$SETTINGS"

# stop "why" ["more lines to show"]
stop() {
  msg="purrbrews-bootstrap installer stopped, nothing was written: $1"
  more="${2:-}"
  if [ -n "${PB_TEST:-}" ]; then printf '%s\n%s' "$msg" "$more" >&2; exit 1; fi
  logger -t purrbrews "$msg" 2>/dev/null || true
  i=120
  while [ "$i" -gt 0 ]; do
    for out in /dev/console /dev/tty1; do
      printf '\n%s\n%sPowering off in %s s. Remove the stick or rebuild it for this machine.\n' \
        "$msg" "$more" "$i" > "$out" 2>/dev/null || true
    done
    sleep 10; i=$((i - 10))
  done
  poweroff -f
}

# The whole disks in this machine, by the names --disk takes, with their sizes.
disks_here() {
  for l in "$BYID"/*; do
    [ -e "$l" ] || continue
    n="${l##*/}"
    case "$n" in *-part[0-9]*|wwn-*|*-eui.*|nvme-nvme.*) continue ;; esac
    d="$(readlink -f "$l")"; b="${d##*/}"
    size=""
    if [ -r "$SYSBLOCK/$b/size" ]; then
      size="$(awk '{ printf ", %d GB", $1 * 512 / 1000000000 }' "$SYSBLOCK/$b/size")"
    fi
    printf '  %s  (%s%s)\n' "$n" "$b" "$size"
  done
}

[ -n "${DISK_ID:-}" ] && [ -n "${BUILD_ID:-}" ] || stop "the image has no target disk in its settings."
link="$BYID/$DISK_ID"
if [ ! -e "$link" ]; then
  found="$(disks_here)"
  [ -n "$found" ] || found="  (none found)"
  stop "the disk $DISK_ID is not in this machine. This image was made for another one." \
    "Disks in this machine (build the image again with --disk set to one of these):
$found
"
fi
dev="$(readlink -f "$link")"
[ -b "$dev" ] || [ -n "${PB_TEST:-}" ] || stop "$DISK_ID does not lead to a disk ($dev)."
case "$DISK_ID" in *-part[0-9]*) stop "$DISK_ID is a partition; the image needs a whole disk." ;; esac

# Never the medium the installer runs from.
media="$(awk '$2 == "/cdrom" { print $1 }' "$MOUNTS" 2>/dev/null)"
case "$media" in "$dev"*) stop "$DISK_ID is the installer stick itself." ;; esac

# Installed by this very image already: a stick still plugged in at reboot.
# late.sh labels the new root file system pb-<build id>. The label is read
# straight from the ext4 superblock (16 bytes at 1144), so the check works
# whether or not this installer has a blkid that knows ext4; blkid is asked too.
label_of() { dd if="$1" bs=1 skip=1144 count=16 2>/dev/null | tr -d '\000'; }
for part in "$dev"*; do
  [ -e "$part" ] || continue
  if [ "$(label_of "$part")" = "pb-$BUILD_ID" ] \
     || blkid "$part" 2>/dev/null | grep "LABEL=\"pb-$BUILD_ID\"" >/dev/null; then
    stop "$DISK_ID was already installed by this stick. Remove it; to install again, build a new image."
  fi
done

if [ -n "${PB_TEST:-}" ]; then echo "target $dev"; exit 0; fi
debconf-set partman-auto/disk "$dev"
debconf-set grub-installer/bootdev "$dev"
logger -t purrbrews "installing onto $dev ($DISK_ID)" 2>/dev/null || true
