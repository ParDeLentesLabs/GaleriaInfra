# =====================================================================================================
#  Respaldo diario de la base de QA (GaleriaQA) en esta PC.
#  Lo corre la tarea programada «Galeria - respaldo diario de QA» (instalar-tarea.ps1); también se puede
#  correr a mano:  powershell -ExecutionPolicy Bypass -File D:\1_CODE\1_ProyectoGaleia\Infra\respaldos\respaldo-qa.ps1
#
#  1. Pide a QA un respaldo nuevo (galeria-respaldo-qa.sh: comprimido, verificado, COPY_ONLY).
#  2. Lo baja a la carpeta de respaldos y compara tamaño y huella SHA-256 con el del servidor.
#  3. Borra los de más de 30 días (por la fecha del nombre).
#  4. Anota todo en respaldos.log y deja el estado para la wiki local (Wiki\datos\respaldos.js).
#  Ninguna clave pasa por esta PC: la de la base se usa dentro del contenedor de QA.
# =====================================================================================================
param(
    [string]$Destino = 'D:\Respaldos\GaleriaQA',
    [int]$Dias = 30
)
$ErrorActionPreference = 'Stop'
$QA = '149.34.48.63'
$RAIZ = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$ESTADO_WIKI = Join-Path $RAIZ 'Wiki\datos\respaldos.js'
$LOG = Join-Path $Destino 'respaldos.log'
$UTF8 = New-Object System.Text.UTF8Encoding $false

New-Item -ItemType Directory -Force -Path $Destino | Out-Null

function Anotar([string]$texto) {
    [System.IO.File]::AppendAllText($LOG, ('{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $texto) + "`r`n", $UTF8)
}

# El cliente SSH de Windows y, si faltara, el de Git.
function Programa([string]$nombre) {
    foreach ($p in "C:\Windows\System32\OpenSSH\$nombre.exe", "C:\Program Files\Git\usr\bin\$nombre.exe") { if (Test-Path $p) { return $p } }
    throw "no se encontró $nombre.exe"
}

# Corre un programa y devuelve su salida y su código (stderr junto, sin que PowerShell lo convierta en error).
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

function Escribir-EstadoWiki([string]$resultado, [string]$mensaje) {
    $archivos = Get-ChildItem -Path $Destino -Filter 'GaleriaQA_*.bak' | Sort-Object Name -Descending | ForEach-Object {
        $sha = ''
        $marca = Join-Path $Destino ($_.Name + '.sha256')
        if (Test-Path $marca) { $sha = ([System.IO.File]::ReadAllText($marca)).Trim().Substring(0, 12) }
        [ordered]@{ nombre = $_.Name; fecha = $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm'); mb = [math]::Round($_.Length / 1MB, 2); sha = $sha }
    }
    $estado = [ordered]@{
        actualizado = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        resultado   = $resultado
        mensaje     = $mensaje
        carpeta     = $Destino
        dias        = $Dias
        archivos    = @($archivos)
    }
    New-Item -ItemType Directory -Force -Path (Split-Path $ESTADO_WIKI) | Out-Null
    $js = '// Lo escribe Infra\respaldos\respaldo-qa.ps1 en cada respaldo; no editar a mano.' + "`r`n" +
          'window.ESTADO_RESPALDOS = ' + ($estado | ConvertTo-Json -Depth 4) + ';' + "`r`n"
    [System.IO.File]::WriteAllText($ESTADO_WIKI, $js, $UTF8)
}

$codigoSalida = 0
$resultado = 'ok'
$mensaje = ''
try {
    Anotar '--- respaldo de QA: inicio'
    $ssh = Programa 'ssh'
    $scp = Programa 'scp'

    # 1. Respaldo nuevo en el servidor
    $r = Ejecutar $ssh @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=30', "root@$QA", '/usr/local/sbin/galeria-respaldo-qa.sh')
    if ($r.codigo -ne 0) { throw "QA no pudo hacer el respaldo (código $($r.codigo)): $($r.errores)" }
    $partes = ($r.salida -split "`n" | Select-Object -Last 1).Trim().Split('|')
    if ($partes.Count -ne 3) { throw "respuesta inesperada de QA: $($r.salida)" }
    $nombre, $bytes, $hash = $partes
    if ($nombre -notmatch '^GaleriaQA_\d{8}_\d{4}\.bak$') { throw "nombre inesperado: $nombre" }

    # 2. Bajarlo y comprobar que llegó entero
    $local = Join-Path $Destino $nombre
    # El scp de Git leería «D:» como el nombre de un servidor: a ese se le pasa la ruta como /d/...
    $rutaScp = if ($scp -like '*\Git\*') { '/' + $local.Substring(0, 1).ToLower() + ($local.Substring(2) -replace '\\', '/') } else { $local }
    $r = Ejecutar $scp @('-q', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=30', "root@${QA}:/data/galeria/qa/backups/$nombre", $rutaScp)
    if ($r.codigo -ne 0) { throw "no se pudo bajar $nombre (código $($r.codigo)): $($r.errores)" }
    $hLocal = (Get-FileHash -Path $local -Algorithm SHA256).Hash.ToLower()
    if ((Get-Item $local).Length -ne [long]$bytes -or $hLocal -ne $hash) {
        Remove-Item $local -Force
        throw "el archivo bajado no coincide con el del servidor ($nombre): se borró para no guardar una copia dañada"
    }
    [System.IO.File]::WriteAllText($local + '.sha256', $hLocal, $UTF8)
    $mensaje = '{0} · {1} MB · verificado en QA y huella igual en la PC' -f $nombre, [math]::Round([long]$bytes / 1MB, 2)
    Anotar "listo: $mensaje"
}
catch {
    $resultado = 'error'
    $mensaje = $_.Exception.Message
    $codigoSalida = 1
    Anotar "ERROR: $mensaje"
}

# 3. Los de más de $Dias días se borran (fecha del nombre: GaleriaQA_AAAAMMDD_HHMM.bak)
try {
    $limite = (Get-Date).Date.AddDays(-$Dias)
    Get-ChildItem -Path $Destino -Filter 'GaleriaQA_*.bak' | ForEach-Object {
        if ($_.Name -match '^GaleriaQA_(\d{8})_') {
            $fecha = [datetime]::ParseExact($Matches[1], 'yyyyMMdd', $null)
            if ($fecha -lt $limite) {
                Remove-Item $_.FullName -Force
                Remove-Item ($_.FullName + '.sha256') -Force -ErrorAction SilentlyContinue
                Anotar "borrado por tener más de $Dias días: $($_.Name)"
            }
        }
    }
    # El registro guarda las últimas 2000 líneas
    $lineas = [System.IO.File]::ReadAllLines($LOG, $UTF8)
    if ($lineas.Count -gt 2000) { [System.IO.File]::WriteAllLines($LOG, $lineas[-2000..-1], $UTF8) }
}
catch { Anotar "aviso al limpiar: $($_.Exception.Message)" }

# 4. Estado para la wiki local
try { Escribir-EstadoWiki $resultado $mensaje } catch { Anotar "aviso al escribir el estado de la wiki: $($_.Exception.Message)" }
exit $codigoSalida
