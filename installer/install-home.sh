#!/usr/bin/env bash
# Idempotent Phase 1 installer for a Motica home server on Debian 13 (without Docker).
# Installs and configures:
#   - Base system dependencies, security updates, and journald limits
#   - SSH hardening (keys only, no root login) and an nftables host firewall
#   - Mosquitto MQTT broker with generated per-home credentials
#   - Node.js and Zigbee2MQTT (versioned directory + current symlink), USB or network coordinator
#   - Python (via uv) and Home Assistant Core (versioned directory + current symlink), wired to
#     the local Mosquitto broker
#   - systemd service units for all components
#   - optional (--tailscale): Tailscale for remote access, from the official apt repository
#
# Every download is pinned in versions.yml and verified (SHA-256 or git commit) before use.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_VERSIONS_FILE="$(cd "$SCRIPT_DIR/.." && pwd)/versions.yml"

VERSIONS_FILE="$DEFAULT_VERSIONS_FILE"
ZIGBEE_PORT=""
ZIGBEE_ADAPTER=""
ZIGBEE_CHANNEL="20"
ZIGBEE_CHANNEL_SET="0"
ADMIN_USER="${SUDO_USER:-}"
# System account (no login, no sudo) that runs Home Assistant and Zigbee2MQTT. The admin login on
# customer boxes is "motica", so the two must never be the same account.
SERVICE_USER="motica-svc"
# Earlier installer versions ran the services as "motica"; its files are moved to SERVICE_USER.
LEGACY_SERVICE_USER="motica"
INSTALL_ROOT="/opt/motica"
DATA_ROOT="/var/lib/motica"
CONFIG_DIR="/etc/motica"
SECRETS_DIR="$CONFIG_DIR/secrets"
COORDINATOR_FILE="$CONFIG_DIR/coordinator.env"
REMOTE_ACCESS_FILE="$CONFIG_DIR/remote-access.env"
TAILSCALE="0"
TAILSCALE_AUTHKEY_FILE=""
# Seconds `tailscale up` waits for a human to open the login URL before the installer carries on.
TAILSCALE_LOGIN_TIMEOUT="${MOTICA_TAILSCALE_LOGIN_TIMEOUT:-180}"
TAILSCALE_KEYRING="/usr/share/keyrings/tailscale-archive-keyring.gpg"
TAILSCALE_SOURCES="/etc/apt/sources.list.d/tailscale.list"
TAILSCALE_LOGIN_URL=""
CLOUDFLARE="0"
CLOUDFLARE_TOKEN_FILE=""
PUBLIC_HOSTNAME=""
CLOUDFLARED_USER="cloudflared"
CLOUDFLARED_TOKEN_SECRET="$SECRETS_DIR/cloudflared-token"
CLOUDFLARED_KEYRING="/usr/share/keyrings/cloudflare-main.gpg"
CLOUDFLARED_SOURCES="/etc/apt/sources.list.d/cloudflared.list"
CLOUDFLARED_METRICS="127.0.0.1:20241"
CLOUDFLARED_READY_TIMEOUT="${MOTICA_CLOUDFLARED_READY_TIMEOUT:-90}"
Z2M_ENV_FILE="$SECRETS_DIR/zigbee2mqtt.env"
Z2M_FRONTEND_TOKEN_FILE="$SECRETS_DIR/zigbee2mqtt-frontend-token"
HA_CONFIG_DIR="$DATA_ROOT/homeassistant"
Z2M_DATA_DIR="$DATA_ROOT/zigbee2mqtt"
Z2M_ADAPTERS="ember zstack deconz zigate zboss ezsp zoh"

# Set by write_if_changed; services restart only when something they read has changed.
LAST_WRITE_CHANGED="0"
RESTART_MOSQUITTO="0"
RESTART_HA="0"
RESTART_Z2M="0"
RESTART_CLOUDFLARED="0"
CLOUDFLARE_CONNECTED="0"

usage() {
  cat <<'EOF'
Usage: install-home.sh [options]

Options:
  --versions <path>        Path to versions.yml (default: ../versions.yml)
  --zigbee-port <port>     Zigbee coordinator. Network: tcp://<ip>:<port> (e.g. tcp://192.168.1.50:6638)
                           or mdns://<name>. USB: /dev/serial/by-id/<id>. Remembered across runs.
  --zigbee-adapter <name>  Zigbee2MQTT adapter driver (default: previous value, else ember)
  --zigbee-channel <num>   Zigbee channel 11-26 (default: 20). Only applied when the Zigbee network is
                           first created; changing it later requires re-pairing every device.
  --admin-user <name>      Existing sudo user that keeps SSH access with its authorized key
                           (default: the user that invoked sudo; recommended name: motica).
                           Password login is disabled. Must not be the service user motica-svc.
  --tailscale              Set up Tailscale for remote access (opt-in; nothing changes without it).
                           Remembered across runs. Tailscale SSH, exit node and subnet routes stay off,
                           and the home's DNS is not touched.
  --tailscale-authkey-file <path>
                           File on this machine with a Tailscale auth key, used once and deleted.
                           Without it, the installer prints a login URL to open in a browser.
  --cloudflare-tunnel-token-file <path>
                           File on this machine with the token of a remotely-managed Cloudflare Tunnel
                           (opt-in; customer access by browser). Stored root-only in /etc/motica/secrets
                           and deleted from <path>. Remembered across runs.
  --public-hostname <fqdn> Public hostname of the tunnel (e.g. customer.example.com): becomes Home
                           Assistant's external_url. Needs the tunnel.
  -h, --help               Show this help
EOF
}

log() {
  printf '[motica-install] %s\n' "$*"
}

warn() {
  printf '[motica-install] WARNING: %s\n' "$*" >&2
}

die() {
  printf '[motica-install] ERROR: %s\n' "$*" >&2
  exit 1
}

on_error() {
  local status="$1" line="$2" command="$3"
  printf '[motica-install] ERROR: command failed with exit code %s at %s line %s:\n  %s\n' \
    "$status" "${BASH_SOURCE[1]:-install-home.sh}" "$line" "$command" >&2
  exit "$status"
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --versions)
        [ "$#" -ge 2 ] || die "--versions requires a value"
        VERSIONS_FILE="$2"
        shift 2
        ;;
      --zigbee-port)
        [ "$#" -ge 2 ] || die "--zigbee-port requires a value"
        ZIGBEE_PORT="$2"
        shift 2
        ;;
      --zigbee-adapter)
        [ "$#" -ge 2 ] || die "--zigbee-adapter requires a value"
        ZIGBEE_ADAPTER="$2"
        shift 2
        ;;
      --zigbee-channel)
        [ "$#" -ge 2 ] || die "--zigbee-channel requires a value"
        ZIGBEE_CHANNEL="$2"
        ZIGBEE_CHANNEL_SET="1"
        shift 2
        ;;
      --admin-user)
        [ "$#" -ge 2 ] || die "--admin-user requires a value"
        ADMIN_USER="$2"
        shift 2
        ;;
      --cloudflare-tunnel-token-file)
        [ "$#" -ge 2 ] || die "--cloudflare-tunnel-token-file requires a value"
        CLOUDFLARE_TOKEN_FILE="$2"
        shift 2
        ;;
      --public-hostname)
        [ "$#" -ge 2 ] || die "--public-hostname requires a value"
        PUBLIC_HOSTNAME="$2"
        shift 2
        ;;
      --tailscale)
        TAILSCALE="1"
        shift
        ;;
      --tailscale-authkey-file)
        [ "$#" -ge 2 ] || die "--tailscale-authkey-file requires a value"
        TAILSCALE_AUTHKEY_FILE="$2"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown argument: $1"
        ;;
    esac
  done
}

