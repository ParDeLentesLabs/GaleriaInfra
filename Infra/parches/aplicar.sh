#!/bin/bash
# Instala los parches de SEGURIDAD de /root/parches-lista-candidata.txt sin reiniciar ningún servicio (policy-rc.d) y sin tocar
# kernel, Docker, red, arranque ni systemd. Corre dentro de systemd-run para que no lo corte una desconexión de SSH.
set -u
FECHA=$(date +%F)
DIR=/root/parches-$FECHA
mkdir -p "$DIR" && chmod 700 "$DIR"
LISTA="$DIR/lista.txt"
cp /root/parches-lista-candidata.txt "$LISTA"
LOG="$DIR/apt.log"
{
  echo "== inicio $(date '+%F %T') · $(hostname) · $(wc -l < "$LISTA") paquetes"
  dpkg-query -W -f='${Package} ${Version}\n' | sort > "$DIR/versiones-antes.txt"
  docker ps --format '{{.Names}} | {{.Status}} | {{.CreatedAt}}' > "$DIR/contenedores-antes.txt" 2>/dev/null
  systemctl --failed --no-legend --no-pager > "$DIR/fallidas-antes.txt" 2>/dev/null
  iptables-save > "$DIR/iptables-antes.rules" 2>/dev/null
} > "$LOG" 2>&1

# Nada de reiniciar servicios mientras se instala (Docker, nginx, sshd… se reinician después, uno por uno y a mano).
cat > /usr/sbin/policy-rc.d <<'EOF'
#!/bin/sh
exit 101
EOF
chmod 755 /usr/sbin/policy-rc.d
trap 'rm -f /usr/sbin/policy-rc.d' EXIT

export DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical UCF_FORCE_CONFFOLD=1 NEEDRESTART_MODE=l INITRD=No
apt-get install --only-upgrade -y \
  -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef \
  $(cat "$LISTA") >> "$LOG" 2>&1
CODIGO=$?
{
  echo "== apt-get terminó con código $CODIGO · $(date '+%F %T')"
  dpkg --audit | head -5
  apt-get check 2>&1 | tail -2
  dpkg-query -W -f='${Package} ${Version}\n' | sort > "$DIR/versiones-despues.txt"
  echo "paquetes con versión distinta: $(diff "$DIR/versiones-antes.txt" "$DIR/versiones-despues.txt" | grep -c '^>')"
  echo "reinicio pendiente: $( [ -f /var/run/reboot-required ] && cat /var/run/reboot-required.pkgs 2>/dev/null | tr '\n' ' ' || echo no)"
  rm -f /usr/sbin/policy-rc.d
  echo "== fin $(date '+%F %T')"
} >> "$LOG" 2>&1
exit $CODIGO
