#!/usr/bin/env bash
# Smoke test for Phase 1 on a clean Debian 13 container. It covers:
#   - provision.sh under macOS conditions (long TMPDIR, bsdtar, non-default key) and honest SSH errors
#   - installer guards: no admin SSH key, root as admin, admin = service user, a login account
#     named like the service user, invalid coordinator
#   - service user motica-svc (system account, no login) separate from the admin login "motica"
#   - migration from the old "motica" service user: a system account created by an earlier
#     installer, and the pilot case where the admin login "motica" ran the services
#   - first run of installer/install-home.sh, second run through installer/provision.sh over SSH as
#     the admin "motica" (idempotency, coordinator remembered)
#   - pinned and verified uv, Node.js, pnpm and Zigbee2MQTT commit
#   - SSH: keys only, no root login; nftables firewall loaded
#   - Mosquitto authentication; Home Assistant connected to Mosquitto out of the box
#   - Zigbee2MQTT settings (frontend on localhost with a token) and exit without a coordinator
#   - systemd units (restart backoff) validated with systemd-analyze
#   - a broken Home Assistant configuration makes the installer fail loudly
#   - remote access: nothing changes without the options; with --tailscale (stubbed binary) and the
#     Cloudflare Tunnel (real cloudflared package): pinned and verified apt repositories, firewall,
#     root-only token, own account, Home Assistant http settings, idempotent re-runs, secrets never
#     on a command line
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
ADMIN=motica
SERVICE=motica-svc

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
expect_failure "admin user is the service user" "must not be the service user" \
  bash "$INSTALLER" --versions "$VERSIONS" --admin-user "$SERVICE"
useradd --create-home --shell /bin/bash --groups sudo "$SERVICE"
expect_failure "service user name taken by a login account" "looks like a login or admin account" \
  bash "$INSTALLER" --versions "$VERSIONS" --admin-user nokey
userdel --remove "$SERVICE" 2>/dev/null

# Admin users log in with this key.
install -d -m 0700 /root/.ssh
ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519
install -m 0600 /root/.ssh/id_ed25519.pub /root/.ssh/authorized_keys
printf 'Host *\n  StrictHostKeyChecking accept-new\n  UserKnownHostsFile /root/.ssh/known_hosts\n' >/root/.ssh/config
add_admin() {
  useradd --create-home --groups sudo --shell /bin/bash "$1"
  printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$1" >"/etc/sudoers.d/motica-test-$1"
  chmod 0440 "/etc/sudoers.d/motica-test-$1"
  install -d -m 0700 -o "$1" -g "$1" "/home/$1/.ssh"
  install -m 0600 -o "$1" -g "$1" /root/.ssh/id_ed25519.pub "/home/$1/.ssh/authorized_keys"
}

step "Box left by an earlier installer: system account 'motica' runs the services"
useradd --system --no-create-home --home-dir /var/lib/motica --shell /usr/sbin/nologin motica
install -d -o motica -g motica -m 0750 /var/lib/motica /var/lib/motica/zigbee2mqtt
install -d -m 0755 /opt/motica
install -o motica -g motica /dev/null /var/lib/motica/zigbee2mqtt/legacy-marker
install -o motica -g motica /dev/null /opt/motica/legacy-marker
legacy_uid="$(id -u motica)"
expect_failure "old service account as admin user" "system account that an earlier Motica install created" \
  bash "$INSTALLER" --versions "$VERSIONS" --admin-user motica

step "First run of install-home.sh (as a temporary admin, migrating the old service account)"
add_admin tech
bash "$INSTALLER" --versions "$VERSIONS" --admin-user tech \
  --zigbee-port "$COORDINATOR" --zigbee-channel 20 2>&1 | tee /tmp/first-run.log
grep -q "Moving their files to '$SERVICE'" /tmp/first-run.log || fail "Old service account not detected"
grep -q "Remove it with: userdel motica" /tmp/first-run.log || fail "No instructions to remove the old service account"
[ "$(stat -c %U /var/lib/motica/zigbee2mqtt/legacy-marker)" = "$SERVICE" ] || fail "Legacy data not moved to $SERVICE"
[ "$(stat -c %U /opt/motica/legacy-marker)" = "$SERVICE" ] || fail "Legacy program files not moved to $SERVICE"
[ -z "$(find /opt/motica /var/lib/motica /etc/motica -uid "$legacy_uid" -print -quit)" ] || fail "Files still owned by the old service account"
echo "Old service account's files moved to $SERVICE"

