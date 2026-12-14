# Motica — initial spec

Status: **draft for review**. Date: 2026-11-28. Last updated: 2026-12-05.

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
| The idea of a commit hook against secrets (rewritten here as `.githooks/pre-commit`) | homelab `.githooks/pre-commit` |
| Per-customer configurations and role model | `motica-web` |

| Not reused | Why |
|---|---|
| Docker Compose, Traefik, Pi-hole | Requirement 2 and simplicity per home |
| Tailscale and cloudflared as the *only* way in, with no alternative | Both depend on a provider. They are the pilot's choice (see [Remote access](#remote-access)); the own-VPS WireGuard design below stays as the way out |
| Node-RED flows | Hard to parameterize per customer; their logic is ported to Home Assistant |
| The OpenCode and Viciomapp workflow | Tied to one person's server |
| Hard-coded domain, IP and names | Each home gets them from its manifest |

## Decisions

| Topic | Decision | Discarded |
|---|---|---|
| Mini PC operating system | Debian stable (13). Confirmed by the owner on 2026-12-05 | Home Assistant OS (uses containers internally) |
| Home Assistant | Core in a Python environment, as a systemd service. Confirmed by the owner on 2026-12-05 | Container; Supervised; Home Assistant OS |
| Pilot hardware | BMAX B6 Plus mini PC (x86_64) with a network Zigbee coordinator | — |
| Updates | Managed by us: version pinned in the repo, switch with rollback | Home Assistant's "Update" button, which this installation does not have |
| Zigbee | Zigbee2MQTT + Mosquitto, native | ZHA (would force revalidating the catalog) |
| Zigbee coordinator | Network (`tcp://<ip>:6638`, e.g. SMLIGHT SLZB-06M or Sonoff Dongle Max, EFR32 with the `ember` driver) or USB (`/dev/serial/by-id/...`); the installer supports both and the pilot uses a network one | Choosing only one type |
| Admin login on every mini PC | `motica`: a regular user with `sudo` that logs in over SSH with keys only (decided by the owner on 2026-12-05) | Root login; per-technician accounts on customer boxes |
| Service user | `motica-svc`: a system account (system UID, no login shell, locked password, no `sudo`) runs Home Assistant and Zigbee2MQTT. The installer refuses to use an existing `motica-svc` that looks like a login account, or an admin user equal to it | `homeassistant` (the user runs more than Home Assistant); `motica` (now the admin login) |
| Downloads | Every piece pinned in `versions.yml` and verified (SHA-256 or git commit) before use | `curl \| sh`, unpinned versions |
| Host firewall | nftables, inbound closed except SSH and Home Assistant from the local network | No firewall |
| Automations | Home Assistant only: YAML packages and blueprints | Node-RED |
| Maintenance access (the Motica team) | **Tailscale** for the pilot and the first customers, decided by the owner on 2026-12-05. Why: no ports opened, no server of our own to run. Reviewable: Headscale (self-hosted control server) later. Opt-in in the installer (`--tailscale`). Customers never install anything | WireGuard to a server of ours (kept for later), NetBird, Pangolin |
| Customer access (by browser) | **Cloudflare Tunnel**, one subdomain per customer (e.g. `customer.motica.es`), decided by the owner on 2026-12-05 for the pilot. Why: no ports opened, no server of our own, nothing for the customer to install. Cost: Cloudflare terminates TLS, so it can see the customer's Home Assistant traffic. Reviewable: own VPS with WireGuard and SNI passthrough (TLS ends in the home) once that matters. Opt-in in the installer (`--cloudflare-tunnel-token-file`, `--public-hostname`) | Tailscale for customers (they would have to install it), Caddy on our server (needs the server) |
| Monitoring | Central, with metrics: VictoriaMetrics + Grafana + alerts | Heartbeat only; external service |
| Customer specifics | Database on the central server with version history, plus encrypted backups of the state | One repo per customer; backups only |
| Shared base | In this repo, versioned | — |
| Language | Everything in English (`AGENTS.md`) | — |

