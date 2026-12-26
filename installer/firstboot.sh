#!/usr/bin/env bash
# purrbrews-firstboot: runs once, on the first boot after an unattended
# install. Waits until the bootstrap server answers with the pinned TLS key,
# runs its one-liner with the options the image was built with, checks the
# result with --check, and then switches itself off. If anything fails, systemd
# starts it again in five minutes; every bootstrap step is safe to repeat.
set -uo pipefail
export LC_ALL=C
CONF="${PB_FIRSTBOOT_CONF:-/etc/purrbrews-firstboot.conf}"
DONE="${PB_FIRSTBOOT_DONE:-/var/lib/purrbrews-firstboot.done}"
# shellcheck disable=SC1090
. "$CONF"
say() { printf '[purrbrews-firstboot] %s\n' "$*"; }

wrapper="$(mktemp)"; trap 'rm -f "$wrapper"' EXIT
# Fetch the one-liner's script, waiting for as long as the server is away (the
# machine it runs on may be asleep). curl refuses any other TLS key.
fetch() {
  local tries=0
  until curl -fsS --proto '=https' -k --pinnedpubkey "$PIN" --max-time 20 -o "$wrapper" "$SERVER/bootstrap.sh"; do
    tries=$((tries + 1))
    say "the bootstrap server at $SERVER does not answer with the pinned key yet (try $tries); again in 30 s"
    sleep 30
  done
}
fetch

# Word splitting is wanted: the options were written one word each.
# shellcheck disable=SC2086
PB_PIN="$PIN" bash "$wrapper" --yes --user "$PB_USER" --hostname "$PB_HOSTNAME" $BOOTSTRAP_ARGS -- $PAYLOAD_ARGS
rc=$?
if (( rc != 0 )); then say "the bootstrap ended with status $rc; trying again in 5 minutes"; exit "$rc"; fi

# A payload may move the machine to another address as its last step and roll
# that back within about a minute if it fails; let it settle before checking.
sleep "${PB_FIRSTBOOT_SETTLE:-75}"
fetch
# shellcheck disable=SC2086
if PB_PIN="$PIN" bash "$wrapper" --user "$PB_USER" --hostname "$PB_HOSTNAME" $BOOTSTRAP_ARGS --check; then
  install -d "$(dirname "$DONE")"; date -u +%FT%TZ > "$DONE"
  systemctl disable purrbrews-firstboot.service 2>/dev/null || true
  say "done: the bootstrap ran and every check passed"
else
  say "the bootstrap ran, but --check found problems (above); trying again in 5 minutes"
  exit 1
fi
