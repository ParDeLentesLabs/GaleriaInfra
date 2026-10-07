# Firewall de los servidores de Galería (v1 el 02/10/2026 por la mañana, v2 esa tarde)

Mitiga los ataques que encontró la revisión 369: fuerza bruta contra el SQL Server (más de 1,6 millones
de intentos contra `sa` entre dev y QA), contra SSH (unos 3 000 intentos por día en cada servidor) y
puertos internos (APIs, frontends, MySQL de otro proyecto) publicados a internet.

| Servidor | Abiertos a internet | Cerrados (solo las IP permitidas y el propio servidor) | SSH |
|---|---|---|---|
| dev 38.250.161.89 | 22, 80, 443 | 1433 3001 3002 3005 3006 3307 5090 5091 8080 8082 8083 8084 | solo llave + fail2ban |
| QA 149.34.48.63 | 22, 80, 443 | 1433 3001 5092 | contraseña + fail2ban |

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

- `jail.local` (copia en esta carpeta, instalado en `/etc/fail2ban/jail.local`): 5 fallos en 10 minutos
  → 1 hora fuera; quien reincide 5 veces en un día → una semana fuera de todos los puertos.
- Modo `aggressive`: sin contraseña los atacantes dejan cierres `[preauth]`, que el modo normal no cuenta.
- `ignoreip` incluye las IP conocidas de la PC de desarrollo (181.64.28.145 y 190.239.145.137); si cambia,
  agregar la nueva para que un error propio no la banee.
- Ver: `fail2ban-client status sshd`. Desbanear una IP: `fail2ban-client set sshd unbanip <ip>`.

## Pendiente (decisión del usuario)

- Rotar la clave de `sa` (es la misma en dev y QA) y darle a las APIs un login propio (S-05, S-06).

Hecho el 02/10/2026 por la tarde: QA solo con llave (S-02) y los contenedores viejos de dev apagados (C-06:
`galeriaapi-prod`, `galeriaauth-api`, `galeriamantenimiento-api`, `healthtest-api`, con `restart=no` y sin
borrar; ningún sitio de nginx ni otro contenedor los usaba). Para volver a prender uno: `docker start <nombre>`.
