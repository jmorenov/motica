#!/usr/bin/env bash
# Smoke test: Home Assistant Core on Debian, without Docker, with Python managed by uv.
#
# Checks the riskiest assumption in the spec (docs/SPEC.md, "Risks"): that the Core installation
# method, which Home Assistant no longer maintains, still installs and starts on a clean Debian.
#
# Run it as root on a freshly installed Debian or in a throwaway container, from the repository root:
#   docker run --rm --platform linux/amd64 -v "$PWD:/repo:ro" debian:13 \
#     bash /repo/tests/ha-core-debian.sh
#
# uv is the version pinned in versions.yml, verified by SHA-256.
# Variables: PYTHON_VERSION (default 3.14), HA_VERSION (empty = latest release),
# STARTUP_TIMEOUT (seconds to wait for the web interface to answer, default 600).
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PYTHON_VERSION="${PYTHON_VERSION:-3.14}"
HA_VERSION="${HA_VERSION:-}"
STARTUP_TIMEOUT="${STARTUP_TIMEOUT:-600}"
INSTALL_DIR=/opt/homeassistant
DATA_DIR=/var/lib/homeassistant

step() { printf '\n== %s (%ss)\n' "$1" "$SECONDS"; }
pin() { awk -F: -v k="$1" '$1 == k { sub(/^[^:]*:[[:space:]]*/, ""); sub(/[[:space:]]+#.*$/, ""); gsub(/"/, ""); print; exit }' "$REPO_DIR/versions.yml"; }

step "System packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends ca-certificates curl build-essential >/dev/null
# shellcheck disable=SC1091
. /etc/os-release && echo "Debian ${VERSION_ID} (${VERSION_CODENAME}), $(uname -m)"

step "uv $(pin uv)"
curl -fsSL -o /tmp/uv.tar.gz "https://github.com/astral-sh/uv/releases/download/$(pin uv)/uv-x86_64-unknown-linux-gnu.tar.gz"
printf '%s  /tmp/uv.tar.gz\n' "$(pin uv_sha256)" | sha256sum -c --quiet - || { echo "FAIL: uv checksum mismatch"; exit 1; }
tar -xzf /tmp/uv.tar.gz -C /tmp
install -m 0755 /tmp/uv-x86_64-unknown-linux-gnu/uv /usr/local/bin/uv
uv --version

step "User and Python ${PYTHON_VERSION} environment"
useradd --system --create-home --home-dir "$DATA_DIR" --shell /usr/sbin/nologin homeassistant
install -d -o homeassistant -g homeassistant "$INSTALL_DIR" "$DATA_DIR/config"
as_ha() { runuser -u homeassistant -- env HOME="$DATA_DIR" "$@"; }
as_ha uv venv --quiet --python "$PYTHON_VERSION" "$INSTALL_DIR/venv"
"$INSTALL_DIR/venv/bin/python" --version

step "Home Assistant ${HA_VERSION:-latest release}"
as_ha uv pip install --quiet --python "$INSTALL_DIR/venv/bin/python" "homeassistant${HA_VERSION:+==$HA_VERSION}"
echo "Home Assistant $("$INSTALL_DIR/venv/bin/hass" --version)"

step "Startup"
as_ha "$INSTALL_DIR/venv/bin/hass" -c "$DATA_DIR/config" >"$DATA_DIR/hass.log" 2>&1 &
pid=$!
status=000
deadline=$((SECONDS + STARTUP_TIMEOUT))
while [ "$SECONDS" -lt "$deadline" ]; do
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "Home Assistant exited before answering."
    break
  fi
  status="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8123/ || true)"
  { [ "$status" = 200 ] || [ "$status" = 302 ]; } && break
  sleep 5
done
kill "$pid" 2>/dev/null || true

step "Result"
errors="$(grep -c ' ERROR ' "$DATA_DIR/hass.log" || true)"
echo "HTTP ${status} on :8123 · ${errors} ERROR lines in the log"
if [ "$status" != 200 ] && [ "$status" != 302 ]; then
  tail -n 40 "$DATA_DIR/hass.log"
  echo "FAIL"
  exit 1
fi
grep ' ERROR ' "$DATA_DIR/hass.log" | cut -c1-220 | head -n 10 || true
echo "OK"
