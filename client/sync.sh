#!/usr/bin/env bash
#
# purrbrews-bootstrap-sync — keep one user's authorized_keys in step with the
# bootstrap server's list of public keys.
#
# Behaviour:
#   - Keys live in a managed block inside ~USER/.ssh/authorized_keys. Lines
#     outside the block (added by hand) are never touched.
#   - Removing a key on the server removes it here on the next sync.
#   - Fail-safe: if the server cannot be reached, or the result would be zero
#     keys, nothing is changed. An outage must never look like "revoke all".
#   - The server is trusted by its pinned TLS key, not by a certificate authority.
#   - Exit codes: 0 ok, 75 the server was unreachable (temporary, nothing
#     changed), 1 anything else (including a TLS pin mismatch).
#
# Usage:  purrbrews-bootstrap-sync [--config FILE] [--dry-run]
#   Config defaults to /etc/purrbrews-bootstrap/client.conf (KEY=value lines).
#
set -Eeuo pipefail
# Patterns below must mean the same on every machine: in UTF-8 locales a
# character range such as [ -~] follows the locale's sort order and can reject
# valid keys. The C locale makes ranges plain byte ranges.
export LC_ALL=C

CONFIG="/etc/purrbrews-bootstrap/client.conf"
DRY_RUN=false
BEGIN_MARK="# >>> purrbrews-bootstrap managed keys — edits inside this block are overwritten >>>"
END_MARK="# <<< purrbrews-bootstrap managed keys <<<"

log()  { printf '[key-sync] %s\n' "$*"; }
die()  { printf '[key-sync] ERROR: %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config)  CONFIG="${2:?--config needs a path}"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

# Minimal KEY=value reader: nothing in the file is ever executed.
SERVER_URL=""; SERVER_PIN=""; KEY_USER=""; CLIENT_NAME=""; CLIENT_ID=""; AUTHORIZED_KEYS_FILE=""
[[ -f "$CONFIG" ]] || die "No config at $CONFIG. Run the server's bootstrap.sh first."
while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line%$'\r'}"
  [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
  key="${line%%=*}"; val="${line#*=}"
  case "$key" in
    SERVER_URL|SERVER_PIN|KEY_USER|CLIENT_NAME|CLIENT_ID|AUTHORIZED_KEYS_FILE) printf -v "$key" '%s' "$val" ;;
  esac
done < "$CONFIG"

