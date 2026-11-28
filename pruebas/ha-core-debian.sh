#!/usr/bin/env bash
# Prueba de humo: Home Assistant Core en Debian, sin Docker, con Python gestionado por uv.
#
# Comprueba el supuesto de más riesgo de la spec (docs/SPEC.md, «Riesgos»): que la instalación
# Core, que Home Assistant ya no mantiene, sigue instalándose y arrancando en un Debian limpio.
#
# Se ejecuta como root en un Debian recién instalado o en un contenedor desechable:
#   docker run --rm --platform linux/amd64 -v "$PWD/pruebas:/pruebas:ro" debian:13 \
#     bash /pruebas/ha-core-debian.sh
#
# Variables: PYTHON_VERSION (por defecto 3.14), HA_VERSION (vacía = la última publicada),
# ESPERA_ARRANQUE (segundos que se espera a que responda la web, por defecto 600).
set -euo pipefail

PYTHON_VERSION="${PYTHON_VERSION:-3.14}"
HA_VERSION="${HA_VERSION:-}"
ESPERA_ARRANQUE="${ESPERA_ARRANQUE:-600}"
RAIZ=/opt/homeassistant
DATOS=/var/lib/homeassistant

paso() { printf '\n== %s (%ss)\n' "$1" "$SECONDS"; }

paso "Paquetes del sistema"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends ca-certificates curl build-essential >/dev/null
. /etc/os-release && echo "Debian ${VERSION_ID} (${VERSION_CODENAME}), $(uname -m)"

paso "uv"
curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh >/dev/null
uv --version

paso "Usuario y entorno Python ${PYTHON_VERSION}"
useradd --system --create-home --home-dir "$DATOS" --shell /usr/sbin/nologin homeassistant
install -d -o homeassistant -g homeassistant "$RAIZ" "$DATOS/config"
como_ha() { runuser -u homeassistant -- env HOME="$DATOS" "$@"; }
como_ha uv venv --quiet --python "$PYTHON_VERSION" "$RAIZ/venv"
"$RAIZ/venv/bin/python" --version

paso "Home Assistant ${HA_VERSION:-última versión}"
como_ha uv pip install --quiet --python "$RAIZ/venv/bin/python" "homeassistant${HA_VERSION:+==$HA_VERSION}"
echo "Home Assistant $("$RAIZ/venv/bin/hass" --version)"

paso "Arranque"
como_ha "$RAIZ/venv/bin/hass" -c "$DATOS/config" >"$DATOS/hass.log" 2>&1 &
pid=$!
codigo=000
limite=$((SECONDS + ESPERA_ARRANQUE))
while [ "$SECONDS" -lt "$limite" ]; do
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "Home Assistant ha terminado antes de responder."
    break
  fi
  codigo="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8123/ || true)"
  [ "$codigo" = 200 ] || [ "$codigo" = 302 ] && break
  sleep 5
done
kill "$pid" 2>/dev/null || true

paso "Resultado"
errores="$(grep -c ' ERROR ' "$DATOS/hass.log" || true)"
echo "HTTP ${codigo} en :8123 · ${errores} líneas ERROR en el registro"
if [ "$codigo" != 200 ] && [ "$codigo" != 302 ]; then
  tail -n 40 "$DATOS/hass.log"
  echo "FALLO"
  exit 1
fi
grep ' ERROR ' "$DATOS/hass.log" | cut -c1-220 | head -n 10 || true
echo "OK"
