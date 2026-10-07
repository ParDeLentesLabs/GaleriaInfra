# -*- coding: utf-8 -*-
"""Pruebas de la marca «GitHub Actions» del monitor (recolector.py).

No tocan nada del servidor: usan una carpeta temporal, una base nueva y una lista de rangos de mentira (con --red
también la de verdad, la de api.github.com/meta). Sirven en la PC y en los servidores (Python 3.8 o más nuevo):

    python prueba_github.py [--red]
    RECOLECTOR=/ruta/recolector.py python3 prueba_github.py     # para probar otra copia del recolector
"""
import importlib.util
import ipaddress
import json
import os
import pathlib
import shutil
import sys
import tempfile
import types

if sys.platform == 'win32':  # el recolector corre en Linux (usa fcntl); para estas pruebas basta un sustituto
    sys.modules.setdefault('fcntl', types.ModuleType('fcntl'))
if hasattr(sys.stdout, 'reconfigure'):
    sys.stdout.reconfigure(encoding='utf-8')

AQUI = os.path.dirname(os.path.abspath(__file__))
RECOLECTOR = os.environ.get('RECOLECTOR') or os.path.join(AQUI, '..', 'recolector.py')
CON_RED = '--red' in sys.argv
FALLAS = []
TEMPORALES = []


def comprobar(condicion, texto):
    print(('OK    ' if condicion else 'FALLA ') + texto)
    if not condicion:
        FALLAS.append(texto)


def entero(ip):
    return int(ipaddress.ip_address(ip))


def cargar():
    """Una copia nueva del recolector (sus variables globales vuelven a empezar) apuntando a una carpeta temporal."""
    spec = importlib.util.spec_from_file_location('recolector_prueba', RECOLECTOR)
    rec = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(rec)
    tmp = tempfile.mkdtemp(prefix='monitor-prueba-')
    TEMPORALES.append(tmp)
    rec.DIR = tmp
    rec.DB = os.path.join(tmp, 'eventos.sqlite3')
    rec.PUB = os.path.join(tmp, 'publico')
    rec.CANDADO = os.path.join(tmp, 'candado')
    return rec


def lista_de_mentira(cuantos=150, extra=()):
    """Una respuesta como la de api.github.com/meta: «cuantos» bloques 20.N.0.0/17 (separados entre sí), tres IPv6 y lo que se agregue."""
    actions = [f'20.{i}.0.0/17' for i in range(cuantos)] + ['2001:db8::/112', '2001:db8:1::/112', '2001:db8:2::/112']
    return {'actions': actions + list(extra), 'hooks': ['192.30.252.0/22']}


def escribir_json(ruta, datos):
    with open(ruta, 'w', encoding='utf-8') as f:
        f.write(datos if isinstance(datos, str) else json.dumps(datos))
    return pathlib.Path(ruta).resolve().as_uri()


# ------------------------------------------------------------------------------------------ 1. RangosIp

def prueba_rangos():
    print('\n== RangosIp: ¿esta IP está en la lista?')
    rec = cargar()
    r = rec.RangosIp(
        [[entero('10.0.0.0'), entero('10.0.0.255')], [entero('20.1.0.0'), entero('20.1.255.255')]],
        [[entero('2001:db8::'), entero('2001:db8::ffff')]])
    for ip, esperado, texto in [
        ('10.0.0.0', True, 'la primera dirección de un rango'),
        ('10.0.0.255', True, 'la última dirección de un rango'),
        ('10.0.1.0', False, 'la siguiente a la última'),
        ('9.255.255.255', False, 'la anterior a la primera'),
        ('20.1.77.9', True, 'una del medio del segundo rango'),
        ('20.2.0.0', False, 'justo después del segundo rango'),
        ('2001:db8::1', True, 'una IPv6 dentro'),
        ('2001:db8:1::', False, 'una IPv6 fuera'),
        ('::ffff:10.0.0.7', True, 'una IPv4 escrita como IPv6'),
        ('no-es-una-ip', False, 'un texto que no es IP'),
        ('', False, 'un texto vacío'),
        (None, False, 'sin IP'),
    ]:
        comprobar(r.contiene(ip) is esperado, f'{ip!r}: {"sí" if esperado else "no"} ({texto})')
    comprobar(rec.RangosIp([], []).contiene('1.2.3.4') is False, 'con listas vacías nada está dentro')

    print('\n== unir_rangos: sin solapes y ordenados')
    comprobar(rec.unir_rangos([[5, 10], [1, 3], [4, 4], [20, 30], [25, 40], [11, 12]]) == [[1, 12], [20, 40]],
              'junta los que se solapan o se tocan, aunque lleguen desordenados')
    comprobar(rec.unir_rangos([[1, 100], [10, 20]]) == [[1, 100]], 'un rango dentro de otro desaparece')
    comprobar(rec.unir_rangos([]) == [], 'una lista vacía queda vacía')


