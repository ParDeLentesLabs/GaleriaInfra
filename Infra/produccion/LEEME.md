# Pase a producción (en el servidor de QA)

Producción vive en el **mismo servidor que QA** (149.34.48.63, 2 vCPU, 1,9 GB de RAM, Ubuntu 20.04 con Ubuntu Pro).
Se separa de QA en todo lo que se puede separar en una sola máquina: dominio, contenedores, base, login SQL, carpeta
de archivos y respaldos. Preparado y ensayado el 14/11/2026, con las decisiones del usuario del mismo día. **Aplicado y
publicado el 16/11/2026** (ver «Publicado el 16/11/2026» al final).

|                    | QA (hoy)                                   | Producción                                              |
|--------------------|--------------------------------------------|---------------------------------------------------------|
| Dominio            | qa.arrendandogamarra.com                   | **arrendandogamarra.com** (www. redirige ahí)           |
| Rama → workflow    | `release` → deploy-release.yml             | `master` → deploy-prod.yml (Environment `PROD`)         |
| API                | galeriaapi-release, 0.0.0.0:5092 (cerrado por firewall) | galeriaapi-prod, **127.0.0.1**:5090, tope 512 MB, `Production` |
| Front              | galeriafrontend-release, 0.0.0.0:3001      | galeriafrontend-prod, **127.0.0.1**:3000, tope 128 MB   |
| Base               | GaleriaQA (con `sa`)                        | GaleriaProd, login `galeria_prod` (db_owner solo de su base) |
| SQL Server         | contenedor galeria-sql-qa                   | el mismo contenedor, misma edición (decidido el 14/11)  |
| Datos              | pruebas                                     | **sin tiendas ni inquilinos**: solo la configuración    |
| Usuarios           | varios de prueba                            | SuperAdmin: pardelentes (protegido) y ollaraya; AdminGaleria: andrea12cp, alfre1475, cleison5868 |
| Archivos           | /apps/galeria-uploads/release              | /apps/galeria-uploads/prod                              |
| Respaldos          | 1 diario a la PC (30 días)                 | completo cada noche + registro cada 30 min (7 días en el servidor) + 1 diario a la PC (90 días, base y archivos) |
| CORS               | dominio de QA + localhost                   | solo `https://arrendandogamarra.com`                    |
| SuperAdmin         | variable `SUPERADMINS_PERMITIDOS`           | variable `SUPERADMINS_PERMITIDOS_PROD` (sin valor por omisión) |

## Decidido el 14/11/2026

- **Dominio**: `arrendandogamarra.com`. Hoy su DNS (Hostinger) apunta a 2.57.91.91, una página de dominio aparcado de
  Hostinger. `www.arrendandogamarra.com` también apunta ahí y en producción redirige al dominio.
- **SQL Server**: el mismo de QA, sin cambiar la edición. Ojo: es la edición **Developer**, que según su licencia es
  solo para desarrollo y pruebas. Quedó dicho y fue decisión del usuario; si algún día hace falta, el cambio a Express
  (gratis) se puede preparar de nuevo.
- **Datos**: producción empieza **sin ninguna tienda ni inquilino** (ni de FoxPro ni de QA). Se conserva solo la
  configuración. Las 11 tiendas creadas en QA en octubre ya no son un tema.
- **Usuarios**: `pardelentes@gmail.com` y `ollaraya@gmail.com` son SuperAdmin. `andrea12cp`, `alfre1475` y
  `cleison5868` son AdminGaleria.

## Piezas

