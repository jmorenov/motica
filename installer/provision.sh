#!/usr/bin/env bash
# Workshop provisioning entrypoint.
# Uploads versions.yml and installer/ over a single SSH connection and runs install-home.sh
# on the target Debian 13 mini PC.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

TARGET_HOST=""
SSH_USER="root"
SSH_PORT="22"
ZIGBEE_PORT=""
ZIGBEE_ADAPTER="ember"
ZIGBEE_CHANNEL="20"

usage() {
  cat <<'EOF'
Usage: provision.sh --host <ip-or-hostname> [options]

Options:
  --host <host>            Target mini PC IP or SSH hostname (required)
  --user <user>            SSH user on target (default: root; uses sudo if non-root)
  --ssh-port <port>        SSH port (default: 22)
  --zigbee-port <port>     Coordinator port (e.g. tcp://192.168.1.50:6638 or /dev/serial/by-id/...)
  --zigbee-adapter <name>  Zigbee2MQTT adapter driver (default: ember)
  --zigbee-channel <num>   Zigbee radio channel: 11, 15, 20, or 25 (default: 20)
  -h, --help               Show this help
EOF
}

die() {
  printf '[motica-provision] ERROR: %s\n' "$*" >&2
  exit 1
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --host)
      [ "$#" -ge 2 ] || die "--host requires a value"
      TARGET_HOST="$2"
      shift 2
      ;;
    --user)
      [ "$#" -ge 2 ] || die "--user requires a value"
      SSH_USER="$2"
      shift 2
      ;;
    --ssh-port)
      [ "$#" -ge 2 ] || die "--ssh-port requires a value"
      SSH_PORT="$2"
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

[ -n "$TARGET_HOST" ] || { usage; exit 1; }
[ -r "$REPO_ROOT/versions.yml" ] || die "Missing $REPO_ROOT/versions.yml"
[ -r "$REPO_ROOT/installer/install-home.sh" ] || die "Missing $REPO_ROOT/installer/install-home.sh"

REMOTE_ARGS=(
  --zigbee-adapter "$ZIGBEE_ADAPTER"
  --zigbee-channel "$ZIGBEE_CHANNEL"
)
if [ -n "$ZIGBEE_PORT" ]; then
  REMOTE_ARGS+=(--zigbee-port "$ZIGBEE_PORT")
fi

SUDO_PREFIX=""
if [ "$SSH_USER" != "root" ]; then
  SUDO_PREFIX="sudo "
fi

REMOTE_CMD="set -euo pipefail
work_dir=\$(mktemp -d /tmp/motica-install.XXXXXX)
trap 'rm -rf \"\$work_dir\"' EXIT
tar -xzf - -C \"\$work_dir\"
${SUDO_PREFIX}bash \"\$work_dir/installer/install-home.sh\" --versions \"\$work_dir/versions.yml\" $(printf '%q ' "${REMOTE_ARGS[@]}")"

printf '[motica-provision] Provisioning %s@%s...\n' "$SSH_USER" "$TARGET_HOST"
tar -czf - -C "$REPO_ROOT" versions.yml installer/install-home.sh | \
  ssh -p "$SSH_PORT" "${SSH_USER}@${TARGET_HOST}" "$REMOTE_CMD"
