# Monitor de seguridad (PWA) — ataques e ingresos de dev y QA

App web instalable (celular o PC) en **https://galeriadev.pardelentes.com/monitor/** que muestra, para los
dos servidores, lo que intenta entrar y lo que entra. Hecha y publicada el 02/10/2026; versión 1.1 (más liviana,
con cuenta regresiva y rastro de cada actualización) el mismo día; versión 1.2 (06/10/2026): los ingresos SSH que
vienen de GitHub Actions (los despliegues) llevan la marca «GitHub Actions».

**Cómo entrar:** con la cuenta de Galería **de dev** de un SuperAdmin (correo y contraseña, o «Iniciar sesión con
Google»), o con «Usar mi sesión abierta de Galería» si ya hay una sesión de Galería dev abierta en ese navegador.
No hay usuarios aparte: otro rol entra pero no ve datos (nginx devuelve 403). Para instalarla: «Instalar app»
en Chrome o Edge, «Agregar a pantalla de inicio» en el iPhone. Al pulsar «Salir» no queda nada en el dispositivo.

## Qué muestra

- **Cuenta regresiva** arriba a la derecha: «Próxima actualización en 42 s», al ritmo del servidor. Al llegar los
  datos dice «✓ Actualizado · +12 eventos nuevos» y queda «Última: 17:45:12». **Historial**: las últimas 12
  actualizaciones con lo que trajo cada una (o si el servidor no respondió). Lo que llegó en la última queda
  marcado: raya a la izquierda en las tablas y «+N» en las cifras de 24 horas y en cada servidor.
- **Defensas**: firewall, fail2ban, SSH solo con llave, SQL cerrado, puertos abiertos, parches pendientes,
  certificados, respaldo y si el recolector está al día; avisos cuando algo falla.
- **Cifras** de 24 h, 7 o 30 días: intentos y escaneos de SSH, bloqueos del firewall (con el puerto), baneos de
  fail2ban, pedidos web sospechosos (`/.env`, `wp-login`, IP directa…), logins SQL fallidos, ingresos
  rechazados en la app, ingresos, IP atacantes distintas. Las de 7 y 30 días se recalculan cada 10 y 20 minutos.
- **Actividad** por hora o por día (barras por tipo, ▲ = hubo ingresos), **IP que más atacan** con país (en
  español), usuarios que probaron, puertos y si siguen baneadas (clic → todo lo que hizo esa IP), **usuarios** que
  prueban por SSH, **puertos** tocados, **rutas web** sospechosas («/.env → 200 con la portada de la app» = no
  encontró nada).
