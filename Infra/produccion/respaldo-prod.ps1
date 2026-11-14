# =====================================================================================================
#  Copia diaria de PRODUCCIÓN en esta PC: la base (GaleriaProd) y la carpeta de archivos (contratos firmados, fotos,
#  documentos). Lo corre la tarea «Galeria - respaldo diario de PRODUCCION» (instalar-tarea-prod.ps1); también a mano:
#    powershell -ExecutionPolicy Bypass -File D:\1_CODE\1_ProyectoGaleia\Infra\produccion\respaldo-prod.ps1
#
#  1. Pide al servidor un respaldo nuevo (galeria-respaldo-prod.sh completo: comprimido, verificado, + .tar.gz de archivos).
#  2. Baja los dos archivos y compara tamaño y huella SHA-256 con los del servidor.
#  3. Borra los de más de $Dias días (por la fecha del nombre).
#  4. Anota todo en respaldos.log y deja el estado para la wiki local (Wiki\datos\respaldos-prod.js).
#  Ninguna clave pasa por esta PC. El servidor además guarda 7 días y respalda el registro cada 30 minutos.
# =====================================================================================================
param(
    [string]$Destino = 'D:\Respaldos\GaleriaProd',
    [int]$Dias = 90
)
$ErrorActionPreference = 'Stop'
$SERVIDOR = '149.34.48.63'
$REMOTO = '/data/galeria/qa/backups/prod'
$RAIZ = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$ESTADO_WIKI = Join-Path $RAIZ 'Wiki\datos\respaldos-prod.js'
$LOG = Join-Path $Destino 'respaldos.log'
$UTF8 = New-Object System.Text.UTF8Encoding $false

New-Item -ItemType Directory -Force -Path $Destino | Out-Null

function Anotar([string]$texto) {
    [System.IO.File]::AppendAllText($LOG, ('{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $texto) + "`r`n", $UTF8)
}

function Programa([string]$nombre) {
    foreach ($p in "C:\Windows\System32\OpenSSH\$nombre.exe", "C:\Program Files\Git\usr\bin\$nombre.exe") { if (Test-Path $p) { return $p } }
    throw "no se encontró $nombre.exe"
}

function Ejecutar([string]$exe, [string[]]$argumentos) {
    $pi = New-Object System.Diagnostics.ProcessStartInfo
    $pi.FileName = $exe
    $pi.Arguments = ($argumentos | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' '
    $pi.UseShellExecute = $false
    $pi.RedirectStandardOutput = $true
    $pi.RedirectStandardError = $true
    $pi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($pi)
    $salida = $p.StandardOutput.ReadToEndAsync()
    $errores = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    return @{ codigo = $p.ExitCode; salida = $salida.Result.Trim(); errores = $errores.Result.Trim() }
}

# Baja un archivo del servidor y comprueba tamaño y huella; si no coinciden lo borra y falla.
function Bajar([string]$scp, [string]$nombre, [string]$bytes, [string]$hash) {
    $local = Join-Path $Destino $nombre
    $rutaScp = if ($scp -like '*\Git\*') { '/' + $local.Substring(0, 1).ToLower() + ($local.Substring(2) -replace '\\', '/') } else { $local }
    $r = Ejecutar $scp @('-q', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=30', "root@${SERVIDOR}:$REMOTO/$nombre", $rutaScp)
    if ($r.codigo -ne 0) { throw "no se pudo bajar $nombre (código $($r.codigo)): $($r.errores)" }
    $hLocal = (Get-FileHash -Path $local -Algorithm SHA256).Hash.ToLower()
    if ((Get-Item $local).Length -ne [long]$bytes -or $hLocal -ne $hash) {
        Remove-Item $local -Force
        throw "el archivo bajado no coincide con el del servidor ($nombre): se borró para no guardar una copia dañada"
    }
    [System.IO.File]::WriteAllText($local + '.sha256', $hLocal, $UTF8)
    return ('{0} ({1} MB)' -f $nombre, [math]::Round([long]$bytes / 1MB, 2))
}

function Escribir-EstadoWiki([string]$resultado, [string]$mensaje) {
    $archivos = Get-ChildItem -Path $Destino -Filter 'GaleriaProd_*.bak' | Sort-Object Name -Descending | ForEach-Object {
        [ordered]@{ nombre = $_.Name; fecha = $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm'); mb = [math]::Round($_.Length / 1MB, 2) }
    }
    $estado = [ordered]@{
        actualizado = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); resultado = $resultado; mensaje = $mensaje
        carpeta = $Destino; dias = $Dias; archivos = @($archivos)
    }
    New-Item -ItemType Directory -Force -Path (Split-Path $ESTADO_WIKI) | Out-Null
    $js = '// Lo escribe Infra\produccion\respaldo-prod.ps1 en cada respaldo; no editar a mano.' + "`r`n" +
          'window.ESTADO_RESPALDOS_PROD = ' + ($estado | ConvertTo-Json -Depth 4) + ';' + "`r`n"
    [System.IO.File]::WriteAllText($ESTADO_WIKI, $js, $UTF8)
}

$codigoSalida = 0; $resultado = 'ok'; $mensaje = ''
try {
    Anotar '--- respaldo de producción: inicio'
    $ssh = Programa 'ssh'; $scp = Programa 'scp'
    $r = Ejecutar $ssh @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=30', "root@$SERVIDOR", '/usr/local/sbin/galeria-respaldo-prod.sh completo')
    if ($r.codigo -ne 0) { throw "el servidor no pudo hacer el respaldo (código $($r.codigo)): $($r.errores)" }
    $lineas = @($r.salida -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[^|]+\|\d+\|[0-9a-f]{64}$' })
    $base = $lineas | Where-Object { $_ -match '^GaleriaProd_\d{8}_\d{4}\.bak\|' } | Select-Object -First 1
    $arch = $lineas | Where-Object { $_ -match '^archivos_prod_\d{8}_\d{4}\.tar\.gz\|' } | Select-Object -First 1
    if (-not $base -or -not $arch) { throw "respuesta inesperada del servidor: $($r.salida)" }
    $hechos = @()
    foreach ($l in @($base, $arch)) { $n, $b, $h = $l.Split('|'); $hechos += Bajar $scp $n $b $h }
    $mensaje = ($hechos -join ' · ') + ' · verificados en el servidor y con la misma huella en la PC'
    Anotar "listo: $mensaje"
}
catch {
    $resultado = 'error'; $mensaje = $_.Exception.Message; $codigoSalida = 1
    Anotar "ERROR: $mensaje"
}

try {
    $limite = (Get-Date).Date.AddDays(-$Dias)
    Get-ChildItem -Path $Destino -File | Where-Object { $_.Name -match '^(GaleriaProd|archivos_prod)_(\d{8})_' } | ForEach-Object {
        $null = $_.Name -match '_(\d{8})_'
        if ([datetime]::ParseExact($Matches[1], 'yyyyMMdd', $null) -lt $limite) {
            Remove-Item $_.FullName -Force
            Anotar "borrado por tener más de $Dias días: $($_.Name)"
        }
    }
    $lineas = [System.IO.File]::ReadAllLines($LOG, $UTF8)
    if ($lineas.Count -gt 2000) { [System.IO.File]::WriteAllLines($LOG, $lineas[-2000..-1], $UTF8) }
}
catch { Anotar "aviso al limpiar: $($_.Exception.Message)" }

try { Escribir-EstadoWiki $resultado $mensaje } catch { Anotar "aviso al escribir el estado de la wiki: $($_.Exception.Message)" }
exit $codigoSalida