[[ "$SERVER_URL" == https://* ]]              || die "SERVER_URL in $CONFIG must start with https://"
[[ "$SERVER_PIN" == sha256//* ]]              || die "SERVER_PIN in $CONFIG must look like sha256//..."
[[ "$KEY_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "KEY_USER in $CONFIG is not a valid user name."
id "$KEY_USER" &>/dev/null                    || die "User '$KEY_USER' does not exist."

if [[ -n "$AUTHORIZED_KEYS_FILE" ]]; then
  AK_FILE="$AUTHORIZED_KEYS_FILE"
else
  home_dir="$(getent passwd "$KEY_USER" 2>/dev/null | cut -d: -f6 || true)"
  [[ -n "$home_dir" ]] || home_dir="$(eval "printf '%s' ~${KEY_USER}")"   # name validated above
  [[ -d "$home_dir" ]] || die "Home directory of '$KEY_USER' not found."
  AK_FILE="${home_dir}/.ssh/authorized_keys"
fi
key_group="$(id -gn "$KEY_USER")"

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# --- fetch ------------------------------------------------------------------------
rc=0
curl -fsS --proto '=https' --tlsv1.2 --connect-timeout 5 --max-time 20 --retry 2 --retry-delay 2 \
     -k --pinnedpubkey "$SERVER_PIN" \
     -H "X-Bootstrap-Client: ${CLIENT_NAME}" -H "X-Bootstrap-Id: ${CLIENT_ID}" -H "X-Bootstrap-User: ${KEY_USER}" \
     -o "$TMP/src" "${SERVER_URL}/keys/authorized_keys" || rc=$?
case "$rc" in
  0) ;;
  90|60|35|51|58) die "TLS check failed for ${SERVER_URL} (curl exit $rc): a different key answered than the pinned one. Leaving authorized_keys unchanged." ;;
  22) die "The server refused the request (curl exit 22). Leaving authorized_keys unchanged." ;;
  *) printf '[key-sync] UNREACHABLE: %s (curl exit %s) — leaving authorized_keys unchanged.\n' "$SERVER_URL" "$rc" >&2; exit 75 ;;
esac

# --- validate -----------------------------------------------------------------------
# Only plain public keys: no authorized_keys options (command=, from=, ...).
grep -q 'PRIVATE KEY' "$TMP/src" && die "The server sent something that looks like a private key. Leaving authorized_keys unchanged."
key_re='^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/]+=*( [[:print:]]*)?$'
: > "$TMP/keys"
while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line%$'\r'}"
  [[ -z "$line" ]] && continue
  if [[ "$line" =~ $key_re ]]; then printf '%s\n' "$line" >> "$TMP/keys"
  else printf '[key-sync] WARNING: ignoring a line that is not a plain public key.\n' >&2; fi
done < "$TMP/src"
sort -u "$TMP/keys" -o "$TMP/keys"
count="$(wc -l < "$TMP/keys" | tr -d ' ')"
[[ "$count" -gt 0 ]] || die "The server returned zero valid keys — refusing to empty authorized_keys."

# --- install --------------------------------------------------------------------------
# Every read and write of the user's authorized_keys happens with the user's
# own rights, never root's. The file and its folder belong to the user, so
# root following a link the user planted there could overwrite any file on the
# machine and hand it to the user (or copy a file like /etc/shadow into the
# new authorized_keys). Done as the user, the kernel refuses that by itself.
install_block() {  # install_block <file> <dry-run> <begin-mark> <end-mark> <count> <server-url> <user>; keys on stdin
  set -Eeuo pipefail
  local ak="$1" dry="$2" begin="$3" end="$4" count="$5" url="$6" who="$7" dir
  dir="$(dirname "$ak")"
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT   # global on purpose: the trap runs after the function returns
  cat > "$tmp/keys"
  : > "$tmp/outside"
  if [[ -e "$ak" || -L "$ak" ]]; then
    awk -v b="$begin" -v e="$end" '
      $0==b {skip=1; next}
      $0==e {skip=0; next}
      !skip {print}' "$ak" > "$tmp/outside"
  fi
  {
    # Hand-added lines first, without trailing blank lines.
    awk '{ lines[NR]=$0 } END { n=NR; while (n>0 && lines[n]=="") n--; for (i=1;i<=n;i++) print lines[i] }' "$tmp/outside"
    printf '%s\n' "$begin"
    cat "$tmp/keys"
    printf '%s\n' "$end"
  } > "$tmp/new_ak"

  if [[ -f "$ak" && ! -L "$ak" ]] && cmp -s "$tmp/new_ak" "$ak"; then
    printf '[key-sync] authorized_keys already up to date for %s (%s key(s)).\n' "$who" "$count"
    return 0
  fi
  if [[ "$dry" == true ]]; then
    printf '[key-sync] dry run: would write %s key(s) to %s\n' "$count" "$ak"
    return 0
  fi
  if [[ ! -d "$dir" ]]; then mkdir -p "$dir"; chmod 700 "$dir"; fi
  # A fresh file made in the same folder, then renamed over the old one: the
  # rename replaces a link itself and never writes through it.
  local new; new="$(mktemp "${dir}/.authorized_keys.XXXXXX")"
  cat "$tmp/new_ak" > "$new" || { rm -f "$new"; return 1; }
  chmod 600 "$new"
  mv -f "$new" "$ak" || { rm -f "$new"; return 1; }
  printf '[key-sync] authorized_keys updated for %s: %s key(s) from %s.\n' "$who" "$count" "$url"
}

as_key_user() {  # run a command with KEY_USER's rights (as is when not root, or when the user is root)
  if [[ "$(id -u)" -ne 0 || "$KEY_USER" == root ]]; then "$@"; return; fi
  if command -v runuser &>/dev/null; then
    (cd / && runuser -u "$KEY_USER" -- "$@")
  elif command -v setpriv &>/dev/null; then
    (cd / && setpriv --reuid="$KEY_USER" --regid="$key_group" --init-groups --inh-caps=-all -- "$@")
  else
    die "Neither runuser nor setpriv (util-linux) is installed, so the keys cannot be written as $KEY_USER. Leaving authorized_keys unchanged."
  fi
}

as_key_user bash -c "$(declare -f install_block); install_block \"\$@\"" install_block \
  "$AK_FILE" "$DRY_RUN" "$BEGIN_MARK" "$END_MARK" "$count" "$SERVER_URL" "$KEY_USER" < "$TMP/keys" \
  || die "Could not write $AK_FILE as $KEY_USER (is it a link, or not the user's own?). Left as it was."