Why the decisions of 2026-12-05 changed:

- **Zigbee coordinator** (was "USB for the first version", open question 3). The pilot hardware the
  owner chose uses a network coordinator, and a network coordinator is independent of the mini PC:
  it can sit in the middle of the house, and replacing a dead mini PC does not touch the Zigbee
  radio. USB stays supported because it is cheaper and needs no extra cabling.
- **Remote access** (was "WireGuard to a central server of ours"). Reopened and decided on
  2026-12-05, in two parts. The *team* reaches homes with Tailscale (SSH and the Home Assistant web
  interface over the tailnet). The *customer* reaches their home from a browser through a
  Cloudflare Tunnel on their own subdomain. Both only open outbound connections, need no server of
  ours and no open port; the WireGuard + Caddy design stays documented below as the alternative.
  The cost of Cloudflare is that it terminates TLS: it can read the traffic between the
  customer's browser and Home Assistant. The alternative that avoids it is a VPS of ours that
  forwards by SNI without decrypting (TLS ends in the home) through WireGuard tunnels opened by the
  homes. The cost of Tailscale is a dependency on its coordination service (Headscale replaces it
  if that stops being acceptable). The home works without either.
- **Service user** (was `homeassistant`, then `motica`). The installer runs Home Assistant and
  Zigbee2MQTT under the same user, so it is named after the product. On the pilot box the owner
  created `motica` as the Debian admin login and wants that name on every customer box; the
  previous installer silently reused that sudo account to run the services. The service account
  is now `motica-svc`, and a re-run moves the files of an earlier `motica` service user (an
  installer-created system account, or the admin login itself) to `motica-svc` and explains what
  to do with the old account.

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

  ts["Tailscale (team maintenance)"]
  cf["Cloudflare Tunnel (customer subdomain)"]

  subgraph central["Central server (ours)"]
    api["API + database"]
    vm["VictoriaMetrics + alerts"]
    graf["Grafana"]
    store["Backup storage"]
  end

  repo["motica repo: base + installer"]
  us["Us"]
  away["Customer, away from home"]
  local["Customer, at home"]

  home == "outbound tunnel opened by the home" ==> ts
  home == "outbound tunnel opened by the home" ==> cf
  ag --> api
  met --> vm
  bak --> store
  repo --> ag
  us --> ts
  away --> cf
  local -. "local network, no Internet" .-> ha
  vm --> graf
```

For the pilot, remote access does not go through our own server: the team uses Tailscale and the
customer a Cloudflare Tunnel, both opened outbound by the home. The central server keeps the
database, metrics and backups. Later, our own VPS with WireGuard (and Caddy or an SNI proxy) can
take the place of both; see [Remote access](#remote-access).

Three pieces:

- **The home.** An x86 mini PC running Debian. It carries Home Assistant, Zigbee2MQTT and Mosquitto
  as systemd services, plus a small agent that keeps it up to date, metrics collection and backups.
  It only opens outbound connections: the customer's router is never touched.
- **The central server.** One for all homes. It stores each home's specifics, receives metrics and
  backups, and alerts when something is wrong. In the pilot it does not terminate tunnels; with an
  own VPS later it would also terminate the WireGuard tunnels and publish the customers' URLs.
- **This repo.** The shared base, the home installer and the central server installer.

## Install and reinstall

Installing a new home and rebuilding one that died are **the same operation**. The only difference
is that in the second case a backup already exists to restore.

New homes are provisioned, paired and tested **in the workshop**, not at the customer's home. The
on-site visit is physical installation and verification only.

### Workshop prerequisites

The workshop technician needs:

- A workshop computer with SSH, access to the central server and an Internet connection.
- The customer's mini PC connected by Ethernet to the workshop network (with a known IP address or
  DHCP reservation).
- For a network coordinator: the coordinator on the same network, with a DHCP reservation so its
  address does not change (the installer stores it as `tcp://<ip>:6638`).
