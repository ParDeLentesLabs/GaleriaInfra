#!/bin/bash
# Respaldo completo de la base, verificado y SACADO del contenedor.
#
# Hoy los .bak viven dentro de sqlserver, que no tiene volumen: un respaldo que muere junto con lo
# que respalda no es un respaldo. Este los deja en el disco del servidor y borra la copia interna.
#
# Uso:  ./03-respaldo-diario.sh [contenedor] [base] [destino] [dias-de-retencion]
# Cron: 15 3 * * * /srv/scripts/03-respaldo-diario.sh >> /var/log/respaldo-galeria.log 2>&1
set -euo pipefail

CONTENEDOR="${1:-sqlserver}"
BASE="${2:-GaleriaDev}"
DESTINO="${3:-/srv/respaldos-sql}"
RETENCION="${4:-14}"

SELLO=$(date '+%Y-%m-%d_%H-%M')
ARCHIVO="${BASE}_${SELLO}.bak"
ADENTRO="/var/opt/mssql/backup/${ARCHIVO}"

echo "== $(date '+%Y-%m-%d %H:%M:%S')  respaldo de $BASE"
mkdir -p "$DESTINO"

# 1. Respaldo. CHECKSUM valida cada pagina al escribirla; COMPRESSION porque es Developer Edition.
#    La clave sale de la variable del propio contenedor: no se escribe ni se imprime.
docker exec "$CONTENEDOR" bash -c \
  "/opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -P \"\$SA_PASSWORD\" -C -b -h -1 -Q \"
     SET NOCOUNT ON;
     BACKUP DATABASE [${BASE}] TO DISK = N'${ADENTRO}'
       WITH INIT, FORMAT, COMPRESSION, CHECKSUM, STATS = 50;\"" >/dev/null

# 2. Verificar antes de confiar: un respaldo que no se puede leer no sirve de nada.
docker exec "$CONTENEDOR" bash -c \
  "/opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -P \"\$SA_PASSWORD\" -C -b -h -1 -Q \"
     SET NOCOUNT ON;
     RESTORE VERIFYONLY FROM DISK = N'${ADENTRO}' WITH CHECKSUM;\"" >/dev/null
echo "   respaldo verificado"

# 3. Sacarlo del contenedor y no dejar la copia interna.
docker cp "${CONTENEDOR}:${ADENTRO}" "${DESTINO}/${ARCHIVO}"
docker exec "$CONTENEDOR" rm -f "$ADENTRO"
echo "   guardado en ${DESTINO}/${ARCHIVO} ($(du -h "${DESTINO}/${ARCHIVO}" | cut -f1))"

# 4. Retencion.
BORRADOS=$(find "$DESTINO" -maxdepth 1 -type f -name "${BASE}_*.bak" -mtime +"$RETENCION" -print -delete | wc -l)
echo "   se conservan $RETENCION dias (borrados ahora: $BORRADOS)"
echo "   en $DESTINO hay $(find "$DESTINO" -maxdepth 1 -name "${BASE}_*.bak" | wc -l) respaldos, $(du -sh "$DESTINO" | cut -f1)"

# Recordatorio: esto sigue siendo el MISMO servidor. Una copia fuera del VPS (otra maquina, un
# bucket, tu PC) es lo unico que te salva si se pierde la maquina entera.
