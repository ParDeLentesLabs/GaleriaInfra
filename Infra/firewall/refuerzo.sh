#!/bin/bash
# Refuerzo de accesos de los servidores de Galería (12/10/2026): fail2ban, SSH, nginx, registros y restricción por país.
# Se copia la carpeta Infra/firewall al servidor (scp -r) y se corre desde ahí, un paso a la vez:
#
#   refuerzo.sh estado                 lo que hay instalado hoy
#   refuerzo.sh fail2ban               jail.local v2 (SSH + 3 jails de nginx + bans que se duplican) y sus filtros
#   refuerzo.sh sshd                   LoginGraceTime 20, MaxStartups 10:30:40, ClientAlive, sin X11. Reversa en 10 min
#   refuerzo.sh nginx                  server_tokens off, tiempos y topes por IP, servidor por omisión cerrado. Reversa en 10 min
#   refuerzo.sh confirmar sshd|nginx   cancela la reversa (después de probar una conexión NUEVA)
#   refuerzo.sh logs                   rotación de los registros de los contenedores (50 MB, 3 copias)
#   refuerzo.sh vaciar-logs [MB]       vacía los registros de contenedores de más de MB (500): solo basura de logins fallidos
#   refuerzo.sh geo                    instala galeria-geo y sus temporizadores (NO activa la restricción: eso lo hace «galeria-geo aplicar»)
#   refuerzo.sh deshacer fail2ban|sshd|nginx|logs|geo
#
# Antes de cada paso se guarda lo que se va a tocar en /root/refuerzo-AAAA-MM-DD/etc-antes.tgz (solo la primera vez del día).
set -u
AQUI=$(cd "$(dirname "$0")" && pwd)
RESPALDO=/root/refuerzo-$(date +%F)
GEO=/etc/galeria-firewall/geo
SITIOS_GALERIA="galeriadev.pardelentes.com qa.arrendandogamarra.com"   # los que llevan «solo se escribe en /api/» y el corte de rutas de escáneres

msg()    { printf '%s\n' "$*"; }
fallar() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || fallar "hay que correrlo como root"

respaldar() {
  mkdir -p "$RESPALDO"
  chmod 700 "$RESPALDO"
  if [ ! -f "$RESPALDO/etc-antes.tgz" ]; then
    tar -czf "$RESPALDO/etc-antes.tgz" --ignore-failed-read -C / etc/fail2ban etc/ssh/sshd_config etc/nginx etc/logrotate.d \
      etc/letsencrypt/renewal-hooks etc/galeria-firewall etc/systemd/system 2>/dev/null
    iptables-save > "$RESPALDO/iptables-antes.rules" 2>/dev/null
    msg "respaldo previo: $RESPALDO/etc-antes.tgz (y iptables-antes.rules)"
  fi
}

# Saca del respaldo del primer día de refuerzo una ruta (o la borra si entonces no existía).
restaurar() {
  local ruta=$1 tgz
  tgz=$(ls -1 /root/refuerzo-*/etc-antes.tgz 2>/dev/null | head -1)
  [ -n "$tgz" ] || fallar "no hay respaldo previo en /root/refuerzo-*/"
  if tar -tzf "$tgz" 2>/dev/null | grep -qx "${ruta#/}"; then
    tar -xzf "$tgz" -C / "${ruta#/}"
  else
    rm -f "$ruta"
  fi
}

