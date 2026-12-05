# AGENTS.md — Motica

Entry point for any agent or person working in this repository. `CLAUDE.md` imports this file.

## What this is

A Home Assistant tailored to each customer, running on a mini PC installed in their home: a shared
base, one-button install and reinstall, remote access and monitoring from our own central server,
and each home's specifics stored in the cloud.

The repo is in **phase 1**: the spec, pinned versions, and an idempotent installer that leaves
Home Assistant Core, Zigbee2MQTT and Mosquitto on a clean Debian 13, wired together, with SSH
hardening and a host firewall. The central server, remote access, backups, monitoring and manifests
come in later phases. Read [`docs/SPEC.md`](docs/SPEC.md) before changing anything; it holds the
decisions, the architecture, the open questions and the phases.

Settled: Debian 13 + Home Assistant Core (not Home Assistant OS), Zigbee2MQTT + Mosquitto, network
or USB Zigbee coordinator. Remote access, decided on 2026-12-05 for the pilot: **Tailscale for the
Motica team only** (maintenance; customers install nothing) and **Cloudflare Tunnel for the
customer** (browser, one subdomain per customer). Both are opt-in installer options. Not built, and
not to be built before the spec says so: our own VPS with WireGuard and SNI passthrough (the way out
if Cloudflare terminating TLS becomes a problem) and Headscale.

## Language: everything in English

**Everything in this repository is written in English.** No exceptions for convenience.

- Documentation, including this file, the spec and the README.
- Code: identifiers, comments, log lines, error messages and script output.
- File and directory names, configuration keys, manifest keys.
- Commit messages, branch names, pull request titles and descriptions.

Two things stay in another language because they are data, not our writing:

- **Text the customer reads** (entity names, notifications, dashboards) is in the customer's
  language. It lives in the customer manifest or in translation files, never hard-coded in the base.
- **Catalog ids** inherited from the existing catalog (for example `luz-por-presencia`) are kept
  as they are until the catalog itself is migrated. They are identifiers, not prose.

If you find Spanish anywhere else, translate it as part of your change.

## Rules

- **The home works on its own.** Nothing in a home may depend on the Internet or on the central
  server to keep lights, climate and local notifications working.
- **No Docker in the homes.** Docker is used only in `tests/`, to get a clean Debian.
- **No secrets in the repository.** They live encrypted on the central server. Do not commit
  tokens, keys, passwords or customer email addresses. Enable the hook that checks this once per
  clone: `git config core.hooksPath .githooks`.
- **No hard-coded customer values.** Domains, IP addresses and names come from the manifest (today:
  from installer arguments such as `--zigbee-port`).
- **A decision in the spec is a decision.** To change one, change `docs/SPEC.md` in the same
  commit and say why.
- **Only tested code.** State in the spec or the README what a test does not cover.
- **Pinned and verified downloads.** Every piece the installer fetches is pinned in
  `versions.yml` with its SHA-256 or commit. No `curl | sh`, no unpinned versions.
- **The installer is idempotent.** Running it again converges without regenerating secrets, without
  touching the Zigbee network and without restarting services whose configuration did not change.
- **Fail loudly.** A failing step stops the installer with a message that says what failed and
  what to do; never exit silently.
- **Services never run as the admin.** Home Assistant and Zigbee2MQTT run as the system account
  `motica-svc`; `motica` is the admin login (key-only SSH + `sudo`). Do not merge the two.
- **Remote access secrets are never command-line arguments.** Tailscale auth keys and the
  Cloudflare tunnel token are uploaded over ssh's stdin, used once or stored `0600 root`, and
  never printed. `cloudflared` runs as its own system account, not `motica-svc` and not root.
- **Nothing listens on the network without authentication.** Inbound ports are closed by the
  firewall except SSH (keys only) and Home Assistant from the local network.

## Where things are

| Looking for | Go to |
|---|---|
| What we build, decisions, architecture, risks, open questions, phases | [`docs/SPEC.md`](docs/SPEC.md) |
| How to run the tests and provision a mini PC | [`README.md`](README.md) |
| Pinned versions and checksums of every piece | [`versions.yml`](versions.yml) |
| The on-host installer (Debian 13, idempotent) | [`installer/install-home.sh`](installer/install-home.sh) |
| The workshop entrypoint (SSH as a sudo user, never root) | [`installer/provision.sh`](installer/provision.sh) |
| Writing the Debian ISO to a USB stick | [`installer/flash-usb.sh`](installer/flash-usb.sh) |
| Commit hook that blocks secrets | [`.githooks/pre-commit`](.githooks/pre-commit) |
| Phase 1 test on a clean Debian container | [`tests/phase1-debian.sh`](tests/phase1-debian.sh) |
| Secret filter test (no Docker) | [`tests/secret-filter.sh`](tests/secret-filter.sh) |
| Home Assistant Core on a clean Debian, without Docker (try a version before pinning it) | [`tests/ha-core-debian.sh`](tests/ha-core-debian.sh) |

## On the mini PC

| What | Where |
|---|---|
| Admin login (key-only SSH + `sudo`), standard on every box | `motica` |
| Service user for Home Assistant and Zigbee2MQTT (system account, no login, no `sudo`; never the admin) | `motica-svc` |
| Programs (versioned directories + `current` symlinks) | `/opt/motica/{homeassistant,node,zigbee2mqtt}` |
| Data (Home Assistant config, Zigbee2MQTT database) | `/var/lib/motica/{homeassistant,zigbee2mqtt}` |
| Coordinator chosen for the home | `/etc/motica/coordinator.env` |
| Generated secrets (root and `motica-svc` only) | `/etc/motica/secrets/` |
| systemd units | `motica-homeassistant.service`, `motica-zigbee2mqtt.service`, `mosquitto.service` |
| Firewall and SSH hardening | `/etc/nftables.conf`, `/etc/ssh/sshd_config.d/10-motica.conf` |
| Remote access options remembered across runs | `/etc/motica/remote-access.env` |
| Cloudflare Tunnel (own system account `cloudflared`, token root-only) | `motica-cloudflared.service`, `/etc/motica/secrets/cloudflared-token` |
| Home Assistant core settings and tunnel settings (rewritten on every run) | `/var/lib/motica/homeassistant/motica_core.yaml`, `generated/motica_remote.yaml` |