step "Admin login 'motica' replaces the old service account"
userdel motica
add_admin "$ADMIN"
id -nG "$ADMIN" | tr ' ' '\n' | grep -qx sudo || fail "$ADMIN is not a sudo user"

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
expect_failure "missing --ssh-key file" "SSH key not found" \
  bash "$REPO_DIR/installer/provision.sh" --host 127.0.0.1 --ssh-key /nonexistent/key
out="$(bash "$REPO_DIR/installer/provision.sh" --host 127.0.0.1 --ssh-port 2 </dev/null 2>&1 || true)"
printf '%s\n' "$out" | grep -q 'Connection refused' || fail "provision.sh hid the ssh output on a connection failure: $out"
printf '%s\n' "$out" | grep -q 'not necessarily a key problem' || fail "No neutral message for a non-key SSH failure"
! printf '%s\n' "$out" | grep -q 'ssh-copy-id' || fail "provision.sh blamed the key for a refused connection"
echo "OK: a refused connection shows the ssh output and does not blame the key"

# macOS conditions: a $TMPDIR far over the 104-byte socket path limit, bsdtar, and a key that is not
# ssh's default (IdentitiesOnly with -i).
long_tmp=/tmp/$(printf 'very-long-macos-style-temporary-directory-%.0s' {1..4})
mkdir -p "$long_tmp"
cp /root/.ssh/id_ed25519 /root/.ssh/id_founder
cp /root/.ssh/id_ed25519.pub /root/.ssh/id_founder.pub
fake_bin=/tmp/fake-bsdtar-bin
mkdir -p "$fake_bin"
cat >"$fake_bin/tar" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "bsdtar 3.5.3 - libarchive 3.5.3"; exit 0; fi
printf 'COPYFILE_DISABLE=%s %s\n' "${COPYFILE_DISABLE:-}" "$*" >>/tmp/fake-bsdtar.log
exec /usr/bin/tar "$@"
EOF
chmod +x "$fake_bin/tar"
rm -f /tmp/fake-bsdtar.log
# No --user: "motica" is the default admin login.
TMPDIR="$long_tmp" PATH="$fake_bin:$PATH" \
  bash "$REPO_DIR/installer/provision.sh" --host 127.0.0.1 --ssh-key /root/.ssh/id_founder </dev/null 2>&1 | tee /tmp/second-run.log
grep -q 'COPYFILE_DISABLE=1 .*--no-xattrs' /tmp/fake-bsdtar.log || { cat /tmp/fake-bsdtar.log; fail "provision.sh did not strip macOS metadata with bsdtar"; }
! compgen -G '/tmp/motica-ssh.*' >/dev/null || fail "provision.sh left its SSH control directory behind"
out="$(MOTICA_SSH_OPTS="-o IdentityFile=/root/.ssh/id_founder -o IdentitiesOnly=yes" \
  bash "$REPO_DIR/installer/provision.sh" --host 127.0.0.1 --zigbee-channel 20 </dev/null 2>&1 | grep -c 'Provisioning of 127.0.0.1 finished')"
[ "$out" = 1 ] || fail "MOTICA_SSH_OPTS was not honoured"
echo "OK: long TMPDIR, bsdtar and a non-default key all work"
grep -q "Provisioning of 127.0.0.1 finished" /tmp/second-run.log || fail "provision.sh did not finish"
grep -q "Admin access kept for '$ADMIN'" /tmp/second-run.log || fail "provision.sh did not run as $ADMIN"
! grep -q "Moving their files" /tmp/second-run.log || fail "Second run migrated again"

for f in "${files_to_compare[@]}"; do
  [ "${before[$f]}" = "$(sha "$f")" ] || fail "$f changed on the second run"
