#!/usr/bin/env python3
"""Galería · restricción por país (12/10/2026).

A SSH (22) y a la web (80 y 443) solo entran las IP de Perú, las de GitHub Actions (solo SSH: por ahí despliegan),
las de /etc/galeria-firewall/permitidos y las de /etc/galeria-firewall/geo/excepciones (el otro servidor, el equipo).
Todo lo demás se descarta en iptables antes de llegar a sshd o a nginx: no gasta RAM ni deja registros que
fail2ban tenga que leer.

Va instalado como /usr/local/sbin/galeria-geo. Sin ipset ni nftables (no están instalados): son dos cadenas de iptables
(GALERIA-GEO-SSH y GALERIA-GEO-WEB) que se cargan de una sola vez y de forma atómica con iptables-restore.

  galeria-geo estado                       modo, listas y lo descartado
  galeria-geo probar <ip>                  dice si esa IP entraría por SSH y por la web
  galeria-geo aplicar [--observar] [--reversa MIN] [--forzar]
                                           carga las reglas. --observar solo anota (GALERIA-OBSERVA), no descarta.
                                           --reversa 10: si en 10 minutos no se confirma, se quitan solas.
  galeria-geo confirmar                    la deja permanente (se vuelve a cargar al arrancar) y cancela la reversa
  galeria-geo quitar [--definitivo]        saca las reglas (--definitivo: también la marca de arranque)
  galeria-geo actualizar [--peru] [--local]
                                           baja la lista de GitHub (--peru: también la de Perú, de LACNIC; --local: GitHub del
                                           archivo que ya baja el monitor, sin ir a la red) y recarga las reglas si están activas
                                           (--auto: lo que corre el temporizador diario; Perú solo si existe geo/peru-automatico)
  galeria-geo peru-desde-lacnic <archivo> [--salida RUTA]
                                           convierte un delegated-lacnic-latest ya descargado en la lista de Perú
  galeria-geo sincronizar                  regenera la lista «ignoreip» de fail2ban y recarga las reglas si están activas
  galeria-geo acme abrir|cerrar            abre el 80 por unos minutos para renovar certificados (lo llama certbot)
"""
import argparse
import datetime
import ipaddress
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import urllib.request

DIR = '/etc/galeria-firewall'
GEO = DIR + '/geo'
PERMITIDOS = DIR + '/permitidos'
EXCEPCIONES = GEO + '/excepciones'
LISTA_PE = GEO + '/peru-ipv4.txt'
LISTA_GH = GEO + '/github-ipv4.txt'
ACTIVO = GEO + '/activo'  # una palabra: «aplicar» u «observar»; lo que se vuelve a cargar al arrancar
IGNOREIP = '/etc/fail2ban/jail.d/20-galeria-ignoreip.local'
PROGRAMA = '/usr/local/sbin/galeria-geo'
UNIDAD_REVERSA = 'galeria-geo-reversa'
UNIDAD_ACME = 'galeria-geo-acme'
CADENA_SSH = 'GALERIA-GEO-SSH'
CADENA_WEB = 'GALERIA-GEO-WEB'
PUERTOS_SSH = [22]
PUERTOS_WEB = [80, 443]
MONITOR_GITHUB = '/var/lib/galeria-monitor/github-actions.json'  # la baja a diario el monitor de seguridad
LACNIC_URL = 'https://ftp.lacnic.net/pub/stats/lacnic/delegated-lacnic-latest'
GITHUB_META = 'https://api.github.com/meta'
# Topes de cordura: una lista fuera de estos rangos es un error de descarga o de formato, no la realidad.
MIN_PE, MAX_PE = 150, 6000
MIN_GH, MAX_GH = 300, 12000


# ------------------------------------------------------------------------------------------------ listas

def leer_redes(texto):
    """Una IP o un CIDR por línea; «#» abre un comentario. Se ignora lo que no sea IPv4 válido."""
    redes = []
    for linea in texto.splitlines():
        linea = linea.split('#', 1)[0].strip()
        if not linea:
            continue
        try:
            red = ipaddress.ip_network(linea.split()[0], strict=False)
        except ValueError:
            continue
        if red.version == 4:
            redes.append(red)
    return redes


def colapsar(redes):
    return sorted(ipaddress.collapse_addresses(redes))