# ------------------------------------------------------------------------------------------------ fail2ban
paso_fail2ban() {
  respaldar
  [ -f "$AQUI/jail.local" ] || fallar "falta $AQUI/jail.local"
  install -m 644 "$AQUI/jail.local" /etc/fail2ban/jail.local
  install -m 644 "$AQUI/fail2ban/fail2ban.local" /etc/fail2ban/fail2ban.local
  install -m 644 "$AQUI"/fail2ban/filter.d/galeria-*.conf /etc/fail2ban/filter.d/
  if ! fail2ban-client -t > /tmp/.f2b_test 2>&1; then
    tail -5 /tmp/.f2b_test
    deshacer_fail2ban
    fallar "fail2ban rechazó la configuración nueva: se volvió a la anterior"
  fi
  [ -x /usr/local/sbin/galeria-geo ] && /usr/local/sbin/galeria-geo sincronizar >/dev/null 2>&1
  fail2ban-client reload > /dev/null 2>&1 || systemctl restart fail2ban
  sleep 3
  msg "fail2ban recargado:"
  fail2ban-client status 2>/dev/null | sed 's/^/   /'
  for j in sshd galeria-nginx galeria-4xx galeria-login recidive; do
    printf '   %-15s bantime=%s maxretry=%s findtime=%s\n' "$j" "$(fail2ban-client get $j bantime 2>/dev/null)" "$(fail2ban-client get $j maxretry 2>/dev/null)" "$(fail2ban-client get $j findtime 2>/dev/null)"
  done
  msg "   dbpurgeage: $(fail2ban-client get dbpurgeage 2>/dev/null | tr '\n' ' ')"
}
deshacer_fail2ban() {
  rm -f /etc/fail2ban/filter.d/galeria-*.conf /etc/fail2ban/jail.d/20-galeria-ignoreip.local
  restaurar /etc/fail2ban/jail.local
  restaurar /etc/fail2ban/fail2ban.local
  fail2ban-client reload > /dev/null 2>&1 || systemctl restart fail2ban
  msg "fail2ban: configuración anterior restaurada"
}

# ------------------------------------------------------------------------------------------------ sshd
paso_sshd() {
  respaldar
  local cfg=/etc/ssh/sshd_config
  [ -f "$RESPALDO/sshd_config.antes-sshd" ] || cp -a "$cfg" "$RESPALDO/sshd_config.antes-sshd"
  sed -i '/^# >>> galeria-refuerzo/,/^# <<< galeria-refuerzo/d' "$cfg"
  local bloque; bloque=$(mktemp)
  cat > "$bloque" <<'EOF'
# >>> galeria-refuerzo (12/10/2026): ver Infra/firewall/LEEME.md. sshd toma el PRIMER valor de cada palabra: va antes que lo demás.
# Quien no se autentica en 20 s se corta (antes 2 min: cada conexión pendiente es un proceso sshd).
LoginGraceTime 20
# A partir de 10 conexiones sin autenticar se descartan al azar (30 %), y todas desde las 40.
MaxStartups 10:30:40
# Sesiones colgadas (la PC se durmió, se cortó la red) se cierran a los 6 minutos.
ClientAliveInterval 120
ClientAliveCountMax 3
X11Forwarding no
# Solo llave: aunque alguien volviera a activar la contraseña, sshd no la aceptaría.
AuthenticationMethods publickey
# <<< galeria-refuerzo
EOF
  if grep -q '^Include ' "$cfg"; then
    sed -i "/^Include /r $bloque" "$cfg"
  else
    cat "$bloque" "$cfg" > "$cfg.nuevo" && mv "$cfg.nuevo" "$cfg"
  fi
  rm -f "$bloque"
  if ! sshd -t 2>/tmp/.sshd_test; then
    cat /tmp/.sshd_test
    cp -a "$RESPALDO/sshd_config.antes-sshd" "$cfg"
    fallar "sshd -t rechazó la configuración: se volvió a la anterior"
  fi
  systemctl stop galeria-refuerzo-sshd-revertir.timer 2>/dev/null
  systemd-run --quiet --unit=galeria-refuerzo-sshd-revertir --on-active=10min \
    /bin/bash -c "cp -a '$RESPALDO/sshd_config.antes-sshd' /etc/ssh/sshd_config && systemctl reload ssh" || fallar "no se pudo programar la reversa: no se recarga sshd"
  systemctl reload ssh
  msg "sshd recargado (las sesiones abiertas siguen). Efectivo ahora:"
  sshd -T | grep -E '^(logingracetime|maxstartups|clientaliveinterval|clientalivecountmax|x11forwarding|maxauthtries|passwordauthentication|permitrootlogin|authenticationmethods) ' | sed 's/^/   /'
  msg "REVERSA en 10 minutos. Pruebe una conexión NUEVA (ssh root@este-servidor true) y luego:  refuerzo.sh confirmar sshd"
}
deshacer_sshd() {
  systemctl stop galeria-refuerzo-sshd-revertir.timer 2>/dev/null
  sed -i '/^# >>> galeria-refuerzo/,/^# <<< galeria-refuerzo/d' /etc/ssh/sshd_config
  sshd -t && systemctl reload ssh && msg "sshd: sin el bloque del refuerzo"
}