- The customer's one-time enrollment code, generated by the central server when the customer is
  created *(central server: phase 2)*.
- Access to the central server to create the customer and generate the remote access keys, the
  `restic` backup key, the subdomain (`customer.<domain>`) and the enrollment code *(phase 2)*.

### Onboarding a new home: phases

1. **Survey visit (floor plan).** The technician visits the customer's home only to measure and take
   notes: where the router is, whether there is a free Ethernet port and a power socket next to it,
   where a network coordinator could sit near the middle of the house, and a scan of the Wi-Fi
   channels. That scan fixes the Zigbee channel before the network is created (changing it later can
   force re-pairing devices). Nothing is installed on this visit.
2. **Customer enrollment on the central server.** The configuration from the configurator
   (`motica-web`) becomes the customer's manifest. The central server generates the remote access
   keys, the `restic` backup key, the subdomain `customer.<domain>` and a one-time enrollment code
   that expires (for example after 24 h).
3. **Workshop provisioning ("the button").** From the workshop computer, one command installs and
   configures the new mini PC for that customer. Details below. On the bench the Zigbee coordinator
   is connected, devices are paired with their manifest names, each one is labelled with its
   destination room, the scenarios are tested, a power cut is simulated to check that everything
   starts on its own, the unit runs for about 48 h (burn-in), and we confirm that the first
   encrypted backup exists on the central server.
4. **Installation at the customer's home.** The mini PC goes to the router by cable (never Wi-Fi;
   the router is not reconfigured). A network coordinator goes on the same network, by cable or
   PoE, near the middle of the house. Mains-powered devices (bulbs, plugs, which act as Zigbee
   repeaters) are plugged in first, battery sensors afterwards. Every scenario is walked through with
   the customer, the app is installed and their user is created with a second factor. Before
   leaving, we check from the central server that the home is green and trigger a backup.
5. **First week.** Closer monitoring from the central server and remote adjustments to the manifest
   parameters, without going back to the home.

### Workshop provisioning ("the button")

An x86 mini PC arrives with a clean Debian installed (the Motica installer **assumes Debian**; it
does not install the operating system). If it arrives with an empty SSD, Debian is installed once,
by hand or from an unattended USB stick, and then the provisioning command is run. With few homes,
installing Debian by hand in the workshop is simpler and more robust than maintaining a shared USB.
When installing Debian by hand: leave the root password empty, so the first user gets `sudo`, name
that user `motica` (the standard admin login on every customer box), and select the "SSH server"
task.

The mini PC BIOS is configured once per unit: **Restore on AC Power Loss = Power On** (so a power
cut never leaves the home without automation). Standardising on one mini PC model (the BMAX B6 Plus
for the pilot) reduces this to a fixed key sequence; the exact menu on that model is still to be
checked on the first unit.

Once Debian is installed and reachable in the workshop, the technician copies their SSH key to the
admin login (`ssh-copy-id motica@<mini-pc-ip>`) and runs from the workshop computer:

```
installer/provision.sh --host <mini-pc-ip> --zigbee-port tcp://<coordinator-ip>:6638
```

The target command is `motica provision <customer> --host <mini-pc-ip>`, which will also talk to the
central server. `provision.sh` logs in as the admin login (`motica` unless `--user` says otherwise)
with its key, never as root, and runs the
installer with `sudo`. The installer can also be run directly on the mini PC
(`sudo installer/install-home.sh ...`). The full command orchestrates the central server and the
mini PC without asking anything. Steps marked *(phase N)* do not exist yet:

1. **Central enrollment and pre-flight.** Checks the customer's manifest on the central server and
   obtains the one-time enrollment code *(phase 2)*. Connects to the mini PC over SSH and checks the
   architecture (`x86_64`) and the Debian release. Still to add: free SSD space (at least 20 GB free;
   64 GB recommended), clock synchronised, Ethernet link up, and that the machine is not already the
   active server of another customer.