# ------------------------------------------------------------------------------- 2. bajar_rangos_github

def prueba_bajar():
    print('\n== bajar_rangos_github: lo que responde GitHub (con un archivo en lugar de internet)')
    rec = cargar()
    ruta = os.path.join(rec.DIR, 'meta.json')

    rec.GITHUB_URL = escribir_json(ruta, lista_de_mentira(150, extra=['20.0.0.0/18', 'basura']))
    datos = rec.bajar_rangos_github()
    comprobar(len(datos['v4']) == 150, 'los 150 bloques /17 (el /18 de adentro y la basura no suman)')
    comprobar(len(datos['v6']) == 3, 'los 3 rangos IPv6')
    comprobar(datos['v4'][0] == [entero('20.0.0.0'), entero('20.0.127.255')], 'el primer rango va de 20.0.0.0 a 20.0.127.255')
    juntos = rec.unir_rangos([[entero('20.0.0.0'), entero('20.0.127.255')], [entero('20.0.128.0'), entero('20.0.255.255')]])
    comprobar(juntos == [[entero('20.0.0.0'), entero('20.0.255.255')]], 'dos bloques que se tocan quedan en uno solo')
    r = rec.RangosIp(datos['v4'], datos['v6'])
    comprobar(r.contiene('20.149.8.8') and not r.contiene('20.150.0.1') and r.contiene('2001:db8:1::5'),
              'con esa lista, la IP de adentro entra y la de afuera no')
    comprobar(json.loads(json.dumps(datos)) == datos, 'queda lista para guardarse como JSON y leerse igual')

    for texto, lista in [
        ('muy pocos rangos', lista_de_mentira(10)),
        ('sin la clave «actions»', {'hooks': ['192.30.252.0/22']}),
        ('una respuesta que no es un objeto', ['no', 'es', 'un', 'objeto']),
    ]:
        rec.GITHUB_URL = escribir_json(ruta, lista)
        try:
            rec.bajar_rangos_github()
            comprobar(False, f'{texto}: tenía que dar error')
        except ValueError as e:
            comprobar(True, f'{texto}: se rechaza ({e})')
    rec.GITHUB_URL = escribir_json(ruta, 'esto no es JSON {')
    try:
        rec.bajar_rangos_github()
        comprobar(False, 'un texto que no es JSON: tenía que dar error')
    except ValueError:
        comprobar(True, 'un texto que no es JSON: se rechaza')
    rec.GITHUB_URL = pathlib.Path(os.path.join(rec.DIR, 'no-existe.json')).resolve().as_uri()
    try:
        rec.bajar_rangos_github()
        comprobar(False, 'sin respuesta: tenía que dar error')
    except OSError:
        comprobar(True, 'sin respuesta (el servidor no contesta): se rechaza')


# ------------------------------------------------------------------------- 3. cargar_rangos_github

