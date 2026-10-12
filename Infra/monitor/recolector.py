#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Recolector del monitor de seguridad de Galería (02/10/2026).

Corre una vez por minuto en un segundo fijo (galeria-monitor.timer: QA en el :00, dev en el :15) y lee cada
fuente desde donde quedó la vez anterior:
  /var/log/auth.log            intentos, escaneos e ingresos por SSH
  /var/log/fail2ban.log        baneos y desbaneos
  /var/log/kern.log            lo que descarta el firewall (prefijo GALERIA-BLOQUEO, ver galeria-firewall.sh)
  /var/log/nginx/monitor.log   peticiones web (formato galeria_monitor, ver nginx-registro.conf)
  errorlog del SQL Server      logins fallidos (leído desde el disco del servidor, sin docker exec)
  dbo.AuditoriaSeguridad       ingresos a la aplicación con usuario (acciones AUTH.*)
  api.github.com/meta          rangos de IP de GitHub Actions (una vez al día): a los ingresos SSH que vienen de ahí
                               se les pone «GitHub Actions» (son los despliegues a dev y QA)
QA deja qa.json para que dev lo traiga por HTTPS (nginx solo lo entrega a la IP de dev y con la clave de
/etc/galeria-monitor.secreto); dev escribe todo.json con los dos, que la PWA lee detrás de nginx (solo SuperAdmin).

Pensado para servidores con poca memoria: cada vuelta dura alrededor de un segundo; lo que cambia poco (7 y 30
días, contenedores, puertos, baneadas, parches, certificados, respaldos) se recalcula cada tanto; entre vueltas no
queda ningún proceso ni archivo temporal; las tablas que crecerían se podan, y en el journal solo escribe avisos.