| Archivo | Qué hace |
|---|---|
| `produccion.conf` | Parámetros (sin secretos): dominio, puertos, base, usuarios, galerías… |
| `pase.sh` | Orquestador desde la PC (Git Bash). Cada paso sin `--aplicar` solo muestra y comprueba. |
| `servidor/sitio-nginx.conf.plantilla` | Sitio del dominio (como el de QA + cabeceras de seguridad S-13 + robots «no indexar») y el de `www.` que redirige. |
| `servidor/galeria-respaldo-prod.sh` + `*.service/*.timer` | Respaldos en el servidor (completo 02:30, registro cada 30 min). |
| `respaldo-prod.ps1`, `lanzar-oculto-prod.vbs`, `instalar-tarea-prod.ps1` | Copia diaria en la PC (`D:\Respaldos\GaleriaProd`, 90 días). |
| `parametros_arranque.py` | Pone los parámetros de produccion.conf en `Backend/Database/produccion/arranque_desde_cero.sql`. |
| Backend `.github/workflows/deploy-prod.yml` | API (rama `chore/pase-produccion`). Se niega a desplegar con `sa`, sin dominio, con clave JWT corta o con una cuenta de prueba como SuperAdmin. |
| Frontend `.github/workflows/deploy-prod.yml` | Front (rama `chore/pase-produccion`). Comprueba que el build no apunte a QA, dev ni localhost. |

## Lo que falta de ti

**Decisiones**
1. **Qué versión sale**: lo que está hoy en QA (release) más lo que está solo en develop (Accesos → Galerías: foto,
   dirección y teléfono) y lo que está en una rama sin subir (orden de las galerías). Lo nuevo tiene que pasar antes por QA.
2. **Dirección y teléfono reales** de la galería: la dirección sale en los contratos y hoy dice «Av. Larco 123,
   Miraflores». También los **datos del recibo** (Configuración de la galería). Se pueden poner en `produccion.conf` o
   cargarlos después desde la aplicación.
3. **Respaldos**: propuesta, se pierden como mucho 30 minutos (registro cada 30 min) y la PC guarda 90 días. ¿Te sirve?
   ¿Quieres además una copia fuera de esta PC (Drive, otro servidor)?
4. **Memoria**: QA + producción + SQL en 1,9 GB. Alcanza con los topes puestos, pero sin holgura: recomiendo subir el
   servidor a 4 GB antes de operar en serio.

**Acciones tuyas fuera de GitHub**
5. ✔ **Hecho el 15/11/2026** (TTL 300; subirlo a 3600 cuando producción esté estable). **DNS en Hostinger** (zona de arrendandogamarra.com, revisada el 14/11/2026): cambiar solo el registro **A** de
   `@` (hoy 2.57.91.91) a **149.34.48.63**. `www` es un CNAME a `arrendandogamarra.com` y sigue solo: no tocarlo.
   Tampoco `qa` (QA) ni registros MX o TXT. El registro A de `app` apunta al servidor, pero ningún sitio lo atiende
   (la conexión se cierra); se puede borrar. Se puede cambiar antes de los pasos del servidor: mientras no exista el
   sitio, el servidor cierra la conexión sin mostrar QA. Cuando el cambio se propague, `bash pase.sh revisar` lo
   muestra con ✔.
6. ✔ **Hecho el 15/11/2026.** **Google**: en la consola de Google Cloud, en el cliente OAuth que uses (`GOOGLE_CLIENT_ID_PROD`), agregar
   `https://arrendandogamarra.com` a «Orígenes de JavaScript autorizados».

**GitHub** (creado el 15/11/2026; los valores de las claves los pones tú)
7. Environment **`PROD`** en GaleriaApi y GaleriaFrontApp, que solo despliega desde `master`. El plan de GitHub de la
   organización no ofrece «Required reviewers» en repos privados: **unir a `master` es publicar**.
