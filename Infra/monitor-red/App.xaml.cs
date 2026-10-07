using System.Windows;

namespace MonitorRed;

/// <summary>
/// Arranque. Un solo gadget a la vez (abrirlo de nuevo no duplica la ventana). Opciones para probarlo sin tocar el
/// escritorio: <c>--captura archivo.png [segundos]</c> guarda una imagen del gadget y se cierra,
/// <c>--diagnostico archivo.txt [segundos]</c> guarda el diagnóstico en texto y <c>--simular tramo</c> finge cortes en un
/// tramo (pc, intermedio, principal, proveedor, internet, dns) para ver cómo los explica; <c>--simular lol</c> o
/// <c>lol-red</c> finge microcortes y saltos en el camino a LoL (en Miami o en tu red) y <c>--partida netlog.txt</c>
/// analiza el registro de red de una partida ya jugada; <c>--grande</c> lo muestra entero aunque esté achicado.
/// </summary>
public partial class App : Application
{
    private Mutex? _unico;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        // Dibujar sin la placa de video: para una ventanita que cambia una vez por segundo alcanza de sobra y no carga
        // el controlador de la placa (que solo eso suma decenas de MB de memoria).
        System.Windows.Media.RenderOptions.ProcessRenderMode = System.Windows.Interop.RenderMode.SoftwareOnly;
        DispatcherUnhandledException += (_, ev) =>
        {
            Bitacora.Anotar(ev.Exception);
            ev.Handled = true;
        };
        TaskScheduler.UnobservedTaskException += (_, ev) =>
        {
            Bitacora.Anotar(ev.Exception);
            ev.SetObserved();
        };
        var opciones = Opciones.Leer(e.Args);

        if (!opciones.EsPrueba)
        {
            _unico = new Mutex(true, @"Local\MonitorRed.Gadget", out bool esElPrimero);
            if (!esElPrimero)
            {
                Shutdown();
                return;
            }
        }

        var ventana = new MainWindow(opciones);
        MainWindow = ventana;
        ventana.Show();
    }

    protected override void OnExit(ExitEventArgs e)
    {
        _unico?.Dispose();
        base.OnExit(e);
    }
}

/// <summary>Opciones de la línea de comandos (solo para probar el gadget).</summary>
public sealed record Opciones(string? Captura, string? Diagnostico, int Segundos, Tramo? Simular, string? SimularLol = null,
    string? Partida = null, bool Grande = false)
{
    public bool EsPrueba => Captura is not null || Diagnostico is not null;

    public static Opciones Leer(string[] args)
    {
        string? captura = null, diagnostico = null;
        int segundos = 15;
        Tramo? simular = null;
        string? simularLol = null, partida = null;
        bool grande = false;
        for (int i = 0; i < args.Length; i++)
        {
            switch (args[i].ToLowerInvariant())
            {
                case "--captura" when i + 1 < args.Length:
                    captura = args[++i];
                    if (i + 1 < args.Length && int.TryParse(args[i + 1], out var s1)) { segundos = s1; i++; }
                    break;
                case "--diagnostico" when i + 1 < args.Length:
                    diagnostico = args[++i];
                    if (i + 1 < args.Length && int.TryParse(args[i + 1], out var s2)) { segundos = s2; i++; }
                    break;
                case "--grande":
                    grande = true;
                    break;
                case "--partida" when i + 1 < args.Length:
                    partida = args[++i];
                    break;
                case "--simular" when i + 1 < args.Length && args[i + 1].ToLowerInvariant() is "lol" or "lol-red":
                    simularLol = args[++i].ToLowerInvariant();
                    break;
                case "--simular" when i + 1 < args.Length:
                    simular = args[++i].ToLowerInvariant() switch
                    {
                        "pc" => Tramo.Pc,
                        "intermedio" => Tramo.RouterIntermedio,
                        "principal" => Tramo.RouterPrincipal,
                        "proveedor" => Tramo.Proveedor,
                        "internet" => Tramo.Internet,
                        "dns" => Tramo.Dns,
                        _ => null,
                    };
                    break;
            }
        }

        return new Opciones(captura, diagnostico, Math.Clamp(segundos, 3, 600), simular, simularLol, partida, grande);
    }
}