read_version() {
  local key="$1"
  local value
  value="$(awk -F: -v k="$key" '
    $1 ~ "^[[:space:]]*" k "[[:space:]]*$" {
      sub(/^[^:]*:[[:space:]]*/, "", $0)
      sub(/[[:space:]]+#.*$/, "", $0)
      gsub(/["'\''[:space:]]/, "", $0)
      print $0
      exit
    }
  ' "$VERSIONS_FILE")"
  [ -n "$value" ] || die "Missing version key '$key' in $VERSIONS_FILE"
  printf '%s' "$value"
}

load_versions() {
  [ -r "$VERSIONS_FILE" ] || die "Cannot read versions file: $VERSIONS_FILE"
  PINNED_DEBIAN="$(read_version debian)"
  PINNED_PYTHON="$(read_version python)"
  PINNED_UV="$(read_version uv)"
  PINNED_UV_SHA256="$(read_version uv_sha256)"
  PINNED_HA="$(read_version homeassistant)"
  PINNED_NODE="$(read_version nodejs)"
  PINNED_NODE_SHA256="$(read_version nodejs_sha256)"
  PINNED_PNPM="$(read_version pnpm)"
  PINNED_PNPM_SHA256="$(read_version pnpm_sha256)"
  PINNED_Z2M="$(read_version zigbee2mqtt)"
  PINNED_Z2M_COMMIT="$(read_version zigbee2mqtt_commit)"
  PINNED_TAILSCALE="$(read_version tailscale)"
  PINNED_TAILSCALE_KEY_FPR="$(read_version tailscale_key_fingerprint)"
  PINNED_CLOUDFLARED="$(read_version cloudflared)"
  PINNED_CLOUDFLARED_KEY_FPR="$(read_version cloudflared_key_fingerprint)"
}

check_host() {
  [ "$(id -u)" -eq 0 ] || die "Run as root (or with sudo)."
  [ "$(uname -m)" = "x86_64" ] || die "Expected x86_64 architecture, found $(uname -m)."
  [ -r /etc/os-release ] || die "Missing /etc/os-release."
  # shellcheck disable=SC1091
  . /etc/os-release
  [ "${ID:-}" = "debian" ] || die "Expected Debian, found ${ID:-unknown}."
  [ "${VERSION_ID:-}" = "$PINNED_DEBIAN" ] || die "Expected Debian ${PINNED_DEBIAN}, found ${VERSION_ID:-unknown}."
  log "Verified Debian ${VERSION_ID} (${VERSION_CODENAME:-unknown}) on $(uname -m)"
}

state_value() {
  local file="$1" key="$2"
  [ -r "$file" ] || return 0
  sed -n "s/^${key}=//p" "$file" | tail -n 1
}

resolve_zigbee_settings() {
  if [ -z "$ZIGBEE_PORT" ]; then
    ZIGBEE_PORT="$(state_value "$COORDINATOR_FILE" ZIGBEE_PORT)"
  fi
  if [ -z "$ZIGBEE_ADAPTER" ]; then
    ZIGBEE_ADAPTER="$(state_value "$COORDINATOR_FILE" ZIGBEE_ADAPTER)"
  fi
  ZIGBEE_ADAPTER="${ZIGBEE_ADAPTER:-ember}"

  case " $Z2M_ADAPTERS " in
    *" $ZIGBEE_ADAPTER "*) ;;
    *) die "Unsupported --zigbee-adapter '$ZIGBEE_ADAPTER'. Expected one of: $Z2M_ADAPTERS" ;;
  esac

  if ! [[ "$ZIGBEE_CHANNEL" =~ ^[0-9]+$ ]] || [ "$ZIGBEE_CHANNEL" -lt 11 ] || [ "$ZIGBEE_CHANNEL" -gt 26 ]; then
    die "--zigbee-channel must be a number between 11 and 26, got '$ZIGBEE_CHANNEL'"
  fi

  if [ -n "$ZIGBEE_PORT" ]; then
    if [[ "$ZIGBEE_PORT" =~ ^tcp://([A-Za-z0-9.-]+|\[[0-9A-Fa-f:]+\]):([0-9]{1,5})$ ]]; then
      ZIGBEE_KIND="network"
    elif [[ "$ZIGBEE_PORT" =~ ^mdns://[A-Za-z0-9._-]+$ ]]; then
      ZIGBEE_KIND="network"
    elif [[ "$ZIGBEE_PORT" =~ ^/dev/[A-Za-z0-9._/:-]+$ ]]; then
      ZIGBEE_KIND="usb"
    else
      die "Invalid --zigbee-port '$ZIGBEE_PORT'. Use tcp://<ip>:<port>, mdns://<name>, or /dev/serial/by-id/<id>."
    fi
    log "Zigbee coordinator: $ZIGBEE_KIND at $ZIGBEE_PORT (adapter $ZIGBEE_ADAPTER)"
  else
    ZIGBEE_KIND="none"
    log "No Zigbee coordinator configured yet; Zigbee2MQTT will be installed but not started."
  fi
}

resolve_remote_access_settings() {
  if [ "$TAILSCALE" != "1" ] && [ "$(state_value "$REMOTE_ACCESS_FILE" TAILSCALE)" = "1" ]; then
    TAILSCALE="1"
    log "Tailscale was enabled by an earlier run; keeping it."
  fi
  if [ -n "$TAILSCALE_AUTHKEY_FILE" ]; then
    [ "$TAILSCALE" = "1" ] || die "--tailscale-authkey-file requires --tailscale (or a Tailscale set up by an earlier run)."
    if [ ! -f "$TAILSCALE_AUTHKEY_FILE" ] || [ ! -s "$TAILSCALE_AUTHKEY_FILE" ]; then
      die "Tailscale auth key file '$TAILSCALE_AUTHKEY_FILE' does not exist or is empty."
    fi
  fi
  if [ "$TAILSCALE" = "1" ]; then
    [[ "$TAILSCALE_LOGIN_TIMEOUT" =~ ^[0-9]+$ ]] || die "MOTICA_TAILSCALE_LOGIN_TIMEOUT must be a number of seconds."
    log "Maintenance access: Tailscale ${PINNED_TAILSCALE}"
  fi

  if [ "$(state_value "$REMOTE_ACCESS_FILE" CLOUDFLARE_TUNNEL)" = "1" ]; then
    CLOUDFLARE="1"
    if [ -z "$PUBLIC_HOSTNAME" ]; then
      PUBLIC_HOSTNAME="$(state_value "$REMOTE_ACCESS_FILE" PUBLIC_HOSTNAME)"
    fi
  fi
  if [ -n "$CLOUDFLARE_TOKEN_FILE" ]; then
    CLOUDFLARE="1"
    if [ ! -f "$CLOUDFLARE_TOKEN_FILE" ] || [ ! -s "$CLOUDFLARE_TOKEN_FILE" ]; then
      die "Cloudflare tunnel token file '$CLOUDFLARE_TOKEN_FILE' does not exist or is empty."
    fi
    cloudflare_token_is_valid "$CLOUDFLARE_TOKEN_FILE" \
      || die "The Cloudflare tunnel token in '$CLOUDFLARE_TOKEN_FILE' is not valid: expected the token shown by Cloudflare Zero Trust for a remotely-managed tunnel (base64 of a JSON document with account, tunnel and secret)."
  fi
  if [ -n "$PUBLIC_HOSTNAME" ]; then
    [ "$CLOUDFLARE" = "1" ] || die "--public-hostname needs the Cloudflare tunnel: pass --cloudflare-tunnel-token-file too."
    [[ "$PUBLIC_HOSTNAME" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]] \
      || die "Invalid --public-hostname '$PUBLIC_HOSTNAME': expected a lowercase fully qualified domain name such as customer.example.com."
    local labels
    labels="$(printf '%s' "$PUBLIC_HOSTNAME" | tr -cd '.' | wc -c)"
    if [ "$labels" -ge 3 ]; then
      warn "'$PUBLIC_HOSTNAME' is more than one level below the zone: Cloudflare's free universal certificate only covers <name>.<zone>, so browsers will reject deeper names."
    fi
  fi
  if [ "$CLOUDFLARE" = "1" ] && [ -z "$CLOUDFLARE_TOKEN_FILE" ] && [ ! -s "$CLOUDFLARED_TOKEN_SECRET" ]; then
    die "Cloudflare tunnel is enabled but there is no token on this box. Pass --cloudflare-tunnel-token-file <file>."
  fi
  if [ "$CLOUDFLARE" = "1" ]; then
    log "Customer access: Cloudflare Tunnel (cloudflared ${PINNED_CLOUDFLARED})${PUBLIC_HOSTNAME:+ at https://$PUBLIC_HOSTNAME}"
  fi
}

# The token is the base64 of {"a": account, "t": tunnel id, "s": secret}. Prints nothing, never the token.
# Plain shell: this runs before python3 is guaranteed to be installed.
cloudflare_token_is_valid() {
  local decoded key
  decoded="$(tr -d '[:space:]' <"$1" | base64 -d 2>/dev/null || true)"
  for key in a t s; do
    printf '%s' "$decoded" | grep -Eq "\"${key}\"[[:space:]]*:[[:space:]]*\"[^\"]+\"" || return 1
  done
}

check_coordinator_reachable() {
  case "$ZIGBEE_PORT" in
    tcp://*)
      local hostport="${ZIGBEE_PORT#tcp://}"
      local host="${hostport%:*}" port="${hostport##*:}"
      host="${host#[}"
      host="${host%]}"
      # shellcheck disable=SC2016
      if timeout 3 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null; then
        log "Network coordinator answers on ${host}:${port}."
      else
        warn "Network coordinator ${host}:${port} is not reachable right now. Zigbee2MQTT keeps retrying with backoff once started."
      fi
      ;;
    /dev/*)
      if [ ! -e "$ZIGBEE_PORT" ]; then
        warn "USB coordinator $ZIGBEE_PORT is not present right now. Plug it in; Zigbee2MQTT keeps retrying with backoff."
      fi
      case "$ZIGBEE_PORT" in
        /dev/serial/by-id/*) ;;
        *) warn "Prefer a stable /dev/serial/by-id/... path over $ZIGBEE_PORT; ttyUSB/ttyACM numbers can change between boots." ;;
      esac
      ;;
  esac
}

uid_min() {
  local value
  value="$(awk '$1 == "UID_MIN" { print $2; exit }' /etc/login.defs 2>/dev/null || true)"
  printf '%s' "${value:-1000}"
}

login_shell() {
  getent passwd "$1" | cut -d: -f7
}

is_nologin_shell() {
  case "$1" in
    */nologin|*/false) return 0 ;;
    *) return 1 ;;
  esac
}

# A system UID with no login shell: what useradd --system --shell nologin creates.
is_system_account() {
  [ "$(id -u "$1")" -lt "$(uid_min)" ] && is_nologin_shell "$(login_shell "$1")"
}

# Prints why an existing account must not run the services; prints nothing if it is fit.
service_account_problems() {
  local user="$1"
  local uid shell home password group
  uid="$(id -u "$user")"
  shell="$(login_shell "$user")"
  home="$(getent passwd "$user" | cut -d: -f6)"
  [ "$uid" -lt "$(uid_min)" ] || printf '  - UID %s is a regular (human) UID, not a system one\n' "$uid"
  is_nologin_shell "$shell" || printf '  - it has a login shell (%s)\n' "$shell"
  for group in sudo adm wheel admin; do
    if id -nG "$user" | tr ' ' '\n' | grep -qx "$group"; then
      printf '  - it is a member of the %s group\n' "$group"
    fi
  done
  password="$(getent shadow "$user" | cut -d: -f2)"
  case "$password" in
    '!'*|'*'*) ;;
    *) printf '  - it has a usable password\n' ;;
  esac
  if [ -s "$home/.ssh/authorized_keys" ]; then
    printf '  - it has SSH keys in %s\n' "$home/.ssh/authorized_keys"
  fi
}

check_service_user() {
  [ "$ADMIN_USER" != "$SERVICE_USER" ] \
    || die "--admin-user must not be the service user '$SERVICE_USER': Home Assistant and Zigbee2MQTT must not run as a sudo account. Use the admin login (recommended: motica)."
  if id -u "$SERVICE_USER" >/dev/null 2>&1; then
    local problems
    problems="$(service_account_problems "$SERVICE_USER")"
    [ -z "$problems" ] || die "Account '$SERVICE_USER' already exists but looks like a login or admin account:
$problems
Refusing to run Home Assistant and Zigbee2MQTT as it. Remove or rename that account (the installer recreates '$SERVICE_USER' as a system account without login), then re-run."
  fi
}

# Password login over SSH is disabled below, so refuse to continue unless someone keeps a way in.
check_admin_access() {
  local hint="Run provision.sh from the workshop (it uses your key), or pass --admin-user <sudo user with ~/.ssh/authorized_keys>."
  [ -n "$ADMIN_USER" ] || die "No admin user. $hint"
  [ "$ADMIN_USER" != "root" ] || die "--admin-user must not be root: root login over SSH is disabled. $hint"
  id -u "$ADMIN_USER" >/dev/null 2>&1 || die "Admin user '$ADMIN_USER' does not exist. $hint"
  if is_system_account "$ADMIN_USER"; then
    if [ "$ADMIN_USER" = "$LEGACY_SERVICE_USER" ]; then
      die "'$ADMIN_USER' is the system account that an earlier Motica install created to run the services; it cannot log in. Run the installer once with another sudo user (--admin-user <user>) so it moves the service files to '$SERVICE_USER'. Then: userdel $LEGACY_SERVICE_USER; adduser $LEGACY_SERVICE_USER; usermod -aG sudo $LEGACY_SERVICE_USER; copy your SSH key to it."
    fi
    die "Admin user '$ADMIN_USER' is a system account without a login shell. $hint"
  fi

  local home keys
  home="$(getent passwd "$ADMIN_USER" | cut -d: -f6)"
  keys="$home/.ssh/authorized_keys"
  grep -Eq '(^|[[:space:]])(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+AAAA' "$keys" 2>/dev/null \
    || die "Admin user '$ADMIN_USER' has no SSH public key in $keys; disabling password login would lock everyone out. Copy a key first (ssh-copy-id $ADMIN_USER@<host>)."
  id -nG "$ADMIN_USER" | tr ' ' '\n' | grep -qx sudo \
    || die "Admin user '$ADMIN_USER' is not in the sudo group. As root: usermod -aG sudo $ADMIN_USER"
  log "Admin access kept for '$ADMIN_USER' (SSH key + sudo)."
}

# Writes stdin to <dest> only when the content differs; sets LAST_WRITE_CHANGED.
write_if_changed() {
  local dest="$1" mode="$2" owner="$3"
  local tmp
  tmp="$(mktemp)"
  cat >"$tmp"
  if [ -f "$dest" ] && cmp -s "$tmp" "$dest"; then
    rm -f "$tmp"
    chmod "$mode" "$dest"
    chown "$owner" "$dest"
    LAST_WRITE_CHANGED="0"
    return 0
  fi
  install -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$tmp" "$dest"
  rm -f "$tmp"
  LAST_WRITE_CHANGED="1"
}

download_verified() {
  local url="$1" dest="$2" sha256="$3"
  curl -fsSL --retry 3 -o "$dest" "$url"
  if ! printf '%s  %s\n' "$sha256" "$dest" | sha256sum -c --quiet - >/dev/null 2>&1; then
    local actual
    actual="$(sha256sum "$dest" | awk '{print $1}')"
    rm -f "$dest"
    die "Checksum mismatch for $url: expected $sha256, got $actual. Refusing to install it."
  fi
}

install_base_packages() {
  log "Installing base Debian packages..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends \
    ca-certificates \
    curl \
    git \
    build-essential \
    python3 \
    openssl \
    xz-utils \
    ffmpeg \
    libturbojpeg0 \
    libpcap0.8t64 \
    mosquitto \
    mosquitto-clients \
    unattended-upgrades \
    openssh-server \
    sudo \
    nftables \
    libsystemd-dev >/dev/null
}

configure_system_limits() {
  log "Configuring unattended security upgrades and journald limits..."
  write_if_changed /etc/apt/apt.conf.d/20auto-upgrades 0644 root:root <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

  install -d -m 0755 /etc/systemd/journald.conf.d
  write_if_changed /etc/systemd/journald.conf.d/motica.conf 0644 root:root <<'EOF'
[Journal]
SystemMaxUse=256M
MaxRetentionSec=14day
EOF
}

configure_ssh() {
  log "Hardening SSH: public keys only, no root login..."
  install -d -m 0755 /etc/ssh/sshd_config.d
  write_if_changed /etc/ssh/sshd_config.d/10-motica.conf 0644 root:root <<'EOF'
# Managed by Motica install-home.sh; local changes are overwritten.
# sshd keeps the first value it reads, and this file sorts before other drop-ins.
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
PubkeyAuthentication yes
AuthenticationMethods publickey
EOF
  local changed="$LAST_WRITE_CHANGED"

  install -d -m 0755 /run/sshd
  local out
  out="$(sshd -t 2>&1)" || die "sshd rejected its configuration: $out"
  local effective
  effective="$(sshd -T 2>/dev/null)"
  local setting
  for setting in "passwordauthentication no" "kbdinteractiveauthentication no" "permitrootlogin no"; do
    printf '%s\n' "$effective" | grep -qx "$setting" \
      || die "Effective sshd setting is not '$setting'; another file in /etc/ssh/sshd_config or sshd_config.d overrides it."
  done

  if [ "$changed" = "1" ] && systemd_running && systemctl is-active --quiet ssh.service; then
    systemctl reload ssh.service
  fi
}

configure_firewall() {
  log "Configuring the nftables host firewall..."
  local reset_rules="flush ruleset"
  local tailscale_rules=""
  if [ "$TAILSCALE" = "1" ]; then
    # Tailscale keeps its own nftables tables; replacing only ours leaves them alone.
    reset_rules=$'table inet motica\ndelete table inet motica'
    tailscale_rules=$'    iifname "tailscale0" tcp dport { 22, 8123 } accept comment "SSH and Home Assistant over Tailscale"\n    udp dport 41641 accept comment "Tailscale direct connections"'
  fi
  local ruleset
  ruleset="$(cat <<'EOF'
#!/usr/sbin/nft -f
# Managed by Motica install-home.sh; local changes are overwritten.
# Inbound: only SSH, Home Assistant and Matter from the local network, plus mDNS/SSDP discovery replies.
# Outbound is open: the home only opens connections (coordinator, updates, central server).

__RESET_RULES__

define LAN4 = { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 }
define LAN6 = { fc00::/7, fe80::/10 }

table inet motica {
  chain input {
    type filter hook input priority filter; policy drop;

    iif "lo" accept
    ct state established,related accept
    ct state invalid drop

    meta l4proto icmp accept
    meta l4proto ipv6-icmp accept
    ip6 saddr fe80::/10 udp dport 546 accept comment "DHCPv6 replies"

    ip saddr $LAN4 tcp dport { 22, 8123 } accept comment "SSH and Home Assistant from the LAN"
    ip6 saddr $LAN6 tcp dport { 22, 8123 } accept comment "SSH and Home Assistant from the LAN"
    ip saddr $LAN4 udp dport 5353 accept comment "mDNS"
    ip6 saddr $LAN6 udp dport 5353 accept comment "mDNS"
    ip saddr $LAN4 udp dport 5540 accept comment "Matter from the LAN"
    ip6 saddr $LAN6 udp dport 5540 accept comment "Matter from the LAN"
    ip saddr $LAN4 udp sport 1900 accept comment "SSDP discovery replies"
    ip6 saddr $LAN6 udp sport 1900 accept comment "SSDP discovery replies"
__TAILSCALE_RULES__
  }

  chain forward {
    type filter hook forward priority filter; policy drop;
  }

  chain output {
    type filter hook output priority filter; policy accept;
  }
}
EOF
)"
  # Placeholder lines vanish completely when empty, so boxes without Tailscale keep the same file.
  write_if_changed /etc/nftables.conf 0755 root:root < <(printf '%s\n' "$ruleset" | awk -v reset="$reset_rules" -v ts="$tailscale_rules" '
    $0 == "__RESET_RULES__" { print reset; next }
    $0 == "__TAILSCALE_RULES__" { if (ts != "") print ts; next }
    { print }
  ')

  local out
  out="$(nft -c -f /etc/nftables.conf 2>&1)" || die "nftables rejected /etc/nftables.conf: $out"
  if systemd_running; then
    systemctl enable --quiet nftables.service
    systemctl restart nftables.service
  else
    out="$(nft -f /etc/nftables.conf 2>&1)" \
      || die "Could not load the firewall (nft -f /etc/nftables.conf): $out. In a container, run it with --cap-add NET_ADMIN."
  fi
  nft list table inet motica >/dev/null 2>&1 || die "Firewall table inet motica is not loaded."
}

gpg_key_summary() {
  local file="$1" home
  home="$(mktemp -d)"
  GNUPGHOME="$home" gpg --batch --quiet --show-keys --with-colons "$file" 2>/dev/null \
    | awk -F: '$1 == "pub" { n++ } $1 == "fpr" && !f { f = $10 } END { print f; print n + 0 }'
  rm -rf "$home"
}

# True when the file holds exactly one primary key and it is the pinned one.
keyring_is_pinned() {
  local file="$1" pinned="$2" fingerprint count
  [ -s "$file" ] || return 1
  { read -r fingerprint; read -r count; } < <(gpg_key_summary "$file")
  [ "$fingerprint" = "$pinned" ] && [ "$count" = "1" ]
}

# Downloads an apt signing key, checks its fingerprint against the pinned one and installs it in
# <dest> in binary form. Returns 0 when it installed a key, 1 when the right key was already there.
install_signing_key() {
  local url="$1" pinned="$2" dest="$3" name="$4"
  if keyring_is_pinned "$dest" "$pinned"; then
    return 1
  fi
  local tmp home
  tmp="$(mktemp)"
  curl -fsSL --retry 3 -o "$tmp" "$url"
  if head -c 64 "$tmp" | grep -q 'BEGIN PGP'; then
    home="$(mktemp -d)"
    GNUPGHOME="$home" gpg --batch --yes --dearmor -o "$tmp.bin" <"$tmp" 2>/dev/null
    mv "$tmp.bin" "$tmp"
    rm -rf "$home"
  fi
  if ! keyring_is_pinned "$tmp" "$pinned"; then
    rm -f "$tmp"
    die "The $name package signing key does not match the pinned fingerprint $pinned (versions.yml). Refusing to trust it."
  fi
  install -m 0644 -o root -g root "$tmp" "$dest"
  rm -f "$tmp"
  return 0
}

# Installs <package>=<version> from an apt repository whose key and sources file are already in place.
install_pinned_package() {
  local package="$1" version="$2" refresh="$3" installed
  installed="$(dpkg-query -W -f='${Version}' "$package" 2>/dev/null || true)"
  if [ "$installed" != "$version" ]; then
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends "${package}=${version}" >/dev/null \
      || die "Could not install ${package}=${version} from its official apt repository. Is that version still published? Update versions.yml."
  else
    log "${package} ${version} already installed."
    [ "$refresh" = "0" ] || apt-get update -qq
  fi
}

write_remote_access_state() {
  [ "$TAILSCALE" = "1" ] || [ "$CLOUDFLARE" = "1" ] || return 0
  install -d -m 0755 "$CONFIG_DIR"
  write_if_changed "$REMOTE_ACCESS_FILE" 0644 root:root <<EOF
# Managed by Motica install-home.sh. Remote access of this home, set by its command-line options.
TAILSCALE=${TAILSCALE}
CLOUDFLARE_TUNNEL=${CLOUDFLARE}
PUBLIC_HOSTNAME=${PUBLIC_HOSTNAME}
EOF
}

install_tailscale() {
  [ "$TAILSCALE" = "1" ] || return 0
  log "Installing Tailscale ${PINNED_TAILSCALE} from the official apt repository..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get install -y -qq --no-install-recommends gnupg >/dev/null
  install -d -m 0755 /usr/share/keyrings "$CONFIG_DIR"

  local refresh="0"
  if install_signing_key "https://pkgs.tailscale.com/stable/debian/trixie.noarmor.gpg" \
    "$PINNED_TAILSCALE_KEY_FPR" "$TAILSCALE_KEYRING" "Tailscale"; then
    refresh="1"
  fi

  # Debian 13 (trixie) is enforced by check_host.
  write_if_changed "$TAILSCALE_SOURCES" 0644 root:root <<EOF
# Managed by Motica install-home.sh; local changes are overwritten.
deb [signed-by=${TAILSCALE_KEYRING}] https://pkgs.tailscale.com/stable/debian trixie main
EOF
  [ "$LAST_WRITE_CHANGED" = "0" ] || refresh="1"

  install_pinned_package tailscale "$PINNED_TAILSCALE" "$refresh"

  if systemd_running; then
    systemctl enable --now --quiet tailscaled.service
  else
    log "systemd is not PID 1; not enabling tailscaled."
  fi
}

install_cloudflared() {
  [ "$CLOUDFLARE" = "1" ] || return 0
  log "Installing cloudflared ${PINNED_CLOUDFLARED} from the official apt repository..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get install -y -qq --no-install-recommends gnupg >/dev/null
  install -d -m 0755 /usr/share/keyrings

  local refresh="0"
  if install_signing_key "https://pkg.cloudflare.com/cloudflare-main.gpg" \
    "$PINNED_CLOUDFLARED_KEY_FPR" "$CLOUDFLARED_KEYRING" "Cloudflare"; then
    refresh="1"
  fi
  write_if_changed "$CLOUDFLARED_SOURCES" 0644 root:root <<EOF
# Managed by Motica install-home.sh; local changes are overwritten.
deb [signed-by=${CLOUDFLARED_KEYRING}] https://pkg.cloudflare.com/cloudflared any main
EOF
  [ "$LAST_WRITE_CHANGED" = "0" ] || refresh="1"
  install_pinned_package cloudflared "$PINNED_CLOUDFLARED" "$refresh"

  # Its own system account: no login, no sudo, no access to the Home Assistant or Zigbee files.
  if [ "$CLOUDFLARED_USER" = "$ADMIN_USER" ] || [ "$CLOUDFLARED_USER" = "$SERVICE_USER" ]; then
    die "The cloudflared account '$CLOUDFLARED_USER' must be distinct from the admin and service users."
  fi
  if ! id -u "$CLOUDFLARED_USER" >/dev/null 2>&1; then
    log "Creating system user $CLOUDFLARED_USER (no login, no sudo)..."
    useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$CLOUDFLARED_USER"
  fi
  local problems
  problems="$(service_account_problems "$CLOUDFLARED_USER")"
  [ -z "$problems" ] || die "Account '$CLOUDFLARED_USER' exists but is not a system account without login:
$problems
Refusing to run cloudflared as it. Remove or rename that account and re-run."

  # Root-only file; systemd hands it to the service through LoadCredential, so the service account
  # never needs read access to /etc/motica/secrets.
  if [ -n "$CLOUDFLARE_TOKEN_FILE" ]; then
    write_if_changed "$CLOUDFLARED_TOKEN_SECRET" 0600 root:root < <(tr -d '[:space:]' <"$CLOUDFLARE_TOKEN_FILE")
    [ "$LAST_WRITE_CHANGED" = "0" ] || RESTART_CLOUDFLARED="1"
    remove_secret_file "$CLOUDFLARE_TOKEN_FILE"
  fi
  chown root:root "$CLOUDFLARED_TOKEN_SECRET"
  chmod 0600 "$CLOUDFLARED_TOKEN_SECRET"

  write_if_changed /etc/systemd/system/motica-cloudflared.service 0644 root:root <<EOF
[Unit]
Description=Motica Cloudflare Tunnel (cloudflared)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=${CLOUDFLARED_USER}
Group=${CLOUDFLARED_USER}
LoadCredential=tunnel-token:${CLOUDFLARED_TOKEN_SECRET}
ExecStart=/usr/bin/cloudflared --no-autoupdate tunnel --metrics ${CLOUDFLARED_METRICS} run --token-file %d/tunnel-token
Restart=always
RestartSec=5s
RestartSteps=6
RestartMaxDelaySec=5min
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
  [ "$LAST_WRITE_CHANGED" = "0" ] || RESTART_CLOUDFLARED="1"
}

# cloudflared only dials out (to Cloudflare, port 7844): no inbound port is opened for it.
start_cloudflared() {
  [ "$CLOUDFLARE" = "1" ] || return 0
  if ! systemd_running; then
    log "systemd is not PID 1; not starting cloudflared (unit and token were written)."
    return
  fi
  systemctl daemon-reload
  start_service motica-cloudflared.service "$RESTART_CLOUDFLARED"

  log "Waiting for the Cloudflare Tunnel to connect..."
  local deadline=$((SECONDS + CLOUDFLARED_READY_TIMEOUT))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if curl -fs -o /dev/null "http://${CLOUDFLARED_METRICS}/ready"; then
      CLOUDFLARE_CONNECTED="1"
      log "Cloudflare Tunnel is connected."
      return
    fi
    sleep 2
  done
  die "The Cloudflare Tunnel did not connect within ${CLOUDFLARED_READY_TIMEOUT} s. Check the token (does the tunnel exist and is it healthy in Zero Trust?) and outbound access to Cloudflare (UDP/TCP 7844). See: journalctl -u motica-cloudflared -n 50"
}

cloudflare_report() {
  [ "$CLOUDFLARE" = "1" ] || return 0
  if [ "$CLOUDFLARE_CONNECTED" != "1" ]; then
    warn "Cloudflare Tunnel: not started here (systemd is not running)."
    return
  fi
  log "Cloudflare Tunnel is connected (outbound only, no inbound port)."
  [ -n "$PUBLIC_HOSTNAME" ] || return 0
  local status
  status="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "https://${PUBLIC_HOSTNAME}/" || true)"
  case "$status" in
    2??|3??)
      log "  https://${PUBLIC_HOSTNAME} answers HTTP ${status}. Enable MFA (TOTP) for every Home Assistant user."
      ;;
    *)
      warn "https://${PUBLIC_HOSTNAME} answered HTTP ${status:-000}. In Cloudflare Zero Trust, add a Public Hostname ${PUBLIC_HOSTNAME} -> HTTP, localhost:8123 on this tunnel."
      ;;
  esac
}

