/*
  Le pone tope a la telemetria de SQL Server. UNA sola vez.

  La sesion system_health guarda diagnosticos en archivos .xel y viene configurada en 100 MB por
  archivo x 10 archivos: hasta 1 GB solo de eso. Es el valor por defecto de la imagen de Linux (en
  Windows son 5 MB x 4), no lo puso nadie. Al 23/09/2026 ocupaba ~900 MB de los 1,1 GB de la carpeta.

  Bajandolo a 5 MB x 4 queda topado en 20 MB para siempre, y la limpieza diaria pasa a ser casi
  simbolica. Se sigue guardando lo mismo, solo que menos historia: para diagnosticar un problema de
  hoy nunca se mira un .xel de hace tres semanas.

  Los archivos viejos no se borran solos: de eso se encarga 01-limpiar-logs.sh.

  Desde el servidor:
    docker exec -i sqlserver bash -c '/opt/mssql-tools18/bin/sqlcmd -S localhost -U sa \
      -P "$SA_PASSWORD" -C -b -i /dev/stdin' < 05-telemetria-una-vez.sql
*/
SET NOCOUNT ON;
GO

PRINT '--- antes ---';
SELECT s.name AS Sesion,
       MAX(CASE WHEN f.name = 'max_file_size'      THEN CAST(f.value AS varchar(20)) END) AS MB_por_archivo,
       MAX(CASE WHEN f.name = 'max_rollover_files' THEN CAST(f.value AS varchar(20)) END) AS Archivos
FROM sys.server_event_sessions s
JOIN sys.server_event_session_targets t ON t.event_session_id = s.event_session_id
JOIN sys.server_event_session_fields  f ON f.event_session_id = s.event_session_id AND f.object_id = t.target_id
WHERE s.name IN ('system_health', 'AlwaysOn_health')
GROUP BY s.name;
GO

-- system_health: la que se comio el disco. Se detiene, se le cambia el destino y se vuelve a
-- arrancar; el corte dura un instante y no afecta a ninguna base.
ALTER EVENT SESSION system_health ON SERVER STATE = STOP;
ALTER EVENT SESSION system_health ON SERVER DROP TARGET package0.event_file;
ALTER EVENT SESSION system_health ON SERVER
  ADD TARGET package0.event_file (SET filename = N'system_health.xel', max_file_size = 5, max_rollover_files = 4);
ALTER EVENT SESSION system_health ON SERVER STATE = START;
GO

-- AlwaysOn_health esta detenida y no escribe nada, pero se le pone el mismo tope por si algun dia
-- alguien la arranca.
ALTER EVENT SESSION AlwaysOn_health ON SERVER DROP TARGET package0.event_file;
ALTER EVENT SESSION AlwaysOn_health ON SERVER
  ADD TARGET package0.event_file (SET filename = N'AlwaysOn_health.xel', max_file_size = 5, max_rollover_files = 4);
GO

PRINT '--- despues ---';
SELECT s.name AS Sesion,
       MAX(CASE WHEN f.name = 'max_file_size'      THEN CAST(f.value AS varchar(20)) END) AS MB_por_archivo,
       MAX(CASE WHEN f.name = 'max_rollover_files' THEN CAST(f.value AS varchar(20)) END) AS Archivos
FROM sys.server_event_sessions s
JOIN sys.server_event_session_targets t ON t.event_session_id = s.event_session_id
JOIN sys.server_event_session_fields  f ON f.event_session_id = s.event_session_id AND f.object_id = t.target_id
WHERE s.name IN ('system_health', 'AlwaysOn_health')
GROUP BY s.name;

SELECT name AS SesionesActivas FROM sys.dm_xe_sessions ORDER BY name;
GO