8. **Secretos del Environment PROD** (15/11/2026: ya con valor `GOOGLE_CLIENT_ID_PROD`, `SSH_PRIVATE_KEY_PROD` y `JWT_SECRET_KEY_PROD`; la llave es `~/.ssh/id_rsa_github_actions_prod` de la PC, autorizada en el servidor ese día; solo sigue en `PENDIENTE` `DB_CONNECTION_STRING_PROD`). Los que dicen `PENDIENTE` los reemplazas tú (Settings → Environments → PROD →
   lápiz). El despliegue se niega a correr si alguno sigue vacío o en `PENDIENTE`.
   - Ya con su valor: `SSH_HOST_PROD` (149.34.48.63) y `SSH_USER_PROD` (root) en los dos repos; en GaleriaApi además
     `JWT_ISSUER_PROD` (GaleriaApi) y `JWT_AUDIENCE_PROD` (GaleriaApi.Client).
   - En `PENDIENTE`:
     - `SSH_PRIVATE_KEY_PROD` (los dos repos): la llave privada completa, con las líneas `-----BEGIN` y `-----END`.
       Puede ser la misma que `SSH_PRIVATE_KEY_RELEASE` o una nueva solo para producción.
     - `GOOGLE_CLIENT_ID_PROD` (los dos repos): el **ID** de cliente de Google Cloud (`….apps.googleusercontent.com`),
       nunca el secreto del cliente (`GOCSPX-…`): el front lo mete en el JavaScript público.
     - `JWT_SECRET_KEY_PROD` (GaleriaApi): nueva, distinta de la de QA, ≥ 48 caracteres: `openssl rand -base64 64`
       en tu Git Bash.
     - `DB_CONNECTION_STRING_PROD` (GaleriaApi): existe recién después de `pase.sh login --aplicar`; en **tu**
       terminal: `ssh root@149.34.48.63 cat /root/.galeria-prod/cadena-conexion`. No pegarla en ningún chat.
   - Opcional: `PERUAPI_TOKEN_PROD` (GaleriaApi); si no está, usa el `PERUAPI_TOKEN` del repo.
9. **Variables del Environment PROD** (ya puestas): `DOMINIO_PROD` = `arrendandogamarra.com` en los dos repos y, en
   GaleriaApi, `SUPERADMINS_PERMITIDOS_PROD` = `pardelentes@gmail.com,ollaraya@gmail.com`.
10. Lo que quedó de la limpieza del 06/11 (S-25): borrar el secreto `GH_PAT`, revocar los tokens viejos, la app
    «GitHub CLI» y la llave de despliegue `galeria_api_release`.

**Permisos para mí**: cada paso con `--aplicar` escribe en el servidor de QA y los merges a develop, release y master
despliegan. Necesito tu «sí» para cada bloque del orden de abajo.

## Orden del pase

**Antes del día (sin cortar nada)**
1. Unir a develop las ramas `chore/pase-produccion` (API y front) y lo que vaya a salir; pasarlo a QA (release) y
   repetir el QA 123. Los workflows de producción viajan así hasta master.
2. DNS (punto 5) y, cuando se propague, `bash pase.sh revisar`: todo lo que falta sale con ⚠ o ✘.
3. `bash pase.sh carpetas --aplicar`
4. `bash pase.sh nginx --aplicar` y `bash pase.sh certificado --aplicar`. El certificado cubre el dominio y `www.`, y
   el dominio queda con «502» hasta el primer despliegue.
5. `bash pase.sh firewall --aplicar`
6. Secretos y variables de GitHub (puntos 7 a 9) y el origen de Google (punto 6).

**El día del pase**
7. `bash pase.sh base --aplicar` — GaleriaProd desde el respaldo de QA de ese día (trae la configuración más reciente).
8. `bash pase.sh arranque ensayo` — revisar galerías y usuarios; tiendas e inquilinos tienen que quedar en 0. Ajustar
   produccion.conf y repetir si hace falta.
9. `bash pase.sh arranque aplicar`
10. `bash pase.sh login --aplicar` y copiar la cadena a `DB_CONNECTION_STRING_PROD` (punto 8).
11. `bash pase.sh respaldos --aplicar` y en la PC `instalar-tarea-prod.ps1`.
12. PR `release` → `master` en los dos repos (el front necesita antes unir las historias: ver abajo) y aprobar el
    despliegue en Actions (Environment PROD).
13. `bash pase.sh verificar` — todo con ✔.
14. Entrar con un SuperAdmin y completar lo que falta:
    - claves temporales a los AdminGaleria (Accesos → Usuarios);
    - dirección y teléfono de la galería (Accesos → Galerías);
    - datos del recibo y constantes de impuestos;
    - tipo de cambio: SUNAT y el del día.

    Después se cargan las tiendas, los inquilinos y los contratos.