tailscale_status_value() {
  tailscale status --json 2>/dev/null | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
if sys.argv[1] == "state":
    print(data.get("BackendState", ""))
elif sys.argv[1] == "dns":
    print((data.get("Self") or {}).get("DNSName", "").rstrip("."))
' "$1"
}

remove_secret_file() {
  [ -z "$1" ] || shred -u -- "$1" 2>/dev/null || rm -f -- "$1"
}

# Never print an auth key, even if a tool echoes it back.
redact_tailscale_keys() {
  sed -E 's/tskey-[A-Za-z0-9_-]+/tskey-REDACTED/g'
}

# Logs the node in unless it already is. Never waits for a human longer than TAILSCALE_LOGIN_TIMEOUT:
# re-running the installer finishes a login that was left pending.
tailscale_connect() {
  [ "$TAILSCALE" = "1" ] || return 0
  local hostname_value state="" waited=0
  hostname_value="$(hostname -s)"
  local flags=(--hostname="$hostname_value" --accept-dns=false --accept-routes=false --ssh=false --advertise-exit-node=false)

  while [ "$waited" -lt 30 ]; do
    state="$(tailscale_status_value state || true)"
    [ -z "$state" ] || break
    sleep 1
    waited=$((waited + 1))
  done
  [ -n "$state" ] || die "tailscaled does not answer. See: journalctl -u tailscaled -n 50"

  if [ "$state" = "Running" ]; then
    log "Tailscale is already logged in; not authenticating again."
    if [ -n "$TAILSCALE_AUTHKEY_FILE" ]; then
      warn "Ignoring --tailscale-authkey-file: the node is already logged in. Deleting the key file."
      remove_secret_file "$TAILSCALE_AUTHKEY_FILE"
    fi
    tailscale set "${flags[@]}" --advertise-routes= >/dev/null
    return
  fi

  if [ -n "$TAILSCALE_AUTHKEY_FILE" ]; then
    log "Logging in to Tailscale with the auth key file..."
    local out status=0
    out="$(tailscale up --auth-key="file:${TAILSCALE_AUTHKEY_FILE}" "${flags[@]}" --timeout=60s 2>&1)" || status=$?
    remove_secret_file "$TAILSCALE_AUTHKEY_FILE"
    if [ "$status" -ne 0 ]; then
      printf '%s\n' "$out" | redact_tailscale_keys >&2
      die "tailscale up with the auth key failed (output above). Check that the key is valid, unused (if single-use) and not expired, then re-run."
    fi
    return
  fi

  log "Starting Tailscale login; open the URL below within ${TAILSCALE_LOGIN_TIMEOUT} s..."
  local log_file pid deadline
  log_file="$(mktemp)"
  tailscale up "${flags[@]}" --timeout="${TAILSCALE_LOGIN_TIMEOUT}s" >"$log_file" 2>&1 &
  pid=$!
  deadline=$((SECONDS + TAILSCALE_LOGIN_TIMEOUT + 5))
  while kill -0 "$pid" 2>/dev/null; do
    if [ -z "$TAILSCALE_LOGIN_URL" ]; then
      TAILSCALE_LOGIN_URL="$(grep -Eo 'https://[^[:space:]]+/a/[A-Za-z0-9]+' "$log_file" | head -n 1 || true)"
      if [ -n "$TAILSCALE_LOGIN_URL" ]; then
        printf '\n[motica-install] ==============================================================\n'
        printf '[motica-install]  TAILSCALE LOGIN: open this URL and sign in to the tailnet:\n'
        printf '[motica-install]    %s\n' "$TAILSCALE_LOGIN_URL"
        printf '[motica-install] ==============================================================\n\n'
      fi
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      kill "$pid" 2>/dev/null || true
      break
    fi
    sleep 1
  done
  wait "$pid" 2>/dev/null || true
  rm -f "$log_file"
}

