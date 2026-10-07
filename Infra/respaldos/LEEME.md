# Respaldos diarios de QA en la PC

Desde el 02/10/2026, todos los días se guarda en esta PC una copia verificada de la base de QA (`GaleriaQA`) y se
conservan 30 días. Para el usuario está explicado en la wiki local (`Wiki\index.html`, acceso directo «Wiki Galería»
en el escritorio); esto es el detalle técnico.

## Piezas

| Archivo | Dónde corre | Qué hace |
|---|---|---|
| `galeria-respaldo-qa.sh` | QA, como `/usr/local/sbin/galeria-respaldo-qa.sh` (700, root) | `BACKUP DATABASE GaleriaQA … WITH COPY_ONLY, COMPRESSION, CHECKSUM` + `RESTORE VERIFYONLY`; deja `GaleriaQA_AAAAMMDD_HHMM.bak` en `/data/galeria/qa/backups/` (= `/var/opt/mssql/backups` en el contenedor), conserva los 3 últimos e imprime `nombre\|bytes\|sha256`. La clave de `sa` solo se usa dentro del contenedor. |
| `respaldo-qa.ps1` | PC (PowerShell 5.1, con BOM por las tildes) | Llama al script de QA por SSH, baja el archivo con `scp` a `D:\Respaldos\GaleriaQA`, compara tamaño y SHA-256 (si no coinciden lo borra y falla), guarda la huella en `.sha256`, borra los de más de 30 días (por la fecha del nombre), anota en `respaldos.log` (últimas 2000 líneas) y escribe `Wiki\datos\respaldos.js` para la wiki. Sale con 1 si falló. |
| `lanzar-oculto.vbs` | PC | Corre el `.ps1` sin abrir ventana y devuelve su código (para que la tarea reintente si falla). En ANSI: VBScript no lee UTF-8. |
| `instalar-tarea.ps1` | PC | Registra la tarea `\Galeria\Galeria - respaldo diario de QA`: diaria a las 13:00 (`-Hora` para cambiarla), `StartWhenAvailable` (si la PC estaba apagada, corre al prenderla), 3 reintentos cada 15 min, 30 min de tope, como el usuario de Windows (usa su llave SSH; no guarda contraseñas). |

SSH: `C:\Windows\System32\OpenSSH\ssh.exe`/`scp.exe` (si faltan, los de Git; al `scp` de Git se le pasa la ruta
como `/d/...` porque leería `D:` como un servidor). Entra la llave de la PC (`~\.ssh`), la misma que usan las
herramientas: QA solo acepta llave desde el 02/10/2026.

## Probado el 02/10/2026

- Respaldo en QA: 3,4 MB comprimido (la base tiene 72 MB de datos), menos de 1 s, verificado.
- Restaurado como copia (`GaleriaQA_verificacion`, después borrada): mismas filas que la base real en
  Movimiento (324), Padron (38), PagoCuota (93), CtaCte (80), Usuario (41) y las 47 tablas. Los nombres lógicos de
  los archivos de la base de QA son `GaleriaDev` y `GaleriaDev_log` (QA se armó desde una copia de dev).
- En la PC: corrida a mano (3,8 s) y desde la tarea (resultado 0); un archivo ficticio con fecha 01/08 se borró
  por tener más de 30 días.

## Restaurar

Siempre como copia primero (los comandos están en la wiki, sección «Respaldos de QA»):
`scp` del `.bak` a `/data/galeria/qa/backups/` y `RESTORE DATABASE GaleriaQA_copia … WITH MOVE` con los nombres
lógicos de arriba. Reemplazar `GaleriaQA` es otra decisión (parar `galeriaapi-release` antes).

## Deshacer

```powershell
schtasks /Delete /TN "Galeria\Galeria - respaldo diario de QA" /F
```
y en QA `rm /usr/local/sbin/galeria-respaldo-qa.sh`. Los respaldos ya bajados quedan en `D:\Respaldos\GaleriaQA`.
