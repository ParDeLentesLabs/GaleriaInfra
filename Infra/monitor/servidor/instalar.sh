#!/bin/bash
# Instala o actualiza el monitor de seguridad en este servidor (lo llama publicar.sh desde la PC).
# Uso: instalar.sh dev|qa   — desde la carpeta subida (/tmp/galeria-monitor).
set -euo pipefail
ROL=${1:?indicar dev o qa}
ORIGEN=$(cd "$(dirname "$0")" && pwd)

install -d -m 755 /usr/local/lib/galeria-monitor
install -m 755 "$ORIGEN/recolector.py" /usr/local/lib/galeria-monitor/recolector.py
install -m 644 "$ORIGEN/galeria-monitor.$ROL.json" /etc/galeria-monitor.json
install -d -m 711 /var/lib/galeria-monitor
install -d -m 755 /var/lib/galeria-monitor/publico
install -m 644 "$ORIGEN/galeria-monitor.service" /etc/systemd/system/galeria-monitor.service
# El temporizador corre en el segundo fijo de este servidor («segundo» de la configuración: QA 00, dev 15).
SEGUNDO=$(python3 -c "import json, sys; print('%02d' % (int(json.load(open(sys.argv[1])).get('segundo', 0)) % 60))" /etc/galeria-monitor.json)
sed "s/@SEGUNDO@/$SEGUNDO/" "$ORIGEN/galeria-monitor.timer" > /etc/systemd/system/galeria-monitor.timer
chmod 644 /etc/systemd/system/galeria-monitor.timer

# País de cada IP (base GeoIP sin conexión). Solo esos dos paquetes; no actualiza nada más.
if ! command -v geoiplookup >/dev/null; then
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends geoip-bin geoip-database >/dev/null \
    || echo "aviso: no se pudo instalar geoip (el monitor anda igual, sin países)"
fi

# Lo que se toca de nginx se guarda antes: si «nginx -t» falla, todo vuelve a como estaba.
TOCADOS=()
preparar() {
  if [ -e "$1" ]; then cp -a "$1" "$1.antes-monitor"; fi
  TOCADOS+=("$1")
}
deshacer() {
  for f in "${TOCADOS[@]}"; do
    if [ -e "$f.antes-monitor" ]; then mv -f "$f.antes-monitor" "$f"; else rm -f "$f"; fi
  done
}

preparar /etc/nginx/conf.d/galeria-monitor-registro.conf
install -m 644 "$ORIGEN/nginx-registro.conf" /etc/nginx/conf.d/galeria-monitor-registro.conf
if [ "$ROL" = dev ]; then
  preparar /etc/nginx/snippets/galeria-monitor.conf
  install -m 644 "$ORIGEN/nginx-monitor.conf" /etc/nginx/snippets/galeria-monitor.conf
  rm -rf /var/www/galeria-monitor.nuevo
  mkdir -p /var/www/galeria-monitor.nuevo
  cp -r "$ORIGEN/app/." /var/www/galeria-monitor.nuevo/
  find /var/www/galeria-monitor.nuevo -type d -exec chmod 755 {} +
  find /var/www/galeria-monitor.nuevo -type f -exec chmod 644 {} +
  rm -rf /var/www/galeria-monitor.viejo
  if [ -d /var/www/galeria-monitor ]; then mv /var/www/galeria-monitor /var/www/galeria-monitor.viejo; fi
  mv /var/www/galeria-monitor.nuevo /var/www/galeria-monitor
fi
if [ "$ROL" = qa ]; then
  # Lo que dev trae cada minuto: el snippet lleva la clave (archivo 600, solo root; la clave no pasa por la
  # línea de comandos) y se incluye en el bloque HTTPS del sitio de QA.
  preparar /etc/nginx/snippets/galeria-monitor-qa.conf
  python3 - "$ORIGEN/nginx-qa-datos.conf" <<'PY'
import os, sys
secreto = open('/etc/galeria-monitor.secreto', encoding='utf-8').read().strip()
if len(secreto) < 32:
    sys.exit('falta la clave del monitor en /etc/galeria-monitor.secreto')
texto = open(sys.argv[1], encoding='utf-8').read().replace('@SECRETO@', secreto)
destino = '/etc/nginx/snippets/galeria-monitor-qa.conf'
fd = os.open(destino + '.nuevo', os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, 'w', encoding='utf-8') as f:
    f.write(texto)
os.replace(destino + '.nuevo', destino)
PY
  SITIO=$(readlink -f /etc/nginx/sites-enabled/qa.arrendandogamarra.com)
  if ! grep -q 'galeria-monitor-qa.conf' "$SITIO"; then
    cp -a "$SITIO" "/root/qa.arrendandogamarra.com.antes-monitor-$(date +%F-%H%M)"
    preparar "$SITIO"
    python3 - "$SITIO" <<'PY'
import re, sys
ruta = sys.argv[1]
lineas = open(ruta, encoding='utf-8').read().split('\n')
bloques, prof, inicio = [], 0, None
for i, linea in enumerate(lineas):
    codigo = linea.split('#', 1)[0]
    if prof == 0 and re.match(r'\s*server\s*\{', codigo):
        inicio = i
    prof += codigo.count('{') - codigo.count('}')
    if inicio is not None and prof == 0:
        bloques.append((inicio, i))
        inicio = None
for a, b in bloques:
    if any(re.match(r'\s*listen\s+443\b', x.split('#', 1)[0]) for x in lineas[a:b + 1]):
        for j in range(a, b + 1):
            if re.match(r'\s*server_name\b', lineas[j]):
                lineas.insert(j + 1, '    include snippets/galeria-monitor-qa.conf;  # monitor de seguridad (Infra/monitor)')
                open(ruta, 'w', encoding='utf-8').write('\n'.join(lineas))
                sys.exit(0)
sys.exit('no se encontró el bloque server con «listen 443» en ' + ruta)
PY
  fi
fi

if ! nginx -t 2>/dev/null; then
  echo "nginx -t falló: se deja nginx como estaba"
  deshacer
  nginx -t
  exit 1
fi
for f in "${TOCADOS[@]}"; do rm -f "$f.antes-monitor"; done
systemctl reload nginx
systemctl daemon-reload
systemctl enable galeria-monitor.timer >/dev/null 2>&1
systemctl restart galeria-monitor.timer
echo "monitor instalado en $ROL ($(hostname)) · una vuelta por minuto en el segundo $SEGUNDO"