# Last thing printed, so it is the first thing a person sees.
tailscale_report() {
  [ "$TAILSCALE" = "1" ] || return 0
  local state
  state="$(tailscale_status_value state || true)"
  if [ "$state" != "Running" ]; then
    warn "Tailscale is NOT connected yet (state: ${state:-unknown}). The home itself is installed."
    if [ "$state" = "NeedsMachineAuth" ]; then
      warn "Approve this device in the Tailscale admin console, then re-run the same command."
    elif [ -n "$TAILSCALE_LOGIN_URL" ]; then
      warn "Open ${TAILSCALE_LOGIN_URL} and sign in, then re-run the same command to finish (it will not install anything twice)."
    else
      warn "Re-run the same command to get a login URL, or pass --tailscale-authkey-file <file>."
    fi
    return
  fi
  local ip dns target
  ip="$(tailscale ip -4 2>/dev/null | head -n 1 || true)"
  dns="$(tailscale_status_value dns || true)"
  target="${dns:-$ip}"
  log "Tailscale is connected."
  log "  Tailscale IP:    ${ip:-unknown}"
  log "  MagicDNS name:   ${dns:-none (enable MagicDNS in the tailnet to get one)}"
  log "  Home Assistant:  http://${target}:8123"
  log "  SSH:             ssh ${ADMIN_USER}@${target}"
}

