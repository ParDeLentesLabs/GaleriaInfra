"""Pruebas de galeria_geo.py (la parte que no toca el sistema: listas, reglas y decisiones).
Correr desde la raíz del proyecto:  python -I -m unittest discover -s Infra/firewall/pruebas -v
"""
import importlib.util
import ipaddress
import os
import re
import unittest

RUTA = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'galeria_geo.py')
spec = importlib.util.spec_from_file_location('galeria_geo', RUTA)
g = importlib.util.module_from_spec(spec)
spec.loader.exec_module(g)

LACNIC = """\
2|lacnic|20261012|98765|19870101|20261012|-03:00
lacnic|*|ipv4|*|20000|summary
# comentario
lacnic|PE|ipv4|181.64.0.0|524288|20060215|allocated
lacnic|PE|ipv4|190.239.0.0|65536|20060301|allocated|abc
lacnic|PE|ipv4|200.10.0.0|768|20030101|assigned
lacnic|PE|ipv4|45.5.0.0|1024|20160101|reserved
lacnic|PE|ipv4|45.6.0.0|1024|20160101|available
lacnic|AR|ipv4|181.0.0.0|65536|20060101|allocated
lacnic|PE|ipv6|2001:1388::|32|20060101|allocated
lacnic|PE|asn|6147|1|19990101|allocated
lacnic|PE|ipv4|no-es-ip|256|20060101|allocated
lacnic|PE|ipv4|9.9.9.0|0|20060101|allocated
"""

META = '{"actions": ["20.10.0.0/16", "20.11.0.0/16", "4.0.0.0/24", "2603:1000::/32"], "hooks": ["192.30.252.0/22"]}'


class Listas(unittest.TestCase):
    def test_lacnic_solo_peru_ipv4_asignado(self):
        redes = g.redes_de_lacnic(LACNIC)
        txt = [str(r) for r in redes]
        self.assertIn('181.64.0.0/13', txt)            # 524288 direcciones = /13
        self.assertIn('190.239.0.0/16', txt)
        self.assertIn('200.10.0.0/23', txt)            # 768 = /23 + /24
        self.assertIn('200.10.2.0/24', txt)
        self.assertNotIn('45.5.0.0/22', txt)           # reservado
        self.assertNotIn('45.6.0.0/22', txt)           # disponible
        self.assertFalse(any(str(r).startswith('181.0.') for r in redes))  # Argentina
        self.assertTrue(all(r.version == 4 for r in redes))
        self.assertEqual(len(redes), 4)

    def test_lacnic_junta_bloques_contiguos(self):
        texto = 'lacnic|PE|ipv4|10.0.0.0|256|2020|allocated\nlacnic|PE|ipv4|10.0.1.0|256|2020|allocated\n'
        self.assertEqual([str(r) for r in g.redes_de_lacnic(texto)], ['10.0.0.0/23'])

    def test_github_solo_ipv4_y_clave_actions(self):
        redes = [str(r) for r in g.redes_de_github(META)]
        self.assertEqual(redes, ['4.0.0.0/24', '20.10.0.0/15'])  # 20.10/16 + 20.11/16 se juntan
        self.assertNotIn('192.30.252.0/22', redes)               # «hooks» no es de los workflows

    def test_leer_redes_con_comentarios_y_marcas_auto(self):
        texto = "# IP que pueden entrar\n181.64.28.145 # auto 2026-10-02\n\n200.1.2.0/24 # oficina\nbasura\n2001:db8::1\n10.0.0.1/8 # no estricta\n"
        redes = [str(r) for r in g.leer_redes(texto)]
        self.assertEqual(redes, ['181.64.28.145/32', '200.1.2.0/24', '10.0.0.0/8'])

    def test_verificar_lista_detecta_listas_rotas(self):
        pocas = [ipaddress.ip_network('1.0.0.0/24')]
        self.assertTrue(g.verificar_lista('Perú', pocas, 150, 6000, 10))
        ancha = [ipaddress.ip_network('0.0.0.0/0')] * 1  # una lista que abre todo internet
        self.assertTrue(any('anchos' in p for p in g.verificar_lista('Perú', ancha, 0, 6000, 10)))
        buena = [ipaddress.ip_network('%d.0.0.0/16' % i) for i in range(11, 200)]
        self.assertEqual(g.verificar_lista('Perú', buena, 150, 6000, 10), [])


