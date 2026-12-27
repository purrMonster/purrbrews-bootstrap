# purrbrews-bootstrap

[![release](https://github.com/purrMonster/purrbrews-bootstrap/actions/workflows/release.yml/badge.svg)](https://github.com/purrMonster/purrbrews-bootstrap/actions/workflows/release.yml)

A small server that hands SSH public keys to machines and keeps them in step.

You keep one list of public keys on an admin page. A new machine runs a one-line
command, pins the server's TLS key, gets set up as a server (packages, a sudo
user, key-only SSH, Docker, a firewall), and from then on pulls the key list on
a timer.
Add a key and every machine has it by the next sync; remove it and it is gone
everywhere. The admin page also shows which machines are pulling.

It knows nothing about any particular network or fleet: no host names, addresses
or site settings are built in. Everything it remembers lives in one `data/` folder.

```
   admin page (this machine only)                    new machine
   http://localhost:8444                             curl --pinnedpubkey … | sudo bash
   ┌───────────────────────────┐    HTTPS :8443     ┌────────────────────────────────┐
   │ keys · clients · settings │ ◄───────────────── │ 1. pin the server's TLS key    │
   │                           │   pinned TLS key   │ 2. install keys for one user   │
   │ data/  state, TLS key,    │                    │ 3. sync on a timer ────────────┤
   │        admin token,       │                    │ 4. optional: fetch + run the   │
   │        payload/           │                    │    payload                     │
   └───────────────────────────┘                    └────────────────────────────────┘
```

## Run it

**With Docker**, from a released image (`linux/amd64` and `linux/arm64`):

```bash
docker compose up -d
docker compose logs bootstrap      # the TLS pin, and where the admin token is
cat data/admin-token               # the admin token (not printed in the log)
```

`compose.yaml` runs the release named by `BOOTSTRAP_VERSION` (set it in `.env`
to pin or upgrade). The machine that runs it needs two things from this
repository: `compose.yaml` and the `client/` folder (see
[Client scripts](#client-scripts)). A checkout gives you both. Without Compose:

```bash
docker run -d --name purrbrews-bootstrap --restart unless-stopped \
  --user "$(id -u):$(id -g)" -v "$PWD/data:/data" -v "$PWD/client:/client:ro" \
  -p 8443:8443 -p 127.0.0.1:8444:8444 \
  ghcr.io/purrmonster/purrbrews-bootstrap:1.0.0
```

On Linux, run the container as the owner of `./data` so the files stay yours:
put `BOOTSTRAP_UID` and `BOOTSTRAP_GID` (`id -u`, `id -g`) in `.env`.

**Built from this checkout** instead of a release:

```bash
docker compose -f compose.yaml -f compose.build.yaml up -d --build
```

**Without Docker** (Python 3 and the `openssl` command; nothing to install):

```bash
python3 server.py
```

Then open <http://localhost:8444> and sign in with the admin token from
`data/admin-token` (the log only says where it is).

## Use it

1. **Settings → Server address.** Enter the address clients reach this machine
   on, e.g. `https://192.0.2.10:8443`. The server cannot always work this out
   itself, least of all inside a container.
2. **SSH keys.** Paste the contents of each `.pub` file. Only plain public keys
   are accepted; private keys and lines with options (`command=`, `from=`) are
   refused.
3. **Add a client.** Choose the user whose keys should be managed, copy the
   command, and run it on the new machine. It carries the TLS pin twice: curl
   checks it before downloading anything, and the script checks it again.
4. **Clients.** Each machine appears once it has pulled the keys. *Active* means
   it pulled within two sync intervals; *Pending* means the key list changed
   since its last pull.

To start with keys already in place, put an `authorized_keys` file in `data/`
before the first start; it is imported once.

## What happens on a client

The one-liner needs root, `bash`, and `curl` + `openssl` (`openssl` is installed
if missing; the admin page offers a variant that installs `curl` first with apt).
Its `curl --pinnedpubkey 'sha256//…'` refuses to download anything unless the
server shows that TLS key, so nothing unverified reaches `sudo bash`. Use the
command exactly as the admin page gives it: fetched without the pin (or with
`wget`), the script is unchecked and whoever answers on that address gets root.
The script then checks the key again against `PB_PIN=…` before it fetches the
installer. Then the installer turns the fresh install into a ready server, one step
at a time. Every step is safe to run again.

| Step | What it does |
|---|---|
| `hostname` | renames the machine. Only with `--hostname NAME` |
| `timezone` | sets the timezone. Only if one is configured or `--timezone` is given |
| `packages` | full upgrade, base tools, unattended security upgrades (apt systems) |
| `user` | makes sure the managed user exists, can `sudo` (through the `sudo` group and a `/etc/sudoers.d` entry, so removing it from the group cannot lock you out), and that sudo asks for a password |
| `keys` | installs the key sync, pulls the SSH public keys into a marked block of `~/.ssh/authorized_keys`, and schedules it (systemd timer, or cron) |
| `ssh` | key-only SSH: no passwords, no root login, only the allowed users. Refuses if the user has no keys, and asks first when you are connected over SSH |
| `power` | never sleeps: lid ignored, suspend and hibernate masked |
| `journald` | system log kept on disk, capped in size |
| `docker` | Docker Engine and the compose plugin from Docker's repository, with log rotation (Debian and Ubuntu) |
| `firewall` | UFW: incoming denied except SSH from the local network; `ufw-docker` (checksum-pinned) keeps published container ports closed until allowed |
| `payload` | downloads the server's payload, verifies it, runs its entry script |

A step that does not apply to the machine (no apt, no systemd, another
distribution) is skipped with a warning, and the warnings are listed at the end.

Choose steps with `--only "keys ssh"` or `--skip "docker firewall"`;
`--list-steps` prints them. To get only the key sync, as in 1.0: `--only keys`.

Other options: `--user NAME` (the managed user), `--name NAME` (how the machine
appears in the client list), `--hostname NAME`, `--timezone ZONE`, `--yes`
(ask nothing), and `--` followed by arguments for the payload's entry script.

**Check a machine without changing it** with `--check` and the same options
as the install (`--user`, `--hostname`, `--only`, `--skip`). Each step's result
gets a PASS, FAIL or SKIP line: the user exists, is in the `sudo` group, may
use sudo and has a password; the key sync is scheduled and the keys are there;
SSH is key-only; Docker answers; UFW is on; the payload matches its checksums.
It exits 1 if anything failed. Run the same command without `--check` to repair
what failed, then check again:

```bash
curl -fsSk --proto =https --pinnedpubkey 'sha256//…' https://<server>:8443/bootstrap.sh \
  | sudo PB_PIN='sha256//…' bash -s -- --user admin --check
```

Site settings (timezone, extra packages, who may log in over SSH, the local
network, which steps run by default) are a block at the top of
`client/bootstrap.sh`. Edit it on the server machine; the next client gets it.

**After the firewall step, nothing but SSH gets in.** A service you add later
needs its port opened: `ufw allow …` for a host service, `ufw-docker allow …`
for a container.

The key sync is fail-safe. If the server is unreachable it changes nothing and
exits `75` (not a failure). If a different TLS key answers, or the server
returns no valid keys, it changes nothing and fails loudly. An outage never
looks like "revoke everything". It runs as root but reads and writes
`authorized_keys` with the managed user's own rights (`runuser`, or `setpriv`;
both come with util-linux), so a link in the user's `~/.ssh` cannot make it
touch any other file.

To remove the key sync from a client: disable `purrbrews-bootstrap-sync.timer`
(or delete `/etc/cron.d/purrbrews-bootstrap-sync`), delete
`/etc/purrbrews-bootstrap` and the sync script, and remove the marked block
from `authorized_keys`. The other steps leave files marked
"Managed by purrbrews-bootstrap" (under `/etc/ssh/sshd_config.d`,
`/etc/systemd/*.conf.d`, `/etc/apt/apt.conf.d`).

## Unattended install image (optional)

`installer/make-installer.sh` turns a Debian netinst ISO into one that installs
**one** machine with no keyboard, then runs this server's one-liner on its first
boot. Write it to a USB stick, boot the machine from it, and come back to a
machine that `--check` has passed.

```bash
openssl passwd -6 > web1.hash            # the user's sudo password, typed twice; only its hash is used
ls -l /dev/disk/by-id/                   # on the machine: the disk to erase (no sudo needed)
bash installer/make-installer.sh --iso debian-13.x.y-amd64-netinst.iso \
  --server https://192.0.2.10:8443 --pin 'sha256//…' --user admin \
  --hostname web1 --disk nvme-Samsung_SSD_980_1TB_S64DNX0R123456 \
  --password-hash-file web1.hash --out web1-installer.iso
sudo dd if=web1-installer.iso of=/dev/<stick> bs=4M conv=fsync status=progress
```

It needs `xorriso`, `cpio` and `gzip`; `--help` shows how to run it in a Debian
container instead (on macOS, for example).

**Don't know the disk's name** and the machine has no system to ask? Build it
with `--disk unknown` and boot it. The installer stops before writing anything
and shows the disks it sees, by the names `--disk` takes, for two minutes; then
build again with the right one.

**Check an image before you write it** with `--verify web1-installer.iso`. It
changes nothing and says what the image will do: the machine, the one disk it
erases, the user, the server and pin, and whether the boot menu installs by
itself. Every build runs it on its result.

What the image does:

| When | What |
|---|---|
| boot menu | two entries: *Install web1, ERASING disk …* (the default after `--timeout`, 10 s) and *Do not install*. With `--ask` the default is not to install, so installing takes one key press |
| before partitioning | finds the disk by its `/dev/disk/by-id` name and **powers off without writing anything** if it isn't in the machine, if it is the stick itself, or if this same image already installed it (a stick left in at reboot) |
| install | the whole named disk, nothing else: other disks stay as they were. `--keep-mount LABEL=srv:/srv` mounts an existing file system on another disk. No root password; the user gets sudo with the password from the hash |
| first boot | `purrbrews-firstboot.service` waits until this server answers with the pinned key, runs the one-liner with `--yes` and your `--bootstrap-args` and `--payload-args`, runs `--check`, and switches itself off. If something fails it tries again every 5 minutes. Watch it with `journalctl -fu purrbrews-firstboot` or on the screen |

Still by hand: plugging the stick in and choosing it in the firmware's boot
menu (F12 on many machines), unless the machine already boots from USB first.

Safety:

- **One image per machine and per install.** Its hostname, its disk and a
  random build id are inside. To reinstall the same machine later, build a new
  image; the old one refuses.
- **The image holds the password hash and the server's address.** Nothing
  secret is in this repository; keep the `.iso` and the `.hash` off shared
  drives and delete them afterwards.
- **It erases the named disk.** Copy off whatever is on it first, and check
  the copy, before you boot the stick.

## Client scripts

What a new machine runs comes in two parts, on purpose:

| Part | Where it lives | Changes |
|---|---|---|
| `wrapper.sh`, served as `/bootstrap.sh` | inside the image | rarely: it only decides whether to trust the server (the TLS pin), then fetches the installer over the pinned connection |
| `client/bootstrap.sh` (the installer) and `client/sync.sh` (the key sync) | plain files in the `client/` folder, mounted into the container at `/client` | whenever you like |

The server reads `client/` on every request. To change what new machines do,
edit the file on the server machine, or `git pull`: the next machine gets the
new version. No image build, no release, no restart. The command on the admin
page stays the same.

Two things follow from that:

- **Releases are for the server, the admin page and the wrapper.** A change to
  `client/` needs a commit, not a version.
- **Machines already bootstrapped keep the `sync.sh` they installed.** To give
  one a newer key sync, run the bootstrap command on it again.

If `client/` is missing or incomplete, the server says so in its log and on the
admin page, and the one-liner fails with a clear message instead of half
installing. To serve the scripts from somewhere else, set `BOOTSTRAP_CLIENT` in
`.env` (Docker) or `BOOTSTRAP_CLIENT_DIR` (without Docker).

## Payload (optional)

Files in `data/payload/` are offered to clients at `/files/…` with a
`SHA256SUMS` list. After key setup, `bootstrap.sh` downloads them to
`/var/lib/purrbrews-bootstrap/payload` (root only) and checks every file. It
leaves a readable copy in `~/purrbrews-bootstrap-payload` for the user who ran
`sudo`, replaced on every run. If you chose an entry script under Settings, it
then runs it, from the root-only original, with:

| Variable | Meaning |
|---|---|
| `BOOTSTRAP_URL` | this server's address |
| `BOOTSTRAP_PIN` | the TLS pin the client verified |
| `BOOTSTRAP_CLIENT` | the client's name |
| `BOOTSTRAP_PAYLOAD_DIR` | where the verified payload is (the root-only original) |

This is how a project hangs its own machine setup off the bootstrap without the
server knowing anything about it. To serve a folder from another project, set
`BOOTSTRAP_PAYLOAD=/path/to/folder` in `.env` (Docker), or copy it into
`data/payload/`.

**The payload is public.** Anyone who can reach the client port can download it.
Never put passwords, tokens or private keys in it.

## Security

- **The admin page decides which SSH keys every client trusts.** That is the
  thing to protect. It listens on loopback only, needs the admin token, refuses
  requests addressed to any other host name, and only accepts changes from its
  own page. To reach it from another machine, use an SSH tunnel
  (`ssh -L 8444:localhost:8444 server`) rather than publishing the port.
- **Nothing on the client port is secret:** public keys, the scripts in
  `client/`, and the payload. It is read-only; no request there can change the
  key list.
- **Clients trust the server by its pinned TLS key,** not a certificate
  authority. The key is created on first start and kept in `data/certs/`. If
  you delete it, every client refuses the server until re-bootstrapped.
- **The client list is for visibility, not access control.** Names and
  identities are reported by the clients themselves and could be faked by
  anyone on the network. Do not treat an entry as proof.
- **Whoever controls this server controls SSH access to every client.** Keep the
  machine it runs on, and its `data/` folder, as safe as the keys themselves.
- **Back up `data/`.** It is the whole state: restore it and clients carry on
  without noticing.

## Settings

Everything is optional. With Docker, put these in `.env` (see `.env.example`).

| Variable | Default | Meaning |
|---|---|---|
| `BOOTSTRAP_PORT` | `8443` | client port (HTTPS) |
| `BOOTSTRAP_BIND` | `0.0.0.0` | address the client port listens on |
| `BOOTSTRAP_ADMIN_PORT` | `8444` | admin port (HTTP) |
| `BOOTSTRAP_ADMIN_BIND` | `127.0.0.1` | address the admin port listens on (without Docker) |
| `BOOTSTRAP_ADMIN_HOSTS` | | extra host names the admin page answers to, comma-separated |
| `BOOTSTRAP_ADMIN_TOKEN` | generated | use your own admin token (16+ characters) |
| `BOOTSTRAP_PUBLIC_URL` | | initial server address, instead of setting it on the page |
| `BOOTSTRAP_DATA` | `./data` | where state is kept (without Docker) |
| `BOOTSTRAP_PAYLOAD` | `./data/payload` | folder served as the payload (Docker) |
| `BOOTSTRAP_CLIENT` | `./client` | folder the client scripts are read from (Docker) |
| `BOOTSTRAP_CLIENT_DIR` | `./client` | the same, without Docker |

## Releases

The `VERSION` file is the version. A release is a git tag `vX.Y.Z` that matches
it; pushing the tag makes GitHub Actions run the tests, build the image for
both architectures, push it to the GitHub Container Registry as `X.Y.Z`, `X.Y`,
`X` and `latest`, and create the GitHub release.

```bash
# add a "## 1.1.0" section to CHANGELOG.md and commit it, then:
bash scripts/release.sh 1.1.0     # sets the version, runs the tests, commits, tags
git push origin HEAD v1.1.0       # publishes
```

The image is named after the repository (`ghcr.io/<owner>/<repo>`), so a fork
publishes under its own name; point `BOOTSTRAP_IMAGE` at it. A new package on
the registry starts private: make it public in the package settings if hosts
should pull it without logging in.

To upgrade a running server, set the new `BOOTSTRAP_VERSION` and run
`docker compose up -d`. State lives in `data/`, so clients notice nothing.

## Layout

```
VERSION              the release version (the tag must match)
server.py            the server (Python standard library only)
web/admin.html       the admin page
wrapper.sh           the small script in the image: pins the server, fetches the installer
client/bootstrap.sh  the installer a new machine runs   } read live from this folder,
client/sync.sh       the key sync installed on each one } never built into the image
installer/           make-installer.sh and what it puts into an unattended install image
compose.yaml         run a released image;  compose.build.yaml  build locally
scripts/release.sh   cut a release
.github/workflows/   ci.yml (tests on every push), release.yml (publish on a tag)
tests/               end-to-end checks:  python3 -m unittest discover -s tests
data/                created at first start; never committed
```

## How this was built

Claude Code wrote most of this from my specs; I reviewed each pull request and merged it myself.
