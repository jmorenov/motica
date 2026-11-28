# Motica — initial spec

Status: **draft for review**. Date: 2026-11-28.

This document records what was agreed while analysing `ier-homelab` and `motica-web` and deciding
what to build the product on. Anything listed as a decision is taken; anything still to validate or
decide is under [Risks](#risks-and-assumptions-to-validate) and [Open questions](#open-questions).

## What we build

A Home Assistant tailored to each customer, on a mini PC installed in their home. The base is
common to all; each home adds its rooms, devices, scenes and parameters.

Four requirements rule over everything else:

1. **One-button install and reinstall.** Bringing up a new server, or rebuilding one that died,
   must not require manual steps or knowledge of that home.
2. **Home Assistant directly on the server, without Docker.**
3. **Remote access and monitoring.** We reach the server and the Home Assistant of every home from
   outside, and we know how each one is doing without the customer calling us.
4. **Each customer's specifics live in the cloud.** The base plus what is stored in the cloud
   rebuilds the whole home.

And one principle inherited from the homelab that is not negotiable: **the home works on its own**.
If the Internet or our central server goes down, lights, climate and local notifications keep
working. Remote features are for us and for the customer's convenience, never a dependency.

## Starting point

### `ier-homelab`

Ignacio's home in production and, inside `clientes/`, the definition of the product.

- Home automation on Docker Compose (22 images): Home Assistant, Node-RED, Zigbee2MQTT, Mosquitto,
  Traefik, Pi-hole, Grafana and VictoriaMetrics, plus native services on the host.
- 799 files: 81,600 lines of Markdown and 27,700 of Python. 1,527 commits in ten weeks, 55 % of
  them documentation. It is operated by an agent (OpenCode) with guardrails enforced in code.
- 484 unit tests that pass (2 fail outside Linux because they read `/proc`). No CI.
- The `clientes/` vault holds the catalog: 57 devices, 16 scenarios, 5 add-ons, 10 notifications
  and 11 domains, with reliability measured in real use.
- What blocks replicating it: the domain and the server IP are hard-coded in about 20 files,
  13 images run on `latest` or `stable`, and the home's logic is split between Home Assistant
  automations and Node-RED flows.

### `motica-web`

The private showcase: catalog and floor-plan configurator per customer.

- Astro + React on Cloudflare Pages, with Functions, D1 and Access. 98 files.
- The API validates identity and per-customer, per-role authorization properly.
- No tests or lint; the configurator takes about 6,000 lines in three files.
- Its content is generated from the vault by `catalogo-web.py`. Today it matches byte for byte, but
  the `sync:check` gate does not actually compare and the exporter has no tests.

### What is reused and what is not

| Reused | From |
|---|---|
| The catalog as the product definition: scenarios, devices, reliability | `clientes/catalogo/` |
| Stable ids (file name) as the key across catalog, web and home | `motica-web` contract |
| Zigbee2MQTT + Mosquitto and the devices already proven with them | `ha/zigbee2mqtt/` |
| Design principles: the entity is the source of truth, a notification delivers what it promises, safety nets live in Home Assistant | homelab `AGENTS.md` |
| Automation standards and linter | `lint-ha.py`, `ha-automatizaciones` skill |
| Encrypted backups with restic and their restore procedure | `host/copias/` |
| Alerts, dashboards and notification format | `victoriametrics/`, `grafana/`, `host/notificador/` |
| Server health checks | `host/deckard-salud/`, `host/latido/` |
| Commit hook against secrets | `.githooks/pre-commit` |
| Per-customer configurations and role model | `motica-web` |

| Not reused | Why |
|---|---|
| Docker Compose, Traefik, Pi-hole | Requirement 2 and simplicity per home |
| cloudflared and Tailscale | We do not want to depend on a provider to reach the homes |
| Node-RED flows | Hard to parameterize per customer; their logic is ported to Home Assistant |
| The OpenCode and Viciomapp workflow | Tied to one person's server |
| Hard-coded domain, IP and names | Each home gets them from its manifest |

## Decisions

| Topic | Decision | Discarded |
|---|---|---|
| Mini PC operating system | Debian stable | Home Assistant OS (uses containers internally) |
| Home Assistant | Core in a Python environment, as a systemd service | Container; Supervised |
| Updates | Managed by us: version pinned in the repo, switch with rollback | Home Assistant's "Update" button, which this installation does not have |
| Zigbee | Zigbee2MQTT + Mosquitto, native | ZHA (would force revalidating the catalog) |
| Automations | Home Assistant only: YAML packages and blueprints | Node-RED |
| Remote access | WireGuard to a central server of ours; Caddy publishes each home's URL | Tailscale, Cloudflare Tunnel, Headscale, NetBird, Pangolin |
| Monitoring | Central, with metrics: VictoriaMetrics + Grafana + alerts | Heartbeat only; external service |
| Customer specifics | Database on the central server with version history, plus encrypted backups of the state | One repo per customer; backups only |
| Shared base | In this repo, versioned | — |
| Language | Everything in English (`AGENTS.md`) | — |

Two of these decisions carry a cost worth keeping in mind:

- **Home Assistant Core is no longer officially supported.** The project retired the Core and
  Supervised installation methods in 2025 and today only maintains Home Assistant OS and Container.
  The package is still published and can still be updated, but we are the ones maintaining it in
  our homes. There are no add-ons: everything that runs next to Home Assistant is installed
  natively.
- **"Not depending on third parties" requires a server of ours.** The software is free; the meeting
  point on the Internet is a rented server (about 5 €/month to start). It hosts remote access,
  monitoring, the database and the backups.

## Architecture

```mermaid
flowchart LR
  subgraph home["Customer home (mini PC, Debian)"]
    ha["Home Assistant Core"]
    z2m["Zigbee2MQTT"]
    mq["Mosquitto"]
    ag["Motica agent"]
    met["Metrics collection"]
    bak["Backups (restic)"]
    z2m --- mq --- ha
  end

  subgraph central["Central server (ours)"]
    wg["WireGuard"]
    caddy["Caddy (HTTPS)"]
    api["API + database"]
    vm["VictoriaMetrics + alerts"]
    graf["Grafana"]
    store["Backup storage"]
  end

  repo["motica repo: base + installer"]
  us["Us"]
  away["Customer, away from home"]
  local["Customer, at home"]

  home == "WireGuard tunnel, opened by the home" ==> wg
  ag --> api
  met --> vm
  bak --> store
  repo --> ag
  us --> wg
  away --> caddy --> ha
  local -. "local network, no Internet" .-> ha
  vm --> graf
```

Three pieces:

- **The home.** An x86 mini PC running Debian. It carries Home Assistant, Zigbee2MQTT and Mosquitto
  as systemd services, plus a small agent that keeps it up to date, metrics collection and backups.
  It only opens outbound connections: the customer's router is never touched.
- **The central server.** One for all homes. It terminates the tunnels, publishes the customers'
  URLs, stores each home's specifics, receives metrics and backups, and alerts when something is
  wrong.
- **This repo.** The shared base, the home installer and the central server installer.

## Install and reinstall

Installing a new home and rebuilding one that died are **the same operation**. The only difference
is that in the second case a backup already exists to restore.

1. **Enrollment on the central server.** The customer is created: its manifest, its WireGuard key
   pair, its backup key and a single-use enrollment code that expires.
2. **The button.** A single command is run on the mini PC with that code. In a second stage it
   becomes a USB stick that installs Debian unattended and runs the command by itself.
3. **What the installer does**, without asking anything:
   1. Prepares the system: users, key-only SSH, automatic security updates.
   2. Redeems the enrollment code and receives that home's secrets and manifest from the central
      server.
   3. Brings up the WireGuard tunnel. From here on we can get in even if something fails later.
   4. Installs Mosquitto, Zigbee2MQTT and Home Assistant at the versions pinned in the repo.
   5. Generates the configuration: shared base + customer manifest.
   6. If a backup of that home exists, restores the state: Zigbee pairings, users, whatever was
      created from the interface.
   7. Enables metrics, backups and the agent, and checks that everything answers before the
      enrollment is considered done.

The installer can be run again on an already installed home without breaking anything: it
converges to the intended state. That is what makes reinstalling safe and what the agent uses to
update.

Physical work stays outside "one button": plugging in the Zigbee coordinator and, in a new home,
pairing the devices. In a reinstall the pairings come back with the backup.

## Updates

- The repo pins the version of every piece: Home Assistant, Python, Zigbee2MQTT, Node.js,
  Mosquitto. A repo version is a set tested together.
- Each Home Assistant version is installed in its own environment, next to the previous one.
  Switching is moving a link and restarting; rolling back is the same in reverse.
- A backup is taken before updating. Afterwards we check that Home Assistant answers and that
  Zigbee2MQTT is connected. If not, it rolls back by itself and alerts.
- Rollout goes in rings: first a test home of ours, then the rest. The central server stores which
  version each home should run and the home's agent applies it.
- The operating system receives only Debian security patches, automatically.

## Remote access

- **Us.** Each home opens a WireGuard tunnel to the central server and keeps it alive. Through it
  we reach SSH and the Home Assistant web interface. Homes cannot see each other: the central
  server does not route traffic between them.
- **The customer, away from home.** Caddy publishes `customer.<domain>` over HTTPS and forwards to
  their Home Assistant through the tunnel. Identity is handled by Home Assistant, with a second
  factor.
- **The customer, at home.** They connect over the local network, straight to the mini PC. Nothing
  goes through the Internet.
- **SSH.** Key only, only over the tunnel and the local network, only for people listed in the
  repo.

## Monitoring

- Each home sends metrics to the central server through the tunnel: server health (disk, memory,
  temperature, services), Home Assistant and Zigbee health (devices down, batteries, last backup,
  installed version). If it loses connection, it buffers them and sends them when it is back.
- The central server stores them in VictoriaMetrics labelled by customer and shows them in
  Grafana, with one dashboard for all homes and one per home.
- Alerts follow the homelab pattern: a title that explains itself, details folded away, and only
  alert on what requires action. A home that stops sending data is an alert.
- Something outside the central server watches it. Otherwise its own outage would be silent.

By default only **health metrics** leave the home. Sensor history (presence, temperatures,
consumption) stays in the local Home Assistant until we decide what is uploaded and with what
consent from the customer.

## Customer specifics

There are three kinds of data and each lives in one place:

| What | Where it lives | How it comes back in a reinstall |
|---|---|---|
| **Shared base**: catalog scenarios turned into automations, blueprints, dashboards, notifications | This repo | The installer downloads it |
| **Customer manifest**: rooms, devices and where they are, active scenarios and their parameters, people, notifications | Central server database, with history | The installer requests it and generates the configuration |
| **State**: Zigbee pairings, users and passwords, whatever the customer creates from the interface, local history | Encrypted backups | The latest backup is restored |

### The manifest

One document per home stating what it has and what it does, using catalog ids:

```yaml
customer: example
home:
  timezone: Europe/Madrid
  language: es
rooms:
  - id: living-room
    name: Salón                      # customer-facing text, in the customer's language
devices:
  - model: hue-motion-sml003         # catalog id
    name: Movimiento salón
    room: living-room
scenarios:
  - id: luz-por-presencia            # catalog id
    room: living-room
    parameters:
      turn_off_after_minutes: 5
```

Every change to the manifest is a new version in the database: we know who changed what and when,
and can go back to a previous one. It is the same data the `motica-web` configurator stores today,
so in the medium term the configurator writes the manifest and the home applies it.

### Why the base is kept apart

If each home existed only as its own backup, fixing a scenario would mean repeating the fix by hand
in every home, and after a year there would be as many versions as customers. With the base in the
repo, a fix is made once and reaches all of them.

### Generated and customer-made configuration do not collide

The configuration the installer generates goes in its own folder, rewritten on every deployment.
Whatever the customer or we create from the Home Assistant interface goes in another one that the
installer never touches and that travels in the backups.

### Backups

- Daily and before every update, encrypted in the home with a key specific to that home.
- The central storage is append-only: a compromised home cannot delete its backups.
- The central server replicates the backups to a second location outside itself.
- A backup that has never been restored does not count: reinstalling the test home is rehearsed
  periodically.

## Security

- **The central server is the most sensitive piece**: it reaches every home. Access with a second
  factor, as few people as possible, its own backups and a record of who enters where.
- **Secrets do not go in the repo.** They live encrypted on the central server and the home
  receives them at enrollment. The repo will carry a hook that blocks secrets, like the homelab's.
- **Each home has its own keys** for the tunnel, the backups and Home Assistant. Losing a mini PC
  compromises that home and no other; its access is revoked on the central server.
- **Personal data.** Entering a home remotely and storing its data in the cloud requires the
  contract with the customer to state it and authorize it.

## Planned repository layout

```
motica/
├── docs/            spec and decisions
├── installer/       the button and what installs each piece of the home
├── base/            shared Home Assistant and Zigbee2MQTT configuration
├── manifest/        manifest schema and an example customer
├── central/         central server installation and its API
├── versions.yml     pinned version of every piece
└── tests/           tests that run on a clean Debian
```

Today `docs/` and `tests/` exist. The rest is created in the phase that needs it.

## Risks and assumptions to validate

| Risk | What we do |
|---|---|
| A new Home Assistant version stops installing or starting outside a container | `tests/ha-core-debian.sh` checks it on a clean Debian before each version is pinned. It passes today: see below |
| Home Assistant requires a newer Python than Debian ships | The installer brings its own Python with `uv` |
| Integrations that need system libraries or add-ons | Listed as each scenario is ported; whatever does not work without an add-on stays out of the catalog |
| Porting the Node-RED logic to Home Assistant costs more than expected | Ported scenario by scenario, starting with the first ones offered to customers |
| The central server goes down | The home keeps working; remote access and monitoring are lost until it is back. It is rebuilt with its own installer and backups |
| What the customer changes from the interface collides with what is generated | Separate folders; still to be tried with real cases |
| Everything depends on one person | This repo and this spec must be enough for someone else to install a home |

### Test of the riskiest assumption

`tests/ha-core-debian.sh`, run on 2026-11-28 in a throwaway Debian 13 container (x86_64):
**passes**.

| What | Result |
|---|---|
| Python | 3.14.10, installed with `uv` (Debian 13 ships an older one) |
| Home Assistant | 2026.11.3, the latest release, installed without compiling anything |
| Startup | The web interface answers on port 8123 within seconds |
| Total time | About one minute, from clean Debian to Home Assistant answering |
| Errors in the log | In one of two runs, one: `ffmpeg` is missing, which the test does not install. The real installer will include it |

What the test does **not** cover: systemd (in the container Home Assistant is started by hand),
real hardware, Zigbee, and behaviour after several hours or after an update between versions.

## Open questions

1. **Domain and provider** for the central server, and which country hosts it.
2. **Debian installation**: unattended USB from the start, or Debian by hand plus one command while
   there are few homes?
3. **Zigbee coordinator**: USB or networked (the homelab uses a networked one).
4. **Which sensor data goes up to the central server**, if any, and with what consent.
5. **Database**: does the central one replace `motica-web`'s D1, or do they coexist?
6. **Customer access from outside**: is the Home Assistant login with a second factor enough, or
   do we want another barrier in front?
7. **Alerts**: which channel they reach and who responds.
8. **Update cadence** and how long a version stays in the test home.
9. **Out of the first version**: voice, cameras, Matter, solar. Is any of them essential for the
   first customer?
10. **Where the catalog lives**: it stays in the homelab vault or it moves to this repo. Its ids
    and texts are in Spanish today; this repo is in English.

## Phases

| Phase | What it delivers | Done when |
|---|---|---|
| 0 | This spec and the Home Assistant Core on Debian test | Reviewed by the partners |
| 1 | Minimal home: installer that leaves Home Assistant, Zigbee2MQTT and Mosquitto on a clean Debian | One command brings up an empty home in a virtual machine |
| 2 | Minimal central server: WireGuard, Caddy and enrollment of one home | We reach the test home over SSH and web from outside |
| 3 | Backups and restore | The test home is wiped and comes back identical with the same command |
| 4 | Central monitoring | Turning off the test home raises an alert |
| 5 | Manifest, generator and first ported scenarios | The test home runs a catalog scenario defined only in its manifest |
| 6 | Ring-based updates with rollback | A broken version rolls back by itself in the test home |
| 7 | Integration with `motica-web` | The configurator writes the manifest |
