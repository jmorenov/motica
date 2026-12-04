#!/usr/bin/env bash
# Smoke test for Phase 1: runs installer/install-home.sh twice on a clean Debian 13 container
# (verifying idempotency) and tests Mosquitto auth, Zigbee2MQTT build, and Home Assistant startup.
#
# Run from the repository root:
#   docker run --rm --platform linux/amd64 -v "$PWD:/repo:ro" debian:13 \
#     bash /repo/tests/phase1-debian.sh

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STARTUP_TIMEOUT="${STARTUP_TIMEOUT:-180}"

step() { printf '\n== %s (%ss)\n' "$1" "$SECONDS"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

step "First run of install-home.sh"
bash "$REPO_DIR/installer/install-home.sh" \
  --versions "$REPO_DIR/versions.yml" \
  --zigbee-port "tcp://127.0.0.1:6638" \
  --zigbee-channel 20

# Save initial secrets and configuration hash to verify idempotency on second run.
mqtt_env_before="$(sha256sum /etc/motica/secrets/mosquitto.env | awk '{print $1}')"
z2m_cfg_before="$(sha256sum /var/lib/motica/zigbee2mqtt/configuration.yaml | awk '{print $1}')"

step "Second run of install-home.sh (idempotency)"
bash "$REPO_DIR/installer/install-home.sh" \
  --versions "$REPO_DIR/versions.yml" \
  --zigbee-port "tcp://127.0.0.1:6638" \
  --zigbee-channel 20

mqtt_env_after="$(sha256sum /etc/motica/secrets/mosquitto.env | awk '{print $1}')"
z2m_cfg_after="$(sha256sum /var/lib/motica/zigbee2mqtt/configuration.yaml | awk '{print $1}')"

[ "$mqtt_env_before" = "$mqtt_env_after" ] || fail "mosquitto.env changed on second run"
[ "$z2m_cfg_before" = "$z2m_cfg_after" ] || fail "zigbee2mqtt configuration.yaml changed on second run"
[ -L /opt/motica/homeassistant/current ] || fail "Missing Home Assistant current symlink"
[ -L /opt/motica/zigbee2mqtt/current ] || fail "Missing Zigbee2MQTT current symlink"
[ -L /opt/motica/node/current ] || fail "Missing Node.js current symlink"
[ -f /etc/systemd/system/motica-homeassistant.service ] || fail "Missing motica-homeassistant.service"
[ -f /etc/systemd/system/motica-zigbee2mqtt.service ] || fail "Missing motica-zigbee2mqtt.service"

step "Mosquitto authentication test"
# shellcheck disable=SC1091
. /etc/motica/secrets/mosquitto.env
mosquitto -c /etc/mosquitto/mosquitto.conf -d
sleep 2
if mosquitto_pub -h 127.0.0.1 -p 1883 -t motica/test -m ping 2>/dev/null; then
  fail "Anonymous MQTT publish succeeded unexpectedly"
fi
if ! mosquitto_pub -h 127.0.0.1 -p 1883 -u "$MQTT_USER" -P "$MQTT_PASSWORD" -t motica/test -m ping; then
  cat /var/log/mosquitto/mosquitto.log || true
  fail "Authenticated MQTT publish failed"
fi
echo "Mosquitto authenticated publish OK"

step "Zigbee2MQTT entrypoint check"
[ -f /opt/motica/zigbee2mqtt/current/index.js ] || fail "Missing Zigbee2MQTT index.js"
/opt/motica/node/current/bin/node --check /opt/motica/zigbee2mqtt/current/index.js
echo "Zigbee2MQTT build and index.js syntax OK"

step "Home Assistant startup test"
runuser -u motica -- env HOME=/var/lib/motica \
  /opt/motica/homeassistant/current/venv/bin/hass -c /var/lib/motica/homeassistant \
  >/var/lib/motica/homeassistant/hass-smoke.log 2>&1 &
ha_pid=$!

status="000"
deadline=$((SECONDS + STARTUP_TIMEOUT))
while [ "$SECONDS" -lt "$deadline" ]; do
  if ! kill -0 "$ha_pid" 2>/dev/null; then
    echo "Home Assistant exited before answering."
    break
  fi
  status="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8123/ || true)"
  if [ "$status" = "200" ] || [ "$status" = "302" ]; then
    break
  fi
  sleep 3
done
kill "$ha_pid" 2>/dev/null || true
pkill -x mosquitto 2>/dev/null || true

errors="$(grep -c ' ERROR ' /var/lib/motica/homeassistant/hass-smoke.log || true)"
echo "HTTP ${status} on :8123 · ${errors} ERROR lines in the log"
if [ "$status" != "200" ] && [ "$status" != "302" ]; then
  tail -n 40 /var/lib/motica/homeassistant/hass-smoke.log || true
  fail "Home Assistant did not answer on :8123"
fi
if [ "$errors" -ne 0 ]; then
  grep ' ERROR ' /var/lib/motica/homeassistant/hass-smoke.log | cut -c1-220 | head -n 10 || true
  fail "Expected 0 ERROR lines in Home Assistant log"
fi
echo "OK"
