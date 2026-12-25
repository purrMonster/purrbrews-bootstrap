# Changelog

## Client scripts (no release needed; they are read live from `client/`)

- 2026-12-26: `installer/make-installer.sh` builds an unattended Debian install
  image for one machine: preseeded, guarded by the target disk's id, and running
  the one-liner on first boot through a one-shot systemd service.

- 2026-12-26: the key sync reads and writes `authorized_keys` with the managed
  user's own rights (`runuser`, or `setpriv`, from util-linux), never root's.
  Before, a link the user planted in `~/.ssh` made root overwrite any file and
  hand it to the user, which got around the sudo password. Machines installed
  earlier keep the old copy in `/usr/local/sbin` until the keys step runs
  again (`--only keys`).

- 2026-12-25: `--check` checks every step's result and changes nothing:
  PASS, FAIL or SKIP per item, exit 1 on any FAIL. It catches a managed user
  who has lost sudo.

- 2026-11-16: the installer now prepares the whole machine, in steps:
  hostname, timezone, packages, user, keys, ssh, power, journald, docker,
  firewall, payload. Choose with `--only` / `--skip`; `--only keys` is the old
  behaviour. Site settings are a block at the top of `client/bootstrap.sh`.
- 2026-12-25: the user step also gives the managed user sudo through
  `/etc/sudoers.d/50-purrbrews-bootstrap-<user>` (checked with `visudo`, still
  behind its password), so taking it out of the `sudo` group no longer locks a
  key-only machine out. `SUDOERS_DROPIN=false` in the settings block leaves it out.

## 1.1.1

- The admin page's command pins the first download: `curl -fsSk --proto =https
  --pinnedpubkey 'sha256//…'` refuses to fetch anything unless the server shows
  that TLS key. Before, `curl -k` fetched the script unverified and `PB_PIN` was
  only checked inside the script it had just downloaded, so anything answering
  on that address got root. The wget choice is gone (wget can't pin a key); in
  its place a variant installs curl with apt first.
- The server no longer prints a generated admin token to its log, only the
  path of `data/admin-token`, because container logs are kept longer and read
  by more tools than the data folder.
- **Upgrading from 1.1.0:** only the image changes. The TLS key, its pin and
  the admin token stay in `data/`, so commands already handed out keep working.

## 1.1.0

- The installer is no longer built into the image. The image carries only a
  small wrapper (`wrapper.sh`, served as `/bootstrap.sh`) that verifies the
  server's TLS key and then fetches `client/bootstrap.sh` over the pinned
  connection. `client/` is mounted into the container and read on every
  request, so the installer and the key sync can change without a new image,
  a release or a restart.
- **Upgrading from 1.0.x:** the server machine now needs the `client/` folder
  next to `compose.yaml` (the new `compose.yaml` mounts it at `/client`).
- The admin page and the log warn when client scripts are missing.

## 1.0.2

- The payload is now also copied to `~/purrbrews-bootstrap-payload` for the
  user who ran `sudo`, owned by them. Before, it was only in a root-only
  folder they could not open. The entry script still runs from the root-only
  original.

## 1.0.1

- Fix: on machines with a UTF-8 locale the key sync rejected every key that
  had a comment ("zero valid keys"), so bootstrapping failed. The client
  scripts now run in the C locale.

## 1.0.0

First release.

- Server with two listeners: a pinned HTTPS port for clients and a
  loopback-only admin port.
- Admin page: manage SSH public keys, see which clients are pulling them, build
  the command for a new client, settings.
- Client `bootstrap.sh` and key sync (systemd timer or cron), with a managed
  block in `authorized_keys` and fail-safe behaviour.
- Optional payload: serve a folder to clients, checksummed, and run one script
  from it.
- Image published for `linux/amd64` and `linux/arm64`.