def prueba_cargar():
    print('\n== cargar_rangos_github: una vez al día, sin insistir cada minuto y sin perder la lista buena')
    rec = cargar()
    llamadas = []
    estado = {'falla': False}

    def falsa():
        llamadas.append(rec.AHORA)
        if estado['falla']:
            raise OSError('sin red')
        return {'v4': [[entero('20.0.0.0'), entero('20.0.255.255')]], 'v6': []}

    rec.bajar_rangos_github = falsa
    base = rec.AHORA

    r = rec.cargar_rangos_github()
    comprobar(len(llamadas) == 1 and r is not None and r.contiene('20.0.5.5'), 'la primera vez la baja y la usa')
    comprobar(not rec.AVISOS, 'sin avisos si todo anduvo')
    comprobar(os.path.exists(os.path.join(rec.DIR, 'github-actions.json')), 'la deja guardada en disco')

    rec.AHORA = base + 60
    rec.cargar_rangos_github()
    comprobar(len(llamadas) == 1, 'un minuto después no la vuelve a bajar')

    rec.AHORA = base + 86400 + 1
    rec.cargar_rangos_github()
    comprobar(len(llamadas) == 2, 'al día siguiente la baja de nuevo')

    estado['falla'] = True
    rec.AHORA = base + 2 * 86400 + 5
    r = rec.cargar_rangos_github()
    comprobar(len(llamadas) == 3 and r is not None and r.contiene('20.0.5.5'), 'si GitHub no responde sigue con la lista anterior')
    comprobar(not rec.AVISOS, 'y sin aviso mientras la lista tenga menos de 3 días')
    rec.AHORA += 120
    rec.cargar_rangos_github()
    comprobar(len(llamadas) == 3, 'no reintenta cada minuto: espera una hora')
    rec.AHORA += 3600
    rec.cargar_rangos_github()
    comprobar(len(llamadas) == 4, 'a la hora vuelve a intentar')
    rec.AHORA = base + 5 * 86400
    r = rec.cargar_rangos_github()
    comprobar(r is not None and any('más de 3 días' in a for a in rec.AVISOS), 'con una lista de más de 3 días avisa (y la sigue usando)')

    print('\n== cargar_rangos_github: sin ninguna lista')
    rec = cargar()
    rec.bajar_rangos_github = falsa
    llamadas.clear()
    r = rec.cargar_rangos_github()
    comprobar(r is None, 'sin lista y sin red: devuelve None (no se marca nada, pero la vuelta sigue)')
    comprobar(any('no hay lista' in a and 'sin red' in a for a in rec.AVISOS), 'y avisa por qué')
    rec.AHORA += 60
    rec.AVISOS.clear()
    rec.cargar_rangos_github()
    comprobar(len(llamadas) == 1 and rec.AVISOS, 'al minuto no reintenta, pero sigue avisando')

    print('\n== cargar_rangos_github: archivo en disco roto')
    rec = cargar()
    rec.bajar_rangos_github = falsa
    estado['falla'] = False
    llamadas.clear()
    escribir_json(os.path.join(rec.DIR, 'github-actions.json'), '{ esto está roto')
    r = rec.cargar_rangos_github()
    comprobar(r is not None and len(llamadas) == 1, 'un archivo roto se trata como vacío y se vuelve a bajar')


# --------------------------------------------------------------------------------------- 4. la salida

def conf_y_extra():
    conf = {'servidor': 'prueba', 'nombre': 'Prueba', 'ip': '203.0.113.1'}
    extra = {'etiquetas': {}, 'sistema': {}, 'contenedores': [], 'puertos': [], 'certificados': [], 'respaldos': {},
             'actualizaciones': {}, 'descartados': {}, 'permitidos': [], 'baneadas': {}, 'conexiones_sql': None}
    return conf, extra