# ------------------------------------------------------------------------------------------------ nginx
paso_nginx() {
  respaldar
  install -m 644 "$AQUI/nginx/galeria-endurecer.conf" /etc/nginx/conf.d/00-galeria-endurecer.conf
  if [ ! -f /etc/nginx/galeria-cerrado.key ]; then
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=localhost" \
      -keyout /etc/nginx/galeria-cerrado.key -out /etc/nginx/galeria-cerrado.crt >/dev/null 2>&1 || fallar "no se pudo crear el certificado autofirmado"
    chmod 600 /etc/nginx/galeria-cerrado.key
  fi
  local v6_80='' v6_443=''
  ss -tlnH 2>/dev/null | awk '{print $4}' | grep -qx '\[::\]:80'  && v6_80='    listen [::]:80 default_server;'
  ss -tlnH 2>/dev/null | awk '{print $4}' | grep -qx '\[::\]:443' && v6_443='    listen [::]:443 ssl default_server;'
  sed -e "s|@IPV6_80@|$v6_80|" -e "s|@IPV6_443@|$v6_443|" "$AQUI/nginx/galeria-cerrado.conf.plantilla" > /etc/nginx/conf.d/01-galeria-cerrado.conf
  # Sitios de Galería: solo se escribe en /api/ y las rutas de escáneres se cortan (el include va dentro de cada server del sitio).
  install -m 644 "$AQUI/nginx/galeria-bloqueos.conf" /etc/nginx/snippets/galeria-bloqueos.conf
  local sitio ruta
  for sitio in $SITIOS_GALERIA; do
    ruta=$(readlink -f "/etc/nginx/sites-enabled/$sitio" 2>/dev/null)
    { [ -n "$ruta" ] && [ -f "$ruta" ]; } || continue
    # El comodín (*) hace que un servidor sin el archivo (p. ej. si se reinstala el monitor sin el refuerzo) no falle en «nginx -t».
    if ! grep -q 'snippets/galeria-bloqueos' "$ruta"; then
      [ -f "$RESPALDO/sitio-$sitio.antes" ] || cp -a "$ruta" "$RESPALDO/sitio-$sitio.antes"
      sed -i -E "s|^([[:space:]]*)server_name[[:space:]]+${sitio//./\\.};|&\n\1include snippets/galeria-bloqueos*.conf;|" "$ruta"
    fi
    msg "sitio $sitio: «include snippets/galeria-bloqueos*.conf» en $(grep -c 'snippets/galeria-bloqueos' "$ruta") bloques server"
  done
  rm -f "$RESPALDO/nginx-default-quitado"
  if [ -L /etc/nginx/sites-enabled/default ]; then
    readlink /etc/nginx/sites-enabled/default > "$RESPALDO/nginx-default-quitado"
    rm /etc/nginx/sites-enabled/default
    msg "se quitó el sitio «default» (página de bienvenida de nginx) de sites-enabled; el original sigue en sites-available"
  fi
  cat > "$RESPALDO/revertir-nginx.sh" <<'EOF'
#!/bin/bash
RESP="$(dirname "$0")"
rm -f /etc/nginx/conf.d/00-galeria-endurecer.conf /etc/nginx/conf.d/01-galeria-cerrado.conf /etc/nginx/snippets/galeria-bloqueos.conf
for sitio in galeriadev.pardelentes.com qa.arrendandogamarra.com; do
  ruta=$(readlink -f "/etc/nginx/sites-enabled/$sitio" 2>/dev/null)
  [ -n "$ruta" ] && [ -f "$ruta" ] && sed -i '/include snippets\/galeria-bloqueos/d' "$ruta"
done
[ -f "$RESP/nginx-default-quitado" ] && ln -sf "$(cat "$RESP/nginx-default-quitado")" /etc/nginx/sites-enabled/default
nginx -t && systemctl reload nginx
EOF
  chmod 700 "$RESPALDO/revertir-nginx.sh"
  if ! nginx -t 2>/tmp/.nginx_test; then
    cat /tmp/.nginx_test
    bash "$RESPALDO/revertir-nginx.sh" >/dev/null 2>&1
    fallar "nginx -t rechazó la configuración: se volvió a la anterior"
  fi
  systemctl stop galeria-refuerzo-nginx-revertir.timer 2>/dev/null
  systemd-run --quiet --unit=galeria-refuerzo-nginx-revertir --on-active=10min /bin/bash "$RESPALDO/revertir-nginx.sh" || fallar "no se pudo programar la reversa: no se recarga nginx"
  systemctl reload nginx
  msg "nginx recargado. Respuestas desde el propio servidor (comparar con las de antes):"
  for host in $(nginx -T 2>/dev/null | grep -E '^\s*server_name ' | tr -d ';' | awk '{for (i=2;i<=NF;i++) print $i}' | grep -v -E '^(_|www\..*)$' | sort -u); do
    printf '   %-40s https=%s http=%s\n' "$host" "$(curl -sk -o /dev/null -m 8 -w '%{http_code}' --resolve $host:443:127.0.0.1 https://$host/)" "$(curl -s -o /dev/null -m 8 -w '%{http_code}' --resolve $host:80:127.0.0.1 http://$host/)"
  done
  printf '   %-40s https=%s http=%s   (000 = conexión cortada, es lo esperado)\n' "por IP, sin nombre de sitio" "$(curl -sk -o /dev/null -m 8 -w '%{http_code}' https://127.0.0.1/)" "$(curl -s -o /dev/null -m 8 -w '%{http_code}' http://127.0.0.1/)"
  for sitio in $SITIOS_GALERIA; do
    grep -q "server_name .*$sitio" /etc/nginx/sites-enabled/* 2>/dev/null || continue
    c() { curl -sk -o /dev/null -m 8 -w '%{http_code}' --resolve "$sitio:443:127.0.0.1" "$@"; }
    msg "   $sitio (000 = cortado sin respuesta):"
    printf '      GET /=%s · GET /api/auth/verify=%s · GET /.env=%s · GET /wp-login.php=%s · GET /x.php=%s · POST /=%s · POST /api/auth/login vacío=%s\n' \
      "$(c https://$sitio/)" "$(c https://$sitio/api/auth/verify)" "$(c https://$sitio/.env)" "$(c https://$sitio/wp-login.php)" "$(c https://$sitio/x.php)" \
      "$(c -X POST -d '{}' https://$sitio/)" "$(c -X POST -H 'Content-Type: application/json' -d '{}' https://$sitio/api/auth/login)"
  done
  msg "REVERSA en 10 minutos. Pruebe los sitios desde el navegador y luego:  refuerzo.sh confirmar nginx"
}
deshacer_nginx() {
  systemctl stop galeria-refuerzo-nginx-revertir.timer 2>/dev/null
  local r; r=$(ls -1 /root/refuerzo-*/revertir-nginx.sh 2>/dev/null | head -1)
  [ -n "$r" ] && bash "$r" && msg "nginx: configuración anterior restaurada (el certificado /etc/nginx/galeria-cerrado.* se deja)"
}

