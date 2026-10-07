using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Win32;

namespace MonitorRed;

/// <summary>
/// Lo que se recuerda entre una vez y otra, en %LOCALAPPDATA%\MonitorRed\config.json: dónde quedó el gadget, si va
/// siempre visible o achicado, la última ruta buena y, si hiciera falta, qué direcciones medir (si se dejan vacías, se
/// descubren solas).
/// </summary>
public sealed class Configuracion
{
    public static string Carpeta { get; } =
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "MonitorRed");

    private static string Archivo => Path.Combine(Carpeta, "config.json");

    private static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        WriteIndented = true,
    };

    public double? X { get; set; }
    public double? Y { get; set; }
    public bool SiempreVisible { get; set; } = true;
    public bool Compacto { get; set; }

    /// <summary>Vacías: se descubren con un traceroute al arrancar y cuando cambia la red.</summary>
    public string? RouterIntermedio { get; set; }
    public string? RouterPrincipal { get; set; }
    public string? Proveedor { get; set; }
    public string[]? Dns { get; set; }

    public string[] Internet { get; set; } = ["1.1.1.1", "8.8.8.8"];
    public string NombreDns { get; set; } = "www.google.com";

    /// <summary>La última ruta que se encontró completa: sirve si el gadget arranca con internet ya caído.</summary>
    public RutaConocida? RutaConocida { get; set; }

    /// <summary>LoL: el servidor de la última partida (se actualiza solo con el registro del juego), un router de Riot
    /// en Miami para ver su red, la referencia UDP y, si el juego no está en la carpeta de siempre, dónde está.</summary>
    public string? LolServidor { get; set; }
    public string LolRiot { get; set; } = "104.160.151.149";
    public string LolReferencia { get; set; } = "8.8.8.8";
    public string? LolCarpeta { get; set; }

    /// <summary>En las pruebas (<c>--captura</c>, <c>--diagnostico</c>) no se escribe nada.</summary>
    [JsonIgnore]
    public bool SoloLectura { get; set; }

    public static Configuracion Cargar()
    {
        try
        {
            if (File.Exists(Archivo))
                return JsonSerializer.Deserialize<Configuracion>(File.ReadAllText(Archivo), Json) ?? new Configuracion();
        }
        catch (Exception ex) when (ex is IOException or JsonException or UnauthorizedAccessException)
        {
        }

        return new Configuracion();
    }

    public void Guardar()
    {
        if (SoloLectura) return;
        try
        {
            Directory.CreateDirectory(Carpeta);
            File.WriteAllText(Archivo, JsonSerializer.Serialize(this, Json));
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
        }
    }

    private const string ClaveInicio = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string NombreInicio = "MonitorRed";

    /// <summary>Abrir el gadget al iniciar Windows: una entrada en el inicio del usuario (sin permisos de administrador).</summary>
    public static bool AbrirAlIniciar
    {
        get
        {
            using var clave = Registry.CurrentUser.OpenSubKey(ClaveInicio);
            return clave?.GetValue(NombreInicio) is string;
        }
        set
        {
            using var clave = Registry.CurrentUser.CreateSubKey(ClaveInicio);
            if (value && Environment.ProcessPath is { } exe)
                clave.SetValue(NombreInicio, $"\"{exe}\"");
            else
                clave.DeleteValue(NombreInicio, throwOnMissingValue: false);
        }
    }
}

/// <summary>Tus routers y el primer salto del proveedor, tal como se encontraron con esa puerta de enlace.</summary>
public sealed record RutaConocida(string Puerta, string? Intermedio, string? Principal, string? Proveedor, int SaltoProveedor = 0);

/// <summary>Errores inesperados en %LOCALAPPDATA%\MonitorRed\errores.log (el gadget sigue funcionando).</summary>
public static class Bitacora
{
    private static string Archivo => Path.Combine(Configuracion.Carpeta, "errores.log");

    public static void Anotar(Exception ex)
    {
        try
        {
            Directory.CreateDirectory(Configuracion.Carpeta);
            if (File.Exists(Archivo) && new FileInfo(Archivo).Length > 1_000_000) File.Move(Archivo, Archivo + ".anterior", overwrite: true);
            File.AppendAllText(Archivo, $"{DateTime.Now:dd/MM/yyyy HH:mm:ss} {ex}{Environment.NewLine}");
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
        }
    }
}
