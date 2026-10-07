# -*- coding: utf-8 -*-
"""Corre un recolector NUEVO en un servidor con una copia de la base del monitor, para ver qué sale con los eventos de
verdad antes de publicarlo. No toca la base viva, ni los JSON publicados, ni los cursores de lectura de los registros:
todo va a /tmp/monitor-prueba y se puede borrar después (tiene IP reales).

Desde la PC (Git Bash), con el recolector nuevo sin los CR de Windows:
    h=149.34.48.63      # o 38.250.161.89
    ssh root@$h 'mkdir -p /tmp/monitor-prueba'
    sed 's/\r$//' Infra/monitor/recolector.py | ssh root@$h 'cat > /tmp/monitor-prueba/recolector.py'
    sed 's/\r$//' Infra/monitor/pruebas/integral_en_servidor.py | ssh root@$h 'nice -n 10 python3 -'
    ssh root@$h 'cat /tmp/monitor-prueba/publico/*.json' > qa-prueba.json     # el JSON, para la app (servidor_prueba.py)
    ssh root@$h 'rm -rf /tmp/monitor-prueba'

En dev se arma sin pedir los datos de QA (remotos = []), así que escribe dev.json; el todo.json de prueba de la app
junta los dos: {"servidores": {"dev": <dev.json>, "qa": <qa.json>}}. Python 3.8 o más nuevo.
"""
import datetime
import importlib.util
import json
import os
import shutil
import sqlite3
import time

ORIGINAL = '/var/lib/galeria-monitor/eventos.sqlite3'
T = '/tmp/monitor-prueba'
RECOLECTOR = os.environ.get('RECOLECTOR') or T + '/recolector.py'

publico = T + '/publico'
shutil.rmtree(publico, ignore_errors=True)
os.makedirs(publico)
for viejo in ('eventos.sqlite3', 'eventos.sqlite3-wal', 'eventos.sqlite3-shm', 'lock'):
    if os.path.exists(os.path.join(T, viejo)):
        os.remove(os.path.join(T, viejo))
origen = sqlite3.connect('file:' + ORIGINAL + '?mode=ro', uri=True)
copia = sqlite3.connect(T + '/eventos.sqlite3')
origen.backup(copia)
# Para que las cifras de 7 y 30 días y las series se calculen de nuevo con el código que se prueba.
copia.execute("DELETE FROM cursores WHERE clave IN ('largo:7d', 'largo:30d', 'largo:horas', 'largo:dias')")
copia.commit()
copia.close()
origen.close()

conf = json.load(open('/etc/galeria-monitor.json', encoding='utf-8'))
conf['remotos'] = []
json.dump(conf, open(T + '/galeria-monitor.json', 'w', encoding='utf-8'))

spec = importlib.util.spec_from_file_location('recolector_nuevo', RECOLECTOR)
rec = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rec)
rec.DIR, rec.DB, rec.PUB = T, T + '/eventos.sqlite3', publico
rec.CONF, rec.CANDADO = T + '/galeria-monitor.json', T + '/lock'
inicio = time.time()
rec.main()
print('servidor:', conf['servidor'], '| vuelta de prueba:', round(time.time() - inicio, 2), 's | avisos:', rec.AVISOS or 'ninguno')
print('lista de GitHub cargada:', 'sí' if rec.GITHUB else 'NO', '| rangos IPv4:', len(rec.GITHUB.v4) if rec.GITHUB else 0)

ruta = publico + '/' + conf['servidor'] + '.json'
datos = json.load(open(ruta, encoding='utf-8'))
print('JSON:', os.path.getsize(ruta) // 1024, 'KB | version', datos['version'])
for ventana in ('24h', '7d', '30d'):
    k = datos['kpi'][ventana]
    print(f"  {ventana}: ssh_ingresos={k.get('ssh_ingresos')} de GitHub={k.get('ssh_ingresos_github')} app_ok={k.get('app_ok')}")
ingresos = datos['ingresos']
print('filas de ingresos:', len(ingresos), '| con 10 datos:', sum(1 for f in ingresos if len(f) == 10),
      '| marcadas github:', sum(1 for f in ingresos if len(f) > 9 and f[9] == 'github'))
print('eventos:', len(datos['eventos']), '| ataques marcados github (debe ser 0):',
      sum(1 for f in datos['eventos'] if len(f) > 9 and f[9] == 'github' and f[1] != 'ssh_ingreso'))
print('\nlos 30 ingresos SSH más nuevos (hora del servidor):')
mostrados = 0
for f in ingresos:
    if f[1] != 'ssh_ingreso':
        continue
    mostrados += 1
    if mostrados > 30:
        break
    hora = datetime.datetime.fromtimestamp(f[0]).strftime('%m-%d %H:%M:%S')
    print(f"  {hora}  {f[2]:<16} {f[6] or '--':<3} {f[5]:<45} {f[9] or '-'}")
llaves = {}
for f in ingresos:
    if f[1] == 'ssh_ingreso':
        llaves.setdefault(f[5], {'github': 0, 'otras': 0})['github' if f[9] == 'github' else 'otras'] += 1
print('\nconexiones por llave (en las últimas 80 filas de ingresos): llave -> desde GitHub / desde otras IP')
for llave, c in sorted(llaves.items()):
    print(f"  {llave:<45} {c['github']} / {c['otras']}")
