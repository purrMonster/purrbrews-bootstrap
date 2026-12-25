#!/bin/sh
# late.sh: preseed/late_command. Runs in the installer with the new system
# mounted at /target. Installs the first-boot service that fetches and runs the
# bootstrap, adds the mounts the image was built with, and labels the root file
# system so early.sh can tell this image already installed here.
set -e
# shellcheck disable=SC1091
. /pb/settings

install -d /target/usr/local/sbin /target/etc/systemd/system
cp /pb/firstboot.sh /target/usr/local/sbin/purrbrews-firstboot
chmod 755 /target/usr/local/sbin/purrbrews-firstboot
cp /pb/purrbrews-firstboot.service /target/etc/systemd/system/
cp /pb/firstboot.conf /target/etc/purrbrews-firstboot.conf
chmod 600 /target/etc/purrbrews-firstboot.conf
in-target systemctl enable purrbrews-firstboot.service

# Existing file systems to keep and mount, e.g. a data disk: LABEL=srv:/srv
for spec in ${MOUNTS_KEEP:-}; do
  src="${spec%%:*}"; dir="${spec#*:}"
  mkdir -p "/target$dir"
  printf '%s\t%s\tauto\tdefaults,nofail\t0\t2\n' "$src" "$dir" >> /target/etc/fstab
done

root="$(awk '$2 == "/target" { print $1 }' /proc/mounts)"
in-target e2label "$root" "pb-$BUILD_ID" || logger -t purrbrews "could not label $root"
