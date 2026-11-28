# AGENTS.md — Motica

Entry point for any agent or person working in this repository. `CLAUDE.md` imports this file.

## What this is

A Home Assistant tailored to each customer, running on a mini PC installed in their home: a shared
base, one-button install and reinstall, remote access and monitoring from our own central server,
and each home's specifics stored in the cloud.

The repo is in **phase 0**: the spec and a test of its riskiest assumption. Read
[`docs/SPEC.md`](docs/SPEC.md) before changing anything; it holds the decisions, the architecture,
the open questions and the phases.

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
  tokens, keys, passwords or customer email addresses.
- **No hard-coded customer values.** Domains, IP addresses and names come from the manifest.
- **A decision in the spec is a decision.** To change one, change `docs/SPEC.md` in the same
  commit and say why.
- **Only tested code.** State in the spec or the README what a test does not cover.

## Where things are

| Looking for | Go to |
|---|---|
| What we build, decisions, architecture, risks, open questions, phases | [`docs/SPEC.md`](docs/SPEC.md) |
| How to run the tests | [`README.md`](README.md) |
| Home Assistant Core on a clean Debian, without Docker | [`tests/ha-core-debian.sh`](tests/ha-core-debian.sh) |
