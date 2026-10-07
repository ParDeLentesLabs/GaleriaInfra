#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Servidor de prueba de la PWA del monitor: para verla en la PC sin servidores ni inicio de sesión.

Sirve la carpeta app/ en /monitor/ y, en /monitor/datos/todo.json, un JSON con el formato que arma el recolector de dev
(por defecto pruebas/todo-prueba.json: {"servidores": {"dev": <JSON de dev>, "qa": <JSON de QA>}}), poniéndole la hora de
ahora y el próximo minuto para que corra la cuenta regresiva. NO comprueba ningún token: es solo para localhost.

    python servidor_prueba.py [--puerto 8765] [--datos ruta/todo.json]

Para entrar sin cuenta (la app solo mira que el token tenga forma de «access» sin vencer), desde la consola del navegador:
    localStorage.setItem('monitor.token', 'x.' + btoa(JSON.stringify({token_type: 'access', exp: Date.now() / 1000 + 86400})) + '.y')
y recargar. Ese «token» no vale en ningún otro lado: solo abre la pantalla contra este servidor de mentira.
"""
import argparse
import http.server
import json
import mimetypes
import os
import sys
import time
import urllib.parse

AQUI = os.path.dirname(os.path.abspath(__file__))
APP = os.path.normpath(os.path.join(AQUI, '..', 'app'))
TIPOS = {'.webmanifest': 'application/manifest+json', '.js': 'text/javascript; charset=utf-8',
         '.css': 'text/css; charset=utf-8', '.html': 'text/html; charset=utf-8', '.svg': 'image/svg+xml'}
DATOS = os.path.join(AQUI, 'todo-prueba.json')


class Manejador(http.server.BaseHTTPRequestHandler):
    server_version = 'monitor-prueba'

    def log_message(self, formato, *args):
        sys.stderr.write('%s - %s\n' % (self.address_string(), formato % args))

    def responder(self, codigo, cuerpo=b'', tipo='text/plain; charset=utf-8', extra=None):
        self.send_response(codigo)
        self.send_header('Content-Type', tipo)
        self.send_header('Content-Length', str(len(cuerpo)))
        self.send_header('Cache-Control', 'no-store')
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != 'HEAD':
            self.wfile.write(cuerpo)

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        ruta = urllib.parse.unquote(urllib.parse.urlsplit(self.path).path)
        if ruta in ('/', '/monitor'):
            return self.responder(301, b'', extra={'Location': '/monitor/'})
        if ruta == '/monitor/datos/todo.json':
            return self.datos()
        if ruta.startswith('/monitor/'):
            return self.archivo(ruta[len('/monitor/'):] or 'index.html')
        self.responder(404, 'No existe'.encode())

    def archivo(self, relativa):
        destino = os.path.normpath(os.path.join(APP, relativa))
        if not destino.startswith(APP + os.sep) or not os.path.isfile(destino):
            return self.responder(404, 'No existe'.encode())
        ext = os.path.splitext(destino)[1].lower()
        tipo = TIPOS.get(ext) or mimetypes.guess_type(destino)[0] or 'application/octet-stream'
        with open(destino, 'rb') as f:
            self.responder(200, f.read(), tipo)

    def datos(self):
        try:
            with open(self.server.ruta_datos, encoding='utf-8') as f:
                todo = json.load(f)
        except (OSError, ValueError) as e:
            return self.responder(404, f'No hay datos de prueba en {self.server.ruta_datos}: {e}'.encode())
        ahora = int(time.time())
        todo.update({'version': 2, 'escrito': ahora, 'cada': 60, 'proximo': ahora // 60 * 60 + 60 + 3})
        self.responder(200, json.dumps(todo, ensure_ascii=False, separators=(',', ':')).encode('utf-8'), 'application/json')


def main():
    p = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    p.add_argument('--puerto', type=int, default=8765)
    p.add_argument('--datos', default=DATOS)
    a = p.parse_args()
    servidor = http.server.ThreadingHTTPServer(('127.0.0.1', a.puerto), Manejador)
    servidor.ruta_datos = os.path.abspath(a.datos)
    print(f'Monitor de prueba en http://127.0.0.1:{a.puerto}/monitor/  (datos: {servidor.ruta_datos})', flush=True)
    try:
        servidor.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == '__main__':
    main()