class Archivos(unittest.TestCase):
    def test_la_lista_se_escribe_y_se_lee_en_utf8_con_cabecera_con_tilde(self):
        # En Windows el archivo se escribía con la codificación de la consola (cp1252) y en el servidor (UTF-8) no se podía leer.
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            ruta = os.path.join(d, 'peru-ipv4.txt')
            redes = g.leer_redes('181.64.0.0/15\n190.232.0.0/15')
            g.escribir_lista(ruta, redes, ['Bloques IPv4 asignados a Perú (LACNIC)', 'Convertida el 2026-10-12'])
            crudo = open(ruta, 'rb').read()
            self.assertIn('Perú'.encode('utf-8'), crudo)
            self.assertNotIn(b'\r', crudo)  # LF también en Windows
            self.assertEqual([str(r) for r in g.leer_redes(g.leer(ruta))], ['181.64.0.0/15', '190.232.0.0/15'])
            # una segunda escritura deja la anterior de respaldo y la lista viva nunca falta
            g.escribir_lista(ruta, redes[:1], ['otra'])
            self.assertTrue(os.path.exists(ruta + '.anterior'))
            self.assertEqual(len(g.leer_redes(g.leer(ruta))), 1)


class Monitor(unittest.TestCase):
    def test_lista_de_github_desde_el_json_del_monitor(self):
        a, b = int(ipaddress.ip_address('20.10.0.0')), int(ipaddress.ip_address('20.11.255.255'))
        c, d = int(ipaddress.ip_address('4.0.0.0')), int(ipaddress.ip_address('4.0.0.255'))
        redes = g.redes_de_monitor('{"descargado": 1, "v4": [[%d, %d], [%d, %d]], "v6": [[1, 2]]}' % (a, b, c, d))
        self.assertEqual([str(r) for r in redes], ['4.0.0.0/24', '20.10.0.0/15'])

    def test_edad_de_un_archivo_que_no_existe_es_enorme(self):
        self.assertGreater(g.edad_dias('/no/existe/nunca'), 100000)


class Decisiones(unittest.TestCase):
    def setUp(self):
        self.ls = {
            'pe': g.leer_redes('181.64.0.0/13\n190.232.0.0/13'),
            'gh': g.leer_redes('20.10.0.0/15\n4.0.0.0/24'),
            'ex': g.leer_redes('38.250.161.89\n149.34.48.63 # QA\n203.0.113.7 # auto 2026-10-12'),
        }

    def test_peru_entra_por_ssh_y_web(self):
        for ip in ('181.64.28.145', '190.233.62.96'):
            self.assertTrue(g.permitida(ip, self.ls, True)[0], ip)
            self.assertTrue(g.permitida(ip, self.ls, False)[0], ip)

    def test_github_entra_solo_por_ssh(self):
        self.assertEqual(g.permitida('20.11.5.5', self.ls, True), (True, 'GitHub Actions'))
        self.assertFalse(g.permitida('20.11.5.5', self.ls, False)[0])

    def test_excepciones_entran_por_todo(self):
        for ip in ('38.250.161.89', '149.34.48.63', '203.0.113.7'):
            self.assertTrue(g.permitida(ip, self.ls, True)[0])
            self.assertTrue(g.permitida(ip, self.ls, False)[0])

    def test_el_resto_del_mundo_no_entra(self):
        for ip in ('77.91.71.90', '185.177.72.9', '95.215.19.53', '8.8.8.8'):
            self.assertFalse(g.permitida(ip, self.ls, True)[0], ip)
            self.assertFalse(g.permitida(ip, self.ls, False)[0], ip)

    def test_ip_invalida_o_ipv6_no_pasa(self):
        self.assertFalse(g.permitida('no-es-ip', self.ls, True)[0])
        self.assertFalse(g.permitida('2001:db8::1', self.ls, True)[0])


