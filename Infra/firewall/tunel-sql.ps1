# Túnel SSH hacia los SQL Server de dev y de QA: la única forma de llegar a sus bases desde esta PC.
#
# Desde el 03/10/2026 el 1433 de los dos servidores está cerrado a internet, también para la IP de esta casa
# (galeria-firewall.sh, lista «solo-servidor»). A cada base llegan solo las aplicaciones de su propio servidor y,
# desde aquí, quien tenga la llave SSH de esta PC (~/.ssh/id_rsa): esa llave es lo que autentica a esta PC,
# además del usuario y la clave del SQL. Los túneles escuchan solo en 127.0.0.1: otro equipo de la casa no los ve.
#
#   dev  ->  127.0.0.1,14331   (GaleriaDev y las copias de prueba, como Galeria123)
#   QA   ->  127.0.0.1,14332   (GaleriaQA)
#
# Uso:  .\Infra\firewall\tunel-sql.ps1              levanta los que falten y muestra cómo quedaron
#       .\Infra\firewall\tunel-sql.ps1 -Silencioso  solo avisa si algo falla (lo usa start-dev.ps1)
#       .\Infra\firewall\tunel-sql.ps1 -Cerrar      los cierra
#
# Cada túnel lo vigila un PowerShell oculto que lo vuelve a abrir si se corta (cambio de red, reinicio del
# servidor). Sigue abierto aunque se cierre `dev`, hasta apagar la PC o usar -Cerrar.
param([switch]$Silencioso, [switch]$Cerrar)

$tuneles = @(
    [pscustomobject]@{ Nombre = 'dev'; Servidor = '38.250.161.89'; Puerto = 14331 },
    [pscustomobject]@{ Nombre = 'QA';  Servidor = '149.34.48.63';  Puerto = 14332 }
)

function Escuchando([int]$puerto) {
    [bool](Get-NetTCPConnection -LocalAddress 127.0.0.1 -LocalPort $puerto -State Listen -ErrorAction SilentlyContinue)
}

# El vigilante (powershell.exe) y su ssh.exe llevan el reenvío en la línea de comandos: así se los encuentra.
function Procesos([int]$puerto) {
    Get-CimInstance Win32_Process -Filter "Name='ssh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine.Contains("127.0.0.1:$($puerto):127.0.0.1:1433") }
}

if ($Cerrar) {
    foreach ($t in $tuneles) {
        $p = @(Procesos $t.Puerto)
        $p | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        Write-Host "  [túnel SQL] $($t.Nombre): cerrado ($($p.Count) procesos)" -ForegroundColor DarkGray
    }
    return
}

foreach ($t in $tuneles) {
    if (-not (Escuchando $t.Puerto)) {
        # Por si quedó un vigilante sin túnel (p. ej. la red estaba caída), se lo reemplaza.
        Procesos $t.Puerto | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        $ssh = 'ssh -N -o BatchMode=yes -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 ' +
               "-o ConnectTimeout=10 -L 127.0.0.1:$($t.Puerto):127.0.0.1:1433 root@$($t.Servidor)"
        $vigilante = 'while ($true) { ' + $ssh + '; Start-Sleep -Seconds 5 }'
        Start-Process powershell.exe -WindowStyle Hidden -ArgumentList '-NoProfile', '-NonInteractive', '-Command', $vigilante | Out-Null
        for ($i = 0; $i -lt 30 -and -not (Escuchando $t.Puerto); $i++) { Start-Sleep -Milliseconds 300 }
    }

    if (Escuchando $t.Puerto) {
        if (-not $Silencioso) { Write-Host "  [túnel SQL] $($t.Nombre): 127.0.0.1,$($t.Puerto) -> $($t.Servidor)" -ForegroundColor DarkGray }
    } else {
        Write-Host "  [túnel SQL] $($t.Nombre): no se pudo abrir (¿sin internet o sin acceso SSH a $($t.Servidor)?). Se reintenta solo cada 5 s." -ForegroundColor Yellow
    }
}
