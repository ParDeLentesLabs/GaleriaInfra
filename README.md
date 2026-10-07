# GaleriaInfra

Lo que rodea a Gestión Galería y no es el código de la aplicación (ese vive en
[GaleriaApi](https://github.com/ParDeLentesLabs/GaleriaApi) y [GaleriaFrontApp](https://github.com/ParDeLentesLabs/GaleriaFrontApp)):
los servidores de dev y QA, sus defensas y respaldos, y la wiki local.

| Carpeta | Qué es |
|---|---|
| `Infra/monitor` | Monitor de seguridad (PWA en `galeriadev.pardelentes.com/monitor/`): recolector de dev y QA, app, pruebas y su `LEEME.md` |
| `Infra/firewall` | Firewall y fail2ban de dev y QA, y el túnel SSH a las bases |
| `Infra/respaldos` | Respaldo diario de la base de QA en la PC |
| `Infra/sqlserver` | Mantenimiento del SQL Server de los servidores |
| `Infra/monitor-red` | Gadget de escritorio que mide la red de la PC (Windows, .NET) |
| `Wiki` | Wiki local (`Wiki/index.html`): respaldos, servidores, monitor, publicación y revisiones |

Cada carpeta explica en su `LEEME.md` cómo se publica, se prueba y se deshace.

## Cómo se trabaja

- **La raíz de este repositorio es la raíz del proyecto en la PC** (`D:\1_CODE\1_ProyectoGaleia`), donde también
  están `Backend/` y `Frontend/`, que son repositorios aparte y aquí se ignoran (`.gitignore`). Los scripts calculan sus
  rutas desde su propia ubicación, así que en otra PC basta clonarlo en una carpeta vacía.
- **Mismo flujo que el backend y el frontend:** `develop` actualizado → rama nueva → un commit → push tras probar →
  PR a `develop`. Lo que se publica en los servidores no sale de aquí por sí solo: cada cambio se sube con los scripts de
  su carpeta (por ejemplo `bash Infra/monitor/publicar.sh`).
- **Nunca claves, tokens ni llaves.** Los servidores las toman de variables de entorno o de archivos de `/etc` (solo
  root); aquí solo van los nombres y las plantillas.
- **Los archivos que corren en Linux llevan siempre LF** (`.gitattributes`): un CR de Windows rompe bash y systemd.

## Lo que no se sube

Las compilaciones de `monitor-red` (`bin/`, `obj/` y `app/`: se rehacen con `Infra/monitor-red/construir.ps1`), `Wiki/datos/`
(lo escribe cada día la tarea de respaldo) y los datos de prueba sacados de los servidores, que llevan IP reales.
