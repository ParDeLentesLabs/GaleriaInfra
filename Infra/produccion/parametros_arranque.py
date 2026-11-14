# -*- coding: utf-8 -*-
"""Arma arranque_desde_cero.sql con los parámetros de produccion.conf y lo escribe en la salida estándar.
Uso: python parametros_arranque.py <produccion.conf> <arranque_desde_cero.sql> ensayo|aplicar"""
import re, shlex, sys

conf_path, sql_path, modo = sys.argv[1], sys.argv[2], sys.argv[3]
if modo not in ('ensayo', 'aplicar'):
    sys.exit('modo: ensayo o aplicar')

conf = {}
for linea in open(conf_path, encoding='utf-8'):
    linea = linea.strip()
    if not linea or linea.startswith('#') or '=' not in linea:
        continue
    k, v = linea.split('=', 1)
    conf[k.strip()] = (shlex.split(v)[0] if shlex.split(v) else '') if v.strip() else ''

def nstr(v):
    return "N'" + v.replace("'", "''") + "'" if v else 'NULL'

def correo(v):
    if not re.fullmatch(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}", v):
        sys.exit(f'correo no válido en produccion.conf: {v!r}')
    return v

s = open(sql_path, encoding='utf-8-sig').read().replace('\r\n', '\n')

def cambiar(patron, nuevo):
    global s
    s2, n = re.subn(patron, nuevo, s, count=1, flags=re.M)
    if n != 1:
        sys.exit(f'no se encontró en el script: {patron}')
    s = s2

def lista_correos(tabla, correos):
    """Reemplaza el INSERT de una tabla de correos (con sus filas en las líneas siguientes)."""
    patron = rf"^INSERT INTO {tabla} \(Email\) VALUES[^\n]*\n(?:\s+\(N'[^']*'\)[,;]\n)+"
    nuevo = (f"INSERT INTO {tabla} (Email) VALUES " + ", ".join(f"({nstr(c)})" for c in correos) + ";\n") if correos \
        else f"-- {tabla}: ninguno\n"
    cambiar(patron, nuevo)

superadmin = correo(conf['SUPERADMIN'])
otros = [correo(x) for x in conf.get('OTROS_SUPERADMIN', '').split()]
admins = [correo(x) for x in conf.get('ADMINS_GALERIA', '').split()]
galerias = [int(x) for x in conf.get('GALERIAS_ACTIVAS', '').split()]
if not galerias:
    sys.exit('GALERIAS_ACTIVAS vacío')
todos = [superadmin.lower()] + [x.lower() for x in otros + admins]
if len(todos) != len(set(todos)):
    sys.exit('un mismo correo figura dos veces en SUPERADMIN / OTROS_SUPERADMIN / ADMINS_GALERIA')
if 1 + len(otros) > 3:
    sys.exit('como mucho 3 SuperAdmin en total')

cambiar(r"^DECLARE @Aplicar\s+bit = [01];", f"DECLARE @Aplicar    bit = {1 if modo == 'aplicar' else 0};")
cambiar(r"^DECLARE @SuperAdmin nvarchar\(256\) = N'[^']*';", f"DECLARE @SuperAdmin nvarchar(256) = {nstr(superadmin)};")
cambiar(r"^DECLARE @InvalidarClavesAdmins bit = [01];", f"DECLARE @InvalidarClavesAdmins bit = {int(conf.get('INVALIDAR_CLAVES_ADMINS', '1'))};")
cambiar(r"^DECLARE @DireccionGaleria nvarchar\(250\) = NULL;", f"DECLARE @DireccionGaleria nvarchar(250) = {nstr(conf.get('DIRECCION_GALERIA', ''))};")
cambiar(r"^DECLARE @TelefonoGaleria  nvarchar\(40\)  = NULL;", f"DECLARE @TelefonoGaleria  nvarchar(40)  = {nstr(conf.get('TELEFONO_GALERIA', ''))};")
lista_correos('@OtrosSuperAdmin', otros)
lista_correos('@AdminsGaleria', admins)
cambiar(r"^INSERT INTO @GaleriasActivas \(EmpresaId\) VALUES \(3\);[^\n]*",
        "INSERT INTO @GaleriasActivas (EmpresaId) VALUES " + ", ".join(f"({g})" for g in galerias) + ";")
sys.stdout.reconfigure(encoding='utf-8', newline='\n')
sys.stdout.write(s)
