# Motica

A Home Assistant tailored to each customer, on a mini PC installed in their home: a shared base,
one-button install and reinstall, remote access and monitoring from our own central server, and
each home's specifics stored in the cloud.

The repo has **phase 1** in place: pinned and verified versions, and the local home installer for
Home Assistant Core, Zigbee2MQTT and Mosquitto without Docker, wired together, with SSH hardening
and a host firewall. Central server, remote access, backups, monitoring and manifests come in later
phases.

- [docs/SPEC.md](docs/SPEC.md): what we build, decisions taken, architecture, risks, open questions
  and phases.
- [versions.yml](versions.yml): pinned software versions and checksums, tested together on
  Debian 13.
- [installer/install-home.sh](installer/install-home.sh): idempotent on-host installer for Debian 13.
- [installer/provision.sh](installer/provision.sh): workshop SSH wrapper that uploads `versions.yml`
  and `installer/install-home.sh` and runs the install on a target mini PC as a sudo user.
- [installer/flash-usb.sh](installer/flash-usb.sh): helper to write a Debian ISO onto an external
  USB stick on macOS or Linux (refuses internal/non-USB disks).
- [.githooks/pre-commit](.githooks/pre-commit): blocks commits that contain secrets or email
  addresses.
- [tests/](tests/): container and local tests, described below.
- [AGENTS.md](AGENTS.md): rules for working in this repo. Everything here is written in English.

After cloning, enable the secret filter once:

```bash
git config core.hooksPath .githooks
```

## Running the tests

In a throwaway container (Docker is only used here, to get a clean Debian; there is no Docker in
the homes). `NET_ADMIN` lets the installer load its firewall inside the container:

```bash
docker run --rm --platform linux/amd64 --cap-add NET_ADMIN -v "$PWD:/repo:ro" debian:13 \
  bash /repo/tests/phase1-debian.sh
```

`tests/phase1-debian.sh` checks, on a clean Debian 13:

- The installer refuses to run without an admin user that has an SSH key and `sudo`, with root as
  admin, with the service user `motica-svc` as admin, when an existing `motica-svc` is a login
  account, or with an invalid coordinator or channel.
- Migration from an earlier installer that ran the services as `motica`: both an installer-created
  system account (its files move to `motica-svc` and the installer says to `userdel motica`) and the
  pilot case where `motica` was the admin login (its files move, it stays the admin).
- A first run of `installer/install-home.sh`, then a second run through `installer/provision.sh`
  over SSH as the admin login `motica` (the default), which must leave secrets, generated
  configuration, the coordinator and the Home Assistant MQTT entry unchanged.
- `provision.sh` under macOS conditions: a `$TMPDIR` longer than the socket path limit, `bsdtar` (macOS
  metadata left out of the upload), a non-default `--ssh-key` / `MOTICA_SSH_OPTS`, and ssh's own error shown
  (without blaming the key) when the connection is refused.
- `motica-svc` has a system UID, no login shell and no `sudo`, runs both units and owns the service
  files; the admin `motica` owns none of them, and Node.js is owned by root.
- uv, Node.js, pnpm and Zigbee2MQTT match `versions.yml` (downloads are SHA-256 or commit verified).
- sshd offers public keys only and refuses root; the nftables firewall drops inbound traffic except
  SSH and Home Assistant, and does not open the Zigbee2MQTT frontend.
- Mosquitto rejects anonymous clients and accepts the generated credentials.
- Zigbee2MQTT applies the installer settings (coordinator, frontend on `127.0.0.1` with a token) and
  exits on its own when the coordinator is unreachable, so systemd can retry with backoff.
- Home Assistant answers on `:8123` with 0 `ERROR` lines and connects to Mosquitto by itself (its
  MQTT birth message arrives).
- The systemd units pass `systemd-analyze verify` and have growing restart delays with no start
  limit.
- A broken Home Assistant configuration makes the installer fail with the checker's output; a later
  run does not rewrite the MQTT entry Home Assistant already uses.

It does **not** cover: services running under `systemd` as PID 1 (the container has no systemd, so
units are written and verified but not started, and restart backoff is not exercised), the
firewall seen from another machine on the LAN, a physical Zigbee coordinator (network or USB) and
pairing, or real mini PC hardware.