done
echo "Second run left secrets, generated configuration and coordinator unchanged"
grep -qx "ZIGBEE_PORT=$COORDINATOR" /etc/motica/coordinator.env || fail "Coordinator not remembered"
[ -L /opt/motica/homeassistant/current ] || fail "Missing Home Assistant current symlink"
[ -L /opt/motica/zigbee2mqtt/current ] || fail "Missing Zigbee2MQTT current symlink"
[ -L /opt/motica/node/current ] || fail "Missing Node.js current symlink"
! compgen -G '/tmp/motica-install.*' >/dev/null || fail "provision.sh left its upload in /tmp"

step "Service user separate from the admin login"
[ "$(id -u "$SERVICE")" -lt 1000 ] || fail "$SERVICE does not have a system UID"
[ "$(getent passwd "$SERVICE" | cut -d: -f7)" = /usr/sbin/nologin ] || fail "$SERVICE has a login shell"
! id -nG "$SERVICE" | tr ' ' '\n' | grep -qx sudo || fail "$SERVICE is a sudo user"
for unit in motica-homeassistant motica-zigbee2mqtt; do
  grep -qx "User=$SERVICE" "/etc/systemd/system/$unit.service" || fail "$unit does not run as $SERVICE"
done
for path in /var/lib/motica /var/lib/motica/homeassistant /var/lib/motica/zigbee2mqtt/configuration.yaml \
  /opt/motica/homeassistant/current/ /opt/motica/zigbee2mqtt/current/; do
  [ "$(stat -c %U "$path")" = "$SERVICE" ] || fail "$path is not owned by $SERVICE"
done
[ "$(stat -c %G /etc/motica/secrets)" = "$SERVICE" ] || fail "Secrets are not readable by $SERVICE"
[ -z "$(find /opt/motica /var/lib/motica /etc/motica -user "$ADMIN" -print -quit)" ] || fail "The admin login owns service files"
[ -z "$(find /opt/motica/node/ -not -user root -print -quit)" ] || fail "Node.js is not owned by root (tarball UID leaked)"
echo "$SERVICE: system UID, nologin, no sudo, owns the service files; $ADMIN owns none; Node.js owned by root"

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
printf '%s\n' "$ruleset" | grep -q 'udp dport 5540' || fail "Matter UDP 5540 rule missing"
! printf '%s\n' "$ruleset" | grep -q '8080' || fail "Firewall opens the Zigbee2MQTT frontend port"
! printf '%s\n' "$ruleset" | grep -q '5580' || fail "Firewall opens the Matter server WebSocket port"
! printf '%s\n' "$ruleset" | grep -q 'tailscale0' || fail "Tailscale rules without --tailscale"
[ ! -e /etc/motica/remote-access.env ] || fail "Remote access state without options"
! dpkg-query -W tailscale cloudflared >/dev/null 2>&1 || fail "Remote access packages installed without options"
! id cloudflared >/dev/null 2>&1 || fail "cloudflared account created without options"
[ ! -e /etc/systemd/system/motica-cloudflared.service ] || fail "cloudflared unit without options"
grep -qx 'flush ruleset' /etc/nftables.conf || fail "Firewall file changed without options"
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
  timeout 240 runuser -u "$SERVICE" -- env HOME=/var/lib/motica NODE_ENV=production \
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
runuser -u "$SERVICE" -- env HOME=/var/lib/motica \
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
chown "$SERVICE:$SERVICE" "$broken"
expect_failure "broken configuration" "Home Assistant configuration check failed" \
  bash "$INSTALLER" --versions "$VERSIONS" --admin-user "$ADMIN"
rm -f "$broken"

