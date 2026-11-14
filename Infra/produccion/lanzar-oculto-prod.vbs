' Corre respaldo-prod.ps1 sin abrir ninguna ventana (lo usa la tarea programada «Galeria - respaldo diario de PRODUCCION»).
' Devuelve el mismo código que el script: si falla, la tarea lo reintenta.
Set sh = CreateObject("WScript.Shell")
carpeta = CreateObject("Scripting.FileSystemObject").GetParentFolderName(WScript.ScriptFullName)
rc = sh.Run("powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & carpeta & "\respaldo-prod.ps1""", 0, True)
WScript.Quit rc
