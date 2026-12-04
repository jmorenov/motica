#!/usr/bin/env bash
# Idempotent Phase 1 installer for a Motica home server on Debian 13 (without Docker).
# Installs and configures:
#   - Base system dependencies, security updates, and journald limits
#   - Mosquitto MQTT broker with generated per-home credentials
#   - Node.js and Zigbee2MQTT (versioned directory + current symlink)
#   - Python (via uv) and Home Assistant Core (versioned directory + current symlink)
#   - systemd service units for all components

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_VERSIONS_FILE="$(cd "$SCRIPT_DIR/.." && pwd)/versions.yml"

VERSIONS_FILE="$DEFAULT_VERSIONS_FILE"
ZIGBEE_PORT=""
ZIGBEE_ADAPTER="ember"
ZIGBEE_CHANNEL="20"
SERVICE_USER="motica"
INSTALL_ROOT="/opt/motica"
DATA_ROOT="/var/lib/motica"
SECRETS_DIR="/etc/motica/secrets"

usage() {
  cat <<'EOF'
Usage: install-home.sh [options]

Options:
  --versions <path>        Path to versions.yml (default: ../versions.yml)
  --zigbee-port <port>     Coordinator port (e.g. tcp://192.168.1.50:6638 or /dev/serial/by-id/...)
  --zigbee-adapter <name>  Zigbee2MQTT adapter driver (default: ember)
  --zigbee-channel <num>   Zigbee radio channel: 11, 15, 20, or 25 (default: 20)
  -h, --help               Show this help
EOF
}

log() {
  printf '[motica-install] %s\n' "$*"
}

die() {
  printf '[motica-install] ERROR: %s\n' "$*" >&2
  exit 1
}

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

read_version() {
  local key="$1"
  local value
  value="$(awk -F: -v k="$key" '
    $1 ~ "^[[:space:]]*" k "[[:space:]]*$" {
      sub(/^[^:]*:[[:space:]]*/, "", $0)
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
  PINNED_HA="$(read_version homeassistant)"
  PINNED_NODE="$(read_version nodejs)"
  PINNED_Z2M="$(read_version zigbee2mqtt)"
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
    mosquitto \
    mosquitto-clients \
    unattended-upgrades \
    libsystemd-dev >/dev/null
}

configure_system_limits() {
  log "Configuring unattended security upgrades and journald limits..."
  cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

  install -d -m 0755 /etc/systemd/journald.conf.d
  cat >/etc/systemd/journald.conf.d/motica.conf <<'EOF'
[Journal]
SystemMaxUse=256M
MaxRetentionSec=14day
EOF
}

ensure_user_and_dirs() {
  if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
    log "Creating system user $SERVICE_USER..."
    useradd --system --create-home --home-dir "$DATA_ROOT" --shell /usr/sbin/nologin "$SERVICE_USER"
  fi
  usermod -aG dialout "$SERVICE_USER"

  install -d -m 0755 "$INSTALL_ROOT" "$INSTALL_ROOT/homeassistant" "$INSTALL_ROOT/zigbee2mqtt" "$INSTALL_ROOT/node"
  install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0750 "$DATA_ROOT"
  install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0750 "$DATA_ROOT/homeassistant" "$DATA_ROOT/homeassistant/generated" "$DATA_ROOT/zigbee2mqtt"
  install -d -o root -g "$SERVICE_USER" -m 0750 "$SECRETS_DIR"
}

as_service_user() {
  runuser -u "$SERVICE_USER" -- env HOME="$DATA_ROOT" "$@"
}

configure_mosquitto() {
  local env_file="$SECRETS_DIR/mosquitto.env"
  if [ ! -f "$env_file" ]; then
    log "Generating local Mosquitto credentials..."
    local password
    password="$(openssl rand -hex 16)"
    (
      umask 027
      cat >"$env_file" <<EOF
MQTT_USER=motica
MQTT_PASSWORD=$password
EOF
    )
    chown root:"$SERVICE_USER" "$env_file"
    chmod 0640 "$env_file"
  fi

  # shellcheck disable=SC1090
  . "$env_file"

  if [ ! -f /etc/mosquitto/passwd ]; then
    mosquitto_passwd -b -c /etc/mosquitto/passwd "$MQTT_USER" "$MQTT_PASSWORD"
  else
    mosquitto_passwd -b /etc/mosquitto/passwd "$MQTT_USER" "$MQTT_PASSWORD"
  fi
  chown root:mosquitto /etc/mosquitto/passwd
  chmod 0640 /etc/mosquitto/passwd

  install -d -m 0755 /etc/mosquitto/conf.d
  cat >/etc/mosquitto/conf.d/motica.conf <<'EOF'
listener 1883 127.0.0.1
allow_anonymous false
password_file /etc/mosquitto/passwd
EOF
}

install_uv() {
  if command -v uv >/dev/null 2>&1; then
    return
  fi
  log "Installing uv..."
  curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh >/dev/null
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

  ln -sfn "$ha_dir" "$current_link"
  log "Home Assistant version: $("$current_link/venv/bin/hass" --version)"

  local ha_cfg="$DATA_ROOT/homeassistant/configuration.yaml"
  local f
  for f in automations.yaml scripts.yaml scenes.yaml; do
    if [ ! -f "$DATA_ROOT/homeassistant/$f" ]; then
      printf '[]\n' >"$DATA_ROOT/homeassistant/$f"
      chown "$SERVICE_USER":"$SERVICE_USER" "$DATA_ROOT/homeassistant/$f"
    fi
  done

  if [ ! -f "$ha_cfg" ]; then
    log "Writing initial Home Assistant configuration..."
    cat >"$ha_cfg" <<'EOF'
# Explicit core integrations (avoids go2rtc binary error from default_config in Core venv).
homeassistant:
  packages: !include_dir_named generated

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
    chown "$SERVICE_USER":"$SERVICE_USER" "$ha_cfg"
  fi

  log "Checking Home Assistant configuration..."
  as_service_user "$current_link/venv/bin/hass" --script check_config -c "$DATA_ROOT/homeassistant" >/dev/null
}

install_nodejs() {
  local node_dir="$INSTALL_ROOT/node/$PINNED_NODE"
  local current_link="$INSTALL_ROOT/node/current"

  if [ ! -x "$node_dir/bin/node" ]; then
    log "Installing Node.js ${PINNED_NODE}..."
    local tmp_tar
    tmp_tar="$(mktemp /tmp/node.XXXXXX.tar.xz)"
    curl -fsSL "https://nodejs.org/dist/v${PINNED_NODE}/node-v${PINNED_NODE}-linux-x64.tar.xz" -o "$tmp_tar"
    install -d "$node_dir"
    tar -xJf "$tmp_tar" --strip-components=1 -C "$node_dir"
    rm -f "$tmp_tar"
  else
    log "Node.js ${PINNED_NODE} already installed."
  fi

  ln -sfn "$node_dir" "$current_link"
  if [ ! -x "$node_dir/bin/pnpm" ]; then
    log "Installing pnpm in Node.js ${PINNED_NODE}..."
    PATH="$node_dir/bin:$PATH" "$node_dir/bin/npm" install -g --prefix "$node_dir" pnpm >/dev/null
  fi
  chmod -R a+rX "$node_dir"
  log "Node.js $("$current_link/bin/node" --version), pnpm $(PATH="$current_link/bin:$PATH" "$current_link/bin/pnpm" --version)"
}

install_zigbee2mqtt() {
  local z2m_dir="$INSTALL_ROOT/zigbee2mqtt/$PINNED_Z2M"
  local current_link="$INSTALL_ROOT/zigbee2mqtt/current"
  local node_bin="$INSTALL_ROOT/node/current/bin"

  if [ ! -f "$z2m_dir/dist/index.js" ] && [ ! -f "$z2m_dir/index.js" ]; then
    log "Installing Zigbee2MQTT ${PINNED_Z2M}..."
    rm -rf "$z2m_dir"
    install -d -o "$SERVICE_USER" -g "$SERVICE_USER" "$z2m_dir"
    as_service_user git clone --depth 1 --branch "$PINNED_Z2M" https://github.com/Koenkk/zigbee2mqtt.git "$z2m_dir"
    as_service_user env PATH="$node_bin:/usr/local/bin:/usr/bin:/bin" bash -c "cd '$z2m_dir' && pnpm install --frozen-lockfile && pnpm run build"
  else
    log "Zigbee2MQTT ${PINNED_Z2M} already installed."
  fi

  ln -sfn "$z2m_dir" "$current_link"

  local z2m_cfg="$DATA_ROOT/zigbee2mqtt/configuration.yaml"
  if [ ! -f "$z2m_cfg" ]; then
    log "Writing initial Zigbee2MQTT configuration..."
    # shellcheck disable=SC1090
    . "$SECRETS_DIR/mosquitto.env"
    local port_value="${ZIGBEE_PORT:-/dev/ttyUSB0}"
    cat >"$z2m_cfg" <<EOF
version: 4
homeassistant:
  enabled: true
mqtt:
  base_topic: zigbee2mqtt
  server: mqtt://127.0.0.1:1883
  user: ${MQTT_USER}
  password: ${MQTT_PASSWORD}
serial:
  port: ${port_value}
  adapter: ${ZIGBEE_ADAPTER}
frontend:
  enabled: true
  port: 8080
advanced:
  channel: ${ZIGBEE_CHANNEL}
  pan_id: GENERATE
  ext_pan_id: GENERATE
  network_key: GENERATE
EOF
    chown "$SERVICE_USER":"$SERVICE_USER" "$z2m_cfg"
    chmod 0640 "$z2m_cfg"
  fi
}

install_systemd_units() {
  log "Writing systemd units..."
  cat >/etc/systemd/system/motica-zigbee2mqtt.service <<EOF
[Unit]
Description=Motica Zigbee2MQTT
After=network-online.target mosquitto.service
Wants=network-online.target mosquitto.service

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${INSTALL_ROOT}/zigbee2mqtt/current
Environment=NODE_ENV=production
Environment=ZIGBEE2MQTT_DATA=${DATA_ROOT}/zigbee2mqtt
ExecStart=${INSTALL_ROOT}/node/current/bin/node ${INSTALL_ROOT}/zigbee2mqtt/current/index.js
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

  cat >/etc/systemd/system/motica-homeassistant.service <<EOF
[Unit]
Description=Motica Home Assistant Core
After=network-online.target mosquitto.service
Wants=network-online.target mosquitto.service

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${DATA_ROOT}/homeassistant
Environment=HOME=${DATA_ROOT}
ExecStart=${INSTALL_ROOT}/homeassistant/current/venv/bin/hass -c ${DATA_ROOT}/homeassistant
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
}

systemd_running() {
  [ -d /run/systemd/system ]
}

start_and_verify_services() {
  if ! systemd_running; then
    log "systemd is not PID 1; skipping systemctl enable/start (units were written)."
    return
  fi

  log "Reloading systemd and starting services..."
  systemctl daemon-reload
  systemctl enable --now mosquitto.service
  systemctl enable --now motica-homeassistant.service

  if [ -n "$ZIGBEE_PORT" ]; then
    systemctl enable --now motica-zigbee2mqtt.service
  else
    systemctl enable motica-zigbee2mqtt.service
    log "No --zigbee-port specified; enabled motica-zigbee2mqtt.service without waiting for a coordinator."
  fi

  log "Waiting for Home Assistant on :8123..."
  local deadline=$((SECONDS + 180))
  local status="000"
  while [ "$SECONDS" -lt "$deadline" ]; do
    status="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8123/ || true)"
    if [ "$status" = "200" ] || [ "$status" = "302" ]; then
      break
    fi
    sleep 3
  done
  [ "$status" = "200" ] || [ "$status" = "302" ] || die "Home Assistant did not answer on :8123 (HTTP $status)"

  systemctl is-active --quiet mosquitto.service || die "mosquitto.service is not active"
  if [ -n "$ZIGBEE_PORT" ]; then
    sleep 3
    systemctl is-active --quiet motica-zigbee2mqtt.service || die "motica-zigbee2mqtt.service is not active"
  fi
  log "All enabled services are active and Home Assistant answers HTTP ${status}."
}

main() {
  parse_args "$@"
  load_versions
  check_host
  install_base_packages
  configure_system_limits
  ensure_user_and_dirs
  configure_mosquitto
  install_uv
  install_homeassistant
  install_nodejs
  install_zigbee2mqtt
  install_systemd_units
  start_and_verify_services
  log "Phase 1 home installation complete."
}

main "$@"