# ------------------------------------------------------------------------------------------------ registros
paso_logs() {
  respaldar
  cat > /etc/logrotate.d/galeria-docker <<'EOF'
# Registros de los contenedores (json-file): sin límite crecían sin fin (el SQL Server de dev llegó a 2,8 GB de logins fallidos).
# copytruncate: Docker sigue escribiendo en el mismo archivo. Sin reiniciar Docker ni los contenedores.
/var/lib/docker/containers/*/*-json.log {
    size 50M
    rotate 3
    missingok
    notifempty
    copytruncate
    compress
    delaycompress
}
EOF
  msg "logrotate instalado (/etc/logrotate.d/galeria-docker). Ensayo de lo que haría hoy:"
  logrotate -d /etc/logrotate.d/galeria-docker 2>&1 | grep -E 'considering log|log needs rotating|size|rotating pattern' | head -12 | sed 's/^/   /'
  for f in /var/lib/docker/containers/*/*-json.log; do
    [ "$(stat -c %s "$f")" -gt 524288000 ] && msg "   AVISO: $(du -h "$f" | cut -f1) $(docker inspect --format '{{.Name}}' "$(basename "$f" -json.log)" 2>/dev/null): conviene «refuerzo.sh vaciar-logs» antes de que logrotate lo copie entero"
  done
}
paso_vaciar_logs() {
  local umbral=${1:-500}
  for f in /var/lib/docker/containers/*/*-json.log; do
    local mb=$(( $(stat -c %s "$f") / 1048576 ))
    if [ "$mb" -gt "$umbral" ]; then
      nombre=$(docker inspect --format '{{.Name}}' "$(basename "$f" -json.log)" 2>/dev/null)
      truncate -s 0 "$f" && msg "vaciado el registro de $nombre ($mb MB)"
    fi
  done
  df -h / | awk 'NR==2 {print "disco: " $3 " usados de " $2 " (" $5 ")"}'
}

# ------------------------------------------------------------------------------------------------ geo
paso_geo() {
  respaldar
  install -m 755 "$AQUI/galeria_geo.py" /usr/local/sbin/galeria-geo
  local u
  for u in galeria-geo.service galeria-geo-actualizar.service galeria-geo-actualizar.timer galeria-geo-sincronizar.service galeria-geo-sincronizar.path; do
    install -m 644 "$AQUI/$u" /etc/systemd/system/$u
  done
  mkdir -p "$GEO"
  if [ ! -f "$GEO/excepciones" ]; then
    cat > "$GEO/excepciones" <<'EOF'
# IP que siempre pasan el filtro por país (SSH, 80 y 443) y a las que fail2ban nunca banea. Una por línea, «#» para comentarios.
# Las de /etc/galeria-firewall/permitidos valen igual; esta lista es para lo que no debe abrir los puertos cerrados.
38.250.161.89   # servidor dev
149.34.48.63    # servidor QA (dev le trae los datos del monitor por HTTPS)
181.64.28.145   # equipo
190.239.145.137 # equipo
190.233.62.96   # equipo (IP del 12/10/2026)
190.236.85.44   # equipo (usuario de QA)
EOF
    msg "creada $GEO/excepciones"
  fi
  [ -f "$AQUI/geo/peru-ipv4.txt" ] && install -m 644 "$AQUI/geo/peru-ipv4.txt" "$GEO/peru-ipv4.txt" && msg "lista de Perú instalada: $(grep -c -v '^#' "$GEO/peru-ipv4.txt") bloques"
  [ -s "$GEO/github-ipv4.txt" ] || /usr/local/sbin/galeria-geo actualizar --local
  mkdir -p /etc/letsencrypt/renewal-hooks/pre /etc/letsencrypt/renewal-hooks/post
  cat > /etc/letsencrypt/renewal-hooks/pre/galeria-geo-abrir <<'EOF'
#!/bin/sh
# Galería: Let's Encrypt valida el dominio desde varios países; con el filtro por país el puerto 80 se abre a todos
# solo mientras certbot renueva (se cierra solo a los 5 minutos aunque este hook falle).
[ -x /usr/local/sbin/galeria-geo ] && /usr/local/sbin/galeria-geo acme abrir >/dev/null 2>&1
exit 0
EOF
  cat > /etc/letsencrypt/renewal-hooks/post/galeria-geo-cerrar <<'EOF'
#!/bin/sh
[ -x /usr/local/sbin/galeria-geo ] && /usr/local/sbin/galeria-geo acme cerrar >/dev/null 2>&1
exit 0
EOF
  chmod 755 /etc/letsencrypt/renewal-hooks/pre/galeria-geo-abrir /etc/letsencrypt/renewal-hooks/post/galeria-geo-cerrar
  systemctl daemon-reload
  systemctl enable --now galeria-geo-actualizar.timer galeria-geo-sincronizar.path >/dev/null 2>&1
  systemctl enable galeria-geo.service >/dev/null 2>&1
  /usr/local/sbin/galeria-geo sincronizar
  msg "galeria-geo instalado (todavía SIN aplicar). Siguiente:  galeria-geo estado ; galeria-geo aplicar --observar ; galeria-geo aplicar --reversa 10"
}
deshacer_geo() {
  [ -x /usr/local/sbin/galeria-geo ] && /usr/local/sbin/galeria-geo quitar --definitivo
  systemctl disable --now galeria-geo-actualizar.timer galeria-geo-sincronizar.path galeria-geo.service >/dev/null 2>&1
  rm -f /etc/systemd/system/galeria-geo*.service /etc/systemd/system/galeria-geo*.timer /etc/systemd/system/galeria-geo*.path \
        /etc/letsencrypt/renewal-hooks/pre/galeria-geo-abrir /etc/letsencrypt/renewal-hooks/post/galeria-geo-cerrar \
        /usr/local/sbin/galeria-geo /etc/fail2ban/jail.d/20-galeria-ignoreip.local
  systemctl daemon-reload
  msg "geo: desinstalado (las listas quedan en $GEO)"
}

# ------------------------------------------------------------------------------------------------ estado
paso_estado() {
  msg "== $(hostname) · $(date '+%F %T')"
  msg "-- fail2ban: $(fail2ban-client status 2>/dev/null | grep 'Jail list' | sed 's/.*:\s*//')"
  msg "-- sshd efectivo: $(sshd -T 2>/dev/null | grep -E '^(logingracetime|maxstartups|clientaliveinterval|x11forwarding) ' | tr '\n' ';')"
  msg "-- nginx: endurecer=$([ -f /etc/nginx/conf.d/00-galeria-endurecer.conf ] && echo sí || echo no) · cerrado=$([ -f /etc/nginx/conf.d/01-galeria-cerrado.conf ] && echo sí || echo no) · server_tokens: $(nginx -T 2>/dev/null | grep -c '^\s*server_tokens off')"
  msg "-- logrotate de Docker: $([ -f /etc/logrotate.d/galeria-docker ] && echo instalado || echo no)"
  msg "-- reversas pendientes: $(systemctl list-timers --no-pager 2>/dev/null | grep -E 'galeria-(refuerzo-[a-z]+-revertir|geo-reversa|geo-acme)' | awk '{print $NF}' | tr '\n' ' ')(ninguna si está vacío)"
  if [ -x /usr/local/sbin/galeria-geo ]; then /usr/local/sbin/galeria-geo estado; else msg "-- galeria-geo: no instalado"; fi
}

