# Aplica el refuerzo de accesos (fail2ban, SSH, nginx, registros y restricción por país) en dev y/o QA, un paso a la vez,
# desde esta PC. Copia la carpeta Infra/firewall al servidor (/root/refuerzo) y corre refuerzo.sh. Los pasos que pueden dejar
# a alguien afuera (sshd, nginx, geo-aplicar) llevan una reversa automática de 10 minutos en el servidor: este script prueba una
# conexión NUEVA desde la PC y solo si responde la confirma; si algo falla, la reversa devuelve todo sola.
#
#   .\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa -Paso estado
#   .\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa,dev -Paso fail2ban
#   .\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa -Paso sshd          (prueba y confirma)
#   .\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa -Paso nginx         (prueba y confirma)
#   .\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa,dev -Paso logs
#   .\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa,dev -Paso geo       (instala galeria-geo, todavía sin aplicar)
#   .\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa -Paso geo-observar  (solo anota lo que bloquearía)
#   .\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa -Paso geo-aplicar   (bloquea; prueba y confirma)
#   .\Infra\firewall\aplicar-refuerzo.ps1 -Servidor qa -Paso geo-quitar
param(
    [Parameter(Mandatory = $true)][ValidateSet('dev', 'qa')][string[]]$Servidor,
    [Parameter(Mandatory = $true)][ValidateSet('estado', 'fail2ban', 'sshd', 'nginx', 'logs', 'vaciar-logs', 'geo', 'geo-observar', 'geo-aplicar', 'geo-quitar', 'confirmar-sshd', 'confirmar-nginx', 'confirmar-geo')][string]$Paso
)

$ips = @{ dev = '38.250.161.89'; qa = '149.34.48.63' }
$sitios = @{
    dev = @('https://galeriadev.pardelentes.com/', 'https://dev.pardelentes.com/', 'https://app.pardelentes.com/', 'https://gastos.pardelentes.com/')
    qa  = @('https://qa.arrendandogamarra.com/')
}
$aqui = Split-Path -Parent $MyInvocation.MyCommand.Path
$paquete = @('refuerzo.sh', 'jail.local', 'fail2ban', 'nginx', 'galeria_geo.py', 'galeria-geo.service', 'galeria-geo-actualizar.service',
             'galeria-geo-actualizar.timer', 'galeria-geo-sincronizar.service', 'galeria-geo-sincronizar.path')
if (Test-Path (Join-Path $aqui 'geo\peru-ipv4.txt')) { $paquete += 'geo' }

function Invoke-ServerSsh($ip, $comando) {
    & ssh.exe -o BatchMode=yes -o ConnectTimeout=15 "root@$ip" $comando 2>&1 | ForEach-Object { Write-Host "   $_" }
    return $LASTEXITCODE
}

function Copiar-Paquete($ip) {
    if ((Invoke-ServerSsh $ip 'rm -rf /root/refuerzo && mkdir -p /root/refuerzo') -ne 0) { throw "no se pudo preparar /root/refuerzo en $ip" }
    Push-Location $aqui
    try {
        & scp.exe -q -r -o BatchMode=yes @($paquete) "root@${ip}:/root/refuerzo/"
        if ($LASTEXITCODE -ne 0) { throw "scp falló hacia $ip" }
    } finally { Pop-Location }
    [void](Invoke-ServerSsh $ip 'chmod 755 /root/refuerzo/refuerzo.sh')
}

# Una conexión NUEVA desde esta PC (sin reutilizar sesiones abiertas) y una vuelta por los sitios del servidor.
function Probar-Acceso($nombre, $ip) {
    $ok = $true
    & ssh.exe -o BatchMode=yes -o ConnectTimeout=15 -o ControlPath=none "root@$ip" 'echo ssh-ok' 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Host "   [prueba] SSH nuevo a ${ip}: FALLÓ" -ForegroundColor Red; $ok = $false } else { Write-Host "   [prueba] SSH nuevo a ${ip}: ok" -ForegroundColor Green }
    foreach ($url in $sitios[$nombre]) {
        try {
            $r = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 20
            Write-Host "   [prueba] $url -> $($r.StatusCode)" -ForegroundColor Green
        } catch {
            Write-Host "   [prueba] $url -> FALLÓ ($($_.Exception.Message))" -ForegroundColor Red; $ok = $false
        }
    }
    return $ok
}

function Con-Reversa($nombre, $ip, $aplicar, $confirmar) {
    [void](Invoke-ServerSsh $ip $aplicar)
    if ($LASTEXITCODE -ne 0) { Write-Host "   ${nombre}: el paso falló; no se confirma (la reversa de 10 minutos devuelve todo)." -ForegroundColor Red; return }
    if (Probar-Acceso $nombre $ip) {
        [void](Invoke-ServerSsh $ip $confirmar)
        Write-Host "   ${nombre}: confirmado." -ForegroundColor Green
    } else {
        Write-Host "   ${nombre}: la prueba falló: NO se confirma. En 10 minutos el servidor vuelve solo a lo anterior." -ForegroundColor Yellow
    }
}

foreach ($nombre in $Servidor) {
    $ip = $ips[$nombre]
    Write-Host "== $nombre ($ip) · $Paso" -ForegroundColor Cyan
    Copiar-Paquete $ip
    switch ($Paso) {
        'estado'          { [void](Invoke-ServerSsh $ip 'bash /root/refuerzo/refuerzo.sh estado') }
        'fail2ban'        { [void](Invoke-ServerSsh $ip 'bash /root/refuerzo/refuerzo.sh fail2ban') }
        'logs'            { [void](Invoke-ServerSsh $ip 'bash /root/refuerzo/refuerzo.sh logs') }
        'vaciar-logs'     { [void](Invoke-ServerSsh $ip 'bash /root/refuerzo/refuerzo.sh vaciar-logs') }
        'geo'             { [void](Invoke-ServerSsh $ip 'bash /root/refuerzo/refuerzo.sh geo') }
        'sshd'            { Con-Reversa $nombre $ip 'bash /root/refuerzo/refuerzo.sh sshd' 'bash /root/refuerzo/refuerzo.sh confirmar sshd' }
        'nginx'           { Con-Reversa $nombre $ip 'bash /root/refuerzo/refuerzo.sh nginx' 'bash /root/refuerzo/refuerzo.sh confirmar nginx' }
        'geo-observar'    { [void](Invoke-ServerSsh $ip '/usr/local/sbin/galeria-geo aplicar --observar && /usr/local/sbin/galeria-geo confirmar') }
        'geo-aplicar'     { Con-Reversa $nombre $ip '/usr/local/sbin/galeria-geo aplicar --reversa 10' '/usr/local/sbin/galeria-geo confirmar' }
        'geo-quitar'      { [void](Invoke-ServerSsh $ip '/usr/local/sbin/galeria-geo quitar --definitivo') }
        'confirmar-sshd'  { [void](Invoke-ServerSsh $ip 'bash /root/refuerzo/refuerzo.sh confirmar sshd') }
        'confirmar-nginx' { [void](Invoke-ServerSsh $ip 'bash /root/refuerzo/refuerzo.sh confirmar nginx') }
        'confirmar-geo'   { [void](Invoke-ServerSsh $ip '/usr/local/sbin/galeria-geo confirmar') }
    }
}