# Earlier installers ran the services as "motica": either an account they created themselves or,
# on boxes where "motica" was already the admin login, that sudo account. Detected by who owns the
# data directory; its files under /opt/motica, /var/lib/motica and /etc/motica move to SERVICE_USER.
migrate_legacy_service_user() {
  [ "$LEGACY_SERVICE_USER" != "$SERVICE_USER" ] || return 0
  id -u "$LEGACY_SERVICE_USER" >/dev/null 2>&1 || return 0
  [ -d "$DATA_ROOT" ] || return 0
  [ "$(stat -c %U "$DATA_ROOT")" = "$LEGACY_SERVICE_USER" ] || return 0

  local old_uid old_gid
  old_uid="$(id -u "$LEGACY_SERVICE_USER")"
  old_gid="$(id -g "$LEGACY_SERVICE_USER")"
  warn "Home Assistant and Zigbee2MQTT ran as '$LEGACY_SERVICE_USER' (earlier installer). Moving their files to '$SERVICE_USER'..."

  if systemd_running; then
    local unit
    for unit in motica-homeassistant.service motica-zigbee2mqtt.service; do
      if systemctl is-active --quiet "$unit"; then
        systemctl stop "$unit"
      fi
    done
  fi

  local dirs=()
  local dir
  for dir in "$INSTALL_ROOT" "$DATA_ROOT" "$CONFIG_DIR"; do
    [ ! -d "$dir" ] || dirs+=("$dir")
  done
  find "${dirs[@]}" -uid "$old_uid" -exec chown -h "$SERVICE_USER" {} +
  find "${dirs[@]}" -gid "$old_gid" -exec chgrp -h "$SERVICE_USER" {} +
  RESTART_HA="1"
  RESTART_Z2M="1"

  if is_system_account "$LEGACY_SERVICE_USER"; then
    warn "The old service account '$LEGACY_SERVICE_USER' owns nothing of Motica now. Remove it with: userdel $LEGACY_SERVICE_USER. Then create '$LEGACY_SERVICE_USER' as the admin login (adduser $LEGACY_SERVICE_USER; usermod -aG sudo $LEGACY_SERVICE_USER) if you want the standard name."
  else
    warn "'$LEGACY_SERVICE_USER' stays your admin login and no longer runs the services. An earlier installer added it to the dialout group; remove it with 'gpasswd -d $LEGACY_SERVICE_USER dialout' if it does not need serial ports."
  fi
  log "Service files now belong to '$SERVICE_USER'."
}

ensure_user_and_dirs() {
  if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
    log "Creating system user $SERVICE_USER (no login, no sudo)..."
    useradd --system --no-create-home --home-dir "$DATA_ROOT" --shell /usr/sbin/nologin "$SERVICE_USER"
  fi
  local problems
  problems="$(service_account_problems "$SERVICE_USER")"
  [ -z "$problems" ] || die "Service account '$SERVICE_USER' is not a system account without login:
$problems"
  usermod -aG dialout "$SERVICE_USER"
  migrate_legacy_service_user

  # Root owns the program directories, so the service user cannot repoint the current symlinks.
  install -d -o root -g root -m 0755 "$INSTALL_ROOT" "$INSTALL_ROOT/homeassistant" "$INSTALL_ROOT/zigbee2mqtt" "$INSTALL_ROOT/node"
  install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0750 "$DATA_ROOT"
  install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0750 "$HA_CONFIG_DIR" "$HA_CONFIG_DIR/generated" "$Z2M_DATA_DIR"
  install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0700 "$HA_CONFIG_DIR/.storage"
  install -d -m 0755 "$CONFIG_DIR"
  install -d -o root -g "$SERVICE_USER" -m 0750 "$SECRETS_DIR"
}

