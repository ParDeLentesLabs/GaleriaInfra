# Compila el gadget «Monitor de red» y crea el acceso directo en el escritorio.
#
#   powershell -ExecutionPolicy Bypass -File Infra\monitor-red\construir.ps1
#
# Deja MonitorRed.exe en Infra\monitor-red\app (un solo archivo; usa el .NET 10 Desktop Runtime que ya está instalado).
# Si el gadget está abierto, primero lo cierra (si no, Windows no deja reemplazar el .exe) y al final lo vuelve a abrir.

$ErrorActionPreference = 'Stop'
$aqui = $PSScriptRoot
$app = Join-Path $aqui 'app'
$exe = Join-Path $app 'MonitorRed.exe'

$abierto = Get-Process -Name MonitorRed -ErrorAction SilentlyContinue
if ($abierto) {
    $abierto | Stop-Process -Force
    Start-Sleep -Milliseconds 500
}

if (-not (Test-Path (Join-Path $aqui 'monitor-red.ico'))) {
    python (Join-Path $aqui 'icono.py')
}

dotnet publish (Join-Path $aqui 'MonitorRed.csproj') -c Release -r win-x64 --no-self-contained `
    -p:PublishSingleFile=true -p:DebugType=none -o $app --nologo -v quiet
if ($LASTEXITCODE -ne 0) { throw "No compiló (código $LASTEXITCODE)." }

$escritorio = [Environment]::GetFolderPath('Desktop')
$acceso = Join-Path $escritorio 'Monitor de red.lnk'
$shell = New-Object -ComObject WScript.Shell
$lnk = $shell.CreateShortcut($acceso)
$lnk.TargetPath = $exe
$lnk.WorkingDirectory = $app
$lnk.IconLocation = "$exe,0"
$lnk.Description = 'Pérdida de paquetes y dónde está el problema: tu PC, tu red (routers) o tu conexión'
$lnk.Save()

Write-Host "Listo: $exe"
Write-Host "Acceso directo: $acceso"

if ($abierto) { Start-Process $exe }
