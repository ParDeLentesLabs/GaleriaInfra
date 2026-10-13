# Firewall de los servidores de Galería (v1 el 02/10/2026 por la mañana, v2 esa tarde)

Mitiga los ataques que encontró la revisión 369: fuerza bruta contra el SQL Server (más de 1,6 millones
de intentos contra `sa` entre dev y QA), contra SSH (unos 3 000 intentos por día en cada servidor) y
puertos internos (APIs, frontends, MySQL de otro proyecto) publicados a internet.

| Servidor | Abiertos a internet | Cerrados (solo las IP permitidas y el propio servidor) | SSH |
|---|---|---|---|
| dev 38.250.161.89 | 22, 80, 443 | 1433 3001 3002 3005 3006 3307 5090 5091 8080 8082 8083 8084 | solo llave + fail2ban |
| QA 149.34.48.63 | 22, 80, 443 | 1433 3001 5092 | solo llave + fail2ban |

## Refuerzo del 12/10/2026 (aplicado en dev y en QA el 12/10/2026)

Pedido del usuario: «revisa los logs de ingreso o de bloqueos… debemos reforzar los baneos y accesos» y «solo usuarios de Perú pueden
acceder a mi web y servidor, y los de GitHub». Informe con todas las cifras: `revision-369/informes/2026-10-12-ataques.md`.

**Qué se midió (solo lectura, dev y QA):** el volumen de ataques es chico para el servidor (sshd 13 MB + fail2ban 20 MB de RAM; sin una
sola matanza por falta de memoria en 30 días); lo que ocupa la RAM es el SQL Server (673 MB en dev, 935 MB en QA de 1 939 MB). Pero el
100 % de los intentos fallidos de SSH de 24 h (285 en dev, 744 en QA) y el 98 % de los pedidos web de 14 días vienen de fuera de Perú, y
nadie legítimo se quedaría afuera: **todos los ingresos SSH aceptados** (dev 860, QA 537) son de Perú, de GitHub Actions o (en QA)
del otro servidor.

**Aplicado en dev (12/10/2026, con el permiso escrito del usuario; todo con respaldo en `/root/refuerzo-2026-10-12/` y reversa de 10 minutos donde podía dejar a alguien afuera):**
fail2ban v2 con sus 3 jails de nginx; `logrotate` de Docker y vaciado del registro del SQL (2,8 GB menos: disco de 55 % a 47 %); sshd con `LoginGraceTime 20`,
`MaxStartups 10:30:40` y `AuthenticationMethods publickey`; nginx endurecido; y la restricción por país **en observación 12 minutos** (85 conexiones de fuera
anotadas, ninguna legítima) y después **aplicada y confirmada** (permanente, se vuelve a cargar al arrancar). Pruebas de después, desde la PC y por los nombres públicos:
SSH con conexión nueva entra; `galeriadev`, `dev`, `app` y `gastos` contestan igual que antes (`hl` sigue en 502 como antes); `/.env`, `/wp-login.php`, `/x.php`,
`POST /` y `PUT /x` quedan cortados sin respuesta; `POST /api/auth/login` llega a la API (400 con cuerpo vacío); la IP del servidor sin nombre de sitio ya no abre
ninguna aplicación; `certbot renew --dry-run` con el filtro activo renueva los 6 certificados (los hooks abren el 80 solo mientras renueva y no queda nada suelto).
Los 61 orígenes distintos con ingreso SSH aceptado en `auth.log` (la PC, el otro servidor y las máquinas de GitHub) entran por el filtro: 0 quedarían afuera.

