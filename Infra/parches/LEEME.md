# Parches de seguridad de los VPS sin tocar Docker (12/10/2026)

Los dos servidores (Ubuntu 20.04) llevaban años sin instalar parches: el 12/10/2026 había **196 de seguridad pendientes en QA y 183 en dev**, y
`unattended-upgrades` no estaba configurado. Esta carpeta es la forma de aplicarlos **sin obstruir ni molestar al VPS ni a Docker**: se instala solo
lo que no obliga a reiniciar nada importante, y los servicios que usan bibliotecas nuevas se reinician después, **uno por uno y a mano**.

## Qué se instala y qué no

Se instalan los parches de **seguridad** (`focal-security`) de bibliotecas y herramientas: `libc6`, `libssl1.1`/`openssl`, `openssh-*`, `sudo`, `bash`, PAM,
`python3.8`, `curl`, `git`, `policykit-1`, `rsyslog`, `apt`, `dpkg`, `util-linux`… Se **dejan fuera** (y se anotan en la simulación):

| Familia | Por qué no |
|---|---|
| `linux-*` (kernel, headers) | Hace falta reiniciar el servidor. Va aparte, en una ventana (ver «Lo que queda»). |
| `docker*`, `containerd*`, `runc` | Reiniciarían Docker y todos los contenedores (el SQL de dev no tiene volumen). Hoy no tienen parches pendientes. |
| `systemd*`, `udev`, `libudev1`, `dbus`, `libdbus-1-3` | Reinician servicios del sistema (red, sesiones); se actualizan en la ventana del reinicio. |
| `apparmor` | Recargar los perfiles puede romper `docker-default` y que los contenedores nuevos no arranquen. |
| `iptables`, `libxtables12`, `ufw`, `nftables` | Son la base del firewall (`GALERIA-*`, `f2b-*`, Docker). Se dejan quietos. |
| `netplan`, `libnetplan0`, `networkd-dispatcher`, `isc-dhcp-*`, `cloud-init` | Configuración de red al arrancar: un desajuste de versiones deja el servidor sin red en el próximo reinicio. |
| `grub*`, `shim*`, `initramfs*`, `klibc*`, `busybox-initramfs`, `*-microcode`, `cryptsetup*`, `mdadm`, `ntfs-3g`, `open-iscsi`, `plymouth*` | Reconstruyen el initramfs o tocan el arranque. |
| `snapd`, `lxd`, `open-vm-tools`, `fwupd*`, `gh` | No hacen falta para esto (o son de otro proveedor). |

Los parches que no son de seguridad (`focal-updates`, ~104 paquetes) tampoco se tocan en esta pasada.

## Cómo se aplica (QA primero, después dev)

```bash
# 1) Copiar los scripts al servidor y armar la lista (hace apt-get update y SOLO simula: no instala nada)
ssh root@<servidor> 'mkdir -p /root/parches'
scp Infra/parches/*.sh root@<servidor>:/root/parches/
ssh root@<servidor> 'bash /root/parches/lista.sh'
#    Mirar: Remv = 0, errores = 0 y «dependencias nuevas» vacío. La lista queda en /root/parches-lista-candidata.txt.
#    En dev, antes: respaldo de la base (el SQL no tiene volumen), p. ej. BACKUP DATABASE … WITH COMPRESSION, CHECKSUM y docker cp a /root/respaldos-dev/.

# 2) Instalar, desconectado de SSH (systemd-run), con respaldo de versiones y sin reiniciar servicios (policy-rc.d)
ssh root@<servidor> 'systemd-run --unit=galeria-parches --collect /bin/bash /root/parches/aplicar.sh'
ssh root@<servidor> 'systemctl is-active galeria-parches; tail -n 5 /root/parches-AAAA-MM-DD/apt.log'

# 3) Ver qué servicios siguen con las bibliotecas viejas en memoria y reiniciar SOLO los de la lista segura
ssh root@<servidor> 'bash /root/parches/reinicios.sh listar'
ssh root@<servidor> 'bash /root/parches/reinicios.sh aplicar'     # ssh, nginx, rsyslog, cron, fail2ban, polkit…; nunca Docker
```

`aplicar.sh` guarda en `/root/parches-AAAA-MM-DD/`: la lista, `apt.log`, las versiones de antes y de después, los contenedores y las unidades fallidas de antes
y las reglas de iptables de antes. `/usr/sbin/policy-rc.d` (que impide que dpkg reinicie servicios) existe solo mientras instala y se borra sola, también si falla.

Después de cada servidor: comprobar contenedores (mismo «Up» de antes), sitios por sus nombres públicos, una conexión SSH nueva, `fail2ban-client status`,
`galeria-geo estado`, y que `systemctl --failed` solo muestre lo que ya estaba (en estos VPS, `fwupd-refresh.service`).

## Lo que queda (decisión del usuario)

- **El kernel (5.4.0-29, de abril de 2020) sigue sin parchar.** `canonical-livepatch` no está instalado y de todos modos no cubre un kernel tan viejo. Se resuelve instalando
  `linux-generic` (5.4.0-216) y reiniciando; todos los contenedores tienen `restart: unless-stopped`, así que vuelven solos, pero hay un corte de 1–2 minutos y, en dev, el SQL
  no tiene volumen (se hace un respaldo antes). Ese reinicio también aplica el resto de lo que quedó en espera (libc/libssl en memoria, systemd, dbus, apparmor, iptables…).
- **Parches automáticos:** configurar `unattended-upgrades` solo para `focal-security`, con lista negra (`linux-*`, `docker*`, `containerd*`, `systemd*`, `apparmor`, `iptables*`, `netplan*`…),
  sin reinicio automático y con aviso al monitor. No está activado.
- Los ~104 parches que no son de seguridad.
