#!/usr/bin/env bash
#
# make-installer.sh: turn a Debian netinst ISO into one that installs a single
# machine with no keyboard and then runs this server's bootstrap on its first
# boot. Write the result to a USB stick, boot the machine from it, walk away.
#
#   bash installer/make-installer.sh --iso debian-13.x.y-amd64-netinst.iso \
#     --server https://192.0.2.10:8443 --pin 'sha256//…' \
#     --hostname web1 --disk nvme-Samsung_SSD_980_1TB_S64DNX0R123456 \
#     --password-hash-file ~/web1.hash --out web1-installer.iso
#
# One image per machine: its hostname and the one disk it may erase are baked
# in. The disk is named by its /dev/disk/by-id entry (model and serial); see it
# on the running machine with `ls -l /dev/disk/by-id/`, without sudo. On any
# other machine the installer powers off before writing anything.
#
# Options:
#   --iso FILE                 a Debian 12 or 13 amd64 netinst ISO (required)
#   --out FILE                 the ISO to write (required)
#   --server URL               this bootstrap server, as the machine reaches it (required)
#   --pin sha256//…            its TLS pin, from the admin page (required)
#   --hostname NAME            the machine's name (required)
#   --disk BY-ID               the whole disk to erase, a /dev/disk/by-id name (required)
#   --password-hash-file FILE  the user's sudo password as a crypt hash, made with
#                              `openssl passwd -6` (required; see below)
#   --user NAME                the managed user (default: admin)
#   --timezone ZONE            default: Etc/UTC
#   --mirror HOST              Debian mirror (default: deb.debian.org)
#   --keep-mount LABEL=x:/dir  an existing file system to leave alone and mount
#                              at /dir (repeatable), e.g. a data disk
#   --bootstrap-args "…"       more bootstrap options, e.g. "--skip firewall"
#   --payload-args "…"         arguments for the payload's entry script (after --)
#   --timeout SECONDS          boot menu wait before the default entry (default: 10)
#   --ask                      make "do not install" the default boot entry, so
#                              installing needs a key press
#   --tree-only DIR            write the files that go into the image to DIR and
#                              stop (no ISO tools needed; for checking them)
#
# Needs: bash, xorriso, cpio, gzip, openssl. On macOS, or anywhere without them:
#   docker run --rm -v "$PWD:/w" -w /w debian:trixie sh -c \
#     'apt-get update -qq && apt-get install -y -qq xorriso cpio openssl >/dev/null && bash installer/make-installer.sh …'
#
# The finished image holds the password hash and the server's address. Keep it
# off shared drives and delete it after use. Nothing secret is in this repo.
#
set -Eeuo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
die() { printf 'make-installer: %s\n' "$*" >&2; exit 1; }
say() { printf 'make-installer: %s\n' "$*"; }

ISO=""; OUT=""; SERVER=""; PIN=""; HOST=""; DISK=""; HASH_FILE=""; USER_NAME="admin"
TIMEZONE="Etc/UTC"; MIRROR="deb.debian.org"; KEEP=(); BOOTSTRAP_ARGS=""; PAYLOAD_ARGS=""
TIMEOUT=10; ASK=false; TREE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --iso) ISO="${2:?}"; shift 2 ;;
    --out) OUT="${2:?}"; shift 2 ;;
    --server) SERVER="${2:?}"; shift 2 ;;
    --pin) PIN="${2:?}"; shift 2 ;;
    --hostname) HOST="${2:?}"; shift 2 ;;
    --disk) DISK="${2:?}"; shift 2 ;;
    --password-hash-file) HASH_FILE="${2:?}"; shift 2 ;;
    --user) USER_NAME="${2:?}"; shift 2 ;;
    --timezone) TIMEZONE="${2:?}"; shift 2 ;;
    --mirror) MIRROR="${2:?}"; shift 2 ;;
    --keep-mount) KEEP+=("${2:?}"); shift 2 ;;
    --bootstrap-args) BOOTSTRAP_ARGS="${2?}"; shift 2 ;;
    --payload-args) PAYLOAD_ARGS="${2?}"; shift 2 ;;
    --timeout) TIMEOUT="${2:?}"; shift 2 ;;
    --ask) ASK=true; shift ;;
    --tree-only) TREE="${2:?}"; shift 2 ;;
    -h|--help) sed -n '2,/^set -Eeuo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

