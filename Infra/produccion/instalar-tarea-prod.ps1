# Registra (o actualiza) en esta PC la tarea programada de la copia diaria de PRODUCCIÓN.
#   powershell -ExecutionPolicy Bypass -File D:\1_CODE\1_ProyectoGaleia\Infra\produccion\instalar-tarea-prod.ps1 [-Hora 13:30]
# Igual que la de QA: como el usuario de Windows (su llave SSH), sin ventana; si la PC estaba apagada, corre al prenderla;
# 3 reintentos cada 15 minutos. Instalarla recién cuando exista el respaldo en el servidor («pase.sh respaldos --aplicar»).
param([string]$Hora = '13:30')
$ErrorActionPreference = 'Stop'
$carpeta = $PSScriptRoot
$accion = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + (Join-Path $carpeta 'lanzar-oculto-prod.vbs') + '"') -WorkingDirectory $carpeta
$disparador = New-ScheduledTaskTrigger -Daily -At $Hora
$ajustes = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 15) -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName 'Galeria - respaldo diario de PRODUCCION' -TaskPath '\Galeria\' -Action $accion -Trigger $disparador `
    -Settings $ajustes -Principal $principal -Force `
    -Description 'Copia diaria de producción (GaleriaProd + archivos) en D:\Respaldos\GaleriaProd; guarda 90 días. Ver la wiki local.' | Out-Null
"Tarea lista: todos los días a las $Hora (o apenas se prenda la PC si a esa hora estaba apagada)."
