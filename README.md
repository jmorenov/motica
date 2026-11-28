# Motica

Home Assistant adaptado a cada cliente, en un mini PC instalado en su casa: una base compartida,
instalación y reinstalación con un botón, acceso remoto y monitorización desde un servidor central
propio, y lo particular de cada casa guardado en la nube.

El repo está en la **fase 0**: la spec y una prueba del supuesto de más riesgo. Todavía no instala
nada.

- [docs/SPEC.md](docs/SPEC.md): qué construimos, decisiones tomadas, arquitectura, riesgos,
  preguntas abiertas y fases.
- [pruebas/ha-core-debian.sh](pruebas/ha-core-debian.sh): instala y arranca Home Assistant Core en
  un Debian limpio, sin Docker.

## Ejecutar la prueba

En un contenedor desechable (Docker solo se usa aquí, para tener un Debian limpio; en las casas no
hay Docker):

```bash
docker run --rm --platform linux/amd64 -v "$PWD/pruebas:/pruebas:ro" debian:13 bash /pruebas/ha-core-debian.sh
```

Termina con `OK` si Home Assistant responde en el puerto 8123. Para probar una versión concreta
antes de fijarla, pasa `-e HA_VERSION=2026.11.3` (y `-e PYTHON_VERSION=3.14`) a `docker run`.