# Runs from the service user's home: tools such as uv read config files from the current directory,
# which under sudo is the admin's home.
as_service_user() {
  (cd "$DATA_ROOT" && runuser -u "$SERVICE_USER" -- env HOME="$DATA_ROOT" UV_NO_CONFIG=1 "$@")
}

generate_secret_once() {
  local file="$1"
  if [ ! -s "$file" ]; then
    (umask 027 && openssl rand -hex 24 >"$file")
  fi
  chown root:"$SERVICE_USER" "$file"
  chmod 0640 "$file"
}

configure_mosquitto() {
  local env_file="$SECRETS_DIR/mosquitto.env"
  local new_credentials="0"
  if [ ! -f "$env_file" ]; then
    log "Generating local Mosquitto credentials..."
    new_credentials="1"
    local password
    password="$(openssl rand -hex 16)"
    (
      umask 027
      cat >"$env_file" <<EOF
MQTT_USER=motica
MQTT_PASSWORD=$password
EOF
    )
  fi
  chown root:"$SERVICE_USER" "$env_file"
  chmod 0640 "$env_file"

  # shellcheck disable=SC1090
  . "$env_file"

  if [ ! -f /etc/mosquitto/passwd ]; then
    mosquitto_passwd -b -c /etc/mosquitto/passwd "$MQTT_USER" "$MQTT_PASSWORD"
    RESTART_MOSQUITTO="1"
  elif [ "$new_credentials" = "1" ] || ! grep -q "^${MQTT_USER}:" /etc/mosquitto/passwd; then
    mosquitto_passwd -b /etc/mosquitto/passwd "$MQTT_USER" "$MQTT_PASSWORD"
    RESTART_MOSQUITTO="1"
  fi
  chown root:mosquitto /etc/mosquitto/passwd
  chmod 0640 /etc/mosquitto/passwd

  install -d -m 0755 /etc/mosquitto/conf.d
  write_if_changed /etc/mosquitto/conf.d/motica.conf 0644 root:root <<'EOF'
listener 1883 127.0.0.1
allow_anonymous false
password_file /etc/mosquitto/passwd
EOF
  [ "$LAST_WRITE_CHANGED" = "0" ] || RESTART_MOSQUITTO="1"
}

install_uv() {
  local current=""
  if [ -x /usr/local/bin/uv ]; then
    current="$(/usr/local/bin/uv --version 2>/dev/null | awk '{print $2}')"
  fi
  if [ "$current" = "$PINNED_UV" ]; then
    log "uv ${PINNED_UV} already installed."
    return
  fi

  log "Installing uv ${PINNED_UV} (SHA-256 verified)..."
  local tmp
  tmp="$(mktemp -d)"
  download_verified \
    "https://github.com/astral-sh/uv/releases/download/${PINNED_UV}/uv-x86_64-unknown-linux-gnu.tar.gz" \
    "$tmp/uv.tar.gz" "$PINNED_UV_SHA256"
  tar -xzf "$tmp/uv.tar.gz" --no-same-owner -C "$tmp"
  install -m 0755 "$tmp/uv-x86_64-unknown-linux-gnu/uv" "$tmp/uv-x86_64-unknown-linux-gnu/uvx" /usr/local/bin/
  rm -rf "$tmp"
  [ "$(/usr/local/bin/uv --version | awk '{print $2}')" = "$PINNED_UV" ] || die "uv reports an unexpected version after install."
}

update_symlink() {
  local target="$1" link="$2"
  if [ "$(readlink "$link" 2>/dev/null || true)" = "$target" ]; then
    LAST_WRITE_CHANGED="0"
    return
  fi
  ln -sfn "$target" "$link"
  LAST_WRITE_CHANGED="1"
}

# configuration.yaml. "legacy" is what earlier installers wrote: core settings inline. "current"
# includes them from motica_core.yaml, which the installer rewrites on every run (external_url
# cannot live in a package, so core settings need their own file).
homeassistant_configuration() {
  cat <<'EOF'
# Explicit core integrations (avoids go2rtc binary error from default_config in Core venv).
EOF
  if [ "$1" = "legacy" ]; then
    printf 'homeassistant:\n  packages: !include_dir_named generated\n'
  else
    printf 'homeassistant: !include motica_core.yaml\n'
  fi
  cat <<'EOF'

frontend:
history:
logbook:
energy:
mobile_app:
sun:
webhook:
zeroconf:
dhcp:
ssdp:
usb:
my:
homeassistant_alerts:

automation: !include automations.yaml
script: !include scripts.yaml
scene: !include scenes.yaml
EOF
}

# Core settings (the packages folder, external_url) live in motica_core.yaml, rewritten on every run.
# A configuration.yaml from an earlier installer is moved to that layout only when external_url is
# needed, and only if nobody edited it; otherwise it is left exactly as it is.
configure_homeassistant_core() {
  local ha_cfg="$1" owner="$SERVICE_USER:$SERVICE_USER"
  if ! grep -qx 'homeassistant: !include motica_core.yaml' "$ha_cfg"; then
    [ -n "$PUBLIC_HOSTNAME" ] || return 0
    if cmp -s <(homeassistant_configuration legacy) "$ha_cfg"; then
      log "Moving Home Assistant's core settings to motica_core.yaml (needed for external_url)..."
      cp -p "$ha_cfg" "$ha_cfg.before-motica-core"
      write_if_changed "$ha_cfg" 0644 "$owner" < <(homeassistant_configuration current)
      RESTART_HA="1"
    else
      warn "$ha_cfg has local changes, so external_url https://$PUBLIC_HOSTNAME was not set. Replace its 'homeassistant:' block with 'homeassistant: !include motica_core.yaml' and re-run."
      return 0
    fi
  fi

  local external_line=""
  [ -z "$PUBLIC_HOSTNAME" ] || external_line="$(printf 'external_url: "https://%s"' "$PUBLIC_HOSTNAME")"
  write_if_changed "$HA_CONFIG_DIR/motica_core.yaml" 0640 "$owner" <<EOF
# Managed by Motica install-home.sh; local changes are overwritten.
packages: !include_dir_named generated
${external_line}
EOF
  [ "$LAST_WRITE_CHANGED" = "0" ] || RESTART_HA="1"
}

# Home Assistant behind the Cloudflare Tunnel: trust only the local cloudflared connection for
# X-Forwarded-For (so ban and login logs show the real client) and ban IPs after repeated failed
# logins. Untouched on boxes without the tunnel.
configure_homeassistant_remote() {
  [ "$CLOUDFLARE" = "1" ] || return 0
  write_if_changed "$HA_CONFIG_DIR/generated/motica_remote.yaml" 0640 "$SERVICE_USER:$SERVICE_USER" <<'EOF'
# Managed by Motica install-home.sh; local changes are overwritten.
http:
  use_x_forwarded_for: true
  trusted_proxies:
    - 127.0.0.1
    - "::1"
  ip_ban_enabled: true
  login_attempts_threshold: 5
EOF
  [ "$LAST_WRITE_CHANGED" = "0" ] || RESTART_HA="1"
}

check_homeassistant_config() {
  local hass="$1"
  log "Checking Home Assistant configuration..."
  local out
  if ! out="$(as_service_user "$hass" --script check_config -c "$HA_CONFIG_DIR" 2>&1)"; then
    printf '%s\n' "$out" | tail -n 40 >&2
    die "Home Assistant configuration check failed for $HA_CONFIG_DIR (output above). Fix the configuration and re-run the installer; nothing was started."
  fi
}

install_homeassistant() {
  local ha_dir="$INSTALL_ROOT/homeassistant/$PINNED_HA"
  local current_link="$INSTALL_ROOT/homeassistant/current"

  if [ ! -x "$ha_dir/venv/bin/hass" ]; then
    log "Installing Home Assistant Core ${PINNED_HA} with Python ${PINNED_PYTHON}..."
    install -d -o "$SERVICE_USER" -g "$SERVICE_USER" "$ha_dir"
    as_service_user uv venv --quiet --python "$PINNED_PYTHON" "$ha_dir/venv"
    as_service_user uv pip install --quiet --python "$ha_dir/venv/bin/python" "homeassistant==${PINNED_HA}"
  else
    log "Home Assistant Core ${PINNED_HA} already installed."
  fi

  # Home Assistant installs integration requirements on first use; MQTT must work without Internet.
  local mqtt_requirements
  mqtt_requirements="$(as_service_user "$ha_dir/venv/bin/python" -c '
import json, pathlib, homeassistant.components as c
print(" ".join(json.loads((pathlib.Path(c.__path__[0]) / "mqtt" / "manifest.json").read_text())["requirements"]))
')"
  # shellcheck disable=SC2086
  as_service_user uv pip install --quiet --python "$ha_dir/venv/bin/python" $mqtt_requirements

  update_symlink "$ha_dir" "$current_link"
  [ "$LAST_WRITE_CHANGED" = "0" ] || RESTART_HA="1"
  log "Home Assistant version: $(as_service_user "$current_link/venv/bin/hass" --version)"

  local f
  for f in automations.yaml scripts.yaml scenes.yaml; do
    if [ ! -f "$HA_CONFIG_DIR/$f" ]; then
      printf '[]\n' >"$HA_CONFIG_DIR/$f"
      chown "$SERVICE_USER":"$SERVICE_USER" "$HA_CONFIG_DIR/$f"
    fi
  done

  local ha_cfg="$HA_CONFIG_DIR/configuration.yaml"
  if [ ! -f "$ha_cfg" ]; then
    log "Writing initial Home Assistant configuration..."
    homeassistant_configuration current >"$ha_cfg"
    chown "$SERVICE_USER":"$SERVICE_USER" "$ha_cfg"
  fi
  configure_homeassistant_core "$ha_cfg"
  configure_homeassistant_remote

  check_homeassistant_config "$current_link/venv/bin/hass"
}

