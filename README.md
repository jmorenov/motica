# Motica

A Home Assistant tailored to each customer, on a mini PC installed in their home: a shared base,
one-button install and reinstall, remote access and monitoring from our own central server, and
each home's specifics stored in the cloud.

The repo has **phase 1** in place (pinned versions and the local home installer for Home Assistant
Core, Zigbee2MQTT and Mosquitto without Docker). Central server, backups, monitoring and manifests
come in later phases.

- [docs/SPEC.md](docs/SPEC.md): what we build, decisions taken, architecture, risks, open questions
  and phases.
- [versions.yml](versions.yml): pinned software versions tested together on Debian 13.
- [installer/install-home.sh](installer/install-home.sh): idempotent on-host installer for Debian 13.
- [installer/provision.sh](installer/provision.sh): workshop SSH wrapper that uploads `versions.yml`
  and `installer/install-home.sh` and runs the install on a target mini PC.
- [installer/flash-usb.sh](installer/flash-usb.sh): helper to write a Debian ISO onto an external
  USB stick on macOS or Linux (refuses internal/non-USB disks).
- [tests/phase1-debian.sh](tests/phase1-debian.sh): Phase 1 smoke test on a clean Debian 13
  container.
- [tests/ha-core-debian.sh](tests/ha-core-debian.sh): Phase 0 smoke test for Home Assistant Core on
  clean Debian.
- [AGENTS.md](AGENTS.md): rules for working in this repo. Everything here is written in English.

## Running the tests

In a throwaway container (Docker is only used here, to get a clean Debian; there is no Docker in
the homes):

```bash
docker run --rm --platform linux/amd64 -v "$PWD:/repo:ro" debian:13 bash /repo/tests/phase1-debian.sh
```

`tests/phase1-debian.sh` runs `installer/install-home.sh` twice (verifying idempotency), checks
Mosquitto authenticated publish (and anonymous rejection), verifies the Zigbee2MQTT build, and
starts Home Assistant Core on `:8123` with 0 `ERROR` lines in the log. It does **not** cover
`systemd` PID 1 unit execution, the SSH transport in `installer/provision.sh`, or a physical Zigbee
coordinator.

The Phase 0 Home Assistant-only test can still be run directly:

```bash
docker run --rm --platform linux/amd64 -v "$PWD/tests:/tests:ro" debian:13 bash /tests/ha-core-debian.sh
```

To try a specific Home Assistant or Python version before pinning it, pass `-e HA_VERSION=2026.11.3`
(and `-e PYTHON_VERSION=3.14`) to `docker run`.

## Provisioning a Debian 13 mini PC (Phase 1)

1. Flash the Debian 13 `amd64` `netinst` ISO onto a USB stick (verified on macOS with `--dry-run`
   against an external USB stick; actual `dd` writes require running interactively with `sudo`):

```bash
./installer/flash-usb.sh --iso ~/Downloads/debian-13.8.0-amd64-netinst.iso --device disk4
```

2. From your workshop computer against a fresh Debian 13 mini PC reachable over SSH:

```bash
./installer/provision.sh --host <mini-pc-ip> --user <ssh-user> \
  --zigbee-port tcp://<dongle-ip>:6638 --zigbee-channel 20
```