def redes_de_lacnic(texto, pais='PE'):
    """El delegated-lacnic-latest: «registro|CC|ipv4|inicio|cantidad|fecha|estado». La cantidad son direcciones
    (no siempre potencia de 2), así que cada tramo se parte en bloques CIDR."""
    redes = []
    for linea in texto.splitlines():
        if not linea or linea[0] == '#':
            continue
        c = linea.split('|')
        if len(c) < 7 or c[2] != 'ipv4' or c[1] != pais or c[6] not in ('allocated', 'assigned'):
            continue
        try:
            ini = ipaddress.IPv4Address(c[3])
            n = int(c[4])
            fin = ipaddress.IPv4Address(int(ini) + n - 1)
        except (ValueError, ipaddress.AddressValueError):
            continue
        if n <= 0:
            continue
        redes.extend(ipaddress.summarize_address_range(ini, fin))
    return colapsar(redes)


def redes_de_github(texto):
    """api.github.com/meta, clave «actions» (las máquinas que corren los workflows): solo IPv4."""
    meta = json.loads(texto)
    return colapsar([ipaddress.ip_network(x) for x in meta.get('actions', []) if ':' not in x])


def verificar_lista(nombre, redes, minimo, maximo, prefijo_minimo=8):
    """Devuelve los problemas de una lista (vacío si está bien)."""
    problemas = []
    if not minimo <= len(redes) <= maximo:
        problemas.append('%s: %d bloques, se esperaban entre %d y %d' % (nombre, len(redes), minimo, maximo))
    anchas = [str(r) for r in redes if r.prefixlen < prefijo_minimo]
    if anchas:
        problemas.append('%s: bloques demasiado anchos (%s)' % (nombre, ', '.join(anchas[:3])))
    return problemas


def escribir_lista(ruta, redes, cabecera):
    os.makedirs(os.path.dirname(ruta), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(ruta), prefix='.nueva-')
    with os.fdopen(fd, 'w', encoding='utf-8', newline='\n') as f:
        f.write(''.join('# %s\n' % l for l in cabecera))
        f.write(''.join('%s\n' % r for r in redes))
    os.chmod(tmp, 0o644)
    if os.path.exists(ruta):
        shutil.copy2(ruta, ruta + '.anterior')
    os.replace(tmp, ruta)  # la lista viva nunca queda a medias ni ausente


def leer(ruta):
    try:
        with open(ruta, encoding='utf-8', errors='replace') as f:
            return f.read()
    except OSError:
        return ''


def listas():
    return {
        'pe': leer_redes(leer(LISTA_PE)),
        'gh': leer_redes(leer(LISTA_GH)),
        'ex': leer_redes(leer(PERMITIDOS)) + leer_redes(leer(EXCEPCIONES)),
    }


def permitida(ip, ls, puerto_ssh):
    """¿Entraría esa IP? Devuelve (sí/no, por qué lista)."""
    try:
        dir_ip = ipaddress.ip_address(ip)
    except ValueError:
        return False, 'IP no válida'
    if dir_ip.version != 4:
        return False, 'IPv6 (no se filtra aquí)'
    for nombre, clave in (('permitidos / excepciones', 'ex'), ('Perú', 'pe')) + ((('GitHub Actions', 'gh'),) if puerto_ssh else ()):
        if any(dir_ip in r for r in ls[clave]):
            return True, nombre
    return False, 'ninguna lista'


# ------------------------------------------------------------------------------------------------ reglas

def reglas_cadena(cadena, puertos, permitir_listas, observar):
    """Reglas de una cadena: lo permitido sale con RETURN (sigue a las reglas de fail2ban y a sshd/nginx); el resto se anota
    como máximo una vez por hora por IP (con el prefijo que lee el monitor de seguridad) y se descarta."""
    prefijo = 'GALERIA-OBSERVA' if observar else 'GALERIA-BLOQUEO'
    out = []
    for redes in permitir_listas:
        out.extend('-A %s -s %s -j RETURN' % (cadena, r) for r in redes)
    for p in puertos:
        out.append(
            '-A %s -p tcp --dport %d -m hashlimit --hashlimit-upto 1/hour --hashlimit-burst 1 --hashlimit-mode srcip '
            '--hashlimit-name galgeo%d --hashlimit-htable-expire 3600000 -m limit --limit 60/min --limit-burst 60 '
            '-j LOG --log-prefix "%s P=%d " --log-level 4' % (cadena, p, p, prefijo, p))
    out.append('-A %s -j %s' % (cadena, 'RETURN' if observar else 'DROP'))
    return out