**Aplicado en QA (12/10/2026, desde las 21:13 hora de Lima y con el filtro por país confirmado a las 21:20, con el permiso escrito del usuario; mismo orden, respaldo y reversas):** fail2ban v2; `logrotate` y vaciado del registro del SQL (1,07 GB menos);
sshd; nginx (además se quitó el sitio `default`, que mostraba la página de bienvenida de nginx en el 80 y la portada de la app por IP en el 443); restricción por país con
**observación de 8 minutos** (4 conexiones de fuera anotadas, ninguna legítima) y después aplicada y confirmada. Se verificó: SSH nuevo entra; el sitio, `/api/auth/verify` (401) y `/tutoriales`
contestan como antes; `/.env`, `/wp-login.php`, `POST /` y `PUT /x` cortados; `POST /api/auth/login` llega a la API; el pedido de los datos del monitor de QA sin clave da 404; **dev sigue trayendo los datos de QA**
(su IP está en las excepciones); **GitHub entra por SSH con el filtro activo** (se volvió a correr Deploy RELEASE #54 del front: en verde, 7 ingresos desde una IP de Azure de GitHub); y `certbot renew --dry-run` renueva
con el filtro activo (por SSH hay que usar `ssh -tt`: sin terminal certbot espera un tiempo al azar de hasta ~8 minutos antes de pedir el certificado). Los 33 orígenes con ingreso SSH aceptado entran (0 afuera) y
las 11 IP que el GeoIP de 2020 ubica en Perú entre las 4 545 de los registros de QA están todas en la lista de LACNIC. Además, en los dos servidores: tope de memoria del SQL (`max server memory` 800 MB en dev y 700 MB en QA),
swap de 1 GB en QA (`/swapfile`, `vm.swappiness=10`) y la lista de Perú en automático (`/etc/galeria-firewall/geo/peru-automatico`).

| Pieza | Archivo | Qué hace |
|---|---|---|
| Restricción por país | `galeria_geo.py` (se instala como `/usr/local/sbin/galeria-geo`) + `galeria-geo*.service/.timer/.path` | A 22, 80 y 443 solo entran Perú, `permitidos`, `geo/excepciones` y, solo al 22, las máquinas de GitHub Actions. Son dos cadenas de iptables (`GALERIA-GEO-SSH` y `-WEB`) cargadas de una vez con `iptables-restore` (no hay ipset ni nftables). Lo descartado se anota con el prefijo `GALERIA-BLOQUEO P=<puerto>` (1 vez por hora por IP), que el monitor ya cuenta. |
| fail2ban v2 | `jail.local`, `fail2ban/fail2ban.local`, `fail2ban/filter.d/galeria-{nginx,4xx,login}.conf` | SSH: 3 fallos en 1 h → 6 h, y cada reincidencia duplica el ban (máximo 1 semana; `dbpurgeage` 8 días para que la base se acuerde). nginx: escáneres de rutas y agentes conocidos (2 pedidos → 1 día), ráfagas de 4xx fuera de `/api/` (15 en 10 min), fuerza bruta a `POST /api/auth/login`. Probado contra los `access.log` reales: 0 coincidencias con IP del equipo. |
| nginx | `nginx/galeria-endurecer.conf`, `nginx/galeria-cerrado.conf.plantilla`, `nginx/galeria-bloqueos.conf` | `server_tokens off`, cortar conexiones que no avanzan (10 s), topes holgados por IP (200 conexiones, 40 pedidos/s), y un servidor por omisión que corta (444) lo que llega a la IP sin nombre de sitio (antes dev abría `app.pardelentes.com` y QA la portada de la app o la página de bienvenida de nginx). En los sitios de Galería (`include snippets/galeria-bloqueos*.conf` dentro de cada `server`): **solo se escribe en `/api/`** (POST, PUT, PATCH, DELETE y métodos raros fuera de `/api/` se cortan) y las rutas de escáneres (archivos ocultos, `.php`, `wp-*`, `phpmyadmin`, `actuator`…) se cortan en vez de contestar 200 con la portada de la app. |
| sshd | bloque en `refuerzo.sh` | `LoginGraceTime 20`, `MaxStartups 10:30:40`, `ClientAliveInterval 120`, sin X11 y `AuthenticationMethods publickey` (solo llave aunque alguien reactivara la contraseña). Menos procesos `sshd` pendientes ante una ráfaga. |
| Registros | `refuerzo.sh logs` / `vaciar-logs` | `logrotate` para `/var/lib/docker/containers/*/*-json.log` (50 MB, 3 copias, sin reiniciar nada) y vaciar los dos de más de 500 MB (el SQL de dev tiene 2,78 GB y el de QA 1,07 GB, casi todo logins fallidos de antes del firewall del 02/10). |
| Instalador | `refuerzo.sh` (en el servidor) y `aplicar-refuerzo.ps1` (desde la PC) | Un paso a la vez, con respaldo previo en `/root/refuerzo-AAAA-MM-DD/`, prueba de configuración (`fail2ban-client -t`, `sshd -t`, `nginx -t`) y, en los pasos que pueden dejar a alguien afuera, **reversa automática de 10 minutos**. |

### Cómo aplicarlo (desde la raíz del proyecto, PowerShell; un servidor a la vez, QA y dev ya están)

```powershell
.\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa -Paso estado      # lo que hay hoy (solo lectura)
.\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa -Paso fail2ban
.\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa -Paso sshd         # prueba una conexión nueva y recién entonces confirma
.\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa -Paso nginx        # prueba los sitios y recién entonces confirma
.\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa -Paso logs
.\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa -Paso geo          # instala galeria-geo y toma la lista de GitHub del monitor; todavía NO bloquea
.\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa -Paso geo-observar # solo anota lo que bloquearía (GALERIA-OBSERVA)
.\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa -Paso geo-aplicar  # bloquea; prueba y confirma, o a los 10 minutos se quita sola
```
(`-Servidor qa,dev` para los dos a la vez). Cada paso se deshace con `refuerzo.sh deshacer <paso>`; la restricción por país, con
`galeria-geo quitar --definitivo`.

### Restricción por país: cómo funciona y qué hay que saber

- **La lista de Perú** (bajada el 12/10/2026 de `https://ftp.lacnic.net/pub/stats/lacnic/delegated-lacnic-latest`, 2,3 MB, sha256 `25e94c00…`: 233 bloques, 3,25 millones de direcciones; cubre las 9 IP que el GeoIP de 2020 ubica en Perú entre las 4 208 de los registros de dev, incluidas las del equipo) sale de LACNIC (`delegated-lacnic-latest`, el registro oficial de las direcciones de América Latina):
  `python -I Infra/firewall/galeria_geo.py peru-desde-lacnic <archivo> --salida Infra/firewall/geo/peru-ipv4.txt` la convierte en bloques CIDR y
  `aplicar-refuerzo.ps1 -Paso geo` la lleva a los servidores. Hay que refrescarla de vez en cuando (las asignaciones nuevas son pocas): con
  `galeria-geo actualizar --peru`, o sola: con `/etc/galeria-firewall/geo/peru-automatico` (**creado en dev y QA el 12/10/2026**) el temporizador de las 03:30 la vuelve a bajar de LACNIC cuando tiene 30 días o más. `galeria-geo estado` avisa si tiene más de 120 días.
- **La lista de GitHub** la baja `galeria-geo` cada noche de `api.github.com/meta` (clave `actions`), igual que el monitor; la primera vez se
  toma del archivo que ya baja el monitor (`/var/lib/galeria-monitor/github-actions.json`), sin ir a la red. Si GitHub no responde se queda la lista anterior.
- **Qué pasa con las IP del equipo:** todo lo de `/etc/galeria-firewall/permitidos` (lo agrega `permitir-mi-ip.ps1`) y de `geo/excepciones`
  (los dos servidores y las IP del equipo) entra siempre y fail2ban nunca lo banea (`galeria-geo sincronizar` escribe esa lista en
  `jail.d/20-galeria-ignoreip.local` y se dispara sola cuando esos archivos cambian).
- **El filtro solo mira conexiones NUEVAS** (`conntrack NEW`): las sesiones abiertas (SSH, el túnel de SQL) no se cortan al aplicarlo.
  Antes de aplicar con una sesión abierta, `galeria-geo` comprueba que la IP desde la que se está conectado pasaría el filtro y, si no, se niega.
- **Let's Encrypt** valida cada dominio desde varios países por el puerto 80. certbot corre `renewal-hooks/pre/galeria-geo-abrir` y
  `post/galeria-geo-cerrar`: el 80 se abre a todos mientras renueva (se cierra solo a los 5 minutos). Los certificados vencen entre el 17/11 y el 14/12/2026
  (la renovación empieza 30 días antes): comprobar con `certbot renew --dry-run` después de aplicar.
- **«Solo GitHub» no es solo tu GitHub:** la lista `actions` son 3 758 bloques de Azure donde corren los workflows de TODOS los usuarios de GitHub.
  En los registros, 64 IP de esas máquinas en dev (62 en QA) probaron usuarios por SSH sin ningún ingreso aceptado (3 369 y 2 200 líneas): son escáneres que
  usan runners gratis. Los despliegues legítimos (55 IP en dev, 27 en QA) no dejan ni una línea de fallo, así que fail2ban sigue baneando a los escáneres
  y no toca a los despliegues. La salida limpia, más adelante, es que el despliegue no necesite SSH entrante (runner propio en el servidor o túnel).
- **Quién se queda afuera:** quien entre desde fuera de Perú (viaje, VPN, iCloud Private Relay, Starlink con IP de EE. UU.). Si es el equipo, hay que
  agregar su IP desde una PC que sí entra (`galeria-firewall.sh permitir <ip>`) o desde la consola web del proveedor (Elastika), que no pasa por la red del servidor.
- **IPv6:** ninguno de los dos servidores tiene dirección IPv6 pública, así que no hay nada que filtrar ahí. Si algún día la tuvieran, `galeria-geo` no la cubre.

### Lo que NO es parte de este refuerzo pero conviene (registrado en `revision-369`)

- **Parches (S-04):** el 12/10/2026 se instalaron en QA (181) y dev (168) los parches de seguridad que **no obligan a reiniciar** (libc, OpenSSL, OpenSSH, sudo, PAM, bash, python, curl, git…);
  la forma de hacerlo, qué se deja afuera y por qué está en `Infra/parches/LEEME.md`. Falta el **kernel** (5.4.0-29 de abril de 2020; `canonical-livepatch` no está instalado y no cubre un kernel tan viejo)
  y todo lo que depende de un reinicio (systemd, dbus, apparmor, iptables…): una ventana de 1–2 minutos con respaldo antes.
- **RAM (S-27):** hecho el 12/10/2026: `max server memory` 800 MB en dev y 700 MB en QA, y 1 GB de swap en QA. Sigue pendiente que el release de la API de QA se construya en GitHub Actions y no en el servidor.

## Puertos cerrados (v2)

- `/usr/local/sbin/galeria-firewall.sh` (copia en esta carpeta) crea la cadena `GALERIA-CERRADOS`: deja
  pasar las IP de `/etc/galeria-firewall/permitidos` y descarta el resto para cada puerto de
  `/etc/galeria-firewall/puertos-cerrados` (copias: `puertos-cerrados.dev` y `puertos-cerrados.qa`).
  Se engancha en `DOCKER-USER` (los puertos que publica Docker no pasan por INPUT ni por ufw) y en INPUT
  (procesos del propio servidor, como el nginx del 3001 de dev), **solo para lo que entra por `eth0`**.
- **Lo de adentro sigue igual:** nginx llega a los contenedores por `127.0.0.1` y las APIs al SQL por la
  red interna de Docker (o por la IP pública desde un contenedor, que tampoco entra por `eth0`).
  Verificado el 02/10: todos los dominios responden igual (galeriadev, app, gastos, dev, QA) y las APIs
  llegan a su base. `hl.pardelentes.com` ya daba 502 antes: no hay nada en su puerto 3007.
- Cada descarte se anota en el registro del kernel (`journalctl -k | grep GALERIA-BLOQUEO`) con el
  puerto original (`P=5091`) y la IP de origen, como máximo 6 por minuto por IP: lo lee el monitor de
  seguridad (`Infra/monitor`).
- `galeria-firewall.service` vuelve a aplicar las reglas al arrancar el servidor y cada vez que arranca
  Docker. La v1 (`GALERIA-SQL`, `sql-permitidos`) se migra sola: `sql-permitidos` queda como enlace a
  `permitidos`.
- Respaldos de las reglas: `/root/iptables-antes-firewall-2026-10-02.rules` (antes de la v1) y
  `/root/iptables-antes-firewall-v2-2026-10-02.rules` (antes de la v2); script v1 en
  `/root/galeria-firewall.v1.sh`.

```bash
galeria-firewall.sh estado                 # listas, enganches y paquetes descartados por puerto
galeria-firewall.sh abrir 3002             # vuelve a abrir un puerto a internet (p. ej. la app dental)
galeria-firewall.sh cerrar 3002 "dental"   # lo cierra de nuevo
```

### A la base se llega por túnel SSH (03/10/2026)

Pedido del usuario: a las bases de dev y QA solo llegan las aplicaciones de su propio servidor y esta PC, y la PC
tiene que autenticarse con algo más que servidor, usuario y clave. La IP sola no alcanza: la comparten todos los
equipos de la casa (celulares, TV, visitas en el Wi-Fi).

- **Hecho en la PC:** `tunel-sql.ps1` abre un túnel SSH por servidor (dev → `127.0.0.1,14331`, QA → `127.0.0.1,14332`),
  que solo acepta la llave de esta PC y escucha solo en `127.0.0.1`. Los `appsettings` locales (no se suben) apuntan a
  `127.0.0.1,14331`; `start-dev.ps1` abre el túnel antes del backend; `db.py` (y con él todas las herramientas del 369
  y del 123) y `entorno123.sh` lo abren solos si está cerrado. Un PowerShell oculto lo vuelve a abrir si se corta.
  Para SSMS u otro cliente: servidor `127.0.0.1,14331` (dev) o `127.0.0.1,14332` (QA), con el túnel abierto.
  Probado: GaleriaDev responde por el túnel (el SQL ve llegar la conexión desde dentro del servidor, `172.17.0.1`) y
  el SQL de QA contesta el saludo del protocolo.
- **Falta en los servidores (pide aprobación del usuario):** la v3 de `galeria-firewall.sh` (copia en esta carpeta,
  todavía no instalada) agrega la lista `solo-servidor`: el 1433 queda cerrado también para las IP permitidas.
  Instalarla, con un temporizador que vuelve a la v2 si algo falla:
  ```bash
  scp Infra/firewall/galeria-firewall.sh root@38.250.161.89:/root/galeria-firewall.v3.sh
  ssh root@38.250.161.89 'cp /usr/local/sbin/galeria-firewall.sh /root/galeria-firewall.v2.sh && systemd-run --on-active=10min --unit=galeria-firewall-revertir /bin/bash -c "cp /root/galeria-firewall.v2.sh /usr/local/sbin/galeria-firewall.sh && rm -f /etc/galeria-firewall/solo-servidor && /usr/local/sbin/galeria-firewall.sh" && install -m 755 /root/galeria-firewall.v3.sh /usr/local/sbin/galeria-firewall.sh && galeria-firewall.sh solo 1433 "SQL Server: solo las apps del servidor y el túnel SSH"'
  ```
  (lo mismo con 149.34.48.63). Comprobar: desde la PC el 1433 directo ya no conecta, por el túnel sí, y cada API
  sigue llegando a su base; recién entonces `systemctl stop galeria-firewall-revertir.timer`.

### La IP de la PC de desarrollo es dinámica

`permitir-mi-ip.ps1` averigua la IP pública de la PC y la agrega en los dos servidores
(`galeria-firewall.sh permitir <ip>`). **`start-dev.ps1` lo corre solo al arrancar `dev`**, así el backend
local no se queda sin base cuando la IP cambia. Las IP agregadas así quedan marcadas `# auto` y solo se
conservan las **dos** más recientes; las que se escriben a mano en la lista (sin `# auto`) son permanentes.

Si el backend local no conecta a la base: correr `.\Infrairewall\permitir-mi-ip.ps1` y reiniciar `dev`.

### Agregar otra IP fija (otra oficina, otra PC)

```bash
ssh root@38.250.161.89 "echo '200.1.2.3 # oficina' >> /etc/galeria-firewall/permitidos && galeria-firewall.sh"
```
(lo mismo en 149.34.48.63 si también debe entrar a QA).

### Deshacer todo

```bash
systemctl disable --now galeria-firewall
iptables -S DOCKER-USER | grep GALERIA-CERRADOS | sed 's/^-A/iptables -D/' | sh
iptables -S INPUT | grep GALERIA-CERRADOS | sed 's/^-A/iptables -D/' | sh
iptables -F GALERIA-CERRADOS && iptables -X GALERIA-CERRADOS
```

## SSH

### Solo con llave (dev y QA, 02/10/2026)

En **dev** y en **QA** ya no se entra con contraseña: `PasswordAuthentication no`, `PermitRootLogin prohibit-password`
(root solo con llave) y `MaxAuthTries 3`. Todos los ingresos registrados eran con llave: la PC
(`~/.ssh/config` → `id_rsa`) y GitHub Actions. Verificado con conexiones nuevas: la llave entra y un
intento con contraseña recibe `Permission denied (publickey)`.

- Las tres líneas están en el **`/etc/ssh/sshd_config` principal**, justo después del `Include`, y no en
  `sshd_config.d/`: en OpenSSH 8.2 cualquier archivo en ese `Include` hace que el `Port 22` se lea dos
  veces y sshd avisa «Bind to port 22 … Address already in use» en cada recarga.
- Original: en dev `/root/sshd_config.antes-2026-10-02`, en QA `/root/sshd_config.antes-solo-llave-2026-10-02`.
  **Deshacer:** copiar ese archivo sobre `/etc/ssh/sshd_config` y `systemctl reload ssh`.
- En QA (por la tarde): antes, todos los ingresos aceptados de `auth.log` eran con llave (la PC, GitHub
  Actions con `SSH_PRIVATE_KEY_RELEASE` y dev); llaves autorizadas: «pardelentes@gmail.com» y
  «ollaraya@gmail.com». La línea vieja `PermitRootLogin yes` quedó comentada.
- Una PC nueva ya no puede registrar su llave con contraseña (lo hace `db-restore-qa.ps1` la primera
  vez, pero contra QA). Para dar acceso a otra PC: agregar su llave pública a `/root/.ssh/authorized_keys`
  desde una PC que ya entra, o desde la consola web del proveedor.
- Cambios así se aplican con red de seguridad: `systemd-run --on-active=10min` que restaura el original,
  probar con una conexión nueva y recién entonces cancelar el temporizador.

### fail2ban (dev y QA)

- `jail.local` (copia en esta carpeta, instalado en `/etc/fail2ban/jail.local`): hasta el 12/10/2026, 5 fallos en 10 minutos
  → 1 hora fuera; quien reincide 5 veces en un día → una semana fuera de todos los puertos. **La copia de esta carpeta ya es
  la v2** (ver «Refuerzo del 12/10/2026»): 3 fallos en 1 h → 6 h, cada reincidencia duplica el ban hasta 1 semana, y 3 jails nuevos
  para nginx. Los servidores corren la v1 hasta que se aplique el refuerzo.
- Modo `aggressive`: sin contraseña los atacantes dejan cierres `[preauth]`, que el modo normal no cuenta.
- `ignoreip` incluye las IP conocidas de la PC de desarrollo (181.64.28.145 y 190.239.145.137); si cambia,
  agregar la nueva para que un error propio no la banee.
- Ver: `fail2ban-client status sshd`. Desbanear una IP: `fail2ban-client set sshd unbanip <ip>`.

## Pendiente (decisión del usuario)

- Rotar la clave de `sa` (es la misma en dev y QA) y darle a las APIs un login propio (S-05, S-06).

Hecho el 02/10/2026 por la tarde: QA solo con llave (S-02) y los contenedores viejos de dev apagados (C-06:
`galeriaapi-prod`, `galeriaauth-api`, `galeriamantenimiento-api`, `healthtest-api`, con `restart=no` y sin
borrar; ningún sitio de nginx ni otro contenedor los usaba). Para volver a prender uno: `docker start <nombre>`.
