#!/bin/bash
# Respaldo de PRODUCCIÓN (base GaleriaProd + carpeta de archivos). Se instala en el servidor como
# /usr/local/sbin/galeria-respaldo-prod.sh (700, root) con «pase.sh respaldos».
#
#   galeria-respaldo-prod.sh completo   → respaldo completo de la base (comprimido, con suma de control, verificado) y un
#                                         .tar.gz de /apps/galeria-uploads/prod (contratos firmados, fotos, documentos).
#                                         Imprime dos líneas «nombre|bytes|sha256» (la base y los archivos) para la PC.
#                                         Lo corre el temporizador cada noche y la PC una vez al día (respaldo-prod.ps1).
#   galeria-respaldo-prod.sh log        → respaldo del registro de transacciones (cada 30 min, temporizador): con la
#                                         recuperación FULL se puede volver hasta el último, no solo a la noche anterior.
#
# Quedan en /data/galeria/qa/backups/prod (= /var/opt/mssql/backups/prod en el contenedor SQL). En el servidor se
# conservan RETENCION_DIAS días; la copia larga vive en la PC. La clave de la base no pasa por aquí: se usa la de sa
# dentro del contenedor ($MSSQL_SA_PASSWORD), igual que el respaldo de QA.
set -euo pipefail
MODO="${1:-completo}"
BASE=GaleriaProd
CONTENEDOR=galeria-sql-qa
DIR=/data/galeria/qa/backups/prod
DIR_SQL=/var/opt/mssql/backups/prod
ARCHIVOS=/apps/galeria-uploads/prod
RETENCION_DIAS="${RETENCION_DIAS:-7}"
AHORA=$(date +%Y%m%d_%H%M)

sql() {
  docker exec -i "$CONTENEDOR" bash -c '/opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -P "$MSSQL_SA_PASSWORD" -C -b -h -1 -W -i /dev/stdin'
}

huella() { echo "$(basename "$1")|$(stat -c %s "$1")|$(sha256sum "$1" | cut -c1-64)"; }

case "$MODO" in
  completo)
    NOMBRE="${BASE}_${AHORA}.bak"
    sql >/dev/null <<SQL
SET NOCOUNT ON;
BACKUP DATABASE [$BASE] TO DISK = N'$DIR_SQL/$NOMBRE'
  WITH COMPRESSION, CHECKSUM, INIT, NAME = N'Respaldo completo de producción';
RESTORE VERIFYONLY FROM DISK = N'$DIR_SQL/$NOMBRE' WITH CHECKSUM;
SQL
    TAR="archivos_prod_${AHORA}.tar.gz"
    tar -czf "$DIR/$TAR" -C "$(dirname "$ARCHIVOS")" "$(basename "$ARCHIVOS")"
    chmod 640 "$DIR/$TAR"
    # Se borra lo de más de RETENCION_DIAS días (completos, registros y archivos), pero nunca el último completo.
    ultimo=$(ls -1t "$DIR"/${BASE}_*.bak 2>/dev/null | head -1)
    find "$DIR" -maxdepth 1 -type f \( -name "${BASE}_*.bak" -o -name "${BASE}_log_*.trn" -o -name 'archivos_prod_*.tar.gz' \) \
      -mtime +"$RETENCION_DIAS" ! -path "$ultimo" -delete
    huella "$DIR/$NOMBRE"
    huella "$DIR/$TAR"
    ;;
  log)
    # Sin un completo previo no hay cadena de registros: no se hace nada (el completo de la noche la empieza).
    if ! ls "$DIR"/${BASE}_*.bak >/dev/null 2>&1; then echo "sin respaldo completo todavía: no se respalda el registro"; exit 0; fi
    modelo=$(echo "SET NOCOUNT ON; SELECT recovery_model_desc FROM sys.databases WHERE name = N'$BASE';" | sql | tr -d '[:space:]')
    if [ "$modelo" != "FULL" ]; then echo "la base está en recuperación $modelo: no hay registro que respaldar"; exit 0; fi
    NOMBRE="${BASE}_log_${AHORA}.trn"
    sql >/dev/null <<SQL
SET NOCOUNT ON;
BACKUP LOG [$BASE] TO DISK = N'$DIR_SQL/$NOMBRE' WITH COMPRESSION, CHECKSUM, INIT, NAME = N'Registro de producción';
SQL
    huella "$DIR/$NOMBRE"
    ;;
  *)
    echo "uso: $0 completo|log" >&2; exit 2 ;;
esac
