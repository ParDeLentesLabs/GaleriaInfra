# -*- coding: utf-8 -*-
"""Pruebas de «IP baneadas ahora» del monitor (recolector.py): lee TODOS los jails de fail2ban que estén corriendo
(sshd, recidive y, desde el refuerzo del 12/10/2026, galeria-nginx, galeria-4xx y galeria-login).

No tocan nada del servidor: sustituyen `cmd` (fail2ban-client) por respuestas de mentira. Sirven en la PC y en los servidores:

    python prueba_jails.py
"""
import importlib.util
import os
import sys
import tempfile
import types

if sys.platform == 'win32':  # el recolector corre en Linux (usa fcntl); para estas pruebas basta un sustituto
    sys.modules.setdefault('fcntl', types.ModuleType('fcntl'))
if hasattr(sys.stdout, 'reconfigure'):
    sys.stdout.reconfigure(encoding='utf-8')

AQUI = os.path.dirname(os.path.abspath(__file__))
RECOLECTOR = os.environ.get('RECOLECTOR') or os.path.join(AQUI, '..', 'recolector.py')
FALLAS = []


def comprobar(condicion, texto):
    print(('OK    ' if condicion else 'FALLA ') + texto)
    if not condicion:
        FALLAS.append(texto)


def cargar():
    spec = importlib.util.spec_from_file_location('recolector_prueba_jails', RECOLECTOR)
    rec = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(rec)
    tmp = tempfile.mkdtemp(prefix='monitor-prueba-')
    rec.DIR, rec.DB, rec.PUB, rec.CANDADO = tmp, os.path.join(tmp, 'e.sqlite3'), os.path.join(tmp, 'publico'), os.path.join(tmp, 'candado')
    return rec


def falso_f2b(respuestas):
    """Un `cmd` que contesta como fail2ban-client según los argumentos."""
    llamadas = []

    def cmd(args, entrada=None, timeout=60, env=None):
        llamadas.append(tuple(args))
        return respuestas.get(tuple(args), (1, '', 'Sorry but the jail does not exist'))
    cmd.llamadas = llamadas
    return cmd


def estado_jail(ips):
    return (0, 'Status for the jail: x\n|- Filter\n`- Actions\n   |- Currently banned:\t%d\n   `- Banned IP list:\t%s\n' % (len(ips), ' '.join(ips)), '')


def main():
    print('== jails_activos: la lista sale de «fail2ban-client status»')
    rec = cargar()
    rec.cmd = falso_f2b({('fail2ban-client', 'status'): (0, 'Status\n|- Number of jail:\t5\n`- Jail list:\tgaleria-4xx, galeria-login, galeria-nginx, recidive, sshd\n', '')})
    comprobar(rec.jails_activos() == ['galeria-4xx', 'galeria-login', 'galeria-nginx', 'recidive', 'sshd'], 'los cinco jails, con guiones y todo')
    rec.cmd = falso_f2b({})
    comprobar(rec.jails_activos() == ['sshd', 'recidive'], 'si fail2ban-client no contesta, quedan los dos de siempre')

    print('\n== baneadas_ahora: junta las IP de todos los jails y dice en cuáles está cada una')
    rec = cargar()
    datos = {}
    rec.cursor_get = lambda con, clave, defecto=None: datos.get(clave, defecto)
    rec.cursor_set = lambda con, clave, valor: datos.__setitem__(clave, valor)
    rec.cmd = falso_f2b({
        ('fail2ban-client', 'status'): (0, 'Status\n`- Jail list:\tgaleria-nginx, recidive, sshd\n', ''),
        ('fail2ban-client', 'status', 'sshd'): estado_jail(['1.1.1.1', '2.2.2.2']),
        ('fail2ban-client', 'status', 'recidive'): estado_jail(['2.2.2.2']),
        ('fail2ban-client', 'status', 'galeria-nginx'): estado_jail(['3.3.3.3']),
    })
    r = rec.baneadas_ahora(None, 1)
    comprobar(set(r) == {'1.1.1.1', '2.2.2.2', '3.3.3.3'}, 'las tres IP, incluida la que solo está en el jail de nginx')
    comprobar(sorted(r['2.2.2.2']) == ['recidive', 'sshd'], 'la IP que está en dos jails los trae a los dos')
    comprobar(r['3.3.3.3'] == ['galeria-nginx'], 'la de nginx dice galeria-nginx')

    print('\n== baneadas_ahora: sin cambios y con respuesta reciente no vuelve a preguntar')
    rec.cmd = falso_f2b({})
    r2 = rec.baneadas_ahora(None, 0)
    comprobar(r2 == r and not rec.cmd.llamadas, 'usa lo guardado y no llama a fail2ban-client')

    print('\n== leer_fail2ban: los baneos de los jails nuevos (con guion) llegan al registro de eventos')
    linea = '2026-10-12 15:20:11,123 fail2ban.actions        [1234]: NOTICE  [galeria-nginx] Ban 185.177.72.9'
    m = rec.F2B.match(linea)
    comprobar(bool(m) and m.group(2) == 'galeria-nginx' and m.group(3) == 'Ban', 'se entiende «[galeria-nginx] Ban 185.177.72.9»')

    if FALLAS:
        print('\nFALLARON %d: %s' % (len(FALLAS), '; '.join(FALLAS)))
        sys.exit(1)
    print('\nTodo bien.')


if __name__ == '__main__':
    main()
