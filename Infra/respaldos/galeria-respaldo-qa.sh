#!/bin/bash
# Respaldo de la base de QA (GaleriaQA). Lo llama la PC una vez al día por SSH (Infra/respaldos/respaldo-qa.ps1)
# y se instala en QA como /usr/local/sbin/galeria-respaldo-qa.sh.
#
# - SQL Server lo arma comprimido y con suma de control (COPY_ONLY: no altera la cadena de respaldos) y lo
#   verifica con RESTORE VERIFYONLY.
# - Queda en /data/galeria/qa/backups/ (= /var/opt/mssql/backups dentro del contenedor) y en el servidor se
#   conservan solo los 3 últimos: la copia de 30 días vive en la PC.
# - Imprime una sola línea «nombre|bytes|sha256» para que la PC baje el archivo y lo compare.
# La clave de sa no pasa por acá: se usa dentro del contenedor ($MSSQL_SA_PASSWORD).
set -euo pipefail
NOMBRE="GaleriaQA_$(date +%Y%m%d_%H%M).bak"
DIR=/data/galeria/qa/backups

docker exec -i galeria-sql-qa bash -c '/opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -P "$MSSQL_SA_PASSWORD" -C -b -i /dev/stdin' >/dev/null <<SQL
BACKUP DATABASE GaleriaQA TO DISK = N'/var/opt/mssql/backups/$NOMBRE'
  WITH COPY_ONLY, COMPRESSION, CHECKSUM, INIT, NAME = N'Respaldo diario para la PC';
RESTORE VERIFYONLY FROM DISK = N'/var/opt/mssql/backups/$NOMBRE' WITH CHECKSUM;
SQL

ls -1t "$DIR"/GaleriaQA_*.bak 2>/dev/null | tail -n +4 | xargs -r rm -f
echo "$NOMBRE|$(stat -c %s "$DIR/$NOMBRE")|$(sha256sum "$DIR/$NOMBRE" | cut -c1-64)"