2. **System bootstrap.** Creates the `motica-svc` service user (system account, no login, no
   `sudo`), separate from the `motica` admin login. Configures SSH: public keys only, no
   root login, and refuses to continue unless the admin user has an authorised key and `sudo`, so
   the home can never be left without a way in. Enables automatic Debian security updates
   (`unattended-upgrades`), limits `journald` growth, and installs system packages: `mosquitto`,
   `ffmpeg`, `nftables`, `uv` and the Node.js version pinned in `versions.yml`; `wireguard-tools`
   and `restic` come with their phases.
   - Sets `hostname` to `motica-<customer>` (for example `motica-pepe`) *(phase 5, from the
     manifest)*.
   - Sets the OS and Home Assistant timezone from the manifest (for example `Europe/Madrid`)
     *(phase 5)*.
   - Configures the nftables firewall: inbound traffic is dropped except SSH (22), Home Assistant
     (8123) and Matter (UDP 5540) from the local network (private IPv4 ranges, IPv6 ULA and
     link-local), mDNS and SSDP discovery replies, ICMP and DHCPv6. Outbound traffic is open: the
     home only opens connections.
     Remote access does not need an inbound port either, because the home opens the tunnels; the
     only addition is opt-in: with `--tailscale`, `tailscale0` accepts SSH and Home Assistant and
     UDP 41641 is open so Tailscale peers can connect directly (it also works without).
3. **Enrollment redemption** *(phase 2)*. The mini PC redeems the enrollment code against the
   central API over HTTPS and receives only what belongs to that home: remote access configuration
   and keys, the `restic` backup key and endpoint, and the manifest. The code is invalidated
   immediately. If it fails, a new code is generated and the step is retried; enrollment is
   idempotent on the central server.
4. **Remote access** (opt-in; a home with neither option is local only).
   - `--tailscale` (maintenance access): installs the pinned Tailscale from the official apt
     repository `pkgs.tailscale.com` (signing key checked against a pinned fingerprint, package
     version pinned in `versions.yml`), enables `tailscaled`, and logs the node in. With
     `--tailscale-authkey-file` the auth key is uploaded over ssh's stdin (never a command line),
     used once and deleted; without it the installer prints a login URL, waits a bounded time
     (180 s) and carries on, and re-running the same command completes the login. The Tailscale
     hostname is the host name; Tailscale SSH, exit node, subnet routes and DNS changes
     (`--accept-dns=false`) stay off. An already logged-in node is not authenticated again. The
     installer ends by printing the Tailscale IP, the MagicDNS name and
     `http://<name>:8123`. The firewall opens, on `tailscale0` only, SSH and Home Assistant, plus
     UDP 41641 for direct connections.
   - `--cloudflare-tunnel-token-file` (+ `--public-hostname`): installs the pinned `cloudflared` from
     the official apt repository `pkg.cloudflare.com` (key fingerprint pinned, version in
     `versions.yml`) and runs the remotely-managed tunnel as the systemd service
     `motica-cloudflared`, under its own system account `cloudflared` (no login, no `sudo`, not
     `motica-svc`). The token is uploaded over ssh's stdin, stored as a `0600 root` file in
     `/etc/motica/secrets` and handed to the service with systemd `LoadCredential`, read by
     `cloudflared --token-file`; it is never in a unit file, a command line or a log. The tunnel is
     created in the Cloudflare dashboard (the installer only receives its token). cloudflared only
     dials out, so no inbound port is opened. Home Assistant gets `use_x_forwarded_for` with
     `trusted_proxies` limited to `127.0.0.1` and `::1`, `ip_ban_enabled` with
     `login_attempts_threshold: 5`, and, with `--public-hostname`, `external_url: https://<fqdn>`
     (`internal_url` is left to Home Assistant's own detection, because the LAN address comes from
     DHCP). The Zigbee2MQTT frontend is never published.
   - Both options are remembered in `/etc/motica/remote-access.env`, so later runs keep them.
     Removing one is manual (stop and disable the unit, remove the package and its
     `/etc/motica/remote-access.env` line); an installer option for it is not built yet.