cd "$AQUI" || exit 1
case "${1:-estado}" in
  estado)       paso_estado ;;
  fail2ban)     paso_fail2ban ;;
  sshd)         paso_sshd ;;
  nginx)        paso_nginx ;;
  logs)         paso_logs ;;
  vaciar-logs)  paso_vaciar_logs "${2:-500}" ;;
  geo)          paso_geo ;;
  confirmar)
    case "${2:-}" in
      sshd)  systemctl stop galeria-refuerzo-sshd-revertir.timer 2>/dev/null; msg "sshd confirmado: reversa cancelada" ;;
      nginx) systemctl stop galeria-refuerzo-nginx-revertir.timer 2>/dev/null; msg "nginx confirmado: reversa cancelada" ;;
      *) fallar "uso: refuerzo.sh confirmar sshd|nginx" ;;
    esac ;;
  deshacer)
    case "${2:-}" in
      fail2ban) deshacer_fail2ban ;;
      sshd)     deshacer_sshd ;;
      nginx)    deshacer_nginx ;;
      logs)     rm -f /etc/logrotate.d/galeria-docker && msg "logrotate de Docker quitado" ;;
      geo)      deshacer_geo ;;
      *) fallar "uso: refuerzo.sh deshacer fail2ban|sshd|nginx|logs|geo" ;;
    esac ;;
  *) fallar "uso: refuerzo.sh estado|fail2ban|sshd|nginx|logs|vaciar-logs [MB]|geo|confirmar sshd|nginx|deshacer fail2ban|sshd|nginx|logs|geo" ;;
esac
