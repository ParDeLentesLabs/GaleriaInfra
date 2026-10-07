# Agrega la IP pública actual de esta PC a la lista de IP que pueden entrar a los puertos cerrados (SQL,
# APIs, frontends) de dev y de QA y vuelve a aplicar el firewall. La IP de la PC es dinámica: start-dev.ps1 lo llama
# al arrancar, así el backend local no se queda sin base cuando la IP cambia.
# Uso:  .\Infra\firewall\permitir-mi-ip.ps1            (muestra lo que hace)
#       .\Infra\firewall\permitir-mi-ip.ps1 -Silencioso (solo avisa si algo falla)
param([switch]$Silencioso)

$servidores = @('38.250.161.89', '149.34.48.63')

try {
    $ip = (Invoke-RestMethod -Uri 'https://api.ipify.org' -TimeoutSec 8).ToString().Trim()
} catch {
    Write-Host "  [firewall] No se pudo averiguar la IP pública de esta PC: $($_.Exception.Message)" -ForegroundColor Yellow
    return
}
if ($ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
    Write-Host "  [firewall] Respuesta inesperada al averiguar la IP: '$ip'" -ForegroundColor Yellow
    return
}

foreach ($s in $servidores) {
    $salida = & ssh -o BatchMode=yes -o ConnectTimeout=8 "root@$s" "/usr/local/sbin/galeria-firewall.sh permitir $ip" 2>&1
    $texto = ($salida | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) {
        Write-Host "  [firewall] $s no respondió ($texto). Si el backend no conecta a la base, vuelve a correr este script." -ForegroundColor Yellow
    } elseif (-not $Silencioso -or $texto -match 'agregada') {
        Write-Host "  [firewall] $s : $(($texto -split "`n")[0])" -ForegroundColor DarkGray
    }
}
