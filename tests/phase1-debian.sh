#!/usr/bin/env bash
# Smoke test for Phase 1 on a clean Debian 13 container. It covers:
#   - installer guards: no admin SSH key, root as admin, invalid coordinator
#   - first run of installer/install-home.sh, second run through installer/provision.sh over SSH as a
#     non-root sudo user (idempotency, coordinator remembered)
#   - pinned and verified uv, Node.js, pnpm and Zigbee2MQTT commit
#   - SSH: keys only, no root login; nftables firewall loaded
#   - Mosquitto authentication; Home Assistant connected to Mosquitto out of the box
#   - Zigbee2MQTT settings (frontend on localhost with a token) and exit without a coordinator
#   - systemd units (restart backoff) validated with systemd-analyze
#   - a broken Home Assistant configuration makes the installer fail loudly
#
# Run from the repository root (NET_ADMIN lets the installer load its nftables firewall):
#   docker run --rm --platform linux/amd64 --cap-add NET_ADMIN -v "$PWD:/repo:ro" debian:13 \
#     bash /repo/tests/phase1-debian.sh

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STARTUP_TIMEOUT="${STARTUP_TIMEOUT:-180}"
INSTALLER="$REPO_DIR/installer/install-home.sh"
VERSIONS="$REPO_DIR/versions.yml"
COORDINATOR="tcp://127.0.0.1:6638"
ADMIN=tech

