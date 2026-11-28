# Motica — spec inicial

Estado: **borrador para revisar**. Fecha: 2026-11-28.

Recoge lo acordado al analizar `ier-homelab` y `motica-web` y decidir sobre qué base construir el
producto. Lo que aquí figura como decisión está tomado; lo que está por validar o por decidir va en
[Riesgos](#riesgos-y-supuestos-por-validar) y en [Preguntas abiertas](#preguntas-abiertas).

## Qué construimos

Un Home Assistant adaptado a cada cliente, en un mini PC que se instala en su casa. La base es
común a todos; cada casa añade sus estancias, dispositivos, escenas y parámetros.

Cuatro requisitos mandan sobre todo lo demás:

1. **Instalar y reinstalar con un botón.** Poner en marcha un servidor nuevo, o rehacer uno que ha
   muerto, no puede exigir pasos manuales ni conocimiento de la casa.
2. **Home Assistant directo en el servidor, sin Docker.**
3. **Acceso remoto y monitorización.** Entramos al servidor y al Home Assistant de cada casa desde
   fuera, y sabemos cómo está cada una sin que nos llame el cliente.
4. **Lo propio de cada cliente vive en la nube.** Con la base y lo guardado en la nube se
   reconstruye la casa entera.

Y un principio heredado del homelab que no se negocia: **la casa funciona sola**. Si se cae
Internet o nuestro servidor central, las luces, el clima y los avisos locales siguen igual. Lo
remoto es para nosotros y para la comodidad del cliente, nunca una dependencia.

## Punto de partida

### `ier-homelab`

La casa de Ignacio en producción y, dentro de `clientes/`, la definición del producto.

- Domótica en Docker Compose (22 imágenes): Home Assistant, Node-RED, Zigbee2MQTT, Mosquitto,
  Traefik, Pi-hole, Grafana y VictoriaMetrics, más servicios nativos del host.
- 799 ficheros: 81.600 líneas de Markdown y 27.700 de Python. 1.527 commits en diez semanas, el
  55 % de documentación. Lo opera un agente (OpenCode) con guardarraíles en código.
- 484 tests unitarios que pasan (2 fallan fuera de Linux por leer `/proc`). Sin CI.
- El vault `clientes/` contiene el catálogo: 57 dispositivos, 16 escenarios, 5 complementos,
  10 notificaciones y 11 dominios, con fiabilidad medida en uso real.
- Limitaciones para replicarlo: el dominio y la IP del servidor están escritos a mano en unos
  20 ficheros, 13 imágenes van con `latest` o `stable`, y la lógica de la casa vive repartida entre
  automatizaciones de Home Assistant y flujos de Node-RED.

### `motica-web`

El escaparate privado: catálogo y configurador de plano por cliente.

- Astro + React en Cloudflare Pages, con Functions, D1 y Access. 98 ficheros.
- La API valida bien la identidad y la autorización por cliente y rol.
- Sin tests ni lint; el configurador ocupa unas 6.000 líneas en tres ficheros.
- Su contenido se genera desde el vault con `catalogo-web.py`. Hoy coincide byte a byte, pero la
  puerta `sync:check` no compara de verdad y el exportador no tiene tests.

### Qué se reutiliza y qué no

| Se reutiliza | De dónde |
|---|---|
| El catálogo como definición del producto: escenarios, dispositivos, fiabilidad | `clientes/catalogo/` |
| Los ids estables (nombre de fichero) como clave entre catálogo, web y casa | contrato de `motica-web` |
| Zigbee2MQTT + Mosquitto y los dispositivos ya probados con ellos | `ha/zigbee2mqtt/` |
| Principios de diseño: la entidad es la fuente de verdad, un aviso cumple lo que promete, las redes de seguridad viven en Home Assistant | `AGENTS.md` del homelab |
| Estándares y linter de automatizaciones | `lint-ha.py`, skill `ha-automatizaciones` |
| Copias cifradas con restic y su procedimiento de restauración | `host/copias/` |
| Alertas, paneles y formato de avisos | `victoriametrics/`, `grafana/`, `host/notificador/` |
| Comprobaciones de salud del servidor | `host/deckard-salud/`, `host/latido/` |
| Hook contra secretos en commits | `.githooks/pre-commit` |
| Configuraciones por cliente y modelo de roles | `motica-web` |

| No se reutiliza | Por qué |
|---|---|
| Docker Compose, Traefik, Pi-hole | Requisito 2 y simplicidad por casa |
| cloudflared y Tailscale | No queremos depender de un proveedor para entrar en las casas |
| Flujos de Node-RED | Difíciles de parametrizar por cliente; su lógica se porta a Home Assistant |
| Flujo de trabajo con OpenCode y Viciomapp | Ligado al servidor de una persona |
| Valores fijos de dominio, IP y nombres | Cada casa los recibe de su manifiesto |

## Decisiones

| Tema | Decisión | Descartado |
|---|---|---|
| Sistema del mini PC | Debian estable | Home Assistant OS (usa contenedores por dentro) |
| Home Assistant | Core en un entorno Python, como servicio de systemd | Container; Supervised |
| Actualizaciones | Las gestionamos nosotros: versión fijada en el repo, cambio con vuelta atrás | El botón «Actualizar» de Home Assistant, que esta instalación no tiene |
| Zigbee | Zigbee2MQTT + Mosquitto, nativos | ZHA (obligaría a revalidar el catálogo) |
| Automatizaciones | Solo Home Assistant: paquetes YAML y plantillas | Node-RED |
| Acceso remoto | WireGuard hacia un servidor central nuestro; Caddy publica la URL de cada casa | Tailscale, Cloudflare Tunnel, Headscale, NetBird, Pangolin |
| Monitorización | Central, con métricas: VictoriaMetrics + Grafana + alertas | Solo latido; servicio externo |
| Lo propio del cliente | Base de datos en el servidor central con historial de versiones, más copias cifradas del estado | Un repo por cliente; solo copias |
| Base compartida | En este repo, con versiones | — |

Dos de estas decisiones tienen un coste que conviene tener presente:

- **Home Assistant Core ya no tiene soporte oficial.** El proyecto retiró en 2025 las instalaciones
  Core y Supervised y hoy solo mantiene Home Assistant OS y Container. El paquete se sigue
  publicando y se sigue pudiendo actualizar, pero quien lo mantiene en nuestras casas somos
  nosotros. No hay complementos: todo lo que acompaña a Home Assistant lo instalamos nativo.
- **«Sin depender de terceros» exige un servidor nuestro.** El software es libre; el punto de
  encuentro en Internet es un servidor alquilado (unos 5 €/mes al empezar). Aloja a la vez el
  acceso remoto, la monitorización, la base de datos y las copias.

## Arquitectura

```mermaid
flowchart LR
  subgraph casa["Casa del cliente (mini PC, Debian)"]
    ha["Home Assistant Core"]
    z2m["Zigbee2MQTT"]
    mq["Mosquitto"]
    ag["Agente motica"]
    met["Recogida de métricas"]
    cop["Copias (restic)"]
    z2m --- mq --- ha
  end

  subgraph central["Servidor central (nuestro)"]
    wg["WireGuard"]
    caddy["Caddy (HTTPS)"]
    api["API + base de datos"]
    vm["VictoriaMetrics + alertas"]
    graf["Grafana"]
    alm["Almacén de copias"]
  end

  repo["Repo motica: base + instalador"]
  nosotros["Nosotros"]
  cliente["Cliente, fuera de casa"]
  movil["Cliente, en casa"]

  casa == "túnel WireGuard, lo abre la casa" ==> wg
  ag --> api
  met --> vm
  cop --> alm
  repo --> ag
  nosotros --> wg
  cliente --> caddy --> ha
  movil -. "red local, sin Internet" .-> ha
  vm --> graf
```

Tres piezas:

- **La casa.** Un mini PC x86 con Debian. Lleva Home Assistant, Zigbee2MQTT y Mosquitto como
  servicios de systemd, más un agente pequeño que la mantiene al día, la recogida de métricas y las
  copias. Solo abre conexiones hacia fuera: no hay que tocar el router del cliente.
- **El servidor central.** Uno para todas las casas. Termina los túneles, publica las URL de los
  clientes, guarda lo propio de cada casa, recibe métricas y copias, y avisa cuando algo va mal.
- **Este repo.** La base compartida, el instalador de la casa y el del servidor central.

## Instalar y reinstalar

Instalar una casa nueva y rehacer una que ha muerto son **la misma operación**. La única diferencia
es que en la segunda ya existe una copia que restaurar.

1. **Alta en el central.** Se crea el cliente: su manifiesto, su par de claves de WireGuard, su
   clave de copias y un código de alta de un solo uso que caduca.
2. **El botón.** En el mini PC se ejecuta un único comando con ese código. En una segunda fase será
   un USB que instala Debian desatendido y lanza el comando solo.
3. **Lo que hace el instalador**, sin preguntar nada:
   1. Prepara el sistema: usuarios, SSH solo con clave, actualizaciones de seguridad automáticas.
   2. Canjea el código de alta y recibe del central los secretos y el manifiesto de esa casa.
   3. Levanta el túnel WireGuard. Desde aquí ya podemos entrar aunque algo falle después.
   4. Instala Mosquitto, Zigbee2MQTT y Home Assistant en las versiones que fija el repo.
   5. Genera la configuración: base compartida + manifiesto del cliente.
   6. Si hay copia de esa casa, restaura el estado: emparejamientos Zigbee, usuarios, lo creado
      desde la interfaz.
   7. Activa métricas, copias y el agente, y comprueba que todo responde antes de dar el alta por
      buena.

El instalador se puede volver a ejecutar sobre una casa ya instalada sin romper nada: converge al
estado que toca. Eso es lo que hace segura la reinstalación y lo que usa el agente para actualizar.

Queda fuera de «un botón» lo físico: enchufar el coordinador Zigbee y, en una casa nueva, emparejar
los dispositivos. En una reinstalación los emparejamientos vuelven con la copia.

## Actualizaciones

- El repo fija la versión de cada pieza: Home Assistant, Python, Zigbee2MQTT, Node.js, Mosquitto.
  Una versión del repo es un conjunto probado junto.
- Cada versión de Home Assistant se instala en su propio entorno, al lado del anterior. Cambiar es
  mover un enlace y reiniciar; volver atrás, lo mismo al revés.
- Antes de actualizar se hace una copia. Después se comprueba que Home Assistant responde y que
  Zigbee2MQTT está conectado. Si no, se vuelve atrás sola y avisa.
- El despliegue va por anillos: primero una casa de pruebas nuestra, después el resto. El central
  guarda qué versión le toca a cada casa y el agente de la casa la aplica.
- El sistema operativo recibe solo los parches de seguridad de Debian, de forma automática.

## Acceso remoto

- **Nosotros.** Cada casa abre un túnel WireGuard hacia el central y lo mantiene vivo. Por él
  entramos por SSH y a la web de Home Assistant. Las casas no se ven entre sí: el central no
  encamina tráfico de una a otra.
- **El cliente, fuera de casa.** Caddy publica `cliente.<dominio>` con HTTPS y reenvía a su Home
  Assistant por el túnel. La identidad la pone Home Assistant, con segundo factor.
- **El cliente, en casa.** Entra por la red local, directo al mini PC. No pasa por Internet.
- **SSH.** Solo con clave, solo por el túnel y la red local, solo para quienes figuren en el repo.

## Monitorización

- Cada casa envía métricas al central por el túnel: salud del servidor (disco, memoria,
  temperatura, servicios), salud de Home Assistant y de Zigbee (dispositivos caídos, pilas, última
  copia, versión instalada). Si se queda sin conexión, las guarda y las manda al volver.
- El central las almacena en VictoriaMetrics con la etiqueta del cliente y las enseña en Grafana,
  con un panel de todas las casas y otro por casa.
- Las alertas siguen el patrón del homelab: un título que se entiende solo, el detalle plegado, y
  solo se avisa de lo que exige hacer algo. Una casa que deja de mandar datos es una alerta.
- Al central lo vigila algo ajeno a él. Si no, su caída sería silenciosa.

Por defecto solo salen de la casa **métricas de salud**. El histórico de sensores (presencia,
temperaturas, consumos) se queda en el Home Assistant local hasta decidir qué se sube y con qué
permiso del cliente.

## Lo propio de cada cliente

Hay tres clases de datos y cada una vive en un sitio:

| Qué | Dónde vive | Cómo vuelve en una reinstalación |
|---|---|---|
| **Base compartida**: los escenarios del catálogo hechos automatización, plantillas, paneles, avisos | Este repo | El instalador la descarga |
| **Manifiesto del cliente**: estancias, dispositivos y dónde están, escenarios activos y sus parámetros, personas, avisos | Base de datos del central, con historial | El instalador lo pide y genera la configuración |
| **Estado**: emparejamientos Zigbee, usuarios y contraseñas, lo que el cliente crea desde la interfaz, histórico local | Copias cifradas | Se restaura la última copia |

### El manifiesto

Un documento por casa que dice qué tiene y qué hace, con los ids del catálogo:

```yaml
cliente: ejemplo
casa:
  zona_horaria: Europe/Madrid
estancias:
  - id: salon
    nombre: Salón
dispositivos:
  - modelo: hue-motion-sml003        # id del catálogo
    nombre: Movimiento salón
    estancia: salon
escenarios:
  - id: luz-por-presencia            # id del catálogo
    estancia: salon
    parametros:
      apagar_tras_minutos: 5
```

Cada cambio del manifiesto es una versión nueva en la base de datos: se sabe quién cambió qué y
cuándo, y se puede volver a una anterior. Es el mismo dato que hoy guarda el configurador de
`motica-web`, así que a medio plazo el configurador escribe el manifiesto y la casa lo aplica.

### Por qué la base va aparte

Si cada casa existiera solo como su copia, arreglar un escenario obligaría a repetir el arreglo a
mano en cada una, y al cabo de un año habría tantas versiones como clientes. Con la base en el repo,
un arreglo se hace una vez y llega a todas.

### Lo generado y lo del cliente no se pisan

La configuración que genera el instalador va en una carpeta propia que se reescribe en cada
despliegue. Lo que el cliente o nosotros creamos desde la interfaz de Home Assistant va en otra que
el instalador nunca toca y que viaja en las copias.

### Copias

- Diarias y antes de cada actualización, cifradas en la casa con una clave propia de esa casa.
- El almacén del central solo deja añadir: una casa comprometida no puede borrar sus copias.
- El central replica las copias a un segundo sitio fuera de él.
- Una copia que no se ha restaurado nunca no cuenta: la reinstalación de la casa de pruebas se
  ensaya de forma periódica.

## Seguridad

- **El central es la pieza más sensible**: llega a todas las casas. Acceso con segundo factor,
  mínimo de personas, copias propias y registro de quién entra dónde.
- **Los secretos no van al repo.** Viven cifrados en el central y la casa los recibe en el alta. El
  repo lleva un hook que bloquea secretos, como el del homelab.
- **Cada casa tiene sus propias claves** de túnel, de copias y de Home Assistant. Perder un mini PC
  compromete esa casa y ninguna otra; su acceso se revoca en el central.
- **Datos personales.** Entrar en remoto a una vivienda y guardar datos suyos en la nube exige que
  el contrato con el cliente lo diga y lo autorice.

## Estructura prevista del repo

```
motica/
├── docs/            spec y decisiones
├── instalador/      el botón y lo que instala cada pieza de la casa
├── base/            configuración compartida de Home Assistant y Zigbee2MQTT
├── manifiesto/      esquema del manifiesto y un cliente de ejemplo
├── central/         instalación del servidor central y su API
├── versiones.yml    versión fijada de cada pieza
└── pruebas/         pruebas que se ejecutan en un Debian limpio
```

Hoy existen `docs/` y `pruebas/`. Lo demás se crea en la fase que lo necesita.

## Riesgos y supuestos por validar

| Riesgo | Qué hacemos |
|---|---|
| Una versión nueva de Home Assistant deja de instalarse o de arrancar fuera de un contenedor | `pruebas/ha-core-debian.sh` lo comprueba en un Debian limpio antes de fijar cada versión. Hoy pasa: ver abajo |
| Home Assistant pide un Python más nuevo que el de Debian | El instalador trae su propio Python con `uv` |
| Integraciones que necesitan librerías del sistema o complementos | Se listan al portar cada escenario; lo que no funcione sin complemento no entra en el catálogo |
| Portar la lógica de Node-RED a Home Assistant cuesta más de lo previsto | Se porta escenario a escenario, empezando por los primeros que se ofrecen a clientes |
| El central cae | La casa sigue funcionando; se pierde acceso remoto y monitorización hasta que vuelve. Se reconstruye con su propio instalador y sus copias |
| Lo que el cliente cambia desde la interfaz choca con lo generado | Carpetas separadas; pendiente de probar con casos reales |
| Todo depende de una persona | Este repo y esta spec deben bastar para que otra instale una casa |

### Prueba del supuesto de más riesgo

`pruebas/ha-core-debian.sh`, ejecutada el 2026-11-28 en un contenedor desechable de Debian 13
(x86_64): **pasa**.

| Qué | Resultado |
|---|---|
| Python | 3.14.10, instalado con `uv` (Debian 13 trae uno más antiguo) |
| Home Assistant | 2026.11.3, la última publicada, instalada sin compilar nada |
| Arranque | La web responde en el puerto 8123 a los pocos segundos |
| Tiempo total | 67 segundos, de Debian limpio a Home Assistant respondiendo |
| Errores en el registro | Uno: falta `ffmpeg`, que la prueba no instala. El instalador real lo incluirá |

Lo que la prueba **no** cubre: systemd (en el contenedor Home Assistant se lanza a mano), hardware
real, Zigbee, y el comportamiento tras varias horas o tras una actualización entre versiones.

## Preguntas abiertas

1. **Dominio y proveedor** del servidor central, y en qué país se aloja.
2. **Instalación de Debian**: ¿USB desatendido desde el principio, o Debian a mano y un comando
   mientras haya pocas casas?
3. **Coordinador Zigbee**: USB o por red (el homelab usa uno por red).
4. **Qué datos de sensores suben al central**, si alguno, y con qué consentimiento.
5. **Base de datos**: ¿la del central sustituye a la D1 de `motica-web` o conviven?
6. **Acceso del cliente desde fuera**: ¿basta el inicio de sesión de Home Assistant con segundo
   factor o queremos una barrera más delante?
7. **Avisos**: a qué canal llegan las alertas y quién responde.
8. **Ritmo de actualizaciones** y cuánto tiempo pasa una versión en la casa de pruebas.
9. **Fuera de la primera versión**: voz, cámaras, Matter, energía solar. ¿Alguno es imprescindible
   para el primer cliente?
10. **Dónde vive el catálogo**: sigue en el vault del homelab o se trae a este repo.

## Fases

| Fase | Qué entrega | Hecho cuando |
|---|---|---|
| 0 | Esta spec y la prueba de Home Assistant Core en Debian | Revisada por los socios |
| 1 | Casa mínima: instalador que deja Home Assistant, Zigbee2MQTT y Mosquitto en un Debian limpio | Un comando levanta una casa vacía en una máquina virtual |
| 2 | Central mínimo: WireGuard, Caddy y alta de una casa | Entramos por SSH y por web a la casa de pruebas desde fuera |
| 3 | Copias y restauración | Se borra la casa de pruebas y vuelve igual con el mismo comando |
| 4 | Monitorización central | Apagar la casa de pruebas genera un aviso |
| 5 | Manifiesto, generador y primeros escenarios portados | La casa de pruebas ejecuta un escenario del catálogo definido solo en su manifiesto |
| 6 | Actualizaciones por anillos con vuelta atrás | Una versión rota se revierte sola en la casa de pruebas |
| 7 | Integración con `motica-web` | El configurador escribe el manifiesto |