5. **Native automation stack.**
   - Configures **Mosquitto** as a systemd service, listening only on `127.0.0.1`, with local
     credentials generated per home.
   - Installs **Zigbee2MQTT** at the pinned version (git tag checked against its pinned commit;
     packages checked against the integrity hashes in its lockfile), configured with the Zigbee
     channel chosen on the survey visit, freshly generated `pan_id` and `network_key`, and the
     coordinator address (network or USB). The coordinator is remembered across runs. Its web
     frontend listens only on `127.0.0.1` and asks for a generated token; it is reached through an
     SSH tunnel.
   - Installs **Home Assistant Core** at the pinned version using `uv` and the pinned Python version,
     inside a versioned directory with a `current` symlink (instant rollback) and a systemd unit.
   - Connects Home Assistant to Mosquitto: the MQTT integration has no YAML configuration, so the
     installer writes its config entry into Home Assistant's storage while Home Assistant is
     stopped, and pre-installs its Python requirements so it works without Internet.
6. **Configuration generation.** Downloads the shared `base/` from the repo, combines it with the
   customer's manifest in the generated configuration folder (separate from the configuration
   managed from the user interface), and runs the automation linter *(phase 5)* and the Home
   Assistant configuration check. A failed check stops the installer with the checker's output and
   nothing is started.
7. **State restore, monitoring, backups and agent** *(phases 3, 4, 6)*. If a backup of that home
   already exists (reinstall after a hardware failure), restores the state (`restic`: Zigbee2MQTT
   database, users, what was created from the interface). A new home starts clean. Starts
   `mosquitto`, `zigbee2mqtt` and `home-assistant` in order *(done in phase 1)*, and enables central
   metrics collection, encrypted daily and pre-update backups with `restic`, and the Motica agent.
   - The **Motica agent** asks the central server which version of Home Assistant and Zigbee2MQTT
     it should run and applies it; it reports the state of the home.
8. **Verification and cleanup.** Checks that Home Assistant answers locally and that Zigbee2MQTT
   reports `online` on Mosquitto (which needs the coordinator) *(done in phase 1)*; later also that
   it answers through `https://customer.<domain>` and that metrics reach VictoriaMetrics/Grafana.
   Removes any temporary workshop SSH key so that only the keys authorised in the repo remain
   *(phase 2)*.

Services restart with growing delays (5 s up to 5 min) and never give up: a coordinator that is off,
unplugged or still booting after a power cut is picked up again without anyone touching the home.
With no coordinator configured, Zigbee2MQTT is installed but not started.

### Idempotency and replacing a failed mini PC

The installer can be run again on an installed home without breaking anything: it converges to the
desired state, keeps generated secrets and the Zigbee network, and only restarts the services whose
configuration changed. That makes reinstalling safe, and it is what the agent uses to update.

Physical work stays outside "the button": connecting the Zigbee coordinator and, in a new home,
pairing the devices. In a reinstall after a hardware failure, the replacement mini PC runs the same
workshop command and the backup restores users, interface state and the Zigbee2MQTT database. The
coordinator stays in the home: a network coordinator does not even need to be moved. If the
coordinator itself is replaced, some devices may need to be paired again because link keys change.

### Zigbee coordinator: network or USB

Both are supported from the first version; `--zigbee-port` selects one:

- **Network** (`tcp://<ip>:6638`), the pilot's choice: SMLIGHT SLZB-06M or Sonoff Dongle Max, EFR32
  chips with the `ember` driver. It is independent of the mini PC, can be placed near the middle of
  the house by cable or PoE, and survives a mini PC replacement untouched. It needs a fixed address
  (DHCP reservation) and its own power. `mdns://<name>` is also accepted.