- **Ingresos**: SSH aceptados (con la llave usada: «pardelentes@gmail.com», «github-actions-prod») e ingresos a
  la aplicación con el correo (desde Api #121, `AUTH.*` en `AuditoriaSeguridad`). Los SSH que vienen de las
  máquinas de **GitHub Actions** (cada despliegue a dev o QA entra con una IP distinta y de cualquier país, casi
  siempre de EE. UU. o Reino Unido) llevan la marca «GitHub Actions» bajo la IP, y la cifra de Ingresos dice
  cuántos fueron de GitHub («365 SSH (32 de GitHub)»). Sirve para no confundir un despliegue con una intrusión;
  ver «GitHub Actions» más abajo para lo que la marca no prueba.
- **Eventos** (los 300 más recientes, con filtros y buscador), **baneos**, **puertos del servidor**, **SQL Server**
  (historia de intentos desde el primer registro, IP que más lo atacaron, quién está conectado ahora),
  **tráfico web** de 48 h y el **servidor** (carga, memoria, disco, contenedores).

## Cómo funciona

```
QA, en el segundo :00 de cada minuto          dev, en el :15                          PWA
recolector.py ──► publico/qa.json ──HTTPS──► recolector.py ──► publico/todo.json ──► nginx /monitor/datos/todo.json
(solo la IP de dev y con la clave)            (dev + QA, «proximo»)                    solo si la API dice que el
                                                                                       token es de un SuperAdmin
```

- **Recolector** (`recolector.py`, Python 3.8, solo biblioteca estándar): lee cada fuente desde donde quedó
  (inodo y posición) — `auth.log`, `fail2ban.log`, `kern.log` (GALERIA-BLOQUEO), `nginx/monitor.log`, el errorlog
  del SQL (desde el disco del servidor, sin entrar al contenedor) y `AuditoriaSeguridad` — y guarda 30 días de
  eventos en `/var/lib/galeria-monitor/eventos.sqlite3`. Los logins fallidos del SQL quedan como totales por día,
  IP y usuario desde el comienzo del registro y por minuto e IP los últimos 31 días (`sql_minutos`); el detalle de
  cada intento, solo de 3 días. Si cambia cómo se guarda el SQL se sube `SQL_VERSION` y relee la historia una vez.
- **Liviano** (servidores de 2 núcleos y 1,9 GB): una vuelta normal dura ~0,6 s, usa ~0,5 s de CPU y ~20 MB de
  memoria (antes 4–6 s, 3–5 s de CPU y 15 comandos por vuelta). Lo que cambia poco se recalcula cada tanto:
  7 y 30 días (10 y 20 min), contenedores y puertos (5 min), baneadas (solo si hubo baneos, o cada 10 min),
  `sshd -T` (10 min), parches (solo si cambió la lista de paquetes), certificados (6 h), respaldos (1 h).
  Entre vueltas no queda ningún proceso; nunca pasa de 256 MB (`MemoryLimit`); una vuelta a la vez (candado en
  `/run/galeria-monitor.lock`). Cada hora poda lo que crecería sin tope (países de IP que ya no están, la cola de
  IP y usuarios del SQL) y deja que SQLite reoptimice. En el journal solo escribe avisos; systemd igual anota
  que la vuelta empezó y terminó.
- **dev ← QA por HTTPS**: dev pide `https://qa.arrendandogamarra.com/__galeria-monitor/qa.json` con la cabecera
  `X-Galeria-Monitor` (clave en `/etc/galeria-monitor.secreto` de los dos servidores, 600, nunca en el repo).
  nginx de QA solo responde a la IP de dev con esa clave (sin clave 404, otra IP 403), comprimido (~23 KB), y
  no lo anota en sus registros. Reemplazó la conexión SSH de cada minuto, que en QA levantaba y bajaba la sesión
  de root (~50 veces por hora) y llenaba el journal.
- **GitHub Actions** (versión 1.2): GitHub publica las IP de sus máquinas en `https://api.github.com/meta` (clave
  `actions`: ~7 mil bloques que, unidos, son ~2 mil IPv4 y ~600 IPv6). Cada servidor baja esa lista una vez al día
  (si falla, reintenta a la hora y sigue con la anterior; avisa si tiene más de 3 días o si no hay ninguna), la
  guarda ya procesada en `/var/lib/galeria-monitor/github-actions.json` (~90 KB, se lee en menos de 1 ms por vuelta)
  y, al armar el JSON, pone `github` como décimo dato de cada fila de **ingreso SSH** que viene de esos rangos y
  cuenta cuántos hay en `kpi.<ventana>.ssh_ingresos_github`. Como se decide al armar el JSON y no al leer el log,
  también se marcan los ingresos viejos (los 30 días guardados).
  **Qué no prueba:** los rangos son bloques grandes de Azure (~28 millones de IPv4) que GitHub comparte con otros
  clientes, así que «viene de GitHub» no demuestra que fuera un despliegue nuestro. Por eso solo se marcan los
  ingresos SSH (para entrar hace falta una llave nuestra) y no los ataques, y la app lo avisa en el detalle: hay que
  cotejar la hora con la de los runs de Actions (así se confirmó el 06/10 que el ingreso de QA del 5/10 a las 12:17
  era el despliegue del release). Un despliegue deja 1 conexión (API) y 7 (front), una a un minuto de empezar el run.
  Para forzar una descarga: borrar `/var/lib/galeria-monitor/github-actions.json` y correr
  `systemctl start galeria-monitor.service`.
- **App** (`app/`): HTML, CSS y JS sin dependencias, gráficos dibujados a mano, modo claro y oscuro, instalable.
  Un solo pedido por minuto (`todo.json`, comprimido ~20 KB), justo después de que el servidor lo arma: el JSON
  trae `proximo` y la app corrige la hora con la cabecera `Date` si el equipo está desfasado más de 2 s. Si al
  pedir todavía no estaba, reintenta a los 3, 4, 6 y 10 s; si el servidor no responde, cada 30 s. Con la pestaña
  oculta no corre nada. Copia para ver sin conexión como mucho cada 5 minutos; «Salir» la borra.
- **Acceso**: la app pide entrar con la cuenta de Galería (usuario y clave, o Google) o usa la sesión abierta de
  Galería en el mismo navegador. Los datos solo salen si el token es de SuperAdmin.

## Archivos

| Archivo | Va en el servidor a |
|---|---|
| `recolector.py` | `/usr/local/lib/galeria-monitor/recolector.py` |
| `servidor/galeria-monitor.{dev,qa}.json` | `/etc/galeria-monitor.json` («segundo»: QA 0, dev 15) |
| `servidor/galeria-monitor.service` + `.timer` | `/etc/systemd/system/` (el timer con su segundo fijo) |
| `servidor/nginx-registro.conf` | `/etc/nginx/conf.d/galeria-monitor-registro.conf` (log con dominio y tipo) |
| `servidor/nginx-monitor.conf` (solo dev) | `/etc/nginx/snippets/galeria-monitor.conf` |
| `servidor/galeriadev.pardelentes.com` (solo dev) | `/etc/nginx/sites-enabled/` (agrega `/monitor/` y `X-Forwarded-For`) |
| `servidor/nginx-qa-datos.conf` (solo QA) | `/etc/nginx/snippets/galeria-monitor-qa.conf` (con la clave, 600), incluido en el sitio de QA |
| `app/` (solo dev) | `/var/www/galeria-monitor/` |
| *(lo crea el recolector)* | `/var/lib/galeria-monitor/github-actions.json`: rangos de GitHub Actions ya procesados (una vez al día) |
| `pruebas/` | solo en la PC: no se sube a los servidores (ver «Probarlo sin servidores») |

## Publicar o actualizar

```bash
bash Infra/monitor/publicar.sh
```
Crea la clave dev ← QA si falta (en QA) y la copia a dev pasando por la PC sin mostrarla; instala en QA y dev
(`servidor/instalar.sh`: si `nginx -t` falla, deja nginx como estaba); pone el sitio de galeriadev con respaldo
(`/root/galeriadev.pardelentes.com.antes-monitor-*`); prueba que dev traiga los datos de QA (y que sin la clave
dé 404); retira la llave SSH vieja (`monitor-dev-a-qa`) y corre la primera vuelta en cada servidor. Instala
también `geoip-bin` y `geoip-database` para el país de cada IP (sin conexión).

**Solo el recolector y la app** (como se publicó la 1.2, sin tocar nginx, el temporizador ni la clave dev ← QA):
subir `recolector.py` sin los CR de Windows (`sed 's/\r$//'`) a `/usr/local/lib/galeria-monitor/recolector.py.nuevo`,
comprobar que compila con el Python 3.8 del servidor, guardar el anterior como `recolector.py.antes-<tema>-<fecha>`
y `mv` encima (el servicio es de una sola vuelta por minuto: una vuelta en curso termina con el código viejo);
en dev, la app con `tar` a `/var/www/galeria-monitor.nuevo` y el cambio de carpetas de `instalar.sh` (el respaldo
queda en `/var/www/galeria-monitor.antes-<tema>`); después `systemctl start galeria-monitor.service` en QA y luego
en dev (dev le trae su JSON a QA).

## Pruebas hechas (02/10/2026)

- Seguridad: sin token, con token falso o con `alg: none`, los datos dan 401; `eventos.sqlite3`, otros archivos,
  rutas con `..`, `%2e%2e` o `%00` no entregan nada (404/400/401, o la portada de Galería); el permiso interno de
  nginx da 404; HTTP pasa a HTTPS; cabeceras CSP (sin scripts en línea), `X-Frame-Options: DENY`, `nosniff`,
  `no-referrer`. El JSON de QA: sin la clave 404, desde otra IP 403.
- HTML en la ruta, en el navegador (User-Agent) y en el usuario de SSH llega tal cual a los datos y la app lo
  muestra como texto (todo pasa por `esc()`; la CSP frenaría igual cualquier `onerror=`).
- Cifras contra las fuentes: baneadas de fail2ban, paquetes descartados por puerto, SSH de 24 h y logins SQL
  fallidos (total exacto y 24 h al minuto) cuadran con `fail2ban-client`, `iptables -L GALERIA-CERRADOS` y los
  registros.
- La auditoría de la API anota la IP real del que entra (no la del contenedor) gracias a `X-Forwarded-For`.
- Versión 1.1 en la PC con un servidor de prueba que imita el ciclo: cuenta regresiva, «✓ Actualizado · +N»,
  historial, filas marcadas, caída del servidor (503: aviso, reintento cada 30 s y recuperación) y celular a
  375 px (la cabecera fija ocupa 132 px).

## Pruebas de la marca «GitHub Actions» (06/10/2026)

- `pruebas/prueba_github.py [--red]` (50 comprobaciones, 55 con la lista de verdad; sirve en la PC y en los
  servidores, con Python 3.8 o más nuevo): rangos (primera y última dirección, IPv4 en IPv6, textos que no son IP), unir bloques que se tocan,
  respuestas rotas de GitHub, descarga una vez al día / reintento a la hora / aviso a los 3 días / sin lista /
  archivo en disco roto, y la salida de `armar` (solo los ingresos SSH llevan la marca; los ataques y la app no; las
  cifras de 24 h, 7 y 30 días; sin lista no se rompe). Con `--red` baja la lista de verdad. Pasó en la PC (3.11) y en
  QA y dev (3.8.2).
- `pruebas/integral_en_servidor.py`: corre el recolector nuevo en cada servidor sobre una copia de su base (no toca
  la viva). Con los eventos de verdad: los 7 ingresos de QA del 5/10 a las 12:17:11–12:17:27 desde 172.215.212.97
  (Reino Unido) y el de las 12:16:20 desde 128.203.198.72 (EE. UU.) salen marcados, igual que los despliegues de dev
  (llave `github-actions-prod`), y ningún ingreso desde la PC ni ningún ataque. La llave de despliegue de cada
  servidor aparece solo desde GitHub (47 de 47 en dev, 24 de 24 en QA) y la de la PC solo desde sus IP.
- La app con ese JSON (`pruebas/servidor_prueba.py`): la marca con el ícono de GitHub bajo la IP, la cifra
  «365 SSH (32 de GitHub)» en 7 días, el detalle de la IP con su aviso, modo claro y oscuro, celular a 375 px sin
  desplazamiento horizontal de la página, y con datos de un recolector viejo (sin el décimo dato) se ve igual que antes.
- Ya publicado: la primera vuelta con el código nuevo duró 1,5 s en cada servidor (con la descarga de la lista), sin
  avisos en el journal, `todo.json` de dev con los dos servidores y las filas de 10 datos.

## Probarlo sin servidores

`pruebas/servidor_prueba.py` (en `.claude/launch.json` como «monitor-prueba», puerto 8765) sirve `app/` en
`/monitor/` y `pruebas/todo-prueba.json` en `/monitor/datos/todo.json` sin pedir token; le pone la hora de ahora para
que corra la cuenta regresiva. Ese JSON (`{"servidores": {"dev": ..., "qa": ...}}`) se saca de cada servidor con
`pruebas/integral_en_servidor.py` (las instrucciones están en su encabezado). Lleva IP reales: no se deja en la
carpeta (se borra al terminar). Para entrar sin cuenta, en la consola del navegador:
`localStorage.setItem('monitor.token', 'x.' + btoa(JSON.stringify({token_type: 'access', exp: Date.now() / 1000 + 86400})) + '.y')`
y recargar (la app solo mira que tenga forma de «access» sin vencer; no vale contra ningún servidor de verdad).
El servidor de prueba de la sesión del 02/10 agregaba además eventos de prueba con IP de documentación (203.0.113.x).

## Deshacer

```bash
systemctl disable --now galeria-monitor.timer
rm -f /etc/nginx/conf.d/galeria-monitor-registro.conf /etc/nginx/snippets/galeria-monitor.conf /etc/galeria-monitor.secreto
cp /root/galeriadev.pardelentes.com.antes-monitor-* /etc/nginx/sites-enabled/galeriadev.pardelentes.com  # solo dev
cp /root/qa.arrendandogamarra.com.antes-monitor-* /etc/nginx/sites-available/qa.arrendandogamarra.com     # solo QA
rm -f /etc/nginx/snippets/galeria-monitor-qa.conf                                                          # solo QA
nginx -t && systemctl reload nginx
```

Solo la marca de GitHub (versión 1.2), en cada servidor: volver al recolector anterior
(`cp -a /usr/local/lib/galeria-monitor/recolector.py.antes-github-20261006-2355 /usr/local/lib/galeria-monitor/recolector.py`)
y, en dev, a la app anterior (`rm -rf /var/www/galeria-monitor && cp -a /var/www/galeria-monitor.antes-github /var/www/galeria-monitor`).
La app vieja entiende el JSON nuevo (ignora el décimo dato). Esos respaldos se pueden borrar pasados unos días.
