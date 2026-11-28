# Motica

A Home Assistant tailored to each customer, on a mini PC installed in their home: a shared base,
one-button install and reinstall, remote access and monitoring from our own central server, and
each home's specifics stored in the cloud.

The repo is in **phase 0**: the spec and a test of its riskiest assumption. It does not install
anything yet.

- [docs/SPEC.md](docs/SPEC.md): what we build, decisions taken, architecture, risks, open questions
  and phases.
- [tests/ha-core-debian.sh](tests/ha-core-debian.sh): installs and starts Home Assistant Core on a
  clean Debian, without Docker.
- [AGENTS.md](AGENTS.md): rules for working in this repo. Everything here is written in English.

## Running the test

In a throwaway container (Docker is only used here, to get a clean Debian; there is no Docker in
the homes):

```bash
docker run --rm --platform linux/amd64 -v "$PWD/tests:/tests:ro" debian:13 bash /tests/ha-core-debian.sh
```

It ends with `OK` if Home Assistant answers on port 8123. To try a specific version before pinning
it, pass `-e HA_VERSION=2026.11.3` (and `-e PYTHON_VERSION=3.14`) to `docker run`.