Se guardan 30 días de eventos en /var/lib/galeria-monitor/eventos.sqlite3. Los logins fallidos del SQL quedan
como totales por día, por IP y por usuario desde el comienzo del registro, y por minuto e IP los últimos 31 días
(de ahí salen las cifras de 24 h, 7 y 30 días); el detalle de cada intento, solo de los últimos 3 días.
Solo usa la biblioteca estándar de Python 3.8.
"""
import bisect
import calendar
import datetime as dt
import fcntl
import glob
import gzip
import ipaddress
import json
import math
import os
import re
import sqlite3
import subprocess
import sys
import time
import urllib.request
import zlib

CONF = '/etc/galeria-monitor.json'
SECRETO = '/etc/galeria-monitor.secreto'
DIR = '/var/lib/galeria-monitor'
DB = os.path.join(DIR, 'eventos.sqlite3')
PUB = os.path.join(DIR, 'publico')
CANDADO = '/run/galeria-monitor.lock'
RETENCION = 30 * 86400
CADA = 60  # una vuelta por minuto (galeria-monitor.timer)
SEP = '\x1f'
INICIO = time.time()
AHORA = int(INICIO)
AVISOS = []

MESES = {m: i for i, m in enumerate(['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'], 1)}
IP_RE = r'(\d{1,3}(?:\.\d{1,3}){3}|[0-9a-fA-F:]+:[0-9a-fA-F:]+)'


def aviso(texto):
    AVISOS.append(texto[:300])


def cmd(args, entrada=None, timeout=60, env=None):
    try:
        r = subprocess.run(args, input=entrada, capture_output=True, text=True, timeout=timeout,
                           env=env, errors='replace')
        return r.returncode, r.stdout, r.stderr
    except Exception as e:  # noqa: BLE001 — una fuente rota no debe parar a las demás
        return 1, '', str(e)


# ---------------------------------------------------------------------------------------------- base local

# Al cambiar cómo se guarda el SQL se borra lo guardado del SQL y se vuelve a leer toda la historia una vez.
# 4 (02/10/2026): totales por día, IP y usuario en tablas chicas (la de día × IP × usuario llegó a 185 mil filas
# en QA), por minuto e IP para las ventanas, y el errorlog leído desde el disco.
SQL_VERSION = 4


def abrir_db():
    os.makedirs(PUB, exist_ok=True)
    con = sqlite3.connect(DB, timeout=30)
    con.executescript('''
        PRAGMA journal_mode = WAL;
        PRAGMA journal_size_limit = 4194304;
        CREATE TABLE IF NOT EXISTS eventos (
            id INTEGER PRIMARY KEY,
            ts INTEGER NOT NULL,
            tipo TEXT NOT NULL,
            ip TEXT, usuario TEXT, puerto INTEGER, detalle TEXT, ref TEXT);
        CREATE INDEX IF NOT EXISTS ix_eventos_ts ON eventos(ts);
        CREATE INDEX IF NOT EXISTS ix_eventos_ip ON eventos(ip, ts);
        CREATE INDEX IF NOT EXISTS ix_eventos_tipo ON eventos(tipo, ts);
        CREATE UNIQUE INDEX IF NOT EXISTS ux_eventos_ref ON eventos(tipo, ref) WHERE ref IS NOT NULL;
        CREATE TABLE IF NOT EXISTS cursores (clave TEXT PRIMARY KEY, valor TEXT);
        CREATE TABLE IF NOT EXISTS trafico (hora INTEGER, host TEXT, total INTEGER, s2 INTEGER, s3 INTEGER,
                                            s4 INTEGER, s5 INTEGER, PRIMARY KEY (hora, host));
        CREATE TABLE IF NOT EXISTS geo (ip TEXT PRIMARY KEY, cc TEXT, pais TEXT);
    ''')
    if cursor_get(con, 'sql_version') != SQL_VERSION:
        con.executescript('''
            DROP TABLE IF EXISTS sql_dias; DROP TABLE IF EXISTS sql_horas; DROP TABLE IF EXISTS sql_minutos;
            DROP TABLE IF EXISTS sql_ips; DROP TABLE IF EXISTS sql_usuarios;
        ''')
        con.execute("DELETE FROM eventos WHERE tipo = 'sql_fallido'")
        con.execute("DELETE FROM cursores WHERE clave IN ('errorlog', 'sql_dir') OR clave LIKE 'largo:%'")
        cursor_set(con, 'sql_version', SQL_VERSION)
        con.commit()
        con.execute('VACUUM')  # devuelve al disco lo que ocupaban las tablas viejas
    con.executescript('''
        CREATE TABLE IF NOT EXISTS sql_dias (dia TEXT PRIMARY KEY, n INTEGER);
        CREATE TABLE IF NOT EXISTS sql_ips (ip TEXT PRIMARY KEY, n INTEGER);
        CREATE TABLE IF NOT EXISTS sql_usuarios (usuario TEXT PRIMARY KEY, n INTEGER);
        CREATE TABLE IF NOT EXISTS sql_minutos (minuto INTEGER, ip TEXT, n INTEGER, PRIMARY KEY (minuto, ip));
    ''')
    return con


def cursor_get(con, clave, defecto=None):
    fila = con.execute('SELECT valor FROM cursores WHERE clave = ?', (clave,)).fetchone()
    return json.loads(fila[0]) if fila else defecto


def cursor_set(con, clave, valor):
    con.execute('INSERT OR REPLACE INTO cursores (clave, valor) VALUES (?, ?)', (clave, json.dumps(valor)))


def guardar(con, ts, tipo, ip=None, usuario=None, puerto=None, detalle=None, ref=None):
    con.execute('INSERT OR IGNORE INTO eventos (ts, tipo, ip, usuario, puerto, detalle, ref) VALUES (?, ?, ?, ?, ?, ?, ?)',
                (int(ts), tipo, ip, (usuario or None) and usuario[:64], puerto, (detalle or None) and detalle[:300], ref))


def lento_cada(con, clave, segundos, funcion):
    """Lo que cambia poco o cuesta (7 y 30 días, contenedores, puertos, certificados…) se calcula cada tanto."""
    guardado = cursor_get(con, clave)
    if guardado and AHORA - guardado.get('ts', 0) < segundos:
        return guardado['valor']
    try:
        valor = funcion()
    except Exception as e:  # noqa: BLE001
        aviso(f'{clave}: {type(e).__name__}: {e}')
        valor = None
    cursor_set(con, clave, {'ts': AHORA, 'valor': valor})
    return valor


def mantenimiento(con):
    """Una vez por hora: poda lo que crecería sin tope y deja que SQLite reoptimice sus consultas."""
    if AHORA - int(cursor_get(con, 'mantenimiento', 0) or 0) < 3600:
        return
    q = con.execute
    for tabla, col in (('sql_ips', 'ip'), ('sql_usuarios', 'usuario')):
        if q(f'SELECT COUNT(*) FROM {tabla}').fetchone()[0] > 2000:
            q(f'DELETE FROM {tabla} WHERE {col} NOT IN (SELECT {col} FROM {tabla} ORDER BY n DESC LIMIT 1000)')
    q('''DELETE FROM geo WHERE NOT EXISTS (SELECT 1 FROM eventos e WHERE e.ip = geo.ip)
         AND ip NOT IN (SELECT ip FROM sql_ips) AND ip NOT IN (SELECT ip FROM sql_minutos)''')
    cursor_set(con, 'mantenimiento', AHORA)
    con.commit()
    q('PRAGMA optimize')


# ------------------------------------------------------------------------------- archivos que van creciendo

def lineas_nuevas(con, clave, ruta):
    """Devuelve las líneas agregadas desde la última lectura. Si el archivo rotó, termina el anterior (.1)."""
    estado = cursor_get(con, clave, {})
    try:
        st = os.stat(ruta)
    except FileNotFoundError:
        return []
    lineas = []

    def leer(path, desde):
        abre = gzip.open if path.endswith('.gz') else open
        with abre(path, 'rb') as f:
            f.seek(desde)
            datos = f.read()
        return datos

    if not estado:
        # Primera vez: lo rotado que haya (más viejo primero) y el actual entero.
        rotados = []
        for i in range(4, 0, -1):
            for p in (f'{ruta}.{i}', f'{ruta}.{i}.gz'):
                if os.path.exists(p):
                    rotados.append(p)
        for p in rotados:
            try:
                lineas.extend(leer(p, 0).decode('utf-8', 'replace').splitlines())
            except OSError:
                pass
        datos = leer(ruta, 0)
    elif estado.get('ino') != st.st_ino:
        viejo = f'{ruta}.1'
        try:
            if os.stat(viejo).st_ino == estado.get('ino'):
                lineas.extend(leer(viejo, estado.get('off', 0)).decode('utf-8', 'replace').splitlines())
        except OSError:
            pass
        datos = leer(ruta, 0)
    else:
        desde = estado.get('off', 0)
        if st.st_size < desde:  # truncado
            desde = 0
        datos = leer(ruta, desde)
        datos_off = desde
        # No cortar una línea a la mitad: se procesa hasta el último salto.
        corte = datos.rfind(b'\n')
        datos = datos[:corte + 1] if corte >= 0 else b''
        cursor_set(con, clave, {'ino': st.st_ino, 'off': datos_off + len(datos)})
        lineas.extend(datos.decode('utf-8', 'replace').splitlines())
        return lineas
    corte = datos.rfind(b'\n')
    datos = datos[:corte + 1] if corte >= 0 else b''
    cursor_set(con, clave, {'ino': st.st_ino, 'off': len(datos)})
    lineas.extend(datos.decode('utf-8', 'replace').splitlines())
    return lineas


def ts_syslog(mes, dia, hora):
    """«Oct  2 14:45:53» en hora local del servidor, sin año → epoch."""
    hoy = dt.datetime.now()
    m = MESES.get(mes, hoy.month)
    anio = hoy.year - 1 if m > hoy.month + 1 else hoy.year
    h, mi, s = (int(x) for x in hora.split(':'))
    return int(time.mktime((anio, m, int(dia), h, mi, s, 0, 0, -1)))


SYSLOG = re.compile(r'^(\w{3})\s+(\d{1,2}) (\d\d:\d\d:\d\d) \S+ ([\w\-.]+)(?:\[(\d+)\])?: (.*)$')

# ----------------------------------------------------------------------------------------------------- SSH

SSH_ACEPTADO = re.compile(r'^Accepted (\S+) for (\S+) from ' + IP_RE + r' port (\d+) ssh2(?:: (\S+) (\S+))?')
SSH_FALLO = re.compile(r'^Failed (\S+) for (?:invalid user )?(.*?) from ' + IP_RE + r' port (\d+)')
SSH_INVALIDO = re.compile(r'^Invalid user (.*?) from ' + IP_RE + r'(?: port (\d+))?')
SSH_CIERRE_USUARIO = re.compile(r'^(?:Connection closed by|Disconnected from|Disconnecting) (?:invalid|authenticating) user (.*?) ' + IP_RE + r' port (\d+)')
SSH_MAXIMO = re.compile(r'maximum authentication attempts exceeded for (?:invalid user )?(.*?) from ' + IP_RE)
SSH_ESCANEOS = [  # (patrón, qué pasó en palabras simples)
    (re.compile(r'^(?:Connection closed by|Disconnected from) ' + IP_RE + r' port \d+ \[preauth\]'), 'cortó antes de identificarse'),
    (re.compile(r'^Did not receive identification string from ' + IP_RE), 'se conectó y no dijo nada (escáner)'),
    (re.compile(r'^Unable to negotiate with ' + IP_RE), 'no pudo negociar el cifrado (escáner o cliente viejo)'),
    (re.compile(r'^banner exchange: Connection from ' + IP_RE), 'saludo inválido (escáner)'),
    (re.compile(r'^Bad protocol version identification .* from ' + IP_RE), 'protocolo inválido (escáner)'),
    (re.compile(r'^Received disconnect from ' + IP_RE + r' port \d+:\d+: .*\[preauth\]'), 'se desconectó antes de entrar'),
    (re.compile(r'^Connection reset by ' + IP_RE + r' port \d+ \[preauth\]'), 'cortó la conexión antes de entrar'),
]
PRIORIDAD = {'ssh_escaneo': 0, 'ssh_fallido': 1, 'ssh_ingreso': 2}


def leer_ssh(con, huellas):
    # Una conexión deja varias líneas con el mismo PID: se guarda un solo evento por conexión.
    conexiones = {}
    for linea in lineas_nuevas(con, 'auth.log', '/var/log/auth.log'):
        m = SYSLOG.match(linea)
        if not m or m.group(4) != 'sshd':
            continue
        ts = ts_syslog(m.group(1), m.group(2), m.group(3))
        pid, msg = m.group(5) or '0', m.group(6)
        tipo = usuario = ip = detalle = None
        if (a := SSH_ACEPTADO.match(msg)):
            tipo, usuario, ip = 'ssh_ingreso', a.group(2), a.group(3)
            llave = huellas.get(a.group(6) or '', '')
            detalle = f'{a.group(1)}' + (f' · {a.group(5)} {llave or a.group(6)}' if a.group(5) else '')
        elif (a := SSH_FALLO.match(msg)):
            tipo, usuario, ip, detalle = 'ssh_fallido', a.group(2), a.group(3), f'{a.group(1)} rechazada'
        elif (a := SSH_INVALIDO.match(msg)):
            tipo, usuario, ip, detalle = 'ssh_fallido', a.group(1), a.group(2), 'usuario inexistente'
        elif (a := SSH_CIERRE_USUARIO.match(msg)):
            tipo, usuario, ip = 'ssh_fallido', a.group(1), a.group(2)
            detalle = 'probó sin llave' if 'authenticating' in msg else 'usuario inexistente'
        elif (a := SSH_MAXIMO.search(msg)):
            tipo, usuario, ip, detalle = 'ssh_fallido', a.group(1), a.group(2), 'agotó los intentos'
        else:
            for patron, que in SSH_ESCANEOS:
                if (a := patron.match(msg)):
                    tipo, ip, detalle = 'ssh_escaneo', a.group(1), que
                    break
        if not tipo:
            continue
        clave = (pid, ip)
        previo = conexiones.get(clave)
        if previo is None or abs(previo['ts'] - ts) > 600:
            conexiones[clave] = {'ts': ts, 'tipo': tipo, 'usuario': usuario, 'ip': ip, 'detalle': detalle, 'pid': pid}
        else:
            if PRIORIDAD[tipo] > PRIORIDAD[previo['tipo']]:
                previo['tipo'], previo['detalle'] = tipo, detalle
            if usuario and not previo['usuario']:
                previo['usuario'] = usuario
            if detalle and previo['tipo'] == tipo and tipo == 'ssh_fallido' and 'rechazada' in (detalle or ''):
                previo['detalle'] = detalle
    for c in conexiones.values():
        ref = f"{c['pid']}:{c['ip']}:{c['ts'] // 3600}"
        guardar(con, c['ts'], c['tipo'], c['ip'], c['usuario'], 22, c['detalle'], ref)
        # Si la conexión venía de la corrida anterior, mejora el evento que ya estaba guardado.
        if c['usuario']:
            con.execute('UPDATE eventos SET usuario = ? WHERE tipo = ? AND ref = ? AND usuario IS NULL',
                        (c['usuario'][:64], c['tipo'], ref))


def huellas_llaves(con):
    """Huella SHA256 de cada llave autorizada → su comentario (quién entra con ella). Solo si cambió el archivo."""
    ruta = '/root/.ssh/authorized_keys'
    try:
        st = os.stat(ruta)
    except OSError:
        return {}
    firma = f'{st.st_mtime_ns}:{st.st_size}'
    guardado = cursor_get(con, 'huellas') or {}
    if guardado.get('firma') == firma:
        return guardado.get('valor') or {}
    codigo, salida, _ = cmd(['ssh-keygen', '-lf', ruta])
    huellas = {}
    for linea in salida.splitlines():
        partes = linea.split()
        if len(partes) >= 3:
            huellas[partes[1]] = ' '.join(partes[2:-1]) or partes[-1]
    cursor_set(con, 'huellas', {'firma': firma, 'valor': huellas})
    return huellas


# ----------------------------------------------------------------------------------------------- fail2ban

F2B = re.compile(r'^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d),\d+ fail2ban\.actions\s+\[\d+\]: NOTICE\s+\[([\w-]+)\] (Ban|Unban|Restore Ban) ' + IP_RE)


def leer_fail2ban(con):
    """Guarda baneos y desbaneos; devuelve cuántos hubo (si no hubo, la lista de baneadas no cambió)."""
    cambios = 0
    for linea in lineas_nuevas(con, 'fail2ban.log', '/var/log/fail2ban.log'):
        m = F2B.match(linea)
        if not m:
            continue
        cambios += 1
        ts = int(time.mktime(time.strptime(m.group(1), '%Y-%m-%d %H:%M:%S')))
        tipo = 'desbaneo' if m.group(3) == 'Unban' else 'baneo'
        detalle = f'{m.group(2)}' + (' (restaurado al reiniciar)' if m.group(3) == 'Restore Ban' else '')
        guardar(con, ts, tipo, m.group(4), None, None, detalle, f'{m.group(2)}:{m.group(4)}:{ts}:{m.group(3)}')
    return cambios


def jails_activos():
    """Los jails que corren ahora (sshd, recidive y, desde el refuerzo del 12/10/2026, galeria-nginx, galeria-4xx y galeria-login)."""
    _, salida, _ = cmd(['fail2ban-client', 'status'], timeout=15)
    m = re.search(r'Jail list:\s*(.*)', salida)
    jails = [j.strip() for j in m.group(1).split(',') if j.strip()] if m else []
    return jails or ['sshd', 'recidive']


def baneadas_ahora(con, cambios):
    """IP baneadas ahora. fail2ban-client es lento (levanta un Python): se pregunta solo si en el registro hubo
    baneos o desbaneos, o cada 10 minutos por las dudas."""
    guardado = cursor_get(con, 'baneadas')
    if guardado and not cambios and AHORA - guardado.get('ts', 0) < 600:
        return guardado.get('ips') or {}
    actuales, respondio = {}, False
    for jail in jails_activos():
        codigo, salida, _ = cmd(['fail2ban-client', 'status', jail], timeout=15)
        m = re.search(r'Banned IP list:\s*(.*)', salida)
        if m:
            respondio = True
            for ip in m.group(1).split():
                actuales.setdefault(ip, []).append(jail)
    if respondio:
        cursor_set(con, 'baneadas', {'ts': AHORA, 'ips': actuales})
        return actuales
    return (guardado or {}).get('ips') or {}


# ------------------------------------------------------------------------------------------------ firewall

FW = re.compile(r'GALERIA-BLOQUEO P=(\d+) .*?SRC=(\S+) DST=(\S+).*?PROTO=(\w+)(?:.*?SPT=(\d+))?')


def leer_firewall(con):
    for linea in lineas_nuevas(con, 'kern.log', '/var/log/kern.log'):
        if 'GALERIA-BLOQUEO' not in linea:
            continue
        m, f = SYSLOG.match(linea), FW.search(linea)
        if not m or not f:
            continue
        ts = ts_syslog(m.group(1), m.group(2), m.group(3))
        guardar(con, ts, 'firewall', f.group(2), None, int(f.group(1)), f'{f.group(4)} al puerto {f.group(1)}',
                f'{ts}:{f.group(2)}:{f.group(1)}:{f.group(5) or ""}')


def contadores_firewall():
    codigo, salida, _ = cmd(['iptables', '-L', 'GALERIA-CERRADOS', '-v', '-n', '-x'])
    porpuerto = {}
    for linea in salida.splitlines():
        partes = linea.split()
        if len(partes) > 3 and partes[2] == 'DROP' and 'ctorigdstport' in partes:
            porpuerto[int(partes[partes.index('ctorigdstport') + 1])] = int(partes[0])
    return porpuerto


def leer_lista(ruta):
    filas = []
    try:
        with open(ruta, encoding='utf-8') as f:
            for linea in f:
                valor, _, nota = linea.partition('#')
                valor = valor.strip()
                if valor:
                    filas.append((valor, nota.strip()))
    except OSError:
        pass
    return filas


# ------------------------------------------------------------------------------------------------------ web

SOSPECHOSAS = re.compile(
    r'(\.env\b|\.git/|/\.svn|wp-(admin|login|content|includes|config)|xmlrpc\.php|phpmyadmin|/pma\b|\.php\b|'
    r'cgi-bin|/boaform|/HNAP1|/actuator|/vendor/|phpunit|/solr/|/jenkins|/manager/html|/\.aws|'
    r'/config\.(json|ya?ml|js)\b|/server-status|/owa/|/remote/login|/autodiscover|\.DS_Store|/etc/passwd|'
    r'\.\./|%2e%2e|/shell|/cmd\b|/druid|/geoserver|/telescope|/_ignition|/api/v1/pods|/login\.action|'
    r'/struts|/wls-wsat|/mifs|/setup\.cgi|/GponForm|/ecp/|/developmentserver|/\.well-known/(?!acme-challenge|security\.txt)|'
    r'/backup|\.sql\b|\.bak\b|\.zip\b|\.tar|/dump|/debug|/console|/admin\b|/administrator|/login\.jsp|/sitemap\.xml\.gz|'
    r'/\.ssh|/id_rsa|/\.htaccess|/\.htpasswd|/web\.config|/aws/|/s3/|/latest/meta-data)', re.I)
AUTH = re.compile(r'^/api/auth/(login|google)\b')
METODOS_NORMALES = {'GET', 'POST', 'PUT', 'DELETE', 'PATCH', 'HEAD', 'OPTIONS'}


def leer_web(con, dominios):
    trafico = {}
    lineas = [linea.split('\t') for linea in lineas_nuevas(con, 'nginx-monitor', '/var/log/nginx/monitor.log')]
    # Cada app responde su portada (HTML) a cualquier ruta que no existe: «GET /.env → 200» con ese mismo HTML
    # no encontró nada. Se guardan los tamaños de la portada de cada dominio (con y sin compresión) para
    # reconocerla; un 200 con otro tamaño o tipo queda como 200 a secas.
    portadas = cursor_get(con, 'portadas', {}) or {}
    for p in lineas:
        if len(p) > 9 and p[3] == 'GET' and p[4] == '/' and p[5] == '200' and p[9].startswith('text/html'):
            tamanos = portadas.setdefault(p[2].lower(), [])
            if p[6] in tamanos:
                tamanos.remove(p[6])
            tamanos.append(p[6])
            del tamanos[:-8]
    cursor_set(con, 'portadas', portadas)
    for partes in lineas:
        if len(partes) < 8:
            continue
        try:
            ts = int(float(partes[0]))
            status = int(partes[5])
        except ValueError:
            continue
        ip, host, metodo, uri = partes[1], partes[2].lower(), partes[3], partes[4]
        agente = partes[8] if len(partes) > 8 else ''
        hora = ts // 3600 * 3600
        clave = (hora, host if host in dominios else '(otros)')
        t = trafico.setdefault(clave, [0, 0, 0, 0, 0])
        t[0] += 1
        if 200 <= status < 600:
            t[status // 100 - 1] += 1
        ref = f'{partes[0]}:{ip}:{zlib.crc32(uri.encode())}'
        if AUTH.match(uri) and metodo == 'POST':
            via = 'Google' if 'google' in uri else 'usuario y clave'
            guardar(con, ts, 'app_http', ip, None, 443, f'{via} → {status}', ref)
            continue
        motivos = []
        ataque = bool(SOSPECHOSAS.search(uri))
        if ataque:
            motivos.append('ruta de ataque conocida')
        if host not in dominios:
            motivos.append(f'entró por {host or "IP directa"}')
        if metodo not in METODOS_NORMALES:
            motivos.append(f'método {metodo[:12]}')
        if motivos:
            resultado = str(status)
            if (ataque and status == 200 and len(partes) > 9 and partes[9].startswith('text/html')
                    and partes[6] in portadas.get(host, [])):
                resultado = '200 con la portada de la app (ahí no hay nada)'
            guardar(con, ts, 'web', ip, None, 443,
                    f'{metodo[:10]} {uri[:150]} → {resultado} · {", ".join(motivos)}' + (f' · {agente[:60]}' if agente else ''), ref)
    for (hora, host), t in trafico.items():
        con.execute('''INSERT INTO trafico (hora, host, total, s2, s3, s4, s5) VALUES (?, ?, ?, ?, ?, ?, ?)
                       ON CONFLICT(hora, host) DO UPDATE SET total = total + excluded.total, s2 = s2 + excluded.s2,
                       s3 = s3 + excluded.s3, s4 = s4 + excluded.s4, s5 = s5 + excluded.s5''',
                    (hora, host, t[0], t[1], t[2], t[3], t[4]))


# ------------------------------------------------------------------------------------------------ SQL Server

# El usuario puede traer comillas (los que prueban inyección) y falta en los intentos con cuenta de Windows
# («Login failed. The login is from an untrusted domain…»): termina en la comilla seguida de «. Reason:» o «[CLIENT».
SQL_FALLO = re.compile(r"^(\d{4}-\d\d-\d\d) (\d\d:\d\d:\d\d)\.\d+\s+Logon\s+Login failed"
                       r"(?: for user '(.*?)'(?=\.\s+(?:Reason:|\[CLIENT)))?\.\s*(?:Reason: ([^\[]*))?.*?\[CLIENT: ([^\]]+)\]")


def motivo_sql(texto):
    t = (texto or '').lower()
    if 'password did not match' in t:
        return 'clave incorrecta'
    if 'could not find a login' in t:
        return 'usuario inexistente'
    if 'disabled' in t:
        return 'usuario desactivado'
    return (texto or '').strip()[:60]


def epoch_utc(fecha, hora):
    """«2026-10-02», «16:41:05» del errorlog (en UTC) → epoch, sin el costo de strptime."""
    return calendar.timegm((int(fecha[:4]), int(fecha[5:7]), int(fecha[8:10]),
                            int(hora[:2]), int(hora[3:5]), int(hora[6:8]), 0, 0, 0))


def sql_exec(conf, consulta, base='master', timeout=60):
    s = conf.get('sql') or {}
    c, var = s.get('contenedor'), s.get('variable_clave')
    if not c or not var:
        return None
    script = ('/opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -P "$' + var + '" -C -d "$BASE" '
              '-h -1 -W -s "$SEP" -i /dev/stdin')
    codigo, salida, error = cmd(['docker', 'exec', '-i', '-e', f'SEP={SEP}', '-e', f'BASE={base}', c, 'bash', '-c', script],
                                entrada='SET NOCOUNT ON;\n' + consulta, timeout=timeout)
    if codigo != 0:
        aviso(f'SQL: {error.strip() or salida.strip()}'[:200])
        return None
    return [linea.split(SEP) for linea in salida.splitlines() if linea.strip()]


def carpeta_errorlog(con, contenedor):
    """Carpeta del errorlog vista desde el servidor (montaje o capa del contenedor): se lee sin docker exec."""
    guardada = cursor_get(con, 'sql_dir')
    if guardada and os.path.isfile(os.path.join(guardada, 'errorlog')):
        return guardada
    codigo, salida, _ = cmd(['docker', 'inspect', '-f', '{{json .Mounts}}' + SEP + '{{.GraphDriver.Data.MergedDir}}', contenedor])
    montajes, _, capa = salida.strip().partition(SEP)
    objetivo = '/var/opt/mssql/log'
    ruta, largo = None, -1
    try:
        for m in json.loads(montajes or '[]') or []:
            destino = (m.get('Destination') or '').rstrip('/')
            if destino and (objetivo == destino or objetivo.startswith(destino + '/')) and len(destino) > largo:
                ruta, largo = (m.get('Source') or '') + objetivo[len(destino):], len(destino)
    except ValueError:
        pass
    if ruta is None and capa.startswith('/'):
        ruta = capa + objetivo
    if ruta and os.path.isfile(os.path.join(ruta, 'errorlog')):
        cursor_set(con, 'sql_dir', ruta)
        return ruta
    return None


def leer_sql(con, conf):
    """Logins fallidos del errorlog: lo nuevo desde la última vuelta (la primera vez, toda la historia)."""
    c = (conf.get('sql') or {}).get('contenedor')
    if not c:
        return 0
    carpeta = carpeta_errorlog(con, c)
    if not carpeta:
        aviso('SQL: no se encontró el errorlog del contenedor en el disco del servidor')
        return 0
    actual = os.path.join(carpeta, 'errorlog')
    st = os.stat(actual)
    estado = cursor_get(con, 'errorlog', {})
    tramos = []  # (archivo, desde, hasta)
    if not estado:
        # Primera vez: toda la historia (errorlog.N, del más viejo al más nuevo) y el actual.
        viejos = [p for p in glob.glob(actual + '.*') if p.rsplit('.', 1)[1].isdigit()]
        for p in sorted(viejos, key=lambda p: -int(p.rsplit('.', 1)[1])):
            tramos.append((p, 0, os.path.getsize(p)))
        tramos.append((actual, 0, st.st_size))
    elif estado.get('ino') != st.st_ino:
        # El SQL Server se reinició y renombró el registro: se termina el anterior (.1) y se lee el nuevo entero.
        try:
            sa = os.stat(actual + '.1')
            if sa.st_ino == estado.get('ino'):
                tramos.append((actual + '.1', estado.get('off', 0), sa.st_size))
        except OSError:
            pass
        tramos.append((actual, 0, st.st_size))
    else:
        desde = estado.get('off', 0)
        tramos.append((actual, desde if desde <= st.st_size else 0, st.st_size))

    dias, ips, usuarios, minutos, recientes = {}, {}, {}, {}, []
    limite_detalle = AHORA - 3 * 86400
    limite_minutos = AHORA - RETENCION - 86400
    dia_minutos = time.strftime('%Y-%m-%d', time.gmtime(limite_minutos))
    leidas, fin = 0, st.st_size
    for ruta, desde, hasta in tramos:
        pos = desde
        if desde < hasta:
            # Línea por línea (la historia de QA pesa cientos de MB) y solo líneas completas.
            with open(ruta, 'rb') as f:
                f.seek(desde)
                for crudo in f:
                    if pos + len(crudo) > hasta or not crudo.endswith(b'\n'):
                        break
                    pos += len(crudo)
                    if b'Login failed' not in crudo:
                        continue
                    m = SQL_FALLO.match(crudo.decode('utf-8', 'replace'))
                    if not m:
                        continue
                    leidas += 1
                    dia, ip = m.group(1), m.group(5).strip()
                    # Sin usuario: quiso entrar con una cuenta de Windows (este SQL solo acepta las suyas).
                    windows = m.group(3) is None
                    usuario = '(cuenta de Windows)' if windows else m.group(3)[:64]
                    dias[dia] = dias.get(dia, 0) + 1
                    ips[ip] = ips.get(ip, 0) + 1
                    usuarios[usuario] = usuarios.get(usuario, 0) + 1
                    if dia < dia_minutos:
                        continue
                    ts = epoch_utc(dia, m.group(2))
                    if ts >= limite_minutos:
                        clave = (ts // 60 * 60, ip)
                        minutos[clave] = minutos.get(clave, 0) + 1
                    if ts >= limite_detalle:
                        recientes.append((ts, ip, usuario, 'probó con una cuenta de Windows' if windows else motivo_sql(m.group(4))))
                        if len(recientes) > 10000:
                            del recientes[:5000]
        if ruta == actual:
            fin = pos
    for tabla, col, valores in (('sql_dias', 'dia', dias), ('sql_ips', 'ip', ips), ('sql_usuarios', 'usuario', usuarios)):
        for clave, n in valores.items():
            con.execute(f'INSERT INTO {tabla} ({col}, n) VALUES (?, ?) ON CONFLICT({col}) DO UPDATE SET n = n + excluded.n',
                        (clave, n))
    for (minuto, ip), n in minutos.items():
        con.execute('''INSERT INTO sql_minutos (minuto, ip, n) VALUES (?, ?, ?)
                       ON CONFLICT(minuto, ip) DO UPDATE SET n = n + excluded.n''', (minuto, ip, n))
    for ts, ip, usuario, motivo in recientes[-5000:]:
        guardar(con, ts, 'sql_fallido', ip, usuario, 1433, motivo, None)
    cursor_set(con, 'errorlog', {'ino': st.st_ino, 'off': fin})
    return leidas


def conexiones_sql(conf):
    filas = sql_exec(conf, '''
        SELECT ISNULL(c.client_net_address, 'local'), s.login_name, ISNULL(s.program_name, ''),
               ISNULL(DB_NAME(s.database_id), ''), COUNT(*), CONVERT(varchar(19), MAX(s.login_time), 126)
        FROM sys.dm_exec_sessions s JOIN sys.dm_exec_connections c ON c.session_id = s.session_id
        WHERE s.is_user_process = 1
        GROUP BY c.client_net_address, s.login_name, s.program_name, s.database_id
        ORDER BY COUNT(*) DESC;''', timeout=30)
    if filas is None:
        return None
    return [{'ip': f[0], 'login': f[1], 'programa': f[2][:60], 'base': f[3], 'n': int(f[4] or 0), 'desde': f[5]}
            for f in filas if len(f) >= 6]


def leer_app(con, conf):
    """Ingresos a la aplicación con el usuario (las acciones AUTH.* que anota la API desde octubre de 2026)."""
    base = (conf.get('sql') or {}).get('base')
    if not base:
        return
    ultimo = int(cursor_get(con, 'auditoria', 0) or 0)
    filas = sql_exec(conf, f'''
        IF OBJECT_ID('dbo.AuditoriaSeguridad') IS NOT NULL
        SELECT TOP 2000 AuditoriaSeguridadId, CONVERT(varchar(19), FechaUtc, 126), Accion,
               ISNULL(CONVERT(varchar(20), ActorUsuarioId), ''), REPLACE(REPLACE(ISNULL(Detalle, ''), CHAR(13), ' '), CHAR(10), ' ')
        FROM dbo.AuditoriaSeguridad
        WHERE AuditoriaSeguridadId > {ultimo} AND Accion LIKE 'AUTH.%'
        ORDER BY AuditoriaSeguridadId;''', base=base, timeout=30)
    for f in filas or []:
        if len(f) < 5:
            continue
        try:
            ident = int(f[0])
            ts = calendar.timegm(time.strptime(f[1][:19], '%Y-%m-%dT%H:%M:%S'))
        except ValueError:
            continue
        try:
            d = json.loads(f[4]) if f[4].startswith('{') else {}
        except ValueError:
            d = {}
        accion = f[2]
        ok = accion.endswith('.OK')
        via = 'Google' if '.GOOGLE.' in accion else 'usuario y clave'
        detalle = f'{via}' + ('' if ok else f' · {d.get("motivo", "rechazado")}')
        guardar(con, ts, 'app_ok' if ok else 'app_fallo', d.get('ip'), d.get('email') or d.get('usuario'), 443, detalle, f'aud:{ident}')
        ultimo = max(ultimo, ident)
    cursor_set(con, 'auditoria', ultimo)


# ----------------------------------------------------------------------------------------------- el sistema

UNIDADES = ('fail2ban', 'galeria-firewall', 'nginx', 'docker', 'ssh')


def leer_sshd():
    codigo, salida, _ = cmd(['sshd', '-T'])
    sshd = dict(linea.split(' ', 1) for linea in salida.splitlines() if ' ' in linea)
    return {'clave_permitida': sshd.get('passwordauthentication') == 'yes', 'root': sshd.get('permitrootlogin'),
            'intentos_max': sshd.get('maxauthtries')}


def sistema(con):
    s = {}
    try:
        with open('/proc/uptime') as f:
            s['encendido_seg'] = int(float(f.read().split()[0]))
        with open('/proc/loadavg') as f:
            s['carga'] = [float(x) for x in f.read().split()[:3]]
        mem = {}
        with open('/proc/meminfo') as f:
            for linea in f:
                k, v = linea.split(':', 1)
                mem[k] = int(v.split()[0])
        s['memoria'] = {'total_mb': mem['MemTotal'] // 1024, 'libre_mb': mem.get('MemAvailable', 0) // 1024}
        v = os.statvfs('/')
        s['disco'] = {'total_gb': round(v.f_blocks * v.f_frsize / 1e9, 1), 'libre_gb': round(v.f_bavail * v.f_frsize / 1e9, 1)}
        s['nucleos'] = os.cpu_count()
        s['kernel'] = os.uname().release
    except OSError as e:
        aviso(f'sistema: {e}')
    s['ssh'] = lento_cada(con, 'lento:sshd', 600, leer_sshd) or {}
    # Un solo systemctl para todos los servicios: responde una línea por unidad, en el mismo orden.
    codigo, salida, _ = cmd(['systemctl', 'is-active', *UNIDADES])
    estados = salida.split()
    s['servicios'] = {u: (estados[i] if i < len(estados) else 'desconocido') for i, u in enumerate(UNIDADES)}
    return s


def contenedores():
    codigo, salida, _ = cmd(['docker', 'ps', '-a', '--format', '{{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'])
    filas = []
    for linea in salida.splitlines():
        p = linea.split('\t')
        if len(p) >= 4:
            filas.append({'nombre': p[0], 'imagen': p[1][:70], 'estado': p[2], 'puertos': p[3][:200],
                          'activo': p[2].startswith('Up')})
    return filas


def escuchando():
    """Puertos TCP en escucha (ss): qué proceso los abrió y si solo atienden al propio servidor."""
    codigo, salida, _ = cmd(['ss', '-tlnpH'])
    vistos = {}
    for linea in salida.splitlines():
        p = linea.split()
        if len(p) < 4:
            continue
        direccion, _, puerto = p[3].rpartition(':')
        try:
            puerto = int(puerto)
        except ValueError:
            continue
        proceso = re.search(r'\(\("([^"]+)"', linea)
        local = direccion.startswith('127.') or direccion in ('[::1]', '::1')
        actual = vistos.get(puerto)
        if actual and not actual['local']:
            continue
        vistos[puerto] = {'puerto': puerto, 'proceso': proceso.group(1) if proceso else '', 'local': local}
    return [vistos[p] for p in sorted(vistos)]


def puertos(cerrados, descartados, abiertos):
    nombres = dict((int(v), n) for v, n in cerrados if v.isdigit())
    filas = []
    for info in abiertos:
        puerto = info['puerto']
        if info['local']:
            estado = 'solo el servidor'
        elif puerto in nombres:
            estado = 'cerrado'
        else:
            estado = 'abierto a internet'
        filas.append({**info, 'estado': estado, 'servicio': nombres.get(puerto, ''), 'descartados': descartados.get(puerto, 0)})
    return filas


def actualizaciones():
    codigo, salida, _ = cmd(['apt', 'list', '--upgradable'], timeout=120)
    lineas = [x for x in salida.splitlines() if '/' in x]
    return {'total': len(lineas), 'seguridad': sum(1 for x in lineas if 'security' in x)}


def actualizaciones_si_cambio(con):
    """apt list es pesado: se vuelve a correr solo si cambió la lista de paquetes (apt update o una instalación)."""
    firma = []
    for p in ('/var/lib/dpkg/status', '/var/lib/apt/lists'):
        try:
            firma.append(str(int(os.stat(p).st_mtime)))
        except OSError:
            firma.append('-')
    firma = ':'.join(firma)
    guardado = cursor_get(con, 'lento:actualizaciones')
    if guardado and guardado.get('firma') == firma and AHORA - guardado.get('ts', 0) < 86400:
        return guardado.get('valor')
    try:
        valor = actualizaciones()
    except Exception as e:  # noqa: BLE001
        aviso(f'actualizaciones: {e}')
        valor = None
    cursor_set(con, 'lento:actualizaciones', {'ts': AHORA, 'firma': firma, 'valor': valor})
    return valor


def certificados():
    filas = []
    base = '/etc/letsencrypt/live'
    for d in sorted(os.listdir(base)) if os.path.isdir(base) else []:
        cert = os.path.join(base, d, 'cert.pem')
        if not os.path.exists(cert):
            continue
        codigo, salida, _ = cmd(['openssl', 'x509', '-enddate', '-noout', '-in', cert])
        m = re.search(r'notAfter=(.*)', salida)
        if m:
            vence = calendar.timegm(time.strptime(m.group(1).replace('  ', ' ').strip(), '%b %d %H:%M:%S %Y %Z'))
            filas.append({'dominio': d, 'vence': vence, 'dias': (vence - AHORA) // 86400})
    return filas


def respaldos(conf):
    rutas = list(conf.get('respaldos') or [])
    mejor = None
    for r in rutas:
        codigo, salida, _ = cmd(['bash', '-c', f'find {r} -maxdepth 2 -name "*.bak" -printf "%T@\\t%s\\t%p\\n" 2>/dev/null'])
        for linea in salida.splitlines():
            t, tam, p = linea.split('\t', 2)
            if not mejor or float(t) > mejor['ts']:
                mejor = {'ts': int(float(t)), 'tam_mb': round(int(tam) / 1e6, 1), 'archivo': p, 'donde': 'servidor'}
    c = (conf.get('sql') or {}).get('contenedor')
    if c:
        codigo, salida, _ = cmd(['docker', 'exec', c, 'bash', '-c',
                                 'find /var/opt/mssql -maxdepth 3 -name "*.bak" -printf "%T@\\t%s\\t%p\\n" 2>/dev/null'])
        for linea in salida.splitlines():
            t, tam, p = linea.split('\t', 2)
            if not mejor or float(t) > mejor['ts']:
                mejor = {'ts': int(float(t)), 'tam_mb': round(int(tam) / 1e6, 1), 'archivo': p, 'donde': f'contenedor {c}'}
    codigo, salida, _ = cmd(['bash', '-c', 'crontab -l 2>/dev/null; ls /etc/cron.d 2>/dev/null; systemctl list-timers --all --no-pager 2>/dev/null'])
    programado = bool(re.search(r'respaldo|backup', salida, re.I))
    return {'ultimo': mejor, 'programado': programado}


# ---------------------------------------------------------------------------------------------- etiquetas

def pais(con, ip):
    fila = con.execute('SELECT cc, pais FROM geo WHERE ip = ?', (ip,)).fetchone()
    if fila:
        return fila
    cc = nombre = ''
    try:
        if ipaddress.ip_address(ip).is_private:
            cc, nombre = '--', 'red interna'
        else:
            codigo, salida, _ = cmd(['geoiplookup', ip], timeout=5)
            m = re.search(r'Country Edition: ([A-Z0-9]{2}), (.*)', salida)
            if m:
                cc, nombre = m.group(1), m.group(2).strip()
            elif codigo != 0 or 'not found' not in salida:
                return cc, nombre  # sin geoiplookup no se guarda: se vuelve a intentar cuando esté
    except ValueError:
        pass
    con.execute('INSERT OR REPLACE INTO geo (ip, cc, pais) VALUES (?, ?, ?)', (ip, cc, nombre))
    return cc, nombre


NO_PAISES = {'A1', 'A2', 'AP', 'EU', 'O1'}


def pais_corto(con, ip):
    """[código, nombre]: el nombre va solo si el código no es un país (la app lo escribe en español)."""
    cc, nombre = pais(con, ip)
    if re.fullmatch(r'[A-Z]{2}', cc or '') and cc not in NO_PAISES:
        return [cc, '']
    return [cc, nombre]


def etiquetas(conf, permitidos):
    e = {}
    for ip, nota in permitidos:
        e[ip] = 'PC de desarrollo (permitida)' if 'auto' in nota else (nota or 'permitida')
    for ip, nombre in (conf.get('etiquetas_ip') or {}).items():
        e[ip] = nombre
    return e


# ------------------------------------------------------------------------------------------- GitHub Actions

# Los despliegues a dev y QA entran por SSH desde las máquinas de GitHub Actions, cada vez con una IP distinta y de
# cualquier país (son servidores de Azure): sin esto cada despliegue parece un ingreso desde el extranjero. GitHub
# publica esos rangos en api.github.com/meta (clave «actions»); se bajan una vez al día y quedan en disco.
# OJO: son bloques grandes de Azure que GitHub comparte con otros clientes, así que «viene de GitHub» no prueba que
# haya sido un despliegue nuestro. Por eso solo se marcan los ingresos con llave (un escáner nunca llega a entrar,
# y en los ataques el mismo rango lo usan otros) y la app lo dice: hay que cotejar la hora con los runs de Actions.
GITHUB_URL = 'https://api.github.com/meta'
GITHUB_CADA = 86400       # la lista se baja una vez al día
GITHUB_REINTENTO = 3600   # si falla, se reintenta a la hora (no cada minuto)
GITHUB_VIEJA = 3 * 86400  # con una lista más vieja que esto se avisa
GITHUB = None             # RangosIp que carga main(); sin lista no se marca nada


class RangosIp:
    """Rangos de IP (IPv4 e IPv6) ordenados y sin solapes: ``contiene`` busca por bisección."""

    def __init__(self, v4, v6):
        self.v4, self.v6 = v4, v6
        self.inicios4 = [r[0] for r in v4]
        self.inicios6 = [r[0] for r in v6]

    def contiene(self, ip):
        try:
            d = ipaddress.ip_address(ip)
        except ValueError:
            return False
        if d.version == 6 and d.ipv4_mapped is not None:
            d = d.ipv4_mapped
        rangos, inicios = (self.v4, self.inicios4) if d.version == 4 else (self.v6, self.inicios6)
        n = int(d)
        i = bisect.bisect_right(inicios, n) - 1
        return i >= 0 and n <= rangos[i][1]


def unir_rangos(pares):
    """Ordena los [inicio, fin] y junta los que se solapan o se tocan."""
    unidos = []
    for inicio, fin in sorted(pares):
        if unidos and inicio <= unidos[-1][1] + 1:
            unidos[-1][1] = max(unidos[-1][1], fin)
        else:
            unidos.append([inicio, fin])
    return unidos


def bajar_rangos_github():
    pedido = urllib.request.Request(GITHUB_URL, headers={'User-Agent': 'galeria-monitor', 'Accept': 'application/vnd.github+json'})
    with urllib.request.urlopen(pedido, timeout=20) as resp:
        cuerpo = resp.read(8 * 1024 * 1024)
    datos = json.loads(cuerpo.decode('utf-8'))
    crudos = datos.get('actions') if isinstance(datos, dict) else None
    v4, v6 = [], []
    for texto in crudos or []:
        try:
            red = ipaddress.ip_network(texto, strict=False)
        except ValueError:
            continue
        (v4 if red.version == 4 else v6).append([int(red.network_address), int(red.broadcast_address)])
    if len(v4) < 100:  # GitHub publica varios miles: una lista corta es una respuesta rota y no reemplaza a la buena
        raise ValueError(f'la lista de GitHub trae solo {len(v4)} rangos IPv4')
    return {'v4': unir_rangos(v4), 'v6': unir_rangos(v6)}


def cargar_rangos_github():
    """Los rangos de GitHub Actions: los guardados en disco, y una vez al día se vuelven a bajar. RangosIp o None."""
    ruta = os.path.join(DIR, 'github-actions.json')
    guardado = leer_json(ruta)
    if not isinstance(guardado, dict):
        guardado = {}
    if AHORA - guardado.get('descargado', 0) >= GITHUB_CADA and AHORA - guardado.get('intento', 0) >= GITHUB_REINTENTO:
        guardado['intento'] = AHORA
        try:
            guardado.update(bajar_rangos_github())
            guardado['descargado'] = AHORA
            guardado.pop('error', None)
        except Exception as e:  # noqa: BLE001 — sin la lista el monitor anda igual, solo que sin la etiqueta
            guardado['error'] = f'{type(e).__name__}: {str(e)[:120]}'
        escribir(ruta, guardado)
    error = guardado.get('error', 'sin error')
    if not guardado.get('v4'):
        aviso(f'GitHub: no hay lista de IP de Actions, así que no se marcan los despliegues ({error})')
        return None
    if AHORA - guardado.get('descargado', 0) > GITHUB_VIEJA:
        aviso(f'GitHub: la lista de IP de Actions tiene más de {GITHUB_VIEJA // 86400} días ({error})')
    return RangosIp(guardado['v4'], guardado.get('v6') or [])


def origen_ip(ip):
    """«github» si la IP es de una máquina de GitHub Actions según la lista bajada; si no, vacío."""
    return 'github' if ip and GITHUB is not None and GITHUB.contiene(ip) else ''


# ------------------------------------------------------------------------------------------------- salida

VENTANAS = {'24h': 86400, '7d': 7 * 86400, '30d': 30 * 86400}
LARGAS = {'7d': 600, '30d': 1200}  # cada cuántos segundos se recalculan (cambian poco y son las consultas caras)
ATAQUES = ('ssh_fallido', 'ssh_escaneo', 'firewall', 'web', 'app_fallo', 'sql_fallido')
# Los logins SQL fallidos se cuentan con sql_minutos: como eventos solo quedan los de los últimos 3 días.
ATAQUES_SIN_SQL = tuple(t for t in ATAQUES if t != 'sql_fallido')
VACIA = {'kpi': {}, 'top_ips': [], 'usuarios_ssh': [], 'rutas_web': [], 'puertos_atacados': []}


def ventana(con, seg):
    """Cifras, IP, usuarios, rutas y puertos de un período. Lo que cambia de una vuelta a otra sin que cambien
    los eventos (país, etiqueta, si sigue baneada) se agrega en decorar()."""
    q = con.execute
    desde = AHORA - seg
    cuenta = dict(q('SELECT tipo, COUNT(*) FROM eventos WHERE ts >= ? GROUP BY tipo', (desde,)).fetchall())
    kpi = {
        'ssh_intentos': cuenta.get('ssh_fallido', 0), 'ssh_escaneos': cuenta.get('ssh_escaneo', 0),
        'ssh_ingresos': cuenta.get('ssh_ingreso', 0),
        # De esos ingresos, los que vinieron de las máquinas de GitHub Actions (los despliegues).
        'ssh_ingresos_github': sum(n for ip, n in q(
            "SELECT ip, COUNT(*) FROM eventos WHERE tipo = 'ssh_ingreso' AND ip IS NOT NULL AND ts >= ? GROUP BY ip",
            (desde,)) if origen_ip(ip)),
        'baneos': cuenta.get('baneo', 0),
        'firewall': cuenta.get('firewall', 0), 'web': cuenta.get('web', 0),
        'app_ok': cuenta.get('app_ok', 0), 'app_fallo': cuenta.get('app_fallo', 0),
        'app_http': cuenta.get('app_http', 0),
        # El minuto que empezó antes del corte cuenta entero: mejor de más que esconder un intento.
        'sql_fallidos': q('SELECT IFNULL(SUM(n), 0) FROM sql_minutos WHERE minuto > ?', (desde - 60,)).fetchone()[0],
        'ips_atacantes': q(f'''SELECT COUNT(*) FROM (
                                 SELECT ip FROM eventos WHERE ts >= ? AND ip IS NOT NULL AND tipo IN {ATAQUES_SIN_SQL}
                                 UNION SELECT ip FROM sql_minutos WHERE minuto > ?)''', (desde, desde - 60)).fetchone()[0],
        'usuarios_probados': q("SELECT COUNT(DISTINCT usuario) FROM eventos WHERE tipo = 'ssh_fallido' AND ts >= ?",
                               (desde,)).fetchone()[0],
        'calculado': AHORA,
    }
    # IP que más atacan. El SQL se cuenta con sus minutos; sus eventos (3 días) dan la hora exacta de la última vez.
    por_ip = {}
    for ip, n, primera, ultima, ssh, escaneo, fw, web, app in q(f'''
            SELECT ip, SUM(tipo != 'sql_fallido'), MIN(ts), MAX(ts), SUM(tipo = 'ssh_fallido'), SUM(tipo = 'ssh_escaneo'),
                   SUM(tipo = 'firewall'), SUM(tipo = 'web'), SUM(tipo = 'app_fallo')
            FROM eventos WHERE ts >= ? AND ip IS NOT NULL AND tipo IN {ATAQUES} GROUP BY ip''', (desde,)):
        por_ip[ip] = [n, primera, ultima, {'ssh': ssh, 'escaneo': escaneo, 'firewall': fw, 'web': web, 'app': app, 'sql': 0}]
    for ip, n, primera, ultima in q('SELECT ip, SUM(n), MAX(MIN(minuto), ?), MAX(minuto) FROM sql_minutos WHERE minuto > ? GROUP BY ip',
                                    (desde, desde - 60)):
        f = por_ip.setdefault(ip, [0, primera, ultima, {'ssh': 0, 'escaneo': 0, 'firewall': 0, 'web': 0, 'app': 0, 'sql': 0}])
        f[0] += n
        f[1], f[2] = min(f[1], primera), max(f[2], ultima)
        f[3]['sql'] = n
    filas = sorted(por_ip.items(), key=lambda x: -x[1][0])[:30]
    ips = [ip for ip, _ in filas]
    probados, baneos, pts = {}, {}, {}
    if ips:
        marcas = ','.join('?' * len(ips))
        for ip, usuario, n in q(f'''SELECT ip, usuario, COUNT(*) FROM eventos WHERE ts >= ? AND ip IN ({marcas})
                                    AND tipo = 'ssh_fallido' AND usuario IS NOT NULL GROUP BY ip, usuario
                                    ORDER BY COUNT(*) DESC''', (desde, *ips)):
            probados.setdefault(ip, []).append(usuario)
        baneos = dict(q(f"SELECT ip, COUNT(*) FROM eventos WHERE tipo = 'baneo' AND ip IN ({marcas}) GROUP BY ip", ips).fetchall())
        for ip, puerto in q(f"SELECT DISTINCT ip, puerto FROM eventos WHERE ts >= ? AND ip IN ({marcas}) AND tipo = 'firewall'", (desde, *ips)):
            pts.setdefault(ip, []).append(puerto)
    top = [{'ip': ip, 'n': f[0], 'primera': f[1], 'ultima': f[2], 'tipos': f[3], 'usuarios': probados.get(ip, [])[:5],
            'puertos': sorted(pts.get(ip, []))[:8], 'baneos': baneos.get(ip, 0)} for ip, f in filas]
    usuarios = [{'usuario': u, 'n': n, 'ips': i} for u, n, i in q(
        '''SELECT usuario, COUNT(*), COUNT(DISTINCT ip) FROM eventos WHERE tipo = 'ssh_fallido' AND ts >= ?
           AND usuario IS NOT NULL GROUP BY usuario ORDER BY COUNT(*) DESC LIMIT 15''', (desde,))]
    rutas = [{'ruta': r, 'n': n} for r, n in q(
        '''SELECT substr(detalle, 1, instr(detalle || ' →', ' →') - 1), COUNT(*) FROM eventos
           WHERE tipo = 'web' AND ts >= ? GROUP BY 1 ORDER BY 2 DESC LIMIT 15''', (desde,))]
    puertos_v = [{'puerto': p, 'n': n, 'ips': i} for p, n, i in q(
        '''SELECT puerto, COUNT(*), COUNT(DISTINCT ip) FROM eventos WHERE tipo = 'firewall' AND ts >= ?
           GROUP BY puerto ORDER BY 2 DESC''', (desde,))]
    return {'kpi': kpi, 'top_ips': top, 'usuarios_ssh': usuarios, 'rutas_web': rutas, 'puertos_atacados': puertos_v}


def decorar(con, v, extra):
    for f in v['top_ips']:
        f['baneada'] = f['ip'] in extra['baneadas']
        f['pais'] = pais_corto(con, f['ip'])
        f['etiqueta'] = extra['etiquetas'].get(f['ip'], '')
    return v


def por_bloques(con, paso, inicio, fin, desfase=0):
    """Eventos por tipo en bloques de «paso» segundos entre inicio y fin (los días, alineados a la hora local)."""
    datos = {}
    for bloque, tipo, n in con.execute(
            "SELECT (ts + ?) / ?, tipo, COUNT(*) FROM eventos WHERE ts >= ? AND ts < ? AND tipo != 'sql_fallido' GROUP BY 1, 2",
            (desfase, paso, inicio, fin)):
        datos.setdefault(bloque * paso - desfase, {})[tipo] = n
    for bloque, n in con.execute('SELECT (minuto + ?) / ?, SUM(n) FROM sql_minutos WHERE minuto >= ? AND minuto < ? GROUP BY 1',
                                 (desfase, paso, inicio, fin)):
        datos.setdefault(bloque * paso - desfase, {})['sql_fallido'] = n
    return [{'t': t, **datos.get(t, {})} for t in range(inicio, fin, paso)]


def serie_horas(con):
    """48 barras por hora: las horas ya cerradas se guardan; la actual se cuenta en cada vuelta."""
    hora = AHORA // 3600 * 3600
    guardado = cursor_get(con, 'largo:horas')
    if guardado and guardado.get('hora') == hora and AHORA - guardado.get('ts', 0) < 600:
        pasadas = guardado['valor']
    else:
        pasadas = por_bloques(con, 3600, hora - 47 * 3600, hora)
        cursor_set(con, 'largo:horas', {'ts': AHORA, 'hora': hora, 'valor': pasadas})
    return pasadas + por_bloques(con, 3600, hora, hora + 3600)


def serie_dias(con, desfase):
    """30 barras por día (hora local): los días ya cerrados se recalculan cada hora; hoy, en cada vuelta."""
    hoy = (AHORA + desfase) // 86400 * 86400 - desfase
    guardado = cursor_get(con, 'largo:dias')
    if guardado and guardado.get('hoy') == hoy and AHORA - guardado.get('ts', 0) < 3600:
        pasados = guardado['valor']
    else:
        pasados = por_bloques(con, 86400, hoy - 29 * 86400, hoy, desfase)
        cursor_set(con, 'largo:dias', {'ts': AHORA, 'hoy': hoy, 'valor': pasados})
    return pasados + por_bloques(con, 86400, hoy, hoy + 86400, desfase)


def armar(con, conf, extra):
    q = con.execute
    etiq = extra['etiquetas']
    salida = {
        'version': 2, 'servidor': conf['servidor'], 'nombre': conf.get('nombre', conf['servidor']),
        'ip': conf.get('ip'), 'generado': AHORA, 'avisos': AVISOS,
        'sistema': extra['sistema'], 'contenedores': extra['contenedores'] or [], 'puertos': extra['puertos'],
        'certificados': extra['certificados'] or [], 'respaldos': extra['respaldos'], 'actualizaciones': extra['actualizaciones'],
        'firewall': {'activo': extra['sistema'].get('servicios', {}).get('galeria-firewall') == 'active',
                     'descartados': extra['descartados'], 'permitidas': [{'ip': ip, 'nota': nota} for ip, nota in extra['permitidos']]},
        'baneadas_ahora': [{'ip': ip, 'jails': j, 'pais': pais_corto(con, ip)} for ip, j in extra['baneadas'].items()],
    }
    for clave in ('kpi', 'top_ips', 'usuarios_ssh', 'rutas_web', 'puertos_atacados'):
        salida[clave] = {}
    for nombre, seg in VENTANAS.items():
        if nombre in LARGAS:
            v = lento_cada(con, f'largo:{nombre}', LARGAS[nombre], lambda s=seg: ventana(con, s)) or VACIA
        else:
            v = ventana(con, seg)
        decorar(con, v, extra)
        for clave in ('kpi', 'top_ips', 'usuarios_ssh', 'rutas_web', 'puertos_atacados'):
            salida[clave][nombre] = v[clave]

    desfase = -time.timezone if not time.daylight else -time.altzone
    salida['serie_horas'] = serie_horas(con)
    salida['serie_dias'] = serie_dias(con, desfase)

    # Ingresos (SSH aceptado y aplicación) y el detalle de los últimos eventos.
    def fila_evento(f):
        cc, nombre = pais_corto(con, f[2]) if f[2] else ('', '')
        # «github» solo en los ingresos con llave: para entrar hace falta una llave nuestra, mientras que en los
        # ataques el mismo rango de Azure lo usan otros clientes y la etiqueta confundiría.
        origen = origen_ip(f[2]) if f[1] == 'ssh_ingreso' else ''
        return [f[0], f[1], f[2], f[3], f[4], f[5], cc, nombre, etiq.get(f[2] or '', ''), origen]

    salida['ingresos'] = [fila_evento(f) for f in q(
        '''SELECT ts, tipo, ip, usuario, puerto, detalle FROM eventos
           WHERE tipo IN ('ssh_ingreso', 'app_ok') ORDER BY ts DESC LIMIT 80''')]
    salida['app_intentos'] = [fila_evento(f) for f in q(
        '''SELECT ts, tipo, ip, usuario, puerto, detalle FROM eventos
           WHERE tipo IN ('app_ok', 'app_fallo', 'app_http') ORDER BY ts DESC LIMIT 100''')]
    salida['eventos'] = [fila_evento(f) for f in q(
        '''SELECT ts, tipo, ip, usuario, puerto, detalle FROM eventos
           WHERE tipo != 'app_http' ORDER BY ts DESC, id DESC LIMIT 300''')]
    salida['baneos'] = [fila_evento(f) for f in q(
        '''SELECT ts, tipo, ip, usuario, puerto, detalle FROM eventos
           WHERE tipo IN ('baneo', 'desbaneo') ORDER BY ts DESC LIMIT 60''')]

    # SQL Server: historia por día desde el comienzo del registro y quién está conectado.
    total, desde_dia, hasta_dia = q('SELECT IFNULL(SUM(n), 0), MIN(dia), MAX(dia) FROM sql_dias').fetchone()
    salida['sql'] = {
        'total': total, 'desde': desde_dia, 'ultimo_dia': hasta_dia,
        'ultimo': q("SELECT MAX(ts) FROM eventos WHERE tipo = 'sql_fallido'").fetchone()[0],
        'dias': [{'dia': d, 'n': n} for d, n in q('SELECT dia, n FROM sql_dias ORDER BY dia')],
        'top_ips': [{'ip': ip, 'n': n, 'pais': pais_corto(con, ip), 'etiqueta': etiq.get(ip, '')}
                    for ip, n in q('SELECT ip, n FROM sql_ips ORDER BY n DESC LIMIT 15')],
        'usuarios': [{'usuario': u, 'n': n} for u, n in q('SELECT usuario, n FROM sql_usuarios ORDER BY n DESC LIMIT 10')],
        'conexiones': extra['conexiones_sql'],
    }
    salida['trafico'] = [{'t': h, 'host': host, 'total': t, 's2': a, 's3': b, 's4': c, 's5': d} for h, host, t, a, b, c, d in q(
        'SELECT hora, host, total, s2, s3, s4, s5 FROM trafico WHERE hora >= ? ORDER BY hora', (AHORA - 48 * 3600,))]
    return salida


# ---------------------------------------------------------------------------------------------- publicación

def escribir(ruta, datos):
    tmp = ruta + '.tmp'
    with open(tmp, 'w', encoding='utf-8') as f:
        json.dump(datos, f, ensure_ascii=False, separators=(',', ':'))
    os.chmod(tmp, 0o644)
    os.replace(tmp, ruta)


def leer_json(ruta):
    try:
        with open(ruta, encoding='utf-8') as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def limpiar_publico(conservar):
    """Borra los JSON que ya no se usan (por ejemplo dev.json y qa.json en dev, de antes de todo.json)."""
    for nombre in os.listdir(PUB):
        if nombre not in conservar and (nombre.endswith('.json') or nombre.endswith('.tmp')):
            try:
                os.remove(os.path.join(PUB, nombre))
            except OSError:
                pass


def proximo(conf):
    """Cuándo estará el próximo JSON: el siguiente segundo fijo del temporizador más lo que tardó esta vuelta."""
    segundo = int(conf.get('segundo', 0)) % 60
    siguiente = int(INICIO) // 60 * 60 + segundo
    while siguiente <= INICIO + 1:
        siguiente += 60
    return siguiente + max(1, math.ceil(time.time() - INICIO))


def traer_remotos(remotos):
    """Los JSON de los otros servidores por HTTPS. En QA, nginx solo los entrega a la IP de dev y con la clave."""
    traidos = {}
    try:
        with open(SECRETO, encoding='utf-8') as f:
            secreto = f.read().strip()
    except OSError:
        aviso('Falta /etc/galeria-monitor.secreto: no se pueden traer los datos de los otros servidores.')
        return traidos
    for r in remotos:
        try:
            pedido = urllib.request.Request(r['url'], headers={
                'X-Galeria-Monitor': secreto, 'Accept-Encoding': 'gzip', 'User-Agent': 'galeria-monitor'})
            with urllib.request.urlopen(pedido, timeout=15) as resp:
                cuerpo = resp.read(16 * 1024 * 1024)
                if resp.headers.get('Content-Encoding') == 'gzip':
                    cuerpo = gzip.decompress(cuerpo)
            datos = json.loads(cuerpo.decode('utf-8'))
            if not isinstance(datos, dict) or datos.get('servidor') != r['servidor']:
                raise ValueError('respuesta inesperada')
            traidos[r['servidor']] = datos
        except Exception as e:  # noqa: BLE001
            aviso(f"No se pudo traer {r['servidor']}: {type(e).__name__}: {str(e)[:150]}")
    return traidos


def publicar(conf, datos):
    """QA deja su JSON para que dev lo traiga; dev escribe todo.json con los dos (la app pide uno solo)."""
    remotos = conf.get('remotos') or []
    if not remotos:
        nombre = f"{conf['servidor']}.json"
        datos.update({'escrito': int(time.time()), 'cada': CADA, 'proximo': proximo(conf)})
        escribir(os.path.join(PUB, nombre), datos)
        limpiar_publico({nombre})
        return
    servidores = {conf['servidor']: datos}
    traidos = traer_remotos(remotos)
    anterior = None
    for r in remotos:
        sid = r['servidor']
        if sid in traidos:
            servidores[sid] = traidos[sid]
            continue
        # Si no respondió, queda lo último que se trajo (la app muestra que está atrasado).
        if anterior is None:
            anterior = leer_json(os.path.join(PUB, 'todo.json')) or {}
        if sid in (anterior.get('servidores') or {}):
            servidores[sid] = anterior['servidores'][sid]
    escribir(os.path.join(PUB, 'todo.json'), {'version': 2, 'escrito': int(time.time()), 'cada': CADA,
                                              'proximo': proximo(conf), 'servidores': servidores})
    limpiar_publico({'todo.json'})


def main():
    global GITHUB
    candado = open(CANDADO, 'w')
    try:
        fcntl.flock(candado, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return  # otra vuelta sigue corriendo (por ejemplo, la que relee la historia del SQL)
    with open(CONF, encoding='utf-8') as f:
        conf = json.load(f)
    con = abrir_db()
    resultado = {}
    pasos = [
        ('ssh', lambda: leer_ssh(con, huellas_llaves(con))),
        ('fail2ban', lambda: leer_fail2ban(con)),
        ('firewall', lambda: leer_firewall(con)),
        ('web', lambda: leer_web(con, set(conf.get('dominios') or []))),
        ('sql', lambda: leer_sql(con, conf)),
        ('app', lambda: leer_app(con, conf)),
    ]
    for nombre, paso in pasos:
        try:
            resultado[nombre] = paso()
            con.commit()
        except Exception as e:  # noqa: BLE001
            con.rollback()
            aviso(f'{nombre}: {type(e).__name__}: {e}')
    con.execute('DELETE FROM eventos WHERE ts < ?', (AHORA - RETENCION,))
    con.execute('DELETE FROM trafico WHERE hora < ?', (AHORA - RETENCION,))
    con.execute('DELETE FROM sql_minutos WHERE minuto < ?', (AHORA - RETENCION - 86400,))
    con.commit()
    mantenimiento(con)

    extra = {}
    extra['permitidos'] = leer_lista('/etc/galeria-firewall/permitidos')
    cerrados = leer_lista('/etc/galeria-firewall/puertos-cerrados')
    extra['descartados'] = contadores_firewall()
    extra['etiquetas'] = etiquetas(conf, extra['permitidos'])
    extra['sistema'] = sistema(con)
    extra['contenedores'] = lento_cada(con, 'lento:contenedores', 300, contenedores)
    extra['puertos'] = puertos(cerrados, extra['descartados'], lento_cada(con, 'lento:escuchando', 300, escuchando) or [])
    extra['baneadas'] = baneadas_ahora(con, resultado.get('fail2ban') or 0)
    extra['conexiones_sql'] = lento_cada(con, 'lento:conexiones', 300, lambda: conexiones_sql(conf))
    extra['actualizaciones'] = actualizaciones_si_cambio(con)
    extra['certificados'] = lento_cada(con, 'lento:certificados', 6 * 3600, certificados)
    extra['respaldos'] = lento_cada(con, 'lento:respaldos', 3600, lambda: respaldos(conf))
    try:
        GITHUB = cargar_rangos_github()
    except Exception as e:  # noqa: BLE001 — la etiqueta de GitHub nunca debe parar la vuelta
        aviso(f'GitHub: {type(e).__name__}: {e}')
    datos = armar(con, conf, extra)
    con.commit()
    con.close()
    publicar(conf, datos)


if __name__ == '__main__':
    main()
    # En el journal solo lo que hay que mirar: «<4>» es aviso y «<5>» nota (el servicio descarta lo demás).
    duracion = time.time() - INICIO
    if AVISOS:
        print('<4>monitor: ' + ' | '.join(AVISOS)[:900], file=sys.stderr, flush=True)
    elif duracion > 30:
        print(f'<5>monitor: la vuelta tardó {duracion:.0f} s', file=sys.stderr, flush=True)
    sys.exit(0)