# The MQTT integration can only be set up through a config entry (there is no YAML for the broker),
# so the installer writes that entry into Home Assistant's storage while Home Assistant is stopped.
configure_homeassistant_mqtt() {
  local storage="$HA_CONFIG_DIR/.storage/core.config_entries"
  local python="$INSTALL_ROOT/homeassistant/current/venv/bin/python"
  # shellcheck disable=SC1091
  . "$SECRETS_DIR/mosquitto.env"

  local script
  script="$(cat <<'PY'
import datetime, json, os, sys, tempfile, uuid

# Field layout of config entry storage version 1.5 (Home Assistant 2024.12 and later).
SUPPORTED_MINOR = 5
mode, path = sys.argv[1], sys.argv[2]
desired = {
    "broker": "127.0.0.1",
    "port": 1883,
    "username": os.environ["MQTT_USER"],
    "password": os.environ["MQTT_PASSWORD"],
    "protocol": "5",
}

if os.path.exists(path):
    with open(path, encoding="utf-8") as f:
        store = json.load(f)
    if store.get("version") != 1 or store.get("minor_version", 1) > SUPPORTED_MINOR:
        sys.exit(
            f"{path} uses config entry storage {store.get('version')}.{store.get('minor_version')}; "
            f"this installer writes 1.{SUPPORTED_MINOR}. Update configure_homeassistant_mqtt."
        )
else:
    store = {"version": 1, "minor_version": SUPPORTED_MINOR, "key": "core.config_entries", "data": {"entries": []}}

now = datetime.datetime.now(datetime.timezone.utc).isoformat()
entries = store["data"]["entries"]
existing = [e for e in entries if e.get("domain") == "mqtt"]
if existing:
    entry = existing[0]
    if all(entry["data"].get(k) == v for k, v in desired.items()):
        sys.exit(0)
    if mode == "check":
        sys.exit(10)
    entry["data"].update(desired)
    entry["modified_at"] = now
else:
    if mode == "check":
        sys.exit(10)
    entries.append({
        "created_at": now,
        "data": desired,
        "disabled_by": None,
        "discovery_keys": {},
        "domain": "mqtt",
        "entry_id": uuid.uuid4().hex,
        "minor_version": 1,
        "modified_at": now,
        "options": {},
        "pref_disable_new_entities": False,
        "pref_disable_polling": False,
        "source": "user",
        "subentries": [],
        "title": "Mosquitto",
        "unique_id": None,
        "version": 2,
    })

fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".core.config_entries.")
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(store, f, indent=2)
os.chmod(tmp, 0o600)
os.replace(tmp, path)
PY
)"

  local rc=0
  as_service_user env MQTT_USER="$MQTT_USER" MQTT_PASSWORD="$MQTT_PASSWORD" \
    "$python" -c "$script" check "$storage" || rc=$?
  case "$rc" in
    0)
      log "Home Assistant is already connected to the local Mosquitto broker."
      return
      ;;
    10) ;;
    *) die "Could not read Home Assistant config entries in $storage (see message above)." ;;
  esac

  if systemd_running && systemctl is-active --quiet motica-homeassistant.service; then
    log "Stopping Home Assistant to update its MQTT config entry..."
    systemctl stop motica-homeassistant.service
  fi
  log "Connecting Home Assistant to the local Mosquitto broker (MQTT config entry)..."
  as_service_user env MQTT_USER="$MQTT_USER" MQTT_PASSWORD="$MQTT_PASSWORD" \
    "$python" -c "$script" apply "$storage"
  RESTART_HA="1"
}

install_nodejs() {
  local node_dir="$INSTALL_ROOT/node/$PINNED_NODE"
  local current_link="$INSTALL_ROOT/node/current"

  if [ ! -x "$node_dir/bin/node" ]; then
    log "Installing Node.js ${PINNED_NODE} (SHA-256 verified)..."
    local tmp
    tmp="$(mktemp -d)"
    download_verified \
      "https://nodejs.org/dist/v${PINNED_NODE}/node-v${PINNED_NODE}-linux-x64.tar.xz" \
      "$tmp/node.tar.xz" "$PINNED_NODE_SHA256"
    rm -rf "$node_dir"
    install -d "$node_dir"
    tar -xJf "$tmp/node.tar.xz" --no-same-owner --strip-components=1 -C "$node_dir"
    rm -rf "$tmp"
  else
    log "Node.js ${PINNED_NODE} already installed."
  fi

  update_symlink "$node_dir" "$current_link"
  [ "$LAST_WRITE_CHANGED" = "0" ] || RESTART_Z2M="1"

  local pnpm_version=""
  if [ -x "$node_dir/bin/pnpm" ]; then
    pnpm_version="$(PATH="$node_dir/bin:$PATH" "$node_dir/bin/pnpm" --version 2>/dev/null || true)"
  fi
  if [ "$pnpm_version" != "$PINNED_PNPM" ]; then
    log "Installing pnpm ${PINNED_PNPM} (SHA-256 verified)..."
    local tmp
    tmp="$(mktemp -d)"
    download_verified "https://registry.npmjs.org/pnpm/-/pnpm-${PINNED_PNPM}.tgz" "$tmp/pnpm.tgz" "$PINNED_PNPM_SHA256"
    PATH="$node_dir/bin:$PATH" "$node_dir/bin/npm" install --global --offline --no-audit --no-fund --no-update-notifier \
      --prefix "$node_dir" "$tmp/pnpm.tgz" >/dev/null
    rm -rf "$tmp"
  fi
  # The Node.js tarball carries UID 1000, the first human account (often the admin): root owns it.
  chown -hR root:root "$INSTALL_ROOT/node"
  chmod -R a+rX "$node_dir"
  log "Node.js $("$current_link/bin/node" --version), pnpm $(PATH="$current_link/bin:$PATH" "$current_link/bin/pnpm" --version)"
}

install_zigbee2mqtt() {
  local z2m_dir="$INSTALL_ROOT/zigbee2mqtt/$PINNED_Z2M"
  local current_link="$INSTALL_ROOT/zigbee2mqtt/current"
  local node_bin="$INSTALL_ROOT/node/current/bin"

  # The build writes dist/.hash as its last step, so a half-finished build is redone.
  if [ ! -f "$z2m_dir/dist/.hash" ]; then
    log "Installing Zigbee2MQTT ${PINNED_Z2M}..."
    rm -rf "$z2m_dir"
    install -d -o "$SERVICE_USER" -g "$SERVICE_USER" "$z2m_dir"
    as_service_user git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$PINNED_Z2M" \
      https://github.com/Koenkk/zigbee2mqtt.git "$z2m_dir"
    local commit
    commit="$(as_service_user git -C "$z2m_dir" rev-parse HEAD)"
    if [ "$commit" != "$PINNED_Z2M_COMMIT" ]; then
      rm -rf "$z2m_dir"
      die "Zigbee2MQTT tag ${PINNED_Z2M} points to ${commit}, expected ${PINNED_Z2M_COMMIT} (versions.yml). Refusing to build it."
    fi
    # pnpm would silently download the version named in packageManager if it differs from ours.
    local package_manager
    package_manager="$("$node_bin/node" -p 'require(process.argv[1]).packageManager || ""' "$z2m_dir/package.json")"
    if [ -n "$package_manager" ] && [ "${package_manager%%+*}" != "pnpm@${PINNED_PNPM}" ]; then
      rm -rf "$z2m_dir"
      die "Zigbee2MQTT ${PINNED_Z2M} expects ${package_manager}, but versions.yml pins pnpm ${PINNED_PNPM}. Update pnpm and pnpm_sha256."
    fi
    # --frozen-lockfile makes pnpm verify every package against the integrity hashes in the lockfile.
    as_service_user env PATH="$node_bin:/usr/local/bin:/usr/bin:/bin" bash -c "cd '$z2m_dir' && pnpm install --frozen-lockfile && pnpm run build"
    [ -f "$z2m_dir/dist/.hash" ] || die "Zigbee2MQTT build did not finish (no dist/.hash)."
  else
    log "Zigbee2MQTT ${PINNED_Z2M} already installed."
  fi

  update_symlink "$z2m_dir" "$current_link"
  [ "$LAST_WRITE_CHANGED" = "0" ] || RESTART_Z2M="1"
}