def prueba_salida():
    print('\n== armar: qué filas llevan «github» y qué dicen las cifras')
    rec = cargar()
    con = rec.abrir_db()
    ahora = rec.AHORA
    gh = '20.5.9.9'          # dentro de la lista de mentira
    pc = '203.0.113.9'       # IP de documentación: la PC
    for i in range(7):
        rec.guardar(con, ahora - 100 + i, 'ssh_ingreso', gh, 'root', 22, 'publickey · ED25519 ollaraya@gmail.com', f'gh{i}')
    rec.guardar(con, ahora - 50, 'ssh_ingreso', pc, 'root', 22, 'publickey · RSA pardelentes@gmail.com', 'pc1')
    rec.guardar(con, ahora - 40, 'ssh_fallido', gh, 'admin', 22, 'usuario inexistente', 'ata1')
    rec.guardar(con, ahora - 30, 'ssh_escaneo', gh, None, 22, 'cortó antes de identificarse', 'ata2')
    rec.guardar(con, ahora - 20, 'app_ok', gh, 'alguien@ejemplo.com', 443, 'usuario y clave', 'app1')
    con.commit()
    conf, extra = conf_y_extra()

    rec.GITHUB = rec.RangosIp([[entero('20.0.0.0'), entero('20.150.255.255')]], [])
    s = rec.armar(con, conf, extra)
    ingresos = s['ingresos']
    comprobar(all(len(f) == 10 for f in ingresos + s['eventos'] + s['baneos'] + s['app_intentos']),
              'cada fila trae 10 datos (los 9 de siempre y el origen al final)')
    de_gh = [f for f in ingresos if f[1] == 'ssh_ingreso' and f[2] == gh]
    comprobar(len(de_gh) == 7 and all(f[9] == 'github' for f in de_gh), 'los 7 ingresos SSH desde la IP de GitHub dicen «github»')
    comprobar(all(f[9] == '' for f in ingresos if f[2] == pc), 'el ingreso desde la PC no lleva nada')
    comprobar(all(f[9] == '' for f in ingresos if f[1] == 'app_ok'), 'un ingreso a la app desde esa IP tampoco (solo cuenta el SSH con llave)')
    comprobar(all(f[9] == '' for f in s['eventos'] if f[1] in ('ssh_fallido', 'ssh_escaneo')),
              'los ataques desde esa misma IP no se marcan (el rango de Azure lo usan otros)')
    comprobar(s['kpi']['24h']['ssh_ingresos'] == 8 and s['kpi']['24h']['ssh_ingresos_github'] == 7,
              'la cifra de 24 h: 8 ingresos SSH, 7 de GitHub')
    comprobar(s['kpi']['7d']['ssh_ingresos_github'] == 7 and s['kpi']['30d']['ssh_ingresos_github'] == 7, 'y lo mismo en 7 y 30 días')
    comprobar(len(json.dumps(s)) > 0, 'y todo sigue siendo JSON')

    rec.GITHUB = None
    for clave in ('largo:7d', 'largo:30d'):
        con.execute('DELETE FROM cursores WHERE clave = ?', (clave,))
    s = rec.armar(con, conf, extra)
    comprobar(all(f[9] == '' for f in s['ingresos']) and s['kpi']['24h']['ssh_ingresos_github'] == 0,
              'sin lista no se marca nada y las cifras dan 0 (no se rompe)')
    con.close()


# ----------------------------------------------------------------------------- 5. la lista de verdad

def prueba_red():
    print('\n== la lista de verdad (api.github.com/meta)')
    rec = cargar()
    datos = rec.bajar_rangos_github()
    r = rec.RangosIp(datos['v4'], datos['v6'])
    comprobar(len(datos['v4']) > 500, f'trae {len(datos["v4"])} rangos IPv4 y {len(datos["v6"])} IPv6 ya unidos')
    comprobar(r.contiene('172.215.212.97'), '172.215.212.97 (el ingreso de QA del 5/10 a las 12:17) está en la lista')
    comprobar(not r.contiene('198.51.100.7'), '198.51.100.7 (una IP común, como la de la casa) no está')
    comprobar(not r.contiene('38.250.161.89') and not r.contiene('149.34.48.63'), 'los servidores de dev y QA no están')
    comprobar(not r.contiene('8.8.8.8'), '8.8.8.8 no está')


def main():
    print('recolector:', os.path.abspath(RECOLECTOR))
    print('Python', sys.version.split()[0])
    try:
        prueba_rangos()
        prueba_bajar()
        prueba_cargar()
        prueba_salida()
        if CON_RED:
            prueba_red()
    finally:
        for t in TEMPORALES:
            shutil.rmtree(t, ignore_errors=True)
    print('\nRESUMEN:', 'todo bien' if not FALLAS else f'{len(FALLAS)} fallas')
    for f in FALLAS:
        print('  -', f)
    sys.exit(1 if FALLAS else 0)


if __name__ == '__main__':
    main()
