#!/usr/bin/env bash
# Después de los parches: qué servicios siguen usando bibliotecas ya reemplazadas, y reinicia SOLO los de una lista segura
# (nunca Docker, containerd, dbus, systemd ni el servicio de otro proyecto). Uso: reinicios.sh listar | aplicar
modo=${1:-listar}
SEGUROS="ssh sshd nginx rsyslog cron fail2ban unattended-upgrades polkit accounts-daemon atd irqbalance packagekit"
python3 - > /tmp/.usan_viejas.txt <<'PYEOF'
import os, re, collections
unidades = collections.defaultdict(set)
for pid in filter(str.isdigit, os.listdir('/proc')):
    try:
        with open('/proc/%s/maps' % pid) as f:
            viejas = {l.split()[-2] for l in f if '(deleted)' in l and ('.so' in l or '/lib' in l)}
        if not viejas:
            continue
        with open('/proc/%s/cgroup' % pid) as c:
            texto = c.read()
        m = re.search(r'/system\.slice/([^/\n]+)', texto)
        nombre = m.group(1) if m else ('sesión/usuario' if '/user.slice' in texto else 'otro')
        with open('/proc/%s/comm' % pid) as c:
            unidades[nombre].add(c.read().strip())
    except Exception:
        pass
for u, procs in sorted(unidades.items()):
    print('%s\t%s' % (u, ','.join(sorted(procs))))
PYEOF
echo "== servicios con bibliotecas reemplazadas ($(wc -l < /tmp/.usan_viejas.txt)):"
while IFS=$'\t' read -r unidad procs; do
  base=${unidad%.service}
  seguro=no; for s in $SEGUROS; do [ "$base" = "$s" ] && seguro=sí; done
  printf '   %-34s %-30s %s\n' "$unidad" "$procs" "$([ "$seguro" = sí ] && echo '→ se puede reiniciar' || echo '→ se deja (reinicio del servidor o decisión aparte)')"
  if [ "$modo" = aplicar ] && [ "$seguro" = sí ]; then
    case "$base" in
      ssh|sshd) sshd -t && systemctl restart ssh && echo "      reiniciado: ssh" || echo "      NO se reinicia ssh: sshd -t falló" ;;
      nginx)    nginx -t 2>/dev/null && systemctl restart nginx && echo "      reiniciado: nginx" || echo "      NO se reinicia nginx: nginx -t falló" ;;
      *)        systemctl restart "$base" && echo "      reiniciado: $base" ;;
    esac
  fi
done < /tmp/.usan_viejas.txt
rm -f /tmp/.usan_viejas.txt