- **USB** (`/dev/serial/by-id/...`): cheaper and no cabling, but it lives where the mini PC is (next
  to the router) and moves with it.

### Physical checklists

**Before going to the customer's home:**
- Mini PC to the router by Ethernet (never Wi-Fi).
- Zigbee coordinator: a network one with power and cable/PoE and its DHCP reservation set on the
  customer's router, or a USB one plugged into the mini PC.
- Labels with the room name for each device.
- Home Assistant app installed on the customer's phone.

**Before leaving the customer's home:**
- Every scenario tested with the customer.
- Customer's user created with a second factor.
- Central server shows the home as green.
- Manual backup triggered and confirmed on the central server.

**Workshop burn-in:**
- Simulate a power cut and check that the mini PC and the coordinator come back on their own.
- Leave the mini PC running for about 48 h to catch faulty hardware or unstable sensors.
- Confirm that the first encrypted backup exists on the central server.

## Updates

- The repo pins the version of every piece in `versions.yml`: Home Assistant, Python, uv,
  Zigbee2MQTT, Node.js, pnpm, Mosquitto. A repo version is a set tested together. Every download is
  verified before use: SHA-256 for uv, Node.js and pnpm; the pinned commit for the Zigbee2MQTT tag;
  the lockfile integrity hashes for Zigbee2MQTT's packages; uv's own checksum list for Python.
- Each Home Assistant version is installed in its own environment, next to the previous one.
  Switching is moving a link and restarting; rolling back is the same in reverse.
- A backup is taken before updating. Afterwards we check that Home Assistant answers and that
  Zigbee2MQTT is connected. If not, it rolls back by itself and alerts.
- Rollout goes in rings: first a test home of ours, then the rest. The central server stores which
  version each home should run and the home's agent applies it.
- The operating system receives only Debian security patches, automatically.

## Remote access

**Not decided yet** (reopened by the owner on 2026-12-05): plain WireGuard to a server of ours, or
Tailscale with a self-hosted Headscale. Nothing is implemented until it is decided. What follows
describes the WireGuard option; the requirements (outbound only, homes isolated from each other,
the home works without it) apply to either.

- **Us (decided 2026-12-05, pilot).** Tailscale. Each home joins the team's tailnet; through it we
  reach SSH and the Home Assistant web interface. Customers are not part of the tailnet and
  install nothing. Tailscale SSH is off: the normal SSH rules apply (keys only, `motica`). Homes
  must not see each other: the tailnet policy (ACLs) must only let the team's users reach the
  homes, and no home reach another (to be written in the tailnet admin console; not verified by the
  installer). Device keys expire by default after 180 days: disable key expiry for the homes, or
  they drop off the tailnet. The tailnet itself is as sensitive as the central server: second
  factor for every member. Reviewable: Headscale.
- **The customer, away from home (decided 2026-12-05, pilot).** A browser on
  `https://<customer>.<zone>`, through a Cloudflare Tunnel with one hostname per customer pointing
  to `http://localhost:8123` on that home. Identity is handled by Home Assistant, which must have
  MFA (TOTP) enabled for every exposed user; failed logins ban the IP. Cloudflare terminates TLS
  and can read the traffic. The hostname must be directly under the zone (`customer.motica.es`):
  Cloudflare's universal certificate covers `*.zone` but not deeper names such as
  `customer.motica.vicioman.com`. Reviewable: own VPS, below.
- **Alternative kept for later: own VPS with WireGuard and SNI passthrough.** Each home opens a
  WireGuard tunnel to a VPS of ours; the VPS forwards TLS by SNI without decrypting, so
  Cloudflare (or any provider) never sees the traffic and the certificate is issued in the home.
  It needs the server (about 5 €/month), WireGuard keys per home, and replaces both Tailscale and
  Cloudflare. Homes cannot see each other: the server does not route traffic between them. Not
  built; to be reconsidered when customers or contracts require TLS to end in the home.
