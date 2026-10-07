# Registra (o actualiza) en esta PC la tarea programada del respaldo diario de QA.
#   powershell -ExecutionPolicy Bypass -File D:\1_CODE\1_ProyectoGaleia\Infra\respaldos\instalar-tarea.ps1 [-Hora 13:00]
# Corre como el usuario de Windows (usa su llave SSH), sin ventana, todos los días a la hora indicada; si a esa
# hora la PC estaba apagada, corre apenas se prenda. Si falla (sin internet, por ejemplo) se reintenta 3 veces,
# cada 15 minutos.
param([string]$Hora = '13:00')
$ErrorActionPreference = 'Stop'
$carpeta = $PSScriptRoot
$accion = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + (Join-Path $carpeta 'lanzar-oculto.vbs') + '"') -WorkingDirectory $carpeta
$disparador = New-ScheduledTaskTrigger -Daily -At $Hora
$ajustes = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 15) -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName 'Galeria - respaldo diario de QA' -TaskPath '\Galeria\' -Action $accion -Trigger $disparador `
    -Settings $ajustes -Principal $principal -Force `
    -Description 'Respaldo diario de la base de QA (GaleriaQA) en D:\Respaldos\GaleriaQA; guarda 30 días. Ver la wiki local: D:\1_CODE\1_ProyectoGaleia\Wiki\index.html' | Out-Null
"Tarea lista: todos los días a las $Hora (o apenas se prenda la PC si a esa hora estaba apagada)."