class Reglas(unittest.TestCase):
    def setUp(self):
        self.ls = {
            'pe': g.leer_redes('181.64.0.0/13\n190.232.0.0/13'),
            'gh': g.leer_redes('20.10.0.0/15'),
            'ex': g.leer_redes('38.250.161.89'),
        }

    def cadena(self, texto, nombre):
        return [l for l in texto.splitlines() if l.startswith('-A %s ' % nombre)]

    def test_estructura_del_restore(self):
        t = g.texto_restore(self.ls, observar=False)
        lineas = t.splitlines()
        self.assertEqual(lineas[0], '*filter')
        self.assertEqual(lineas[-1], 'COMMIT')
        self.assertIn(':GALERIA-GEO-SSH - [0:0]', lineas)
        self.assertIn(':GALERIA-GEO-WEB - [0:0]', lineas)
        # solo toca sus dos cadenas: ninguna otra regla ni política
        self.assertTrue(all(l.startswith(('-A GALERIA-GEO-', ':GALERIA-GEO-', '*filter', 'COMMIT')) for l in lineas))

    def test_ssh_lleva_github_y_la_web_no(self):
        t = g.texto_restore(self.ls, observar=False)
        ssh, web = self.cadena(t, 'GALERIA-GEO-SSH'), self.cadena(t, 'GALERIA-GEO-WEB')
        self.assertIn('-A GALERIA-GEO-SSH -s 20.10.0.0/15 -j RETURN', ssh)
        self.assertNotIn('-A GALERIA-GEO-WEB -s 20.10.0.0/15 -j RETURN', web)
        for cadena in (ssh, web):
            self.assertIn('-s 181.64.0.0/13 -j RETURN', ' '.join(cadena))
            self.assertIn('-s 38.250.161.89/32 -j RETURN', ' '.join(cadena))

    def test_las_excepciones_van_primero(self):
        ssh = self.cadena(g.texto_restore(self.ls, False), 'GALERIA-GEO-SSH')
        self.assertEqual(ssh[0], '-A GALERIA-GEO-SSH -s 38.250.161.89/32 -j RETURN')

    def test_cierre_descarta_y_anota_con_el_prefijo_del_monitor(self):
        t = g.texto_restore(self.ls, observar=False)
        ssh, web = self.cadena(t, 'GALERIA-GEO-SSH'), self.cadena(t, 'GALERIA-GEO-WEB')
        self.assertEqual(ssh[-1], '-A GALERIA-GEO-SSH -j DROP')
        self.assertEqual(web[-1], '-A GALERIA-GEO-WEB -j DROP')
        self.assertTrue(any('--log-prefix "GALERIA-BLOQUEO P=22 "' in l for l in ssh))
        self.assertTrue(any('--log-prefix "GALERIA-BLOQUEO P=80 "' in l for l in web))
        self.assertTrue(any('--log-prefix "GALERIA-BLOQUEO P=443 "' in l for l in web))
        # el LOG va antes del DROP y limitado a 1 por hora por IP
        self.assertTrue(all('--hashlimit-upto 1/hour' in l for l in ssh if '-j LOG' in l))
        self.assertLess(max(i for i, l in enumerate(ssh) if '-j LOG' in l), len(ssh) - 1)

    def test_observar_no_descarta(self):
        t = g.texto_restore(self.ls, observar=True)
        self.assertNotIn('-j DROP', t)
        self.assertIn('-A GALERIA-GEO-SSH -j RETURN', t)
        self.assertIn('GALERIA-OBSERVA P=22 ', t)
        self.assertNotIn('GALERIA-BLOQUEO', t)

    def test_nombres_de_hashlimit_dentro_del_limite_de_15_caracteres(self):
        for nombre in re.findall(r'--hashlimit-name (\S+)', g.texto_restore(self.ls, False)):
            self.assertLessEqual(len(nombre), 15, nombre)

    def test_el_prefijo_lo_entiende_el_monitor(self):
        # copia de la expresión FW de Infra/monitor/recolector.py
        fw = re.compile(r'GALERIA-BLOQUEO P=(\d+) .*?SRC=(\S+) DST=(\S+).*?PROTO=(\w+)(?:.*?SPT=(\d+))?')
        linea = ('Oct 12 15:00:01 sv kernel: [123.4] GALERIA-BLOQUEO P=22 IN=eth0 OUT= MAC=aa:bb SRC=77.91.71.90 '
                 'DST=38.250.161.89 LEN=60 TOS=0x00 PREC=0x00 TTL=50 ID=1 DF PROTO=TCP SPT=40000 DPT=22 WINDOW=64240 RES=0x00 SYN URGP=0')
        m = fw.search(linea)
        self.assertEqual((m.group(1), m.group(2), m.group(4)), ('22', '77.91.71.90', 'TCP'))

    def test_con_listas_reales_de_tamano_normal_las_reglas_caben(self):
        gh = [ipaddress.ip_network('%d.%d.0.0/16' % (20 + i // 200, i % 200)) for i in range(3800)]
        pe = [ipaddress.ip_network('%d.%d.0.0/16' % (181 + i // 200, i % 200)) for i in range(700)]
        t = g.texto_restore({'pe': pe, 'gh': gh, 'ex': []}, False)
        self.assertLess(len(t.splitlines()), 6000)
        self.assertLess(len(t.encode()), 400000)


if __name__ == '__main__':
    unittest.main()