def texto_restore(ls, observar):
    """Entrada de iptables-restore --noflush: declara las dos cadenas (si ya existen se vacían y se vuelven a llenar, todo
    en un solo cambio) y no toca ninguna otra regla (Docker, fail2ban, GALERIA-CERRADOS)."""
    ex = ls['ex']
    L = ['*filter', ':%s - [0:0]' % CADENA_SSH, ':%s - [0:0]' % CADENA_WEB]
    L += reglas_cadena(CADENA_SSH, PUERTOS_SSH, [ex, ls['pe'], ls['gh']], observar)
    L += reglas_cadena(CADENA_WEB, PUERTOS_WEB, [ex, ls['pe']], observar)
    L.append('COMMIT')
    return '\n'.join(L) + '\n'


# ------------------------------------------------------------------------------------------------ sistema

def run(cmd, entrada=None, check=False):
    r = subprocess.run(cmd, input=entrada, stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
    if check and r.returncode != 0:
        raise SystemExit('falló «%s»: %s' % (' '.join(cmd), (r.stderr or r.stdout).strip()))
    return r


def interfaz_publica():
    salida = run(['ip', '-o', '-4', 'route', 'show', 'to', 'default']).stdout
    m = re.search(r'dev (\S+)', salida)
    if not m:
        raise SystemExit('no se encontró la interfaz pública (ip route show to default)')
    return m.group(1)


def enganches(ext):
    return [
        (CADENA_SSH, ['-i', ext, '-p', 'tcp', '--dport', '22', '-m', 'conntrack', '--ctstate', 'NEW', '-j', CADENA_SSH]),
        (CADENA_WEB, ['-i', ext, '-p', 'tcp', '-m', 'multiport', '--dports', '80,443', '-m', 'conntrack', '--ctstate', 'NEW', '-j', CADENA_WEB]),
    ]


def quitar_enganches():
    reglas = [l for l in run(['iptables', '-w', '-S', 'INPUT']).stdout.splitlines() if re.search(r'-j GALERIA-GEO-(SSH|WEB)$', l)]
    for l in reglas:
        run(['iptables', '-w', '-D', 'INPUT'] + shlex.split(l)[2:])


def cargar(ls, observar):
    texto = texto_restore(ls, observar)
    run(['iptables-restore', '--test', '--noflush', '-w', '10'], entrada=texto, check=True)  # primero solo se valida
    r = run(['iptables-restore', '--noflush', '-w', '10'], entrada=texto)
    if r.returncode != 0:
        # Un iptables que no vacía una cadena ya declarada: se quitan las reglas de país y se cargan de nuevo (por un instante
        # no hay filtro, que es lo mismo que antes de aplicarlas).
        quitar_reglas()
        run(['iptables-restore', '--noflush', '-w', '10'], entrada=texto, check=True)
    ext = interfaz_publica()
    for cadena, regla in enganches(ext):
        if run(['iptables', '-w', '-C', 'INPUT'] + regla).returncode != 0:
            run(['iptables', '-w', '-I', 'INPUT', '1'] + regla, check=True)


def quitar_reglas():
    quitar_enganches()
    for cadena in (CADENA_SSH, CADENA_WEB):
        run(['iptables', '-w', '-F', cadena])
        run(['iptables', '-w', '-X', cadena])


def programar(unidad, minutos, argumentos):
    run(['systemctl', 'stop', unidad + '.timer', unidad + '.service'])
    run(['systemd-run', '--unit=' + unidad, '--on-active=%dmin' % minutos, '--description=Galería: ' + unidad, PROGRAMA] + argumentos, check=True)


def cancelar(unidad):
    # Solo el temporizador: si esto lo llama el propio servicio de la unidad (la reversa o el cierre del 80), detener el
    # servicio sería matarse a mitad de camino.
    run(['systemctl', 'stop', unidad + '.timer'])


def problemas_de_listas(ls):
    return verificar_lista('lista de Perú', ls['pe'], MIN_PE, MAX_PE, 10) + verificar_lista('lista de GitHub', ls['gh'], MIN_GH, MAX_GH, 8)


# ------------------------------------------------------------------------------------------------ órdenes

def cmd_aplicar(a):
    ls = listas()
    problemas = problemas_de_listas(ls)
    if problemas and not a.forzar:
        raise SystemExit('No se aplica: ' + '; '.join(problemas) + '. Cargue las listas (actualizar --peru) o use --forzar.')
    cliente = os.environ.get('SSH_CONNECTION', '').split(' ')[0]
    if cliente and not a.observar and not a.forzar:
        ok, _ = permitida(cliente, ls, True)
        if not ok:
            raise SystemExit('No se aplica: la IP desde la que está conectado (%s) no pasaría el filtro y se quedaría afuera. '
                             'Agréguela en %s o use --observar.' % (cliente, EXCEPCIONES))
    cargar(ls, a.observar)
    print('Restricción por país %s: SSH %d bloques (Perú %d, GitHub %d, excepciones %d), web %d bloques.' % (
        'EN OBSERVACIÓN (solo anota, no descarta)' if a.observar else 'APLICADA',
        len(ls['ex']) + len(ls['pe']) + len(ls['gh']), len(ls['pe']), len(ls['gh']), len(ls['ex']), len(ls['ex']) + len(ls['pe'])))
    if a.reversa:
        programar(UNIDAD_REVERSA, a.reversa, ['quitar'])
        print('Reversa programada: en %d minutos se quita sola. Pruebe una conexión NUEVA y luego: galeria-geo confirmar' % a.reversa)
    else:
        print('Sin reversa. Para dejarla permanente al arrancar: galeria-geo confirmar')
    open('/run/galeria-geo.modo', 'w').write('observar' if a.observar else 'aplicar')


def cmd_confirmar(a):
    modo = leer('/run/galeria-geo.modo').strip() or 'aplicar'
    if run(['iptables', '-w', '-S', 'INPUT']).stdout.count('-j GALERIA-GEO-') < 2:
        raise SystemExit('No hay reglas cargadas: primero «galeria-geo aplicar».')
    os.makedirs(GEO, exist_ok=True)
    open(ACTIVO, 'w').write(modo + '\n')
    cancelar(UNIDAD_REVERSA)
    print('Confirmada (%s): queda permanente y se vuelve a cargar al arrancar. Reversa cancelada.' % modo)


def cmd_quitar(a):
    quitar_reglas()
    cancelar(UNIDAD_REVERSA)
    if a.definitivo and os.path.exists(ACTIVO):
        os.remove(ACTIVO)
    print('Reglas de país quitadas%s.' % (' y marca de arranque borrada' if a.definitivo else ' (al arrancar se vuelven a cargar si estaban confirmadas)'))


def contador(cadena):
    """Paquetes de las dos últimas reglas de la cadena (el LOG por puerto y el cierre)."""
    filas = [l.split() for l in run(['iptables', '-w', '-L', cadena, '-n', '-v', '-x']).stdout.splitlines()[2:] if l.strip()]
    return [int(f[0]) for f in filas[-3:]] if filas else []


def cmd_estado(a):
    ls = listas()
    ext = interfaz_publica()
    hooks = run(['iptables', '-w', '-S', 'INPUT']).stdout.count('-j GALERIA-GEO-')
    modo = leer(ACTIVO).strip()
    cargadas = hooks == 2
    print('Restricción por país (Perú + GitHub) · interfaz %s' % ext)
    print('  reglas cargadas ahora: %s · al arrancar: %s' % (
        'sí' if cargadas else 'NO', {'aplicar': 'se aplica', 'observar': 'se observa'}.get(modo, 'no se carga (sin confirmar)')))

    def edad(ruta):
        try:
            d = (datetime.datetime.now() - datetime.datetime.fromtimestamp(os.path.getmtime(ruta))).days
            return 'hace %d días' % d
        except OSError:
            return 'no existe'
    print('  Perú: %d bloques (%s) · GitHub: %d bloques (%s) · permitidos+excepciones: %d' % (
        len(ls['pe']), edad(LISTA_PE), len(ls['gh']), edad(LISTA_GH), len(ls['ex'])))
    for p in problemas_de_listas(ls):
        print('  AVISO:', p)
    if cargadas:
        for cadena in (CADENA_SSH, CADENA_WEB):
            print('  %s: %d reglas · paquetes en las últimas reglas (LOG…, cierre): %s' % (
                cadena, len(run(['iptables', '-w', '-S', cadena]).stdout.splitlines()) - 1, contador(cadena)))
        j = run(['journalctl', '-k', '--since', '24 hours ago', '--no-pager', '-o', 'cat']).stdout
        for etiqueta, pat in (('descartes anotados (24 h)', r'GALERIA-BLOQUEO P=(22|80|443) '), ('que se habrían descartado (24 h)', r'GALERIA-OBSERVA P=(22|80|443) ')):
            cuenta = {}
            for p in re.findall(pat, j):
                cuenta[p] = cuenta.get(p, 0) + 1
            print('  %s: %s' % (etiqueta, cuenta or 'ninguno'))


def cmd_probar(a):
    ls = listas()
    for ip in a.ip:
        ssh, por_ssh = permitida(ip, ls, True)
        web, por_web = permitida(ip, ls, False)
        print('%s · SSH: %s (%s) · web: %s (%s)' % (ip, 'entra' if ssh else 'NO entra', por_ssh, 'entra' if web else 'NO entra', por_web))


def descargar(url, tope):
    req = urllib.request.Request(url, headers={'User-Agent': 'galeria-geo/1.0', 'Accept': '*/*'})
    with urllib.request.urlopen(req, timeout=60) as r:
        datos = r.read(tope + 1)
    if len(datos) > tope:
        raise SystemExit('la descarga de %s pasa de %d MB: se descarta' % (url, tope // 1048576))
    return datos.decode('utf-8', 'replace')


def redes_de_monitor(texto):
    """El github-actions.json que ya baja a diario el monitor de seguridad: «v4» son rangos [inicio, fin] como enteros."""
    d = json.loads(texto)
    redes = []
    for ini, fin in d.get('v4', []):
        redes.extend(ipaddress.summarize_address_range(ipaddress.IPv4Address(int(ini)), ipaddress.IPv4Address(int(fin))))
    return colapsar(redes)


def edad_dias(ruta):
    try:
        return (datetime.datetime.now() - datetime.datetime.fromtimestamp(os.path.getmtime(ruta))).days
    except OSError:
        return 10 ** 6


def cmd_actualizar(a):
    hoy = datetime.date.today().isoformat()
    cambios = []
    try:
        if a.local:
            redes = redes_de_monitor(open(MONITOR_GITHUB, encoding='utf-8').read())
            origen = 'el archivo del monitor de seguridad (%s)' % MONITOR_GITHUB
        else:
            redes = redes_de_github(descargar(GITHUB_META, 8 * 1048576))
            origen = GITHUB_META
        problemas = verificar_lista('GitHub', redes, MIN_GH, MAX_GH, 8)
        if problemas:
            print('GitHub: no se actualiza (%s); queda la lista anterior.' % '; '.join(problemas))
        else:
            escribir_lista(LISTA_GH, redes, ['Máquinas de GitHub Actions (IPv4), de %s' % origen, 'Actualizada el %s por galeria-geo' % hoy])
            cambios.append('GitHub %d bloques' % len(redes))
    except Exception as e:  # sin red o GitHub caído: se sigue con la lista anterior
        print('GitHub: no se pudo bajar (%s); queda la lista anterior.' % e)
    if a.peru or (a.auto and os.path.exists(GEO + '/peru-automatico') and edad_dias(LISTA_PE) >= 30):
        try:
            redes = redes_de_lacnic(descargar(LACNIC_URL, 40 * 1048576))
            problemas = verificar_lista('Perú', redes, MIN_PE, MAX_PE, 10)
            if problemas:
                print('Perú: no se actualiza (%s); queda la lista anterior.' % '; '.join(problemas))
            else:
                escribir_lista(LISTA_PE, redes, ['Bloques IPv4 asignados a Perú (LACNIC, %s)' % LACNIC_URL, 'Bajada el %s por galeria-geo' % hoy])
                cambios.append('Perú %d bloques' % len(redes))
        except Exception as e:
            print('Perú: no se pudo bajar (%s); queda la lista anterior.' % e)
    print('Listas actualizadas: %s' % (', '.join(cambios) or 'ninguna'))
    if cambios and leer(ACTIVO).strip():
        recargar()


def recargar():
    modo = leer(ACTIVO).strip()
    if modo in ('aplicar', 'observar'):
        ls = listas()
        problemas = problemas_de_listas(ls)
        if problemas:
            print('No se recargan las reglas: ' + '; '.join(problemas))
            return
        cargar(ls, modo == 'observar')
        print('Reglas recargadas (%s).' % modo)


def cmd_peru_desde_lacnic(a):
    redes = redes_de_lacnic(open(a.archivo, encoding='utf-8', errors='replace').read())
    problemas = verificar_lista('Perú', redes, MIN_PE, MAX_PE, 10)
    if problemas:
        raise SystemExit('No se escribe: ' + '; '.join(problemas))
    total = sum(r.num_addresses for r in redes)
    cabecera = ['Bloques IPv4 asignados a Perú (LACNIC, delegated-lacnic-latest)', 'Convertida el %s: %d bloques, %d direcciones' % (datetime.date.today().isoformat(), len(redes), total)]
    salida = a.salida or LISTA_PE
    escribir_lista(salida, redes, cabecera)
    print('%s: %d bloques CIDR, %d direcciones (%.1f millones)' % (salida, len(redes), total, total / 1e6))


def cmd_sincronizar(a):
    """Mantiene el «ignoreip» de fail2ban igual a permitidos + excepciones y recarga las reglas de país si están activas."""
    ls = listas()
    ips = ['127.0.0.1/8', '::1'] + [str(r) if r.prefixlen < 32 else str(r.network_address) for r in ls['ex']]
    nuevo = '# Generado por galeria-geo sincronizar: permitidos + geo/excepciones. No editar a mano.\n[DEFAULT]\nignoreip = %s\n' % ' '.join(dict.fromkeys(ips))
    if leer(IGNOREIP) != nuevo and os.path.isdir(os.path.dirname(IGNOREIP)):
        open(IGNOREIP, 'w').write(nuevo)
        run(['fail2ban-client', 'reload'])
        print('ignoreip de fail2ban actualizado (%d direcciones).' % len(ips))
    recargar()


def cmd_arranque(a):
    modo = leer(ACTIVO).strip()
    if modo not in ('aplicar', 'observar'):
        print('Restricción por país sin confirmar: no se carga al arrancar.')
        return
    recargar()


def cmd_acme(a):
    regla = ['-p', 'tcp', '--dport', '80', '-j', 'ACCEPT']
    if a.accion == 'abrir':
        if run(['iptables', '-w', '-C', 'INPUT'] + regla).returncode != 0:
            run(['iptables', '-w', '-I', 'INPUT', '1'] + regla, check=True)
        programar(UNIDAD_ACME, 5, ['acme', 'cerrar'])
        print('Puerto 80 abierto a todos por 5 minutos (renovación de certificados).')
    else:
        while run(['iptables', '-w', '-D', 'INPUT'] + regla).returncode == 0:
            pass
        cancelar(UNIDAD_ACME)
        print('Puerto 80 de nuevo solo para lo permitido.')


def main(argv=None):
    p = argparse.ArgumentParser(prog='galeria-geo', description=__doc__.split('\n')[0])
    s = p.add_subparsers(dest='orden', required=True)
    x = s.add_parser('aplicar'); x.add_argument('--observar', action='store_true'); x.add_argument('--reversa', type=int, default=0); x.add_argument('--forzar', action='store_true'); x.set_defaults(f=cmd_aplicar)
    s.add_parser('confirmar').set_defaults(f=cmd_confirmar)
    x = s.add_parser('quitar'); x.add_argument('--definitivo', action='store_true'); x.set_defaults(f=cmd_quitar)
    s.add_parser('estado').set_defaults(f=cmd_estado)
    x = s.add_parser('probar'); x.add_argument('ip', nargs='+'); x.set_defaults(f=cmd_probar)
    x = s.add_parser('actualizar'); x.add_argument('--peru', action='store_true'); x.add_argument('--auto', action='store_true'); x.add_argument('--local', action='store_true', help='GitHub desde el archivo del monitor, sin ir a la red'); x.set_defaults(f=cmd_actualizar)
    x = s.add_parser('peru-desde-lacnic'); x.add_argument('archivo'); x.add_argument('--salida'); x.set_defaults(f=cmd_peru_desde_lacnic)
    s.add_parser('sincronizar').set_defaults(f=cmd_sincronizar)
    s.add_parser('arranque').set_defaults(f=cmd_arranque)
    x = s.add_parser('acme'); x.add_argument('accion', choices=['abrir', 'cerrar']); x.set_defaults(f=cmd_acme)
    a = p.parse_args(argv)
    a.f(a)


if __name__ == '__main__':
    main()
