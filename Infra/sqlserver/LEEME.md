# SQL Server del VPS de desarrollo — puesta a punto

Estado al 23/09/2026, medido en el servidor:

| Qué | Cuánto | Se resuelve con |
|---|---|---|
| `/var/opt/mssql/log` (telemetría: 30 `.xel`, `errorlog`, 5 trazas) | **1,1 GB** | `01-limpiar-logs.sh`, a diario |
| `GaleriaDev_log.ldf` (log de transacciones) | **1 GB** para 20 MB de datos | `02-log-transacciones.sql`, **una sola vez** |
| Respaldos | el último real es del 14/09, y vive dentro del contenedor | `03-respaldo-diario.sh`, a diario |
| El contenedor `sqlserver` no tiene volumen | toda la base está en su capa de escritura | `04-migrar-a-volumen.md` |

## Las dos cosas que se llaman «log»

No son lo mismo y conviene no confundirlas:

- **`/var/opt/mssql/log/`** — archivos de texto y telemetría que SQL Server deja por el camino:
  el `errorlog`, las sesiones de eventos extendidos (`.xel`) y las trazas (`.trc`). **Esto se borra
  sin drama** y es lo que hace el script 01. Acá se acumuló 1,1 GB porque los `.xel` están
  configurados en 100 MB por archivo (lo normal son 5 MB) y el `errorlog` no se ha rotado en los
  diez meses que lleva el contenedor arriba.

- **`GaleriaDev_log.ldf`** — el log de transacciones. **No es un registro de consultas: es parte de
  la base.** Ahí SQL escribe cada cambio *antes* de aplicarlo; es lo que hace que un cobro se grabe
  entero o no se grabe, y lo que permite levantar la base tras un corte de luz. Si se borra, la base
  no abre. Este no se limpia borrándolo: se controla con el modelo de recuperación (script 02).

## Por qué el `.ldf` llegó a 1 GB

La base está en modo `FULL`, que le promete a SQL Server que alguien va a respaldar el log. Hasta que
eso pase, el motor tiene **prohibido** soltar una sola transacción. Nunca se tomó un respaldo de log
(cero desde el 16/11/2025), así que ahí está todo: cada cobro, cada edición, cada carga, de diez
meses. Por eso `log_reuse_wait` dice literalmente `LOG_BACKUP`.

En dev eso no sirve de nada, así que el script 02 lo pasa a `SIMPLE`: SQL recicla el log solo después
de cada punto de control y el archivo se queda chico para siempre, sin mantenimiento. Lo único que se
resigna es poder restaurar a un minuto exacto **de la base de pruebas**.

En producción la decisión es la contraria: ahí conviene `FULL` con respaldos de log cada hora, que es
lo que permite deshacer un error puntual sin perder el día entero. Esa decisión se toma cuando se
monte producción.

## Por qué la telemetría llegó a 1,1 GB

La sesión `system_health` viene configurada en **100 MB por archivo × 10 archivos** — hasta 1 GB solo
de eso. Es el valor por defecto de la imagen de Linux (en Windows son 5 MB × 4), no lo puso nadie.
`05-telemetria-una-vez.sql` lo baja a 5 MB × 4 y queda topado en 20 MB para siempre; después de eso
la limpieza diaria pasa a ser casi simbólica, pero conviene dejarla para las trazas y el `errorlog`.

## Orden

1. `03-respaldo-diario.sh` — correrlo **antes** de tocar nada más.
2. `05-telemetria-una-vez.sql` — una vez. Ataca la causa de los 900 MB de `.xel`.
3. `01-limpiar-logs.sh` — barre lo viejo. Con 3 días de retención libera ~361 MB de entrada; una vez
   aplicado el paso 2, los `.xel` nuevos ya no vuelven a acumularse.
4. `02-log-transacciones.sql` — una vez, con la base tranquila. Baja el `.ldf` de 1 GB a 128 MB.
5. `04-migrar-a-volumen.md` — el paso delicado, con ventana de unos minutos.

Los pasos 1, 2, 3 y 4 no tocan datos y son reversibles. El 5 es el único que exige cuidado.

Los dos scripts de cron van al servidor, por ejemplo en `/srv/scripts/`:

```bash
scp Infra/sqlserver/01-limpiar-logs.sh Infra/sqlserver/03-respaldo-diario.sh root@38.250.161.89:/srv/scripts/
ssh root@38.250.161.89 'chmod +x /srv/scripts/*.sh'
```

Y en el `crontab -e` del servidor:

```
15 3 * * * /srv/scripts/03-respaldo-diario.sh >> /var/log/respaldo-galeria.log 2>&1
45 3 * * * /srv/scripts/01-limpiar-logs.sh   >> /var/log/limpieza-sql.log   2>&1
```

Primero el respaldo, después la limpieza.

## Ninguno de estos archivos lleva la clave de `sa`

Todos la leen de la variable `SA_PASSWORD` que ya vive **dentro** del contenedor. No se escribe, no
se imprime y no se guarda en el repositorio.

## Para tener en cuenta en producción

- El contenedor corre **Developer Edition**: gratis, pero su licencia **no permite producción**. Para
  producción va Express (gratis, tope de 10 GB por base — con 20 MB de datos sobra) o una licencia
  Standard.
- El puerto **1433 está publicado en `0.0.0.0` y el firewall del servidor está apagado**: el SQL, con
  la cuenta `sa`, está abierto a internet. Conviene restringirlo por IP en la misma ventana en que se
  toque el contenedor — pero ojo, así es como se conecta el entorno local de desarrollo, así que no
  es cuestión de cerrarlo sin más.