**El `master` del frontend no comparte historia con `release`** (es un «Initial commit» con un README de marzo): GitHub
no deja abrir el PR. Una sola vez, antes del paso 12:
```bash
git fetch origin && git checkout -b chore/unir-historia-master origin/release
git merge origin/master --allow-unrelated-histories -s ours -m "chore: unir la historia de master con release"
git push -u origin chore/unir-historia-master   # y PR de esa rama a master
```
`-s ours` deja el contenido de release tal cual. El `master` del backend sí comparte historia (release le lleva 299
commits): PR `release` → `master` directo. Ojo: los dos `master` todavía tienen el `deploy-prod.yml` viejo de marzo; el PR
lo reemplaza por el nuevo, y es el nuevo el que corre al unirlo.

## Vuelta atrás

- **Despliegue que no levanta**: el workflow vuelve solo a la imagen anterior (la API, si no responde en 60 s).
- **Volver a una versión anterior**: revertir el merge en master (PR de revert) o volver a correr en Actions el despliegue
  de un commit anterior. En el servidor quedan la imagen actual y la previa.
- **Base**: los respaldos de `CARPETA_RESPALDOS` (completo + registros) y la copia de la PC. Restaurar siempre como copia
  primero (`GaleriaProd_copia`), como en la wiki para QA.
- **Sacar producción del aire**: `docker stop galeriaapi-prod galeriafrontend-prod` (QA no se entera).

## Ensayado el 14/11/2026

- **Base**: el arranque (sin tiendas ni inquilinos, 2 SuperAdmin y 3 AdminGaleria) sobre una copia del respaldo de QA
  del día (Galeria123). Ensayo, aplicación y segunda pasada sin errores. Detalle en `Backend/Database/produccion/LEEME.md`.
- **API**: en modo `Production` con un login que solo es `db_owner` de su base (+ `VIEW SERVER STATE`):
  - arranca y crea sola una columna que faltaba;
  - 87 GET × 2 roles dieron 0 errores 500;
  - el panel de estado del sistema sale completo;
  - al elegir galería solo aparece Exportadores.
- **Workflows**: YAML y bash revisados. Las 11 reglas de validación de producción, probadas con valores de ejemplo:
  - falta un secreto;
  - `sa` escrito de 3 maneras;
  - la base de QA;
  - una clave corta;
  - un dominio con `https://` o con barra;
  - una cuenta de prueba como SuperAdmin.

  El build del front con un dominio de ejemplo solo lleva ese dominio (ni QA, ni dev, ni localhost).
- **pase.sh**: todos los pasos en ensayo contra el servidor (solo lectura). El sitio nginx con `www.` generado y revisado.
- **Sin ensayar**: los pasos con `--aplicar`.

## Riesgos que quedan (de las revisiones 369/123)

- **Licencia**: SQL Server Developer en producción (decisión del 14/11, ver arriba).
- **S-05/S-06**: QA sigue entrando como `sa` y esa misma clave sirve en dev. Como QA y producción están en el mismo
  servidor, quien tome la API de QA llega a GaleriaProd. Arreglo, recomendado antes de operar:
  1. `pase.sh login-qa --aplicar` crea el login propio de QA;
  2. cambiar `DB_CONNECTION_STRING_RELEASE` y redesplegar release.
- **S-04**: el kernel 5.4.0-29 espera una ventana con reinicio (los parches sin reinicio ya están). Mejor antes del pase.
- **S-14** (subidas con límite alto), **S-16** (dependencias del front con avisos), **D-04/D-05** (cambios sin autor ni
  historial en egresos, cuotas y datos maestros): no bloquean, pero conviene decidir cuándo.
- Las fotos de galería y los adjuntos de QA no viajan: producción empieza con la foto genérica y sin documentos.

## En construcción (desde el 26/11/2026)

Pedido del usuario: producción publicada, pero que **nadie pueda ingresar** todavía, con un cartel. Va en nginx, sin
tocar contenedores ni base, y se quita en segundos:

```bash
bash pase.sh construccion estado                 # solo lectura
bash pase.sh construccion activar --aplicar      # pone el cartel
bash pase.sh construccion quitar --aplicar       # abre la aplicación
```

- **Cartel:** `servidor/construccion/index.html` (todo en un archivo, claro y oscuro, celular) → `/var/www/galeria-construccion/`.
  Cualquier ruta del dominio lo muestra con **503** (no se indexa; `robots.txt` sigue igual).
- **API:** `/api/` responde 503 en JSON (`EN_CONSTRUCCION`) a todo, también al ingreso con clave y con Google: no se
  puede entrar ni llamándola directo.
- **Cómo:** `servidor/galeria-construccion.conf` → `/etc/nginx/snippets/galeria-construccion.conf`, incluido con comodín
  después de los bloqueos (`include snippets/galeria-construccion*.conf;`, ya en la plantilla y en el sitio). Sin ese archivo
  el sitio funciona normal. `/.well-known/` pasa como antes, para que certbot renueve.
- **Sigue igual:** los contenedores corren, los despliegues de `master` funcionan (comprueban por 127.0.0.1), los
  respaldos y QA. `pase.sh verificar` lo reconoce: espera el cartel por fuera y la API y el front vivos por dentro.
- **Probado** el 26/11 en dev (sitio temporal en 127.0.0.1:8099, ya borrado) y en producción: páginas, `/login`, assets y
  favicon con el cartel; `POST /api/auth/login`, `/api/auth/google` y cualquier `/api/` en 503; www y http siguen
  redirigiendo; cabeceras de seguridad presentes; `qa.arrendandogamarra.com` sin cambios. Respaldo del sitio antes del
  cambio en `/root/nginx-arrendandogamarra.com.antes-construccion-*`.

## Publicado el 16/11/2026

- **Pasos 3 a 13** aplicados con el «sí» del usuario para cada bloque. GaleriaProd salió del respaldo de QA del 15/11
  (`GaleriaQA_20261115_1300.bak`) con el arranque desde cero. Primera publicación: Api #164 (imagen `prod-ce49416`) y
  Front #194 (`prod-92b9ca3`, la rama `chore/unir-historia-master`). `pase.sh verificar`: todo ✔. QA no se enteró.
- **`pase.sh arranque`** fallaba en Git Bash: con `MSYS_NO_PATHCONV=1` las rutas `/d/...` llegaban así a Python de
  Windows. Ahora se pasan con `cygpath -w`.
- **Ingreso con Google**: daba «Error 401: invalid_client» porque `GOOGLE_CLIENT_ID_PROD` tenía el **secreto** del
  cliente (`GOCSPX-…`) en los dos repos, y el front lo había publicado dentro del JavaScript. Se puso el ID en los dos
  repos y se volvieron a correr los despliegues de `master` (Actions → «Re-run all jobs»; no hace falta tocar código).
  Ese secreto conviene rotarlo en Google Cloud: estuvo a la vista.
- **Salud del sistema**:
  - «SQL Server · Bases de datos» salía «No disponible»: `galeria_prod` no ve `sys.master_files` sin
    `VIEW ANY DEFINITION`. La API ahora mide su propia base con `sys.database_files`, sin permisos nuevos (Api #165–#167).
  - «Advertencia» por un log de 1 GB (heredado del respaldo de QA) al 2 %: el log se achicó a 264 MB
    (`DBCC SHRINKFILE`) y la regla exige además que el log esté al 50 % o más (Api #168–#170).
- **Falta, desde la aplicación** (paso 14): claves de los AdminGaleria, dirección y teléfono de Exportadores, datos del
  recibo, constantes de impuestos y tipo de cambio; después, tiendas, inquilinos y contratos.
- **Sigue recomendado**: `pase.sh login-qa --aplicar` (S-05/S-06), reinicio por el kernel (S-04), 4 GB de RAM, TTL
  del DNS a 3600, borrar `GH_PAT` (punto 10) y, si no se usa, el registro `app` del DNS.
