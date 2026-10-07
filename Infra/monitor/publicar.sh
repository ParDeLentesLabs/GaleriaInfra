#!/usr/bin/env bash
# Publica o actualiza el monitor de seguridad en los dos servidores (desde la PC, Git Bash):
#   bash Infra/monitor/publicar.sh
# 1. Clave para que dev traiga los datos de QA por HTTPS: se crea en QA si falta y se copia a dev pasando por la
#    PC, sin mostrarla ni guardarla en la PC.
# 2. Sube el recolector, la configuración y la PWA; instalar.sh los deja en su lugar y ajusta nginx (en QA, el
#    pedido de dev; en dev, /monitor/ con los datos comprimidos). Si «nginx -t» falla, deja nginx como estaba.
# 3. Sitio galeriadev en nginx (/monitor/ y X-Forwarded-For para la API), con respaldo antes de tocarlo.
# 4. Prueba que dev traiga los datos de QA y retira la llave SSH que se usaba antes para eso.
# 5. Primera vuelta en cada servidor (si cambió cómo se guarda el SQL, relee su historia: ~1 min en QA).
# Volver a correrlo es seguro: cada paso comprueba si ya estaba hecho.
set -euo pipefail
AQUI=$(cd "$(dirname "$0")" && pwd)
DEV=38.250.161.89
QA=149.34.48.63
SSH="ssh -o BatchMode=yes"

echo "== clave para que dev traiga los datos de QA (no se muestra)"
$SSH root@$QA 'umask 077; [ -s /etc/galeria-monitor.secreto ] || python3 -c "import secrets; print(secrets.token_hex(32))" > /etc/galeria-monitor.secreto'
$SSH root@$QA 'cat /etc/galeria-monitor.secreto' | $SSH root@$DEV 'umask 077; cat > /etc/galeria-monitor.secreto.nuevo && mv /etc/galeria-monitor.secreto.nuevo /etc/galeria-monitor.secreto'

for par in "qa:$QA" "dev:$DEV"; do
  rol=${par%%:*}; h=${par#*:}
  echo "== $rol ($h)"
  $SSH root@$h 'rm -rf /tmp/galeria-monitor && mkdir -p /tmp/galeria-monitor'
  scp -q -o BatchMode=yes "$AQUI/recolector.py" "$AQUI"/servidor/* root@$h:/tmp/galeria-monitor/
  if [ "$rol" = dev ]; then scp -q -o BatchMode=yes -r "$AQUI/app" root@$h:/tmp/galeria-monitor/; fi
  $SSH root@$h "bash /tmp/galeria-monitor/instalar.sh $rol && rm -rf /tmp/galeria-monitor"
done

echo "== nginx de galeriadev (/monitor/ e IP real para la API)"
$SSH root@$DEV 'f=/etc/nginx/sites-enabled/galeriadev.pardelentes.com; grep -q "galeria-monitor.conf" $f || cp $f /root/galeriadev.pardelentes.com.antes-monitor-$(date +%F-%H%M)'
scp -q -o BatchMode=yes "$AQUI/servidor/galeriadev.pardelentes.com" root@$DEV:/tmp/galeriadev.pardelentes.com.nuevo
$SSH root@$DEV 'if cmp -s /tmp/galeriadev.pardelentes.com.nuevo /etc/nginx/sites-enabled/galeriadev.pardelentes.com; then echo "sin cambios"; rm -f /tmp/galeriadev.pardelentes.com.nuevo; exit 0; fi; cp /etc/nginx/sites-enabled/galeriadev.pardelentes.com /tmp/galeriadev.pardelentes.com.antes; mv /tmp/galeriadev.pardelentes.com.nuevo /etc/nginx/sites-enabled/galeriadev.pardelentes.com; if nginx -t 2>/dev/null; then systemctl reload nginx && echo "nginx recargado"; rm -f /tmp/galeriadev.pardelentes.com.antes; else echo "nginx -t falló: vuelvo al anterior"; mv /tmp/galeriadev.pardelentes.com.antes /etc/nginx/sites-enabled/galeriadev.pardelentes.com; nginx -t && systemctl reload nginx; exit 1; fi'

echo "== dev trae los datos de QA por HTTPS"
$SSH root@$DEV python3 - <<'PY'
import gzip, json, urllib.request
secreto = open('/etc/galeria-monitor.secreto', encoding='utf-8').read().strip()
url = json.load(open('/etc/galeria-monitor.json', encoding='utf-8'))['remotos'][0]['url']
pedido = urllib.request.Request(url, headers={'X-Galeria-Monitor': secreto, 'Accept-Encoding': 'gzip', 'User-Agent': 'galeria-monitor'})
with urllib.request.urlopen(pedido, timeout=15) as r:
    cuerpo = r.read()
    comprimido = r.headers.get('Content-Encoding') == 'gzip'
datos = json.loads(gzip.decompress(cuerpo) if comprimido else cuerpo)
print(f"  {r.status} · {len(cuerpo) // 1024} KB por la red ({'comprimido' if comprimido else 'sin comprimir'}) · servidor {datos.get('servidor')}")
PY
echo "  sin la clave responde: $($SSH root@$DEV "curl -s -o /dev/null -w '%{http_code}' https://qa.arrendandogamarra.com/__galeria-monitor/qa.json") (debe ser 404)"
echo "  desde la PC con cualquier clave: $(curl -s -o /dev/null -w '%{http_code}' -H 'X-Galeria-Monitor: prueba' https://qa.arrendandogamarra.com/__galeria-monitor/qa.json) (debe ser 404)"

echo "== se retira la llave SSH con que dev entraba a QA (ya no hace falta)"
$SSH root@$QA "sed -i '/monitor-dev-a-qa/d' /root/.ssh/authorized_keys"
$SSH root@$DEV 'rm -f /root/.ssh/monitor_qa /root/.ssh/monitor_qa.pub'

echo "== primera vuelta (si relee la historia del SQL tarda: ~1 min en QA)"
$SSH root@$QA 'systemctl start galeria-monitor.service; systemctl list-timers galeria-monitor.timer --no-pager | sed -n 2p; ls -la /var/lib/galeria-monitor/publico/'
$SSH root@$DEV 'systemctl start galeria-monitor.service; systemctl list-timers galeria-monitor.timer --no-pager | sed -n 2p; ls -la /var/lib/galeria-monitor/publico/'
echo "Listo: https://galeriadev.pardelentes.com/monitor/"
