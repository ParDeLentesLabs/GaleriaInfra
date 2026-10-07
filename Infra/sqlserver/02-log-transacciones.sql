/*
  El log de transacciones de GaleriaDev: de 1 GB a tamano razonable, UNA sola vez.

  Por que esta en 1 GB: la base esta en modo FULL, que le promete a SQL Server que alguien va a
  respaldar el log. Hasta que eso pase el motor tiene prohibido soltar una sola transaccion, y nunca
  se tomo un respaldo de log (cero desde el 16/11/2025). Asi que ahi estan diez meses de cambios
  esperando un respaldo que no llega. No es basura: es historia que el motor esta obligado a guardar.

  Esto lo pasa a SIMPLE, que es lo que corresponde a una base de pruebas: SQL recicla el log solo
  despues de cada punto de control y el archivo se queda chico para siempre, sin mantenimiento.
  Lo unico que se resigna es restaurar a un minuto exacto de la base de DEV.

  >>> En produccion la decision es la contraria: FULL con respaldos de log cada hora. <<<

  Correr con la base tranquila, DESPUES de un respaldo completo (script 03).

  Desde el servidor:
    docker exec -i sqlserver bash -c '/opt/mssql-tools18/bin/sqlcmd -S localhost -U sa \
      -P "$SA_PASSWORD" -C -b -i /dev/stdin' < 02-log-transacciones.sql
*/
SET NOCOUNT ON;
USE master;
GO

PRINT '--- antes ---';
SELECT f.name AS Archivo,
       CAST(f.size * 8.0 / 1024 AS decimal(10,1))                     AS TamanoMB,
       CAST(FILEPROPERTY(f.name,'SpaceUsed') * 8.0 / 1024 AS decimal(10,1)) AS UsadoMB
FROM GaleriaDev.sys.database_files f;
SELECT recovery_model_desc AS Modelo, log_reuse_wait_desc AS EsperandoPor
FROM sys.databases WHERE name = 'GaleriaDev';
GO

-- 1. Modelo SIMPLE: el motor deja de guardar el historial y recicla el log por su cuenta.
ALTER DATABASE GaleriaDev SET RECOVERY SIMPLE;
GO

-- 2. Punto de control: libera de verdad el espacio dentro del archivo.
USE GaleriaDev;
CHECKPOINT;
GO

-- 3. Una unica reduccion del archivo a 128 MB. Esto NO se hace a diario: encoger seguido fragmenta
--    y el archivo vuelve a crecer igual. Con SIMPLE no hace falta repetirlo.
DBCC SHRINKFILE (GaleriaDev_log, 128);
GO

-- 4. Tope de seguridad: crece de 64 en 64 MB y no pasa de 4 GB, para que no pueda volver a comerse
--    el disco. Con 20 MB de datos sobra; si algun dia hiciera falta, se sube este numero.
ALTER DATABASE GaleriaDev
  MODIFY FILE (NAME = GaleriaDev_log, FILEGROWTH = 64MB, MAXSIZE = 4096MB);
GO

PRINT '--- despues ---';
SELECT f.name AS Archivo,
       CAST(f.size * 8.0 / 1024 AS decimal(10,1))                     AS TamanoMB,
       CAST(FILEPROPERTY(f.name,'SpaceUsed') * 8.0 / 1024 AS decimal(10,1)) AS UsadoMB
FROM GaleriaDev.sys.database_files f;
SELECT recovery_model_desc AS Modelo, log_reuse_wait_desc AS EsperandoPor
FROM sys.databases WHERE name = 'GaleriaDev';
GO
