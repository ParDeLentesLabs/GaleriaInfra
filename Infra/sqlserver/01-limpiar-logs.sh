#!/bin/bash
# Limpia la telemetria que SQL Server deja en /var/opt/mssql/log: el errorlog, las sesiones de
# eventos extendidos (.xel) y las trazas (.trc). Nada de esto es la base: son archivos que el motor
# deja por el camino y que nadie lee.
#
# NO toca GaleriaDev_log.ldf, que es el log de transacciones y SI es parte de la base.
#
# Uso:  ./01-limpiar-logs.sh [contenedor] [dias-a-conservar]
# Cron: 45 3 * * * /srv/scripts/01-limpiar-logs.sh >> /var/log/limpieza-sql.log 2>&1
set -euo pipefail

CONTENEDOR="${1:-sqlserver}"
DIAS="${2:-3}"

echo "== $(date '+%Y-%m-%d %H:%M:%S')  limpieza de logs de $CONTENEDOR (conserva $DIAS dias)"

# Se borran solo los archivos que ya no estan abiertos. En Linux, borrar uno que SQL todavia tiene
# abierto no libera el espacio hasta que lo cierra, de ahi el margen de dias.
docker exec -i "$CONTENEDOR" bash -s -- "$DIAS" <<'ADENTRO'
set -eu
DIAS="$1"
CARPETA=/var/opt/mssql/log
antes=$(du -sm "$CARPETA" | cut -f1)

find "$CARPETA" -maxdepth 1 -type f \( -name '*.xel' -o -name '*.trc' \) -mtime +"$DIAS" -delete
find "$CARPETA" -maxdepth 1 -type f -name 'errorlog.*'                   -mtime +"$DIAS" -delete
find "$CARPETA" -maxdepth 1 -type f -name '*.dmp'                        -mtime +"$DIAS" -delete

despues=$(du -sm "$CARPETA" | cut -f1)
echo "   telemetria: ${antes} MB -> ${despues} MB  (liberados $((antes - despues)) MB)"
ADENTRO

# Cierra el errorlog activo y abre uno nuevo, para que no vuelva a crecer sin limite.
# La clave sale de la variable del propio contenedor: no se escribe ni se imprime.
docker exec "$CONTENEDOR" bash -c \
  '/opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -P "$SA_PASSWORD" -C -b -h -1 \
     -Q "SET NOCOUNT ON; EXEC sp_cycle_errorlog;"' >/dev/null
echo "   errorlog rotado"

LIBRE=$(df -h / | awk 'NR==2 {print $4}')
TOTAL=$(df -h / | awk 'NR==2 {print $2}')
echo "   disco del servidor: $LIBRE libres de $TOTAL"