# --- check everything before touching anything -------------------------------
url_re='^https://[][A-Za-z0-9.:-]+$'
[[ "$SERVER" =~ $url_re ]] || die "--server must look like https://host:8443 (got '${SERVER}')"
[[ "$PIN" =~ ^sha256//[A-Za-z0-9+/]{43}=$ ]] || die "--pin must be the sha256//… value from the admin page"
[[ "$HOST" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || die "--hostname: letters, digits and - only"
[[ "$DISK" =~ ^[A-Za-z0-9][A-Za-z0-9._:+-]*$ ]] || die "--disk must be a name from /dev/disk/by-id (no slashes), e.g. nvme-Model_SERIAL"
[[ "$DISK" != *-part[0-9]* ]] || die "--disk names a partition ($DISK); give the whole disk"
[[ "$USER_NAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ && "$USER_NAME" != root ]] || die "--user is not a valid user name"
[[ "$TIMEZONE" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+){0,2}$ ]] || die "--timezone does not look like a timezone"
[[ "$MIRROR" =~ ^[A-Za-z0-9.-]+$ ]] || die "--mirror must be a host name"
[[ "$TIMEOUT" =~ ^[0-9]{1,3}$ ]] || die "--timeout must be whole seconds"
safe_words='^[A-Za-z0-9 ._=/:+,-]*$'
[[ "$BOOTSTRAP_ARGS" =~ $safe_words && "$PAYLOAD_ARGS" =~ $safe_words ]] \
  || die "--bootstrap-args and --payload-args take plain words only (letters, digits, - . _ = / : + ,)"
[[ " $BOOTSTRAP_ARGS " != *" --"[[:space:]]* ]] || die "--bootstrap-args may not contain a bare --; use --payload-args"
for k in ${KEEP[@]+"${KEEP[@]}"}; do
  [[ "$k" =~ ^(LABEL|UUID)=[A-Za-z0-9._-]+:/[A-Za-z0-9._/-]*$ && "$k" != *..* ]] \
    || die "--keep-mount must look like LABEL=srv:/srv (got '$k')"
done
[[ -n "$HASH_FILE" && -r "$HASH_FILE" ]] || die "--password-hash-file is required: openssl passwd -6 > file (type the password twice)"
HASH="$(head -n1 "$HASH_FILE" | tr -d '\r\n')"
[[ "$HASH" =~ ^\$(6|5|y|2b)\$[./A-Za-z0-9\$=]+$ ]] || die "$HASH_FILE does not hold a crypt hash (make one with: openssl passwd -6)"
if [[ -z "$TREE" ]]; then
  [[ -n "$ISO" && -f "$ISO" ]] || die "--iso: no such file '${ISO}'"
  [[ -n "$OUT" ]] || die "--out is required"
  [[ "$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")" != "$(cd "$(dirname "$ISO")" && pwd)/$(basename "$ISO")" ]] \
    || die "--out must not be the input ISO"
  for t in xorriso cpio gzip; do command -v "$t" >/dev/null || die "needs $t (see --help for the Docker way)"; done
fi

# --- the files that go into the installer's initrd ----------------------------
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
T="${TREE:-$WORK/tree}"
install -d "$T/pb"
BUILD_ID="$(openssl rand -hex 4)"

sed -e "s|@HOSTNAME@|$HOST|g" -e "s|@MIRROR@|$MIRROR|g" -e "s|@USER@|$USER_NAME|g" \
    -e "s|@TIMEZONE@|$TIMEZONE|g" "$HERE/preseed.cfg.in" > "$T/preseed.cfg.tmp"
# The hash may hold characters sed treats specially; put it in with awk.
awk -v h="$HASH" 'index($0, "@PASSWORD_HASH@") { sub(/@PASSWORD_HASH@.*/, ""); print $0 h; next } { print }' \
  "$T/preseed.cfg.tmp" > "$T/preseed.cfg"
rm -f "$T/preseed.cfg.tmp"
grep -qE '@(HOSTNAME|MIRROR|USER|TIMEZONE|PASSWORD_HASH)@' "$T/preseed.cfg" && die "a placeholder was left in preseed.cfg"

{
  printf '# Written by make-installer.sh. Read by early.sh and late.sh in the installer.\n'
  printf 'DISK_ID=%s\nBUILD_ID=%s\nHOSTNAME_WANTED=%s\n' "$DISK" "$BUILD_ID" "$HOST"
  printf 'MOUNTS_KEEP="%s"\n' "${KEEP[*]+${KEEP[*]}}"
} > "$T/pb/settings"
{
  printf '# Written by make-installer.sh. Read by purrbrews-firstboot.\n'
  printf 'SERVER=%q\nPIN=%q\nPB_USER=%q\nPB_HOSTNAME=%q\n' "$SERVER" "$PIN" "$USER_NAME" "$HOST"
  printf 'BOOTSTRAP_ARGS=%q\nPAYLOAD_ARGS=%q\n' "$BOOTSTRAP_ARGS" "$PAYLOAD_ARGS"
} > "$T/pb/firstboot.conf"
cp "$HERE/early.sh" "$HERE/late.sh" "$HERE/firstboot.sh" "$HERE/purrbrews-firstboot.service" "$T/pb/"
chmod 644 "$T/pb/"*; chmod 600 "$T/pb/firstboot.conf"

# --- boot menus: one entry installs, the other leaves the machine alone ----------
if $ASK; then g_default=1; i_default=local; else g_default=0; i_default=install; fi
label="Install $HOST, ERASING disk $DISK"
GRUB="$WORK/grub.cfg"; ISOLINUX="$WORK/isolinux.cfg"
cat > "$GRUB" <<EOF
# Written by make-installer.sh (build $BUILD_ID)
set default=$g_default
set timeout=$TIMEOUT
menuentry "$label" {
  linux /install.amd/vmlinuz priority=critical quiet ---
  initrd /install.amd/initrd.gz
}
menuentry "Do not install: boot the next device" {
  exit
}
EOF
cat > "$ISOLINUX" <<EOF
# Written by make-installer.sh (build $BUILD_ID)
default $i_default
prompt 1
timeout $((TIMEOUT * 10))
display boot.txt
label install
  kernel /install.amd/vmlinuz
  append initrd=/install.amd/initrd.gz priority=critical quiet ---
label local
  localboot 0x80
EOF
printf '%s\n  install  %s\n  local    do not install: boot the hard disk\nDefault: %s in %s s.\n' \
  "purrbrews-bootstrap installer, build $BUILD_ID" "$label" "$i_default" "$TIMEOUT" > "$WORK/boot.txt"

if [[ -n "$TREE" ]]; then
  cp "$GRUB" "$ISOLINUX" "$WORK/boot.txt" "$T/"
  say "files written to $T (build $BUILD_ID); no image made"
  exit 0
fi

# --- the image -------------------------------------------------------------------
say "reading $ISO"
for f in /install.amd/vmlinuz /install.amd/initrd.gz /boot/grub/grub.cfg /isolinux/isolinux.cfg; do
  [[ -n "$(xorriso -indev "$ISO" -lsl "$f" 2>/dev/null)" ]] || die "$ISO has no $f: is it a Debian amd64 netinst ISO?"
done
xorriso -osirrox on -indev "$ISO" -extract /install.amd/initrd.gz "$WORK/initrd.orig.gz" 2>/dev/null \
  || die "could not read the initrd from $ISO"
# A second cpio archive after the first: the kernel unpacks both, so the
# installer finds /preseed.cfg and /pb/ without the original being unpacked.
( cd "$T" && find . | cpio -o -H newc --quiet ) | gzip -9 > "$WORK/extra.cpio.gz"
cat "$WORK/initrd.orig.gz" "$WORK/extra.cpio.gz" > "$WORK/initrd.gz"

rm -f "$OUT"
xorriso -indev "$ISO" -outdev "$OUT" \
  -map "$WORK/initrd.gz" /install.amd/initrd.gz \
  -map "$GRUB" /boot/grub/grub.cfg \
  -map "$ISOLINUX" /isolinux/isolinux.cfg \
  -map "$WORK/boot.txt" /isolinux/boot.txt \
  -boot_image any replay > "$WORK/xorriso.log" 2>&1 \
  || { cat "$WORK/xorriso.log" >&2; die "xorriso could not write $OUT"; }
[[ -s "$OUT" && -n "$(xorriso -indev "$OUT" -lsl /install.amd/initrd.gz 2>/dev/null)" ]] \
  || die "the new image is missing its initrd"

say "wrote $OUT (build $BUILD_ID) for $HOST, erasing $DISK"
say "write it to a stick:  sudo dd if=$OUT of=/dev/<stick> bs=4M conv=fsync status=progress"
say "it holds the password hash: delete it when the machine is done"