configure_zigbee2mqtt() {
  # shellcheck disable=SC1091
  . "$SECRETS_DIR/mosquitto.env"
  generate_secret_once "$Z2M_FRONTEND_TOKEN_FILE"

  local z2m_cfg="$Z2M_DATA_DIR/configuration.yaml"
  if [ ! -f "$z2m_cfg" ]; then
    log "Writing initial Zigbee2MQTT configuration (channel ${ZIGBEE_CHANNEL})..."
    # Zigbee2MQTT owns this file from now on (it writes the generated network keys and devices into
    # it). Installer-owned settings go in $Z2M_ENV_FILE, which Zigbee2MQTT applies on every start.
    cat >"$z2m_cfg" <<EOF
version: 5
mqtt:
  base_topic: zigbee2mqtt
homeassistant:
  enabled: true
advanced:
  channel: ${ZIGBEE_CHANNEL}
  pan_id: GENERATE
  ext_pan_id: GENERATE
  network_key: GENERATE
EOF
    chown "$SERVICE_USER":"$SERVICE_USER" "$z2m_cfg"
    chmod 0640 "$z2m_cfg"
  elif [ "$ZIGBEE_CHANNEL_SET" = "1" ] && ! grep -Eq "^[[:space:]]+channel:[[:space:]]*${ZIGBEE_CHANNEL}[[:space:]]*$" "$z2m_cfg"; then
    warn "Ignoring --zigbee-channel ${ZIGBEE_CHANNEL}: the Zigbee network already exists. Changing its channel requires re-pairing every device."
  fi

  write_if_changed "$COORDINATOR_FILE" 0644 root:root <<EOF
# Managed by Motica install-home.sh. Zigbee coordinator of this home; change it with --zigbee-port.
ZIGBEE_PORT=${ZIGBEE_PORT}
ZIGBEE_ADAPTER=${ZIGBEE_ADAPTER}
EOF

  # The frontend can pair devices and change the network: it only listens on localhost and asks for a
  # token. Reach it through an SSH tunnel (see README).
  write_if_changed "$Z2M_ENV_FILE" 0600 root:root <<EOF
# Managed by Motica install-home.sh; local changes are overwritten.
ZIGBEE2MQTT_CONFIG_MQTT_SERVER=mqtt://127.0.0.1:1883
ZIGBEE2MQTT_CONFIG_MQTT_USER=${MQTT_USER}
ZIGBEE2MQTT_CONFIG_MQTT_PASSWORD=${MQTT_PASSWORD}
ZIGBEE2MQTT_CONFIG_SERIAL_PORT=${ZIGBEE_PORT}
ZIGBEE2MQTT_CONFIG_SERIAL_ADAPTER=${ZIGBEE_ADAPTER}
ZIGBEE2MQTT_CONFIG_HOMEASSISTANT_ENABLED=true
ZIGBEE2MQTT_CONFIG_FRONTEND_ENABLED=true
ZIGBEE2MQTT_CONFIG_FRONTEND_HOST=127.0.0.1
ZIGBEE2MQTT_CONFIG_FRONTEND_PORT=8080
ZIGBEE2MQTT_CONFIG_FRONTEND_AUTH_TOKEN=$(cat "$Z2M_FRONTEND_TOKEN_FILE")
ZIGBEE2MQTT_CONFIG_ADVANCED_LOG_OUTPUT='["console"]'
EOF
  [ "$LAST_WRITE_CHANGED" = "0" ] || RESTART_Z2M="1"

  if [ "$ZIGBEE_KIND" != "none" ]; then
    check_coordinator_reachable
  fi
}

install_systemd_units() {
  log "Writing systemd units..."
  # Restart delays grow from 5 s to 5 min and never stop: a coordinator that is off, unplugged or
  # still booting after a power cut must be picked up again without anyone touching the home.
  write_if_changed /etc/systemd/system/motica-zigbee2mqtt.service 0644 root:root <<EOF
[Unit]
Description=Motica Zigbee2MQTT
After=network-online.target mosquitto.service
Wants=network-online.target mosquitto.service
StartLimitIntervalSec=0

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${INSTALL_ROOT}/zigbee2mqtt/current
Environment=NODE_ENV=production
Environment=ZIGBEE2MQTT_DATA=${Z2M_DATA_DIR}
Environment=Z2M_ONBOARD_NO_SERVER=1
EnvironmentFile=${Z2M_ENV_FILE}
ExecStart=${INSTALL_ROOT}/node/current/bin/node ${INSTALL_ROOT}/zigbee2mqtt/current/index.js
Restart=always
RestartSec=5s
RestartSteps=6
RestartMaxDelaySec=5min

[Install]
WantedBy=multi-user.target
EOF
  [ "$LAST_WRITE_CHANGED" = "0" ] || RESTART_Z2M="1"

  write_if_changed /etc/systemd/system/motica-homeassistant.service 0644 root:root <<EOF
[Unit]
Description=Motica Home Assistant Core
After=network-online.target mosquitto.service
Wants=network-online.target mosquitto.service
StartLimitIntervalSec=0

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${HA_CONFIG_DIR}
Environment=HOME=${DATA_ROOT}
ExecStart=${INSTALL_ROOT}/homeassistant/current/venv/bin/hass -c ${HA_CONFIG_DIR}
# DHCP discovery of devices on the LAN listens on a raw socket.
AmbientCapabilities=CAP_NET_RAW
Restart=always
RestartSec=5s
RestartSteps=6
RestartMaxDelaySec=5min

[Install]
WantedBy=multi-user.target
EOF
  [ "$LAST_WRITE_CHANGED" = "0" ] || RESTART_HA="1"
}

systemd_running() {
  [ -d /run/systemd/system ]
}

start_service() {
  local unit="$1" restart="$2"
  systemctl enable --quiet "$unit"
  if [ "$restart" = "1" ]; then
    systemctl restart "$unit"
  else
    systemctl start "$unit"
  fi
}

wait_for_homeassistant() {
  log "Waiting for Home Assistant on :8123..."
  local deadline=$((SECONDS + 180))
  local status="000"
  while [ "$SECONDS" -lt "$deadline" ]; do
    status="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8123/ || true)"
    if [ "$status" = "200" ] || [ "$status" = "302" ]; then
      log "Home Assistant answers HTTP ${status}."
      return
    fi
    sleep 3
  done
  die "Home Assistant did not answer on :8123 within 180 s (last HTTP status $status). See: journalctl -u motica-homeassistant -n 100"
}

wait_for_zigbee2mqtt() {
  log "Waiting for Zigbee2MQTT to reach the coordinator and Mosquitto..."
  # shellcheck disable=SC1091
  . "$SECRETS_DIR/mosquitto.env"
  local deadline=$((SECONDS + 120))
  local state=""
  while [ "$SECONDS" -lt "$deadline" ]; do
    state="$(mosquitto_sub -h 127.0.0.1 -p 1883 -u "$MQTT_USER" -P "$MQTT_PASSWORD" \
      -t zigbee2mqtt/bridge/state -C 1 -W 5 2>/dev/null || true)"
    case "$state" in
      *online*)
        log "Zigbee2MQTT is online."
        return
        ;;
    esac
    sleep 2
  done
  die "Zigbee2MQTT did not come online within 120 s with coordinator ${ZIGBEE_PORT}. Check that the coordinator is powered and reachable, then see: journalctl -u motica-zigbee2mqtt -n 100"
}

start_and_verify_services() {
  if ! systemd_running; then
    log "systemd is not PID 1; skipping systemctl enable/start (units were written)."
    return
  fi

  log "Reloading systemd and starting services..."
  systemctl daemon-reload
  start_service mosquitto.service "$RESTART_MOSQUITTO"
  systemctl is-active --quiet mosquitto.service || die "mosquitto.service is not active. See: journalctl -u mosquitto -n 50"

  start_service motica-homeassistant.service "$RESTART_HA"

  if [ "$ZIGBEE_KIND" != "none" ]; then
    start_service motica-zigbee2mqtt.service "$RESTART_Z2M"
  elif systemctl is-enabled --quiet motica-zigbee2mqtt.service 2>/dev/null \
    || systemctl is-active --quiet motica-zigbee2mqtt.service; then
    systemctl disable --now --quiet motica-zigbee2mqtt.service
  fi

  wait_for_homeassistant
  if [ "$ZIGBEE_KIND" != "none" ]; then
    wait_for_zigbee2mqtt
  else
    warn "Zigbee2MQTT is not running: no coordinator configured. Re-run with --zigbee-port tcp://<ip>:6638 or /dev/serial/by-id/<id>."
  fi
  log "All enabled services are active."
}

main() {
  parse_args "$@"
  load_versions
  check_host
  resolve_zigbee_settings
  resolve_remote_access_settings
  check_service_user
  check_admin_access
  install_base_packages
  configure_system_limits
  configure_ssh
  configure_firewall
  ensure_user_and_dirs
  write_remote_access_state
  install_tailscale
  install_cloudflared
  configure_mosquitto
  install_uv
  install_homeassistant
  configure_homeassistant_mqtt
  install_nodejs
  install_zigbee2mqtt
  configure_zigbee2mqtt
  install_systemd_units
  start_and_verify_services
  start_cloudflared
  tailscale_connect
  log "Phase 1 home installation complete."
  cloudflare_report
  tailscale_report
}

# Sourcing the file (tests) loads the functions without installing anything.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