step "Pilot box: an earlier installer ran the services as the admin login 'motica'"
chown -R "$ADMIN:$ADMIN" /var/lib/motica /opt/motica/homeassistant/* /opt/motica/zigbee2mqtt/*
chown -R "$(id -u "$ADMIN")" /opt/motica/node
chgrp -R "$ADMIN" /etc/motica/secrets
out="$(bash "$INSTALLER" --versions "$VERSIONS" --admin-user "$ADMIN" 2>&1)" || { printf '%s\n' "$out" | tail -n 30; fail "Re-run failed"; }
printf '%s\n' "$out" | grep -q "Moving their files to '$SERVICE'" || fail "Admin login running the services not detected"
printf '%s\n' "$out" | grep -q "'$ADMIN' stays your admin login" || fail "No explanation for the admin login"
[ -z "$(find /opt/motica /var/lib/motica /etc/motica -user "$ADMIN" -print -quit)" ] || fail "The admin login still owns service files"
[ -z "$(find /opt/motica /var/lib/motica /etc/motica -group "$ADMIN" -print -quit)" ] || fail "The admin group still owns service files"
[ -z "$(find /opt/motica/node/ -not -user root -print -quit)" ] || fail "Node.js not given back to root"
for dir in /opt/motica /opt/motica/homeassistant /opt/motica/zigbee2mqtt /opt/motica/node; do
  [ "$(stat -c %U "$dir")" = root ] || fail "$dir is not owned by root"
done
echo "Service files moved from the admin login to $SERVICE"
printf '%s\n' "$out" | grep -q 'already connected to the local Mosquitto broker' \
  || fail "Re-run rewrote the MQTT config entry that Home Assistant already uses"

step "Remote access guards fail before touching the system"
printf 'not-a-token\n' >/tmp/bad-token
expect_failure "auth key without --tailscale" "requires --tailscale" \
  bash "$INSTALLER" --versions "$VERSIONS" --admin-user "$ADMIN" --tailscale-authkey-file /tmp/bad-token
expect_failure "invalid Cloudflare token" "is not valid" \
  bash "$INSTALLER" --versions "$VERSIONS" --admin-user "$ADMIN" --cloudflare-tunnel-token-file /tmp/bad-token
expect_failure "public hostname without the tunnel" "--public-hostname needs the Cloudflare tunnel" \
  bash "$INSTALLER" --versions "$VERSIONS" --admin-user "$ADMIN" --public-hostname casa.example.com
printf '%s' '{"a":"0123456789abcdef","t":"11111111-2222-3333-4444-555555555555","s":"c2VjcmV0LXNlY3JldC1zZWNyZXQ="}' | base64 -w0 >/tmp/cf-token
expect_failure "invalid public hostname" "Invalid --public-hostname" \
  bash "$INSTALLER" --versions "$VERSIONS" --admin-user "$ADMIN" \
    --cloudflare-tunnel-token-file /tmp/cf-token --public-hostname "Casa_Example"
[ -s /tmp/cf-token ] || fail "A failed run deleted the token file"
cf_token="$(cat /tmp/cf-token)"
! [ -e /etc/motica/remote-access.env ] || fail "Guards wrote remote access state"

step "Tailscale stub (the real package is installed, its binary is replaced by a stub)"
fake_ts_state=/var/lib/fake-ts
mkdir -p "$fake_ts_state"
dpkg-divert --add --rename --divert /usr/bin/tailscale.real /usr/bin/tailscale >/dev/null
cat >/usr/bin/tailscale <<'STUB'
#!/usr/bin/env bash
state=/var/lib/fake-ts
echo "$*" >>"$state/calls.log"
case "${1:-}" in
  status)
    if [ -f "$state/logged_in" ]; then
      echo '{"BackendState":"Running","Self":{"DNSName":"mockbox.tail1234.ts.net.","TailscaleIPs":["100.64.0.7"]}}'
    else
      echo '{"BackendState":"NeedsLogin"}'
    fi
    ;;
  up)
    keyfile=""
    for arg in "$@"; do
      case "$arg" in --auth-key=file:*) keyfile="${arg#--auth-key=file:}" ;; esac
    done
    if [ -n "$keyfile" ]; then
      key="$(cat "$keyfile")"
      if [ "$key" = "tskey-auth-kTESTvalidvalidvalid-0123456789" ]; then touch "$state/logged_in"; exit 0; fi
      echo "backend error: invalid key: $key" >&2
      exit 1
    fi
    [ ! -f "$state/logged_in" ] || exit 0
    printf '\nTo authenticate, visit:\n\n\thttps://login.tailscale.com/a/mocklogin1234\n\n' >&2
    for _ in $(seq 1 300); do
      if [ -f "$state/approve" ]; then touch "$state/logged_in"; exit 0; fi
      sleep 1
    done
    exit 1
    ;;
  ip) echo 100.64.0.7 ;;
  version) echo 1.106.4 ;;
esac
STUB
chmod 0755 /usr/bin/tailscale

# A configuration.yaml as earlier installers wrote it (core settings inline, no motica_core.yaml).
ha_dir=/var/lib/motica/homeassistant
sed -i 's|^homeassistant: !include motica_core.yaml$|homeassistant:\n  packages: !include_dir_named generated|' "$ha_dir/configuration.yaml"
rm -f "$ha_dir/motica_core.yaml"
grep -qx '  packages: !include_dir_named generated' "$ha_dir/configuration.yaml" || fail "Could not recreate a legacy configuration.yaml"

step "Tailscale and Cloudflare Tunnel, first run (login left pending)"
nft_before="$(sha /etc/nftables.conf)"
MOTICA_TAILSCALE_LOGIN_TIMEOUT=6 bash "$INSTALLER" --versions "$VERSIONS" --admin-user "$ADMIN" \
  --tailscale --cloudflare-tunnel-token-file /tmp/cf-token --public-hostname casa.example.com \
  2>&1 | tee /tmp/remote-run1.log
grep -q 'TAILSCALE LOGIN: open this URL' /tmp/remote-run1.log || fail "No clear login banner"
grep -q 'https://login.tailscale.com/a/mocklogin1234' /tmp/remote-run1.log || fail "Login URL not shown"
grep -q 'Tailscale is NOT connected yet' /tmp/remote-run1.log || fail "Pending login not reported"
grep -q 'Home installation complete\|home installation complete' /tmp/remote-run1.log || fail "Installer did not finish with a pending login"
! grep -qF -- "$cf_token" /tmp/remote-run1.log || fail "The Cloudflare token was printed"
[ ! -e /tmp/cf-token ] || fail "The Cloudflare token file was not deleted after use"
printf '%s' "$cf_token" >/tmp/cf-token

[ "$(dpkg-query -W -f='${Version}' tailscale)" = "$(pin tailscale)" ] || fail "Tailscale is not the pinned version"
[ "$(dpkg-query -W -f='${Version}' cloudflared)" = "$(pin cloudflared)" ] || fail "cloudflared is not the pinned version"
for pair in "/usr/share/keyrings/tailscale-archive-keyring.gpg:tailscale_key_fingerprint" \
  "/usr/share/keyrings/cloudflare-main.gpg:cloudflared_key_fingerprint"; do
  keyring="${pair%%:*}"
  [ "$(gpg --show-keys --with-colons "$keyring" 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')" = "$(pin "${pair#*:}")" ] \
    || fail "$keyring does not hold the pinned key"
done
grep -qx 'deb \[signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg\] https://pkgs.tailscale.com/stable/debian trixie main' \
  /etc/apt/sources.list.d/tailscale.list || fail "Tailscale sources line"
grep -qx 'deb \[signed-by=/usr/share/keyrings/cloudflare-main.gpg\] https://pkg.cloudflare.com/cloudflared any main' \
  /etc/apt/sources.list.d/cloudflared.list || fail "Cloudflare sources line"
echo "Pinned versions installed from signed repositories; key fingerprints match"

grep -qx 'TAILSCALE=1' /etc/motica/remote-access.env || fail "Tailscale not remembered"
grep -qx 'CLOUDFLARE_TUNNEL=1' /etc/motica/remote-access.env || fail "Tunnel not remembered"
grep -qx 'PUBLIC_HOSTNAME=casa.example.com' /etc/motica/remote-access.env || fail "Hostname not remembered"
ruleset="$(nft list table inet motica)"
printf '%s\n' "$ruleset" | grep -q 'iifname "tailscale0" tcp dport { 22, 8123 } accept' || fail "No SSH/HA rule on tailscale0"
printf '%s\n' "$ruleset" | grep -q 'udp dport 41641 accept' || fail "UDP 41641 not open"
printf '%s\n' "$ruleset" | grep -q 'policy drop' || fail "Input policy is no longer drop"
! printf '%s\n' "$ruleset" | grep -q '8080' || fail "Firewall opens the Zigbee2MQTT frontend port"
! printf '%s\n' "$ruleset" | grep -q '7844' || fail "Firewall opens an inbound port for cloudflared"
[ "$nft_before" != "$(sha /etc/nftables.conf)" ] || fail "Firewall did not change with --tailscale"
grep -qx 'ZIGBEE2MQTT_CONFIG_FRONTEND_HOST=127.0.0.1' /etc/motica/secrets/zigbee2mqtt.env || fail "Frontend left localhost"
echo "Firewall: tailscale0 gets SSH and Home Assistant, UDP 41641 is open, nothing else new"

grep -q -- '--ssh=false' /var/lib/fake-ts/calls.log || fail "Tailscale SSH not disabled"
grep -q -- '--accept-dns=false' /var/lib/fake-ts/calls.log || fail "Tailscale would change the DNS"
grep -q -- '--advertise-exit-node=false' /var/lib/fake-ts/calls.log || fail "Exit node not disabled"
grep -q -- "--hostname=$(hostname -s)" /var/lib/fake-ts/calls.log || fail "Tailscale hostname is not the host name"
! grep -q -- '--advertise-routes=[0-9]' /var/lib/fake-ts/calls.log || fail "Subnet routes advertised"

secret=/etc/motica/secrets/cloudflared-token
[ "$(stat -c '%a %U %G' "$secret")" = "600 root root" ] || fail "$secret must be 0600 root:root"
[ "$(cat "$secret")" = "$cf_token" ] || fail "Stored token differs from the one given"
[ "$(getent passwd cloudflared | cut -d: -f7)" = /usr/sbin/nologin ] || fail "cloudflared has a login shell"
[ "$(id -u cloudflared)" -lt 1000 ] || fail "cloudflared is not a system account"
[ "$(id -u cloudflared)" != "$(id -u "$SERVICE")" ] || fail "cloudflared shares the Home Assistant account"
! id -nG cloudflared | tr ' ' '\n' | grep -qx "$SERVICE" || fail "cloudflared is in the $SERVICE group"
unit=/etc/systemd/system/motica-cloudflared.service
grep -qx 'User=cloudflared' "$unit" || fail "cloudflared unit user"
grep -qx "LoadCredential=tunnel-token:$secret" "$unit" || fail "cloudflared does not load its token as a credential"
grep -q -- '--token-file %d/tunnel-token' "$unit" || fail "cloudflared does not read the token from a file"
! grep -qF -- "$cf_token" "$unit" || fail "The token is in the unit file"
grep -qx 'StartLimitIntervalSec=0' "$unit" || fail "cloudflared gives up restarting"
grep -qx 'NoNewPrivileges=true' "$unit" || fail "cloudflared unit is not hardened"
systemd-analyze verify "$unit"
# The flags of the unit must be understood by the real binary (it fails on the missing token file).
probe="$(runuser -u cloudflared -- timeout 30 /usr/bin/cloudflared --no-autoupdate tunnel --metrics 127.0.0.1:20241 run --token-file /nonexistent 2>&1 || true)"
! printf '%s\n' "$probe" | grep -qiE 'flag provided but not defined|incorrect usage|unknown flag' || { printf '%s\n' "$probe"; fail "cloudflared does not accept the unit's flags"; }
echo "cloudflared: root-only token via LoadCredential, own nologin account, hardened unit, flags accepted"

cat /var/lib/motica/homeassistant/motica_core.yaml
grep -qx 'homeassistant: !include motica_core.yaml' /var/lib/motica/homeassistant/configuration.yaml || fail "Core settings not moved to motica_core.yaml"
grep -qx 'external_url: "https://casa.example.com"' /var/lib/motica/homeassistant/motica_core.yaml || fail "external_url missing"
[ -f /var/lib/motica/homeassistant/configuration.yaml.before-motica-core ] || fail "No backup of the old configuration.yaml"
remote_yaml=/var/lib/motica/homeassistant/generated/motica_remote.yaml
for line in 'use_x_forwarded_for: true' '- 127.0.0.1' '- "::1"' 'ip_ban_enabled: true' 'login_attempts_threshold: 5'; do
  grep -qF -- "$line" "$remote_yaml" || fail "Home Assistant http setting missing: $line"
done
echo "Home Assistant: trusted proxies, IP bans and external_url configured (its config check passed)"

# A configuration.yaml edited by hand is never rewritten: the installer warns instead.
edited_dir="$(mktemp -d)"
cp "$ha_dir/configuration.yaml.before-motica-core" "$edited_dir/configuration.yaml"
printf 'logger:\n  default: warning\n' >>"$edited_dir/configuration.yaml"
edited_sum="$(sha "$edited_dir/configuration.yaml")"
# shellcheck disable=SC1090,SC2034,SC2317
out="$(source "$INSTALLER"; HA_CONFIG_DIR="$edited_dir"; PUBLIC_HOSTNAME=casa.example.com; configure_homeassistant_core "$edited_dir/configuration.yaml" 2>&1)"
printf '%s\n' "$out" | grep -q 'has local changes, so external_url' || fail "No warning for a hand-edited configuration.yaml"
[ "$edited_sum" = "$(sha "$edited_dir/configuration.yaml")" ] || fail "A hand-edited configuration.yaml was rewritten"
[ ! -e "$edited_dir/motica_core.yaml" ] || fail "motica_core.yaml written next to a configuration that does not include it"
echo "Hand-edited configuration.yaml left alone with a warning"

step "Second run: login completed, remembered options, nothing regenerated"
touch /var/lib/fake-ts/approve
files_remote=(
  /etc/motica/remote-access.env /etc/nftables.conf "$secret" "$unit" "$remote_yaml"
  /var/lib/motica/homeassistant/motica_core.yaml /var/lib/motica/homeassistant/configuration.yaml
  /etc/apt/sources.list.d/tailscale.list /etc/apt/sources.list.d/cloudflared.list
  /var/lib/motica/homeassistant/.storage/core.config_entries
)
declare -A remote_before
for f in "${files_remote[@]}"; do remote_before[$f]="$(sha "$f")"; done
printf '%s' "$cf_token" >/tmp/cf-token
# Neither --tailscale nor --public-hostname: both are remembered.
bash "$INSTALLER" --versions "$VERSIONS" --admin-user "$ADMIN" \
  --cloudflare-tunnel-token-file /tmp/cf-token 2>&1 | tee /tmp/remote-run2.log
grep -q 'Tailscale was enabled by an earlier run' /tmp/remote-run2.log || fail "Tailscale option not remembered"
grep -q 'Tailscale is connected' /tmp/remote-run2.log || fail "Login not completed on re-run"
grep -q 'Tailscale IP:    100.64.0.7' /tmp/remote-run2.log || fail "Tailscale IP not shown"
grep -q 'MagicDNS name:   mockbox.tail1234.ts.net' /tmp/remote-run2.log || fail "MagicDNS name not shown"
grep -q 'Home Assistant:  http://mockbox.tail1234.ts.net:8123' /tmp/remote-run2.log || fail "Home Assistant URL not shown"
grep -q 'already installed' /tmp/remote-run2.log || fail "Packages were reinstalled"
for f in "${files_remote[@]}"; do
  [ "${remote_before[$f]}" = "$(sha "$f")" ] || fail "$f changed on the second run"
done
echo "Second run left firewall, token, units, Home Assistant files and sources unchanged"

step "Already logged in: no new authentication, key file deleted"
ups_before="$(grep -c '^up ' /var/lib/fake-ts/calls.log)"
printf 'tskey-auth-kTESTvalidvalidvalid-0123456789' >/tmp/ts-key
bash "$INSTALLER" --versions "$VERSIONS" --admin-user "$ADMIN" --tailscale --tailscale-authkey-file /tmp/ts-key 2>&1 \
  | tee /tmp/remote-run3.log
grep -q 'already logged in; not authenticating again' /tmp/remote-run3.log || fail "Re-authenticated a logged-in node"
[ "$ups_before" = "$(grep -c '^up ' /var/lib/fake-ts/calls.log)" ] || fail "tailscale up ran on a logged-in node"
[ ! -e /tmp/ts-key ] || fail "Auth key file kept after use"

step "Auth key login: invalid key is redacted, valid key logs in, key never on a command line"
rm -f /var/lib/fake-ts/logged_in /var/lib/fake-ts/approve
printf 'tskey-auth-kBADbadbadbadbad-0123456789' >/tmp/ts-key
expect_failure "invalid auth key" "tailscale up with the auth key failed" \
  bash "$INSTALLER" --versions "$VERSIONS" --admin-user "$ADMIN" --tailscale-authkey-file /tmp/ts-key
[ ! -e /tmp/ts-key ] || fail "Auth key file kept after a failed login"
printf 'tskey-auth-kBADbadbadbadbad-0123456789' >/tmp/ts-key
out="$(bash "$INSTALLER" --versions "$VERSIONS" --admin-user "$ADMIN" --tailscale-authkey-file /tmp/ts-key 2>&1 || true)"
! printf '%s\n' "$out" | grep -qF 'kBADbadbadbad' || fail "The invalid auth key was printed"
printf '%s\n' "$out" | grep -q 'tskey-REDACTED' || fail "Auth key not redacted in the error output"
[ ! -e /tmp/ts-key ] || fail "Auth key file kept after a failed login"
! grep -rqF 'kBADbadbadbad' /var/lib/fake-ts/calls.log || fail "Auth key reached a command line"

# Through provision.sh: a recording ssh wrapper proves the key is never in argv.
fake_ssh_bin=/tmp/fake-ssh-bin
mkdir -p "$fake_ssh_bin"
cat >"$fake_ssh_bin/ssh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>/tmp/ssh-argv.log
exec /usr/bin/ssh "$@"
STUB
chmod +x "$fake_ssh_bin/ssh"
rm -f /tmp/ssh-argv.log /var/lib/fake-ts/logged_in
printf 'tskey-auth-kTESTvalidvalidvalid-0123456789' >/tmp/ts-key
printf '%s' "$cf_token" >/tmp/cf-token
PATH="$fake_ssh_bin:$PATH" bash "$REPO_DIR/installer/provision.sh" --host 127.0.0.1 \
  --tailscale --tailscale-authkey-file /tmp/ts-key \
  --cloudflare-tunnel-token-file /tmp/cf-token --public-hostname casa.example.com </dev/null 2>&1 | tee /tmp/remote-run4.log
grep -q 'Tailscale is connected' /tmp/remote-run4.log || fail "Auth key login through provision.sh failed"
! grep -qF 'kTESTvalidvalid' /tmp/ssh-argv.log || fail "The Tailscale auth key appeared in an ssh command line"
! grep -qF -- "$cf_token" /tmp/ssh-argv.log || fail "The Cloudflare token appeared in an ssh command line"
! grep -qF 'kTESTvalidvalid' /tmp/remote-run4.log || fail "The auth key was printed"
grep -q -- '--tailscale-authkey-file' /tmp/ssh-argv.log || fail "provision.sh did not forward the auth key file"
[ -e /tmp/ts-key ] || fail "provision.sh deleted the local key file"
! compgen -G '/tmp/motica-install.*' >/dev/null || fail "provision.sh left secrets in /tmp on the target"
echo "Secrets went over ssh stdin only and were removed from the target"

step "cloudflared start and readiness (systemd and the tunnel's ready endpoint simulated)"
mkdir -p /tmp/ready-dir
printf 'ok' >/tmp/ready-dir/ready
# shellcheck disable=SC1090,SC2034,SC2317
(
  source "$INSTALLER"
  CLOUDFLARE=1
  CLOUDFLARED_READY_TIMEOUT=4
  systemd_running() { return 0; }
  systemctl() { echo "systemctl $*" >>/tmp/systemctl.log; }
  : >/tmp/systemctl.log
  python3 -m http.server 20241 --bind 127.0.0.1 --directory /tmp/ready-dir >/dev/null 2>&1 &
  server_pid=$!
  sleep 1
  start_cloudflared
  [ "$CLOUDFLARE_CONNECTED" = "1" ] || exit 1
  kill "$server_pid"
  wait "$server_pid" 2>/dev/null || true
) || fail "start_cloudflared failed against a ready tunnel"
grep -q 'systemctl enable --quiet motica-cloudflared.service' /tmp/systemctl.log || fail "cloudflared not enabled"
grep -q 'systemctl start motica-cloudflared.service' /tmp/systemctl.log || fail "cloudflared not started"
# shellcheck disable=SC2016
expect_failure "tunnel that never connects" "did not connect within 4 s" \
  bash -c 'source "$1"; CLOUDFLARE=1; CLOUDFLARED_READY_TIMEOUT=4; systemd_running() { return 0; }; systemctl() { :; }; start_cloudflared' _ "$INSTALLER"

pkill -x mosquitto 2>/dev/null || true
pkill -x sshd 2>/dev/null || true
echo "OK"