step() { printf '\n== %s (%ss)\n' "$1" "$SECONDS"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pin() { awk -F: -v k="$1" '$1 == k { sub(/^[^:]*:[[:space:]]*/, ""); sub(/[[:space:]]+#.*$/, ""); gsub(/"/, ""); print; exit }' "$VERSIONS"; }

# Runs a command that must fail and print the expected text.
expect_failure() {
  local description="$1" expected="$2"
  shift 2
  local out status=0
  out="$("$@" 2>&1)" || status=$?
  if [ "$status" -eq 0 ]; then
    printf '%s\n' "$out" | tail -n 20
    fail "$description: expected a failure, got exit 0"
  fi
  if ! printf '%s\n' "$out" | grep -qF -- "$expected"; then
    printf '%s\n' "$out" | tail -n 20
    fail "$description: output does not contain '$expected'"
  fi
  echo "OK: $description (exit $status)"
  printf '%s\n' "$out" | tail -n 3 | sed 's/^/    | /'
}

sha() { sha256sum "$1" | awk '{print $1}'; }

step "Test prerequisites"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends openssh-client procps systemd sudo >/dev/null

step "Installer guards fail before touching the system"
useradd --create-home --groups sudo nokey
expect_failure "admin user without SSH key" "has no SSH public key" \
  bash "$INSTALLER" --versions "$VERSIONS" --admin-user nokey
expect_failure "no admin user" "No admin user" \
  env -u SUDO_USER bash "$INSTALLER" --versions "$VERSIONS"
expect_failure "root as admin user" "must not be root" \
  bash "$INSTALLER" --versions "$VERSIONS" --admin-user root
expect_failure "invalid coordinator" "Invalid --zigbee-port" \
  bash "$INSTALLER" --versions "$VERSIONS" --zigbee-port "192.168.1.50:6638"
expect_failure "invalid channel" "between 11 and 26" \
  bash "$INSTALLER" --versions "$VERSIONS" --zigbee-channel 27

step "Admin user with an SSH key"
useradd --create-home --groups sudo --shell /bin/bash "$ADMIN"
printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$ADMIN" >/etc/sudoers.d/motica-test
chmod 0440 /etc/sudoers.d/motica-test
install -d -m 0700 /root/.ssh
ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519
install -d -m 0700 -o "$ADMIN" -g "$ADMIN" "/home/$ADMIN/.ssh"
install -m 0600 -o "$ADMIN" -g "$ADMIN" /root/.ssh/id_ed25519.pub "/home/$ADMIN/.ssh/authorized_keys"
install -m 0600 /root/.ssh/id_ed25519.pub /root/.ssh/authorized_keys
printf 'Host *\n  StrictHostKeyChecking accept-new\n  UserKnownHostsFile /root/.ssh/known_hosts\n' >/root/.ssh/config

step "First run of install-home.sh"
bash "$INSTALLER" --versions "$VERSIONS" --admin-user "$ADMIN" \
  --zigbee-port "$COORDINATOR" --zigbee-channel 20

files_to_compare=(
  /etc/motica/secrets/mosquitto.env
  /etc/motica/secrets/zigbee2mqtt.env
  /etc/motica/coordinator.env
  /etc/mosquitto/passwd
  /var/lib/motica/zigbee2mqtt/configuration.yaml
  /var/lib/motica/homeassistant/.storage/core.config_entries
  /etc/nftables.conf
  /etc/ssh/sshd_config.d/10-motica.conf
)
declare -A before
for f in "${files_to_compare[@]}"; do
  [ -f "$f" ] || fail "Missing $f after the first run"
  before[$f]="$(sha "$f")"
done

step "Second run through provision.sh over SSH as '$ADMIN' (idempotency)"
/usr/sbin/sshd
expect_failure "provision.sh as root" "Refusing to provision as root" \
  bash "$REPO_DIR/installer/provision.sh" --host 127.0.0.1 --user root
bash "$REPO_DIR/installer/provision.sh" --host 127.0.0.1 --user "$ADMIN" </dev/null

for f in "${files_to_compare[@]}"; do
  [ "${before[$f]}" = "$(sha "$f")" ] || fail "$f changed on the second run"
done
echo "Second run left secrets, generated configuration and coordinator unchanged"
grep -qx "ZIGBEE_PORT=$COORDINATOR" /etc/motica/coordinator.env || fail "Coordinator not remembered"
[ -L /opt/motica/homeassistant/current ] || fail "Missing Home Assistant current symlink"
[ -L /opt/motica/zigbee2mqtt/current ] || fail "Missing Zigbee2MQTT current symlink"
[ -L /opt/motica/node/current ] || fail "Missing Node.js current symlink"
! compgen -G '/tmp/motica-install.*' >/dev/null || fail "provision.sh left its upload in /tmp"

step "Pinned and verified downloads"
[ "$(uv --version | awk '{print $2}')" = "$(pin uv)" ] || fail "uv is not the pinned version"
[ "$(/opt/motica/node/current/bin/node --version)" = "v$(pin nodejs)" ] || fail "Node.js is not the pinned version"
[ "$(PATH=/opt/motica/node/current/bin:$PATH pnpm --version)" = "$(pin pnpm)" ] || fail "pnpm is not the pinned version"
[ "$(git -c safe.directory='*' -C /opt/motica/zigbee2mqtt/current rev-parse HEAD)" = "$(pin zigbee2mqtt_commit)" ] || fail "Zigbee2MQTT is not the pinned commit"
! grep -q 'curl[^|]*|[[:space:]]*\(env [^|]*\)\?sh' "$INSTALLER" || fail "Installer still pipes a download into a shell"
echo "uv, Node.js, pnpm and Zigbee2MQTT match versions.yml"

step "SSH accepts keys only and refuses root"
effective="$(sshd -T)"
for setting in "passwordauthentication no" "kbdinteractiveauthentication no" "permitrootlogin no"; do
  printf '%s\n' "$effective" | grep -qx "$setting" || fail "sshd: expected '$setting'"
done
out="$(ssh -o BatchMode=yes -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive \
  "$ADMIN@127.0.0.1" true 2>&1 || true)"
printf '%s\n' "$out" | grep -q 'Permission denied (publickey)' || fail "sshd still offers password login: $out"
if ssh -o BatchMode=yes root@127.0.0.1 true 2>/dev/null; then
  fail "Root logged in over SSH with a valid key"
fi
ssh -o BatchMode=yes "$ADMIN@127.0.0.1" true || fail "Admin user cannot log in with its key"
echo "Password and root logins refused; admin key login works"

step "nftables firewall"
ruleset="$(nft list table inet motica)"
printf '%s\n' "$ruleset" | grep -q 'hook input priority filter; policy drop;' || fail "Input policy is not drop"
printf '%s\n' "$ruleset" | grep -Eq 'tcp dport \{ 22, 8123 \}' || fail "SSH/Home Assistant rule missing"
! printf '%s\n' "$ruleset" | grep -q '8080' || fail "Firewall opens the Zigbee2MQTT frontend port"
echo "Inbound drop by default; only SSH and Home Assistant from the LAN"

step "systemd units"
for unit in motica-homeassistant motica-zigbee2mqtt; do
  file="/etc/systemd/system/$unit.service"
  grep -qx 'StartLimitIntervalSec=0' "$file" || fail "$unit gives up restarting"
  grep -qx 'RestartMaxDelaySec=5min' "$file" || fail "$unit has no restart backoff"
done
grep -qx 'EnvironmentFile=/etc/motica/secrets/zigbee2mqtt.env' /etc/systemd/system/motica-zigbee2mqtt.service \
  || fail "Zigbee2MQTT unit does not load its settings"
grep -qx 'Environment=Z2M_ONBOARD_NO_SERVER=1' /etc/systemd/system/motica-zigbee2mqtt.service \
  || fail "Zigbee2MQTT onboarding server (no authentication) is not disabled"
systemd-analyze verify /etc/systemd/system/motica-homeassistant.service /etc/systemd/system/motica-zigbee2mqtt.service
echo "Units valid, with growing restart delays and no start limit"

step "Zigbee2MQTT settings"
z2m_env=/etc/motica/secrets/zigbee2mqtt.env
[ "$(stat -c '%a %U' "$z2m_env")" = "600 root" ] || fail "$z2m_env must be 0600 root"
grep -qx 'ZIGBEE2MQTT_CONFIG_FRONTEND_HOST=127.0.0.1' "$z2m_env" || fail "Frontend is not bound to localhost"
grep -Eq '^ZIGBEE2MQTT_CONFIG_FRONTEND_AUTH_TOKEN=[0-9a-f]{48}$' "$z2m_env" || fail "Frontend has no auth token"
grep -qx "ZIGBEE2MQTT_CONFIG_SERIAL_PORT=$COORDINATOR" "$z2m_env" || fail "Coordinator port not set"
grep -qx 'ZIGBEE2MQTT_CONFIG_SERIAL_ADAPTER=ember' "$z2m_env" || fail "Adapter not set"
echo "Frontend on 127.0.0.1 with a token; network coordinator configured"

step "Mosquitto authentication"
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

step "Zigbee2MQTT without a coordinator exits instead of hanging"
z2m_log=/var/lib/motica/zigbee2mqtt/z2m-smoke.log
z2m_status=0
(
  set -a
  # shellcheck disable=SC1090
  . "$z2m_env"
  set +a
  cd /opt/motica/zigbee2mqtt/current
  timeout 240 runuser -u motica -- env HOME=/var/lib/motica NODE_ENV=production \
    ZIGBEE2MQTT_DATA=/var/lib/motica/zigbee2mqtt Z2M_ONBOARD_NO_SERVER=1 \
    /opt/motica/node/current/bin/node index.js
) >"$z2m_log" 2>&1 || z2m_status=$?
[ "$z2m_status" -ne 0 ] || fail "Zigbee2MQTT exited 0 without a coordinator"
[ "$z2m_status" -ne 124 ] || { tail -n 30 "$z2m_log"; fail "Zigbee2MQTT kept running without a coordinator"; }
z2m_cfg=/var/lib/motica/zigbee2mqtt/configuration.yaml
grep -q 'host: 127.0.0.1' "$z2m_cfg" || { cat "$z2m_cfg"; fail "Zigbee2MQTT did not apply the frontend host"; }
grep -q 'auth_token:' "$z2m_cfg" || fail "Zigbee2MQTT did not apply the frontend token"
grep -q "port: $COORDINATOR" "$z2m_cfg" || fail "Zigbee2MQTT did not apply the coordinator port"
grep -q 'channel: 20' "$z2m_cfg" || fail "Zigbee2MQTT lost the channel"
echo "Zigbee2MQTT applied the installer settings and exited with status $z2m_status (systemd retries with backoff)"
grep -iE 'error|fail' "$z2m_log" | head -n 3 || true

step "Home Assistant startup, connected to Mosquitto"
mosquitto_sub -h 127.0.0.1 -p 1883 -u "$MQTT_USER" -P "$MQTT_PASSWORD" \
  -t homeassistant/status -C 1 -W "$((STARTUP_TIMEOUT + 60))" >/tmp/ha-birth.txt 2>&1 &
sub_pid=$!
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
birth_deadline=$((SECONDS + 60))
while kill -0 "$sub_pid" 2>/dev/null && [ "$SECONDS" -lt "$birth_deadline" ]; do
  sleep 1
done
kill "$sub_pid" 2>/dev/null || true
kill "$ha_pid" 2>/dev/null || true
wait "$ha_pid" 2>/dev/null || true

ha_log=/var/lib/motica/homeassistant/hass-smoke.log
errors="$(grep -c ' ERROR ' "$ha_log" || true)"
echo "HTTP ${status} on :8123 · ${errors} ERROR lines in the log · MQTT birth: $(cat /tmp/ha-birth.txt)"
if [ "$status" != "200" ] && [ "$status" != "302" ]; then
  tail -n 40 "$ha_log" || true
  fail "Home Assistant did not answer on :8123"
fi
if [ "$errors" -ne 0 ]; then
  grep ' ERROR ' "$ha_log" | cut -c1-220 | head -n 10 || true
  fail "Expected 0 ERROR lines in Home Assistant log"
fi
grep -qx online /tmp/ha-birth.txt || { grep -i mqtt "$ha_log" | tail -n 10; fail "Home Assistant did not connect to Mosquitto"; }

step "A broken Home Assistant configuration fails loudly"
broken=/var/lib/motica/homeassistant/generated/broken.yaml
printf 'sensor: [unclosed\n' >"$broken"
chown motica:motica "$broken"
expect_failure "broken configuration" "Home Assistant configuration check failed" \
  bash "$INSTALLER" --versions "$VERSIONS" --admin-user "$ADMIN"
rm -f "$broken"

step "Re-run after Home Assistant has used its storage"
out="$(bash "$INSTALLER" --versions "$VERSIONS" --admin-user "$ADMIN" 2>&1)" || { printf '%s\n' "$out" | tail -n 30; fail "Re-run failed"; }
printf '%s\n' "$out" | grep -q 'already connected to the local Mosquitto broker' \
  || fail "Re-run rewrote the MQTT config entry that Home Assistant already uses"
pkill -x mosquitto 2>/dev/null || true
pkill -x sshd 2>/dev/null || true
echo "OK"