- **The customer, at home.** They connect over the local network, straight to the mini PC. Nothing
  goes through the Internet.
- **SSH.** Key only, no root login, only over the tailnet and the local network (enforced by the host
  firewall: `tailscale0` and the private ranges), only for people listed in the repo. Today: keys
  only, no root login and those two sources are in place; the list of authorised people in the repo
  comes with phase 2.

## Monitoring

- Each home sends metrics to the central server over an authenticated outbound connection
  (transport decided in phase 4): server health (disk, memory,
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
  receives them at enrollment. `.githooks/pre-commit` blocks commits whose files contain private
  keys, tokens, credential assignments, WireGuard keys, key files or email addresses (enable it with
  `git config core.hooksPath .githooks`; tested by `tests/secret-filter.sh`). It is a local hook and
  can be skipped with `--no-verify`: it stops accidents, not someone determined.
- **Secrets generated in the home** (Mosquitto password, Zigbee2MQTT frontend token) live in
  `/etc/motica/secrets`, readable only by root and the `motica-svc` service user (the `motica`
  admin reads them with `sudo`).
- **Nothing in the home listens on the network without authentication.** Inbound traffic is closed
  by nftables except SSH (keys only) and Home Assistant (its own login) from the local network.
  Mosquitto listens on `127.0.0.1` with a password. The Zigbee2MQTT frontend, which can pair
  devices and change the network, listens on `127.0.0.1` with a token and is reached through an SSH
  tunnel; its onboarding page (no authentication) is disabled.
- **Remote access secrets.** The Cloudflare Tunnel token (it lets whoever holds it run that
  tunnel) lives root-only in the home and encrypted on the central server; Tailscale auth keys are
  used once and deleted. Neither is ever a command-line argument. The Home Assistant behind the
  tunnel is exposed to the Internet: MFA for its users, IP bans after 5 failed logins, and
  `cloudflared` runs as its own unprivileged account with a hardened unit. A tunnel token leak is
  fixed by rotating the tunnel in Cloudflare.
- **Each home has its own keys** for the tunnel, the backups and Home Assistant. Losing a mini PC
  compromises that home and no other; its access is revoked on the central server.
- **Personal data.** Entering a home remotely and storing its data in the cloud requires the
  contract with the customer to state it and authorize it.

## Planned repository layout

```
motica/
├── docs/            spec and decisions
├── .githooks/       commit hook that blocks secrets
├── installer/       the button and what installs each piece of the home
├── base/            shared Home Assistant and Zigbee2MQTT configuration
├── manifest/        manifest schema and an example customer
├── central/         central server installation and its API
├── versions.yml     pinned version of every piece
└── tests/           tests that run on a clean Debian
```

Today `docs/`, `.githooks/`, `tests/`, `installer/` and `versions.yml` exist. The rest is created in the phase
that needs it.

## Risks and assumptions to validate

| Risk | What we do |
|---|---|
| A new Home Assistant version stops installing or starting outside a container | `tests/ha-core-debian.sh` checks it on a clean Debian before each version is pinned. It passes today: see below |
| Home Assistant requires a newer Python than Debian ships | The installer brings its own Python with `uv` |
| Integrations that need system libraries or add-ons | Listed as each scenario is ported; whatever does not work without an add-on stays out of the catalog |
| Porting the Node-RED logic to Home Assistant costs more than expected | Ported scenario by scenario, starting with the first ones offered to customers |
| The central server goes down | The home keeps working; remote access and monitoring are lost until it is back. It is rebuilt with its own installer and backups |
| What the customer changes from the interface collides with what is generated | Separate folders; still to be tried with real cases |
| Cloudflare terminates TLS and can read the customer's Home Assistant traffic; the tunnel needs Cloudflare to be up | Accepted for the pilot and said in the customer contract; customer access is the only thing lost if Cloudflare is down. Own VPS with SNI passthrough is the planned way out |
| Tailscale's coordination service is a dependency and a high-value target (it reaches every home) | MFA for every tailnet member, ACLs so homes cannot reach each other, no Tailscale SSH, key expiry disabled for homes; Headscale is the way out |
| Home Assistant is on the public Internet behind the tunnel | MFA, IP bans after 5 failed logins, trusted proxy limited to localhost; consider Cloudflare Access |
| Everything depends on one person | This repo and this spec must be enough for someone else to install a home |
| The MQTT config entry is written into Home Assistant's private storage (`.storage/core.config_entries`, format 1.5), which can change between versions | The installer refuses to touch a newer format and fails loudly; `tests/phase1-debian.sh` checks that Home Assistant connects to Mosquitto before each version is pinned |
| Home Assistant installs integration requirements from PyPI on first use, and the `homeassistant` package's dependencies are not hash-pinned | First start happens in the workshop, with Internet; MQTT requirements are pre-installed so it works offline. Hash-locking Home Assistant's dependencies is pending |
| A network coordinator is off or unreachable (power cut, router reboot) | Zigbee2MQTT exits and systemd retries with delays growing to 5 min, forever; lights controlled through Home Assistant only come back when the coordinator does |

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
3. **Remote access beyond the pilot**: when to move maintenance access from Tailscale to Headscale
   and customer access from Cloudflare Tunnel to our own VPS with WireGuard and SNI passthrough
   (so TLS ends in the home). Decided for the pilot on 2026-12-05: Tailscale and Cloudflare Tunnel.
4. **Which sensor data goes up to the central server**, if any, and with what consent.
5. **Database**: does the central one replace `motica-web`'s D1, or do they coexist?
6. **Customer access from outside**: with the Cloudflare Tunnel, Home Assistant's own login (with
   mandatory MFA) is the only barrier. Is that enough, or do we add Cloudflare Access in front?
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
| 1 | Minimal home: installer that leaves Home Assistant, Zigbee2MQTT and Mosquitto on a clean Debian, wired together, with SSH hardening and a host firewall | Clean-Debian container test (`tests/phase1-debian.sh`) passes: installer guards, install, idempotent second run through `provision.sh` over SSH as a non-root sudo user, verified downloads, SSH keys only, firewall loaded, Mosquitto auth, Home Assistant connected to Mosquitto with 0 errors, Zigbee2MQTT settings and exit without a coordinator, valid units, loud failure on a broken configuration. Still to validate on the pilot mini PC (BMAX B6 Plus): services under `systemd` as PID 1, restart backoff, firewall seen from the LAN, a real network coordinator pairing devices |
| 2 | Remote access and enrollment of one home: Tailscale for the team and Cloudflare Tunnel for the customer (installer options already built); minimal central server for enrollment | We reach the test home over SSH and web from outside, and the customer's browser reaches it on its subdomain |
| 3 | Backups and restore | The test home is wiped and comes back identical with the same command |
| 4 | Central monitoring | Turning off the test home raises an alert |
| 5 | Manifest, generator and first ported scenarios | The test home runs a catalog scenario defined only in its manifest |
| 6 | Ring-based updates with rollback | A broken version rolls back by itself in the test home |
| 7 | Integration with `motica-web` | The configurator writes the manifest |

## Future work

- **Matter server through the installer: pending.** The installer does not yet install the Matter
  server (matter.js server, `ws://localhost:5580/ws`, data in `/var/lib/matter-server`), which Home
  Assistant Core's Matter integration uses. The firewall already allows Matter's UDP 5540 from the
  LAN, and port 5580 stays closed. Open decision: install it natively with Node.js, like
  Zigbee2MQTT, or revisit the "No Docker in the homes" rule. Javier's home currently runs it
  manually in Docker as an exception.