The secret filter test needs only bash and git:

```bash
bash tests/secret-filter.sh
```

The Phase 0 Home Assistant-only test can still be run directly:

```bash
docker run --rm --platform linux/amd64 -v "$PWD:/repo:ro" debian:13 bash /repo/tests/ha-core-debian.sh
```

To try a specific Home Assistant or Python version before pinning it, pass `-e HA_VERSION=2026.11.3`
(and `-e PYTHON_VERSION=3.14`) to `docker run`.

## Provisioning a Debian 13 mini PC (Phase 1)

The pilot hardware is a BMAX B6 Plus mini PC with a network Zigbee coordinator (SMLIGHT SLZB-06M or
Sonoff Dongle Max, EFR32, `ember` driver, reachable at `tcp://<ip>:6638`). A USB coordinator works
too.

1. Flash the Debian 13 `amd64` `netinst` ISO onto a USB stick (verified on macOS with `--dry-run`
   against an external USB stick; actual `dd` writes require running interactively with `sudo`):

```bash
./installer/flash-usb.sh --iso ~/Downloads/debian-13.8.0-amd64-netinst.iso --device disk4
```

2. Install Debian on the mini PC. Leave the root password empty, so the user you create gets
   `sudo`, name that user **`motica`** (the standard admin login on every customer box), and select
   the "SSH server" task. In the BIOS, set "Restore on AC Power Loss" to "Power On".

3. Give the coordinator a fixed address (DHCP reservation) and copy your SSH key to `motica`.
   The installer disables SSH password login and root login, so from then on `motica` logs in with
   keys only and uses `sudo`. It refuses to run if this key is missing:

```bash
ssh-copy-id motica@<mini-pc-ip>
```

4. From your workshop computer, provision the mini PC (it logs in as `motica`, or the user given
   with `--user`, and runs the installer with `sudo`; you may be asked for the admin password):

```bash
# Network coordinator (pilot)
./installer/provision.sh --host <mini-pc-ip> \
  --zigbee-port tcp://<coordinator-ip>:6638 --zigbee-channel 20

# USB coordinator
./installer/provision.sh --host <mini-pc-ip> \
  --zigbee-port /dev/serial/by-id/<coordinator-id>
```

If your SSH key is not the default one (for example `~/.ssh/id_work`), pass it with `--ssh-key`, or
give any other ssh options through `MOTICA_SSH_OPTS`:

```bash
./installer/provision.sh --host <mini-pc-ip> --ssh-key ~/.ssh/id_work --zigbee-port tcp://<coordinator-ip>:6638
MOTICA_SSH_OPTS="-o IdentityFile=~/.ssh/id_work -o IdentitiesOnly=yes" ./installer/provision.sh --host <mini-pc-ip>
```

`provision.sh` works from macOS and Linux: it keeps its SSH control socket under `/tmp` (macOS's
`$TMPDIR` is too long for it), leaves macOS extended attributes out of the upload, and prints ssh's own
error when the connection fails. `ssh-copy-id` is only suggested when the server refuses the key.

Home Assistant and Zigbee2MQTT run as `motica-svc`, a system account without login or `sudo` that
the installer creates; never use it as the admin user. A box provisioned by an earlier installer,
which ran the services as `motica`, is migrated on the next run: the files move to `motica-svc`
and the installer prints what to do with the old account.

The coordinator is remembered: later runs can omit `--zigbee-port`. The channel is only used when the
Zigbee network is first created. Without a coordinator, Zigbee2MQTT is installed but not started.
When a coordinator is configured, the installer waits until Zigbee2MQTT reports `online` and fails
if it does not.

Home Assistant is then at `http://<mini-pc-ip>:8123`, already connected to the local Mosquitto
broker. The Zigbee2MQTT frontend only listens on the mini PC itself; open it through an SSH tunnel
and log in with the token stored on the mini PC:

```bash
ssh -L 8080:127.0.0.1:8080 motica@<mini-pc-ip>
sudo cat /etc/motica/secrets/zigbee2mqtt-frontend-token   # in that SSH session
# then browse to http://localhost:8080
```
