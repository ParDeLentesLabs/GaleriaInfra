using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;

namespace MonitorRed;

/// <summary>Los tramos que se miden, de adentro (tu PC) hacia afuera (internet). El orden importa: el problema está en el
/// primer tramo que deja de responder cuando internet deja de responder.</summary>
public enum Tramo { Pc, RouterIntermedio, RouterPrincipal, Proveedor, Internet, Dns }

public enum Nivel { Midiendo, Bien, Aviso, Grave }

/// <summary>Qué pasa ahora y dónde, en palabras. <paramref name="Lugar"/>: dónde, si no es uno de los tramos (LoL).</summary>
public sealed record Veredicto(Nivel Nivel, Tramo? Donde, string Titulo, string Texto, string? Lugar = null);

/// <summary>Los últimos intentos de un tramo en un anillo: si respondió y en cuántos milisegundos.</summary>
public sealed class Historial(int capacidad)
{
    private readonly bool[] _ok = new bool[capacidad];
    private readonly int[] _ms = new int[capacidad];
    private int _siguiente;

    public int Cantidad { get; private set; }

    public void Agregar(bool ok, int ms)
    {
        _ok[_siguiente] = ok;
        _ms[_siguiente] = ms;
        _siguiente = (_siguiente + 1) % _ok.Length;
        if (Cantidad < _ok.Length) Cantidad++;
    }

    public void Limpiar()
    {
        _siguiente = 0;
        Cantidad = 0;
    }

    /// <summary>Los últimos <paramref name="n"/> intentos, del más viejo al más nuevo.</summary>
    public IEnumerable<(bool Ok, int Ms)> Ultimos(int n)
    {
        n = Math.Min(n, Cantidad);
        for (int i = n; i > 0; i--)
        {
            int j = (_siguiente - i + _ok.Length) % _ok.Length;
            yield return (_ok[j], _ms[j]);
        }
    }

    public bool? Ultimo => Resultado(0);

    /// <summary>Si respondió hace <paramref name="atras"/> intentos (0 = el último); null si no hay dato.</summary>
    public bool? Resultado(int atras) =>
        atras < 0 || atras >= Cantidad ? null : _ok[(_siguiente - 1 - atras + _ok.Length) % _ok.Length];

    public (int Perdidos, int Total) Perdida(int n)
    {
        int perdidos = 0, total = 0;
        foreach (var (ok, _) in Ultimos(n))
        {
            total++;
            if (!ok) perdidos++;
        }

        return (perdidos, total);
    }

    public double PorcentajePerdida(int n)
    {
        var (perdidos, total) = Perdida(n);
        return total == 0 ? 0 : 100.0 * perdidos / total;
    }

    /// <summary>La mediana de los que respondieron (más estable que el promedio ante un pico suelto).</summary>
    public double? Latencia(int n)
    {
        var ms = Ultimos(n).Where(x => x.Ok).Select(x => x.Ms).OrderBy(x => x).ToList();
        return ms.Count == 0 ? null : ms[ms.Count / 2];
    }

    /// <summary>Cuántos intentos seguidos se perdieron al final.</summary>
    public int PerdidosSeguidos()
    {
        int seguidos = 0;
        while (Resultado(seguidos) == false) seguidos++;
        return seguidos;
    }
}

/// <summary>Un tramo de la ruta: lo que se le pregunta y lo que contestó.</summary>
public sealed class Nodo(Tramo tramo, string nombre, string ayuda)
{
    public Tramo Tramo { get; } = tramo;
    public string Nombre { get; set; } = nombre;
    public string Ayuda { get; } = ayuda;
    public string Detalle { get; set; } = "";
    public IPAddress? Ip { get; set; }

    /// <summary>Falso si ese tramo no existe en esta red (por ejemplo, un solo router).</summary>
    public bool Aplica { get; set; } = true;

    /// <summary>El equipo descarta los pings (pero el tráfico pasa): no se usa para decidir.</summary>
    public bool NoContestaPing { get; set; }

    /// <summary>Si es mayor que 0, se mide como un traceroute: un ping a internet que muere en ese salto (lo usa el
    /// proveedor, que suele descartar los pings directos pero sí avisa cuando un paquete muere en él).</summary>
    public int Ttl { get; set; }

    public Historial Historial { get; } = new(3600);
}

/// <summary>Un corte: desde cuándo, hasta cuándo, cuántos intentos se perdieron y en qué tramo fue.</summary>
public sealed class Corte(DateTime inicio, long tick)
{
    public DateTime Inicio { get; } = inicio;
    public long Tick { get; } = tick;
    public DateTime Fin { get; set; } = inicio;
    public int Perdidos { get; set; }
    public Tramo Donde { get; set; } = Tramo.Internet;
    public int Segundos => (int)Math.Max(1, Math.Round((Fin - Inicio).TotalSeconds) + 1);
}

/// <summary>
/// Mide cada segundo los tramos entre tu PC e internet y decide dónde se pierden los paquetes. Corre en el hilo de la
/// ventana: los pings son asíncronos y no la traban.
/// </summary>
public sealed class Medicion
{
    /// <summary>El «último minuto»: 60 intentos, uno por segundo.</summary>
    public const int Ventana = 60;

    /// <summary>El DNS se consulta cada 5 segundos: 12 consultas en un minuto.</summary>
    public const int VentanaDns = 12;

    private static readonly CultureInfo Es = CultureInfo.GetCultureInfo("es-PE");
    private static readonly byte[] Carga = new byte[32];

    private readonly Configuracion _config;
    private readonly Tramo? _simular;
    private readonly IPAddress[] _destinos;
    private List<IPAddress> _servidoresDns = [];
    private string? _interfazId;
    private IPAddress? _puerta;
    private bool _rutaLista, _forzar;
    private volatile bool _redescubrir, _revisarEnlace = true;
    private bool _enlace;
    private long _tick;
    private long _erroresPrevios = -1;
    private int _erroresMinuto;
    private Corte? _corte, _corteDns;
    private int _seguidosBien;

    public Nodo Pc { get; } = new(Tramo.Pc, "Tu PC",
        "La tarjeta de red de tu PC: que tenga enlace (cable conectado) y dirección. Si se corta aquí, es tu PC, su cable o el equipo al que se conecta.");
    public Nodo RouterIntermedio { get; } = new(Tramo.RouterIntermedio, "Router intermedio",
        "El primer router, al que está conectada tu PC (su puerta de enlace). Si se corta aquí, es ese router o el cable de tu red hasta él.");
    public Nodo RouterPrincipal { get; } = new(Tramo.RouterPrincipal, "Router principal",
        "El router que sale a internet. Si se corta aquí y el intermedio responde, es el router principal o el cable entre los dos.");
    public Nodo Proveedor { get; } = new(Tramo.Proveedor, "Tu conexión",
        "El primer equipo de tu proveedor, ya fuera de tu casa. Si se corta aquí y tus routers responden, es la línea o el proveedor.");
    public Nodo Internet { get; } = new(Tramo.Internet, "Internet",
        "Servidores públicos (1.1.1.1 y 8.8.8.8). Si responden, hay internet.");
    public Nodo Dns { get; } = new(Tramo.Dns, "DNS",
        "El servidor que traduce los nombres (www…) a direcciones; se le pregunta por www.google.com cada 5 segundos. Si falla, las páginas no cargan aunque haya conexión.");

    public IReadOnlyList<Nodo> Nodos => [Pc, RouterIntermedio, RouterPrincipal, Proveedor, Internet, Dns];

    public Veredicto Veredicto { get; private set; } = new(Nivel.Midiendo, null, "Midiendo…", "Buscando tus routers y juntando las primeras muestras.");
    public RegistroCortes Registro { get; }
    public Corte? UltimoCorte { get; private set; }
    public string Ruta { get; private set; } = "";
    public DateTime Desde { get; } = DateTime.Now;

    public event Action? Actualizado;

    /// <summary>La línea de LoL (si el juego está instalado): sus saltos y microcortes recientes entran al veredicto.</summary>
    public MedicionLol? Lol { get; set; }

    public Medicion(Configuracion config, Tramo? simular)
    {
        _config = config;
        _simular = simular;
        Registro = new RegistroCortes(config.SoloLectura);
        _destinos = config.Internet.Select(Ip).OfType<IPAddress>().ToArray();
        if (_destinos.Length == 0) _destinos = [IPAddress.Parse("1.1.1.1"), IPAddress.Parse("8.8.8.8")];
        Internet.Detalle = string.Join(" · ", _destinos.Select(d => d.ToString()));
        NetworkChange.NetworkAddressChanged += (_, _) => _redescubrir = _revisarEnlace = true;
        NetworkChange.NetworkAvailabilityChanged += (_, _) => _redescubrir = _revisarEnlace = true;
    }

    /// <summary>Vuelve a buscar los routers en el próximo segundo (aunque internet esté caído).</summary>
    public void Redescubrir() => _forzar = true;

    /// <summary>El ciclo: busca la ruta y mide una vez por segundo hasta que se cancele.</summary>
    public async Task EmpezarAsync(CancellationToken ct)
    {
        await DescubrirSinFallarAsync();
        Actualizado?.Invoke();
        using var reloj = new PeriodicTimer(TimeSpan.FromSeconds(1));
        try
        {
            while (await reloj.WaitForNextTickAsync(ct))
            {
                try
                {
                    await MedirUnaVezAsync();
                }
                catch (Exception ex)
                {
                    // Un error raro de Windows no debe dejar el gadget congelado: se anota y se sigue midiendo.
                    Bitacora.Anotar(ex);
                }

                Actualizado?.Invoke();
            }
        }
        catch (OperationCanceledException)
        {
        }
    }

    // ── Ruta: qué hay entre tu PC e internet ────────────────────────────────────────

    private async Task DescubrirSinFallarAsync()
    {
        try
        {
            await DescubrirAsync();
        }
        catch (Exception ex)
        {
            Bitacora.Anotar(ex);
        }
    }

    /// <summary>
    /// Busca la ruta con un «traceroute»: los saltos con direcciones de casa (192.168.x.x, 172.16–31.x.x o la puerta de
    /// enlace) antes del primero que no lo es son tus routers; el primero es el intermedio y el último, el principal. El
    /// salto que sigue es tu proveedor. Si el trazado no sale de casa (internet ya estaba caído), vale la última ruta
    /// completa con la misma puerta de enlace. Lo que diga <c>config.json</c> manda.
    /// </summary>
    private async Task DescubrirAsync()
    {
        _redescubrir = false;
        var nic = InterfazConSalida();
        if (nic is null)
        {
            _rutaLista = false;
            Pc.Detalle = "sin conexión de red";
            Ruta = "";
            return;
        }

        _interfazId = nic.Id;
        var propiedades = nic.GetIPProperties();
        var puerta = PuertaDe(propiedades);
        _puerta = puerta;
        var saltos = await TrazarAsync(_destinos[0], 8);

        int afuera = saltos.FindIndex(s => s is not null && !EsDeCasa(s) && !s.Equals(puerta));
        var casa = (afuera < 0 ? saltos : saltos.Take(afuera)).OfType<IPAddress>().Distinct().ToList();
        if (puerta is not null && !casa.Contains(puerta)) casa.Insert(0, puerta);
        var proveedor = afuera >= 0 && !_destinos.Contains(saltos[afuera]!) ? saltos[afuera] : null;
        int saltoProveedor = proveedor is null ? 0 : afuera + 1;

        var conocida = _config.RutaConocida;
        if (afuera < 0 && conocida is not null && conocida.Puerta == puerta?.ToString())
        {
            casa = new[] { conocida.Intermedio, conocida.Principal }.Select(Ip).OfType<IPAddress>().ToList();
            proveedor = Ip(conocida.Proveedor);
            saltoProveedor = conocida.SaltoProveedor;
        }
        else if (afuera >= 0 && puerta is not null)
        {
            var nueva = new RutaConocida(puerta.ToString(), casa.Count >= 2 ? casa[0].ToString() : null,
                casa.Count >= 1 ? casa[^1].ToString() : null, proveedor?.ToString(), saltoProveedor);
            if (nueva != conocida)
            {
                _config.RutaConocida = nueva;
                _config.Guardar();
            }
        }

        var intermedio = Ip(_config.RouterIntermedio) ?? (casa.Count >= 2 ? casa[0] : null);
        var principal = Ip(_config.RouterPrincipal) ?? (casa.Count >= 1 ? casa[^1] : null);
        if (Ip(_config.Proveedor) is { } propio)
        {
            proveedor = propio;
            saltoProveedor = 0;
        }

        Asignar(RouterIntermedio, intermedio, intermedio?.ToString() ?? "no hay: un solo router");
        Asignar(RouterPrincipal, principal, principal?.ToString() ?? "no encontrado");
        RouterPrincipal.Nombre = intermedio is null ? "Router" : "Router principal";
        Asignar(Proveedor, proveedor, proveedor is null ? "no contesta" : $"{proveedor} · proveedor");
        Proveedor.Ttl = saltoProveedor;

        _servidoresDns = _config.Dns?.Select(Ip).OfType<IPAddress>().ToList() is { Count: > 0 } propios
            ? propios
            : propiedades.DnsAddresses.Where(EsIpv4).ToList();
        if (_servidoresDns.Count == 0 && principal is not null) _servidoresDns = [principal];
        Dns.Detalle = string.Join(", ", _servidoresDns);

        Pc.Detalle = $"{nic.Name} · {Velocidad(nic.Speed)}";
        Ruta = string.Join(" → ", new[] { "tu PC", intermedio?.ToString(), principal?.ToString(), proveedor?.ToString(), "internet" }
            .Where(x => x is not null));
        _rutaLista = principal is not null;
    }

    private static void Asignar(Nodo nodo, IPAddress? ip, string detalle)
    {
        if (!Equals(nodo.Ip, ip))
        {
            nodo.Historial.Limpiar();
            nodo.NoContestaPing = false;
        }

        nodo.Ip = ip;
        nodo.Aplica = ip is not null;
        nodo.Detalle = detalle;
    }

    /// <summary>Un traceroute sin permisos de administrador: un ping por cada TTL (todos a la vez), 3 intentos por salto.</summary>
    private static async Task<List<IPAddress?>> TrazarAsync(IPAddress destino, int maxSaltos)
    {
        var saltos = await Task.WhenAll(Enumerable.Range(1, maxSaltos).Select(ttl => SaltoAsync(destino, ttl)));
        int llega = Array.FindIndex(saltos, s => s is not null && s.Equals(destino));
        return (llega >= 0 ? saltos.Take(llega + 1) : saltos).ToList();
    }

    private static async Task<IPAddress?> SaltoAsync(IPAddress destino, int ttl)
    {
        for (int intento = 0; intento < 3; intento++)
        {
            try
            {
                using var ping = new Ping();
                var r = await ping.SendPingAsync(destino, 1000, Carga, new PingOptions(ttl, true));
                if (r.Status is IPStatus.TtlExpired or IPStatus.TimeExceeded or IPStatus.Success) return r.Address;
            }
            catch (Exception ex) when (ex is PingException or InvalidOperationException or SocketException)
            {
            }
        }

        return null;
    }

    /// <summary>La tarjeta por la que Windows sale a internet: la dueña de la dirección local de un socket UDP «conectado»
    /// a 1.1.1.1 (eso no envía nada). Si no se puede saber, la primera activa con puerta de enlace que no sea virtual.</summary>
    private NetworkInterface? InterfazConSalida()
    {
        var activas = NetworkInterface.GetAllNetworkInterfaces()
            .Where(n => n.OperationalStatus == OperationalStatus.Up
                        && n.NetworkInterfaceType is not (NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel)
                        && PuertaDe(n.GetIPProperties()) is not null)
            .ToList();
        try
        {
            using var socket = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
            socket.Connect(_destinos[0], 53);
            if (socket.LocalEndPoint is IPEndPoint local
                && activas.FirstOrDefault(n => n.GetIPProperties().UnicastAddresses.Any(u => u.Address.Equals(local.Address))) is { } nic)
                return nic;
        }
        catch (SocketException)
        {
        }

        return activas.OrderBy(n => n.Description.Contains("Virtual", StringComparison.OrdinalIgnoreCase) ? 1 : 0).FirstOrDefault();
    }

    /// <summary>¿Cambió por dónde se sale (otra tarjeta u otra puerta de enlace)? Entonces hay que buscar la ruta ya mismo.</summary>
    private bool CambioLaSalida()
    {
        var nic = InterfazConSalida();
        return nic is null || nic.Id != _interfazId || !Equals(PuertaDe(nic.GetIPProperties()), _puerta);
    }

    private static IPAddress? PuertaDe(IPInterfaceProperties p) => p.GatewayAddresses.Select(g => g.Address).FirstOrDefault(EsIpv4);

    private static bool EsIpv4(IPAddress a) => a.AddressFamily == AddressFamily.InterNetwork && !a.Equals(IPAddress.Any);

    private static bool EsDeCasa(IPAddress a)
    {
        if (a.AddressFamily != AddressFamily.InterNetwork) return false;
        var b = a.GetAddressBytes();
        return (b[0] == 192 && b[1] == 168) || (b[0] == 172 && b[1] is >= 16 and <= 31);
    }

    private static IPAddress? Ip(string? texto) => IPAddress.TryParse(texto, out var ip) ? ip : null;

    private static string Velocidad(long bps) =>
        bps <= 0 ? "sin enlace" : bps >= 1_000_000_000 ? (bps / 1_000_000_000.0).ToString("0.#", Es) + " Gbps" : $"{bps / 1_000_000} Mbps";

    // ── Medir ───────────────────────────────────────────────────────────────────────

    private async Task MedirUnaVezAsync()
    {
        _tick++;

        // La ruta se vuelve a buscar si cambió la red, cada 10 minutos o, si no se encontró, cada 10 segundos. Durante un
        // corte no (el trazado saldría cortado y se perdería lo que se sabe), salvo que haya cambiado la salida.
        bool caido = Internet.Historial.Ultimo == false;
        if (_forzar
            || (!_rutaLista && _tick % 10 == 0)
            || (_redescubrir && (!caido || CambioLaSalida()))
            || (_tick % 600 == 0 && !caido && _corte is null))
        {
            _forzar = false;
            await DescubrirSinFallarAsync();
        }

        if (_revisarEnlace || _tick % 15 == 0) RevisarEnlace();
        if (_tick % 30 == 0) Registro.Reintentar();

        // Prueba: un corte fingido de 5 segundos cada 15 en el tramo elegido y, como en la vida real, en los de más afuera.
        bool fingido = _simular is not null && _tick % 15 is >= 3 and < 8;
        bool Falla(Tramo t) => fingido && (_simular == Tramo.Dns ? t == Tramo.Dns : t >= _simular);

        Pc.Historial.Agregar(_enlace && !Falla(Tramo.Pc), 0);

        var tareas = new List<Task>
        {
            MedirNodoAsync(RouterPrincipal, Falla(Tramo.RouterPrincipal)),
            MedirInternetAsync(Falla(Tramo.Internet)),
        };
        if (RouterIntermedio.Aplica) tareas.Add(MedirNodoAsync(RouterIntermedio, Falla(Tramo.RouterIntermedio)));
        if (Proveedor.Aplica) tareas.Add(MedirNodoAsync(Proveedor, Falla(Tramo.Proveedor)));
        if (_tick % 5 == 1) tareas.Add(MedirDnsAsync(Falla(Tramo.Dns)));
        await Task.WhenAll(tareas);

        MarcarLosQueNoContestan();
        Veredicto = Evaluar();
        SeguirCortes();
    }

    /// <summary>
    /// ¿La tarjeta tiene enlace y dirección? Preguntarle a Windows por las tarjetas cuesta unos 25 ms de procesador, así
    /// que no se hace cada segundo: cuando Windows avisa que cambió la red (desenchufar el cable avisa en un segundo o dos)
    /// y, por las dudas, cada 15 segundos.
    /// </summary>
    private void RevisarEnlace()
    {
        _revisarEnlace = false;
        var nic = _interfazId is null ? null : NetworkInterface.GetAllNetworkInterfaces().FirstOrDefault(n => n.Id == _interfazId);
        _enlace = nic is not null && nic.OperationalStatus == OperationalStatus.Up
                  && nic.GetIPProperties().UnicastAddresses.Any(u => EsIpv4(u.Address));
        ContarErrores(nic);
    }

    private static async Task<(bool Ok, int Ms)> PingAsync(IPAddress ip, int espera = 1000)
    {
        try
        {
            using var ping = new Ping();
            var r = await ping.SendPingAsync(ip, espera, Carga).ConfigureAwait(false);
            return r.Status == IPStatus.Success ? (true, (int)r.RoundtripTime) : (false, espera);
        }
        catch (Exception ex) when (ex is PingException or InvalidOperationException or SocketException)
        {
            return (false, espera);
        }
    }

    /// <summary>Un ping a <paramref name="destino"/> que muere en el salto <paramref name="ttl"/>: vale si ese salto avisa
    /// que el paquete murió ahí (o si llega). Windows no da la demora de ese aviso, así que se mide con un reloj.</summary>
    private static async Task<(bool Ok, int Ms)> SondearAsync(IPAddress destino, int ttl, int espera = 1000)
    {
        var reloj = Stopwatch.StartNew();
        try
        {
            using var ping = new Ping();
            var r = await ping.SendPingAsync(destino, espera, Carga, new PingOptions(ttl, true)).ConfigureAwait(false);
            return r.Status is IPStatus.TtlExpired or IPStatus.TimeExceeded or IPStatus.Success
                ? (true, (int)reloj.ElapsedMilliseconds)
                : (false, espera);
        }
        catch (Exception ex) when (ex is PingException or InvalidOperationException or SocketException)
        {
            return (false, espera);
        }
    }

    private async Task MedirNodoAsync(Nodo nodo, bool fingirFalla)
    {
        var (ok, ms) = nodo.Ip is null ? (false, 1000)
            : nodo.Ttl > 0 ? await SondearAsync(_destinos[0], nodo.Ttl)
            : await PingAsync(nodo.Ip);
        nodo.Historial.Agregar(ok && !fingirFalla, ms);
    }

    /// <summary>Internet responde si contesta cualquiera de los destinos (que uno solo falle no es un corte).</summary>
    private async Task MedirInternetAsync(bool fingirFalla)
    {
        var resultados = await Task.WhenAll(_destinos.Select(d => PingAsync(d)));
        var buenos = resultados.Where(r => r.Ok).Select(r => r.Ms).ToList();
        Internet.Historial.Agregar(buenos.Count > 0 && !fingirFalla, buenos.Count > 0 ? buenos.Min() : 1000);
    }

    private async Task MedirDnsAsync(bool fingirFalla)
    {
        if (_servidoresDns.Count == 0) return;
        var resultados = await Task.WhenAll(_servidoresDns.Select(s => ConsultarDnsAsync(s, _config.NombreDns)));
        var buenos = resultados.Where(r => r.Ok).Select(r => r.Ms).ToList();
        Dns.Historial.Agregar(buenos.Count > 0 && !fingirFalla, buenos.Count > 0 ? buenos.Min() : 1500);
    }

    /// <summary>
    /// Una consulta DNS directa al servidor (sin la caché de Windows): pide la dirección de <paramref name="nombre"/> y
    /// vale si llega una respuesta sin error y con al menos una dirección.
    /// </summary>
    private static async Task<(bool Ok, int Ms)> ConsultarDnsAsync(IPAddress servidor, string nombre, int espera = 1500)
    {
        var id = (ushort)Random.Shared.Next(1, ushort.MaxValue);
        var pedido = new List<byte> { (byte)(id >> 8), (byte)id, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0 };
        foreach (var parte in nombre.Trim('.').Split('.'))
        {
            pedido.Add((byte)parte.Length);
            pedido.AddRange(Encoding.ASCII.GetBytes(parte));
        }

        pedido.AddRange([0, 0, 1, 0, 1]);
        var reloj = Stopwatch.StartNew();
        try
        {
            using var udp = new UdpClient(AddressFamily.InterNetwork);
            await udp.SendAsync(pedido.ToArray(), pedido.Count, new IPEndPoint(servidor, 53)).ConfigureAwait(false);
            using var tope = new CancellationTokenSource(espera);
            while (true)
            {
                var r = await udp.ReceiveAsync(tope.Token).ConfigureAwait(false);
                var b = r.Buffer;
                if (b.Length < 12 || b[0] != (byte)(id >> 8) || b[1] != (byte)id) continue;
                bool ok = (b[3] & 0x0F) == 0 && ((b[6] << 8) | b[7]) > 0;
                return (ok, (int)reloj.ElapsedMilliseconds);
            }
        }
        catch (Exception ex) when (ex is OperationCanceledException or SocketException)
        {
            return (false, espera);
        }
    }

    /// <summary>Errores de la tarjeta de red en el minuto en curso (paquetes dañados que entran o salen); se cuentan cada
    /// vez que se revisa el enlace.</summary>
    private void ContarErrores(NetworkInterface? nic)
    {
        if (nic is null) return;
        try
        {
            var e = nic.GetIPStatistics();
            long total = e.IncomingPacketsWithErrors + e.OutgoingPacketsWithErrors;
            if (_tick % Ventana == 0) _erroresMinuto = 0;
            if (_erroresPrevios >= 0 && total > _erroresPrevios) _erroresMinuto += (int)(total - _erroresPrevios);
            _erroresPrevios = total;
        }
        catch (NetworkInformationException)
        {
        }
    }

    /// <summary>
    /// Un equipo que descarta casi todos los pings mientras internet funciona no está caído: los ignora para cuidar su
    /// procesador (muchos routers y proveedores lo hacen). Se marca y no se usa para decidir. Durante un corte no se puede
    /// saber, así que queda lo que se sabía.
    /// </summary>
    private void MarcarLosQueNoContestan()
    {
        if (Internet.Historial.PorcentajePerdida(Ventana) > 20) return;
        foreach (var n in new[] { RouterIntermedio, RouterPrincipal, Proveedor })
            n.NoContestaPing = n.Aplica && n.Historial.Cantidad >= 10 && n.Historial.PorcentajePerdida(Ventana) >= 80;
    }

    // ── Decidir dónde está el problema ─────────────────────────────────────────────

    /// <summary>Los tramos que cuentan para decidir, de adentro hacia afuera.</summary>
    private List<Nodo> Cadena() =>
        new[] { Pc, RouterIntermedio, RouterPrincipal, Proveedor, Internet }.Where(n => n.Aplica && !n.NoContestaPing).ToList();

    /// <summary>
    /// Dónde está el problema, mirando los segundos en que internet no respondió (<paramref name="malos"/>, contados hacia
    /// atrás desde el último): es el primer tramo, de adentro hacia afuera, que también falló en al menos la mitad de esos
    /// segundos y bastante más que en los segundos buenos (así no se culpa a un equipo que descarta pings por su cuenta).
    /// Si ninguno, el problema está más allá de lo que se ve: en internet.
    /// </summary>
    private Nodo Culpable(IReadOnlyCollection<int> malos)
    {
        var buenos = Enumerable.Range(0, Math.Min(Ventana, Internet.Historial.Cantidad))
            .Where(i => Internet.Historial.Resultado(i) == true).ToList();
        foreach (var n in Cadena())
        {
            if (n.Tramo == Tramo.Internet) break;
            double enMalos = Tasa(n, malos), enBuenos = Tasa(n, buenos);
            if (enMalos >= 0.5 && enMalos - enBuenos >= 0.4) return n;
        }

        return Internet;
    }

    /// <summary>En qué proporción de esos segundos falló el tramo (sin contar los segundos en que no se midió).</summary>
    private static double Tasa(Nodo n, IEnumerable<int> segundos)
    {
        int medidos = 0, fallas = 0;
        foreach (var i in segundos)
        {
            if (n.Historial.Resultado(i) is not bool ok) continue;
            medidos++;
            if (!ok) fallas++;
        }

        return medidos == 0 ? 0 : (double)fallas / medidos;
    }

    private Veredicto Evaluar()
    {
        if (!_rutaLista && Pc.Historial.Ultimo != false)
            return new(Nivel.Midiendo, null, "Buscando la red…", "Todavía no se encontró la salida a internet de esta PC.");
        if (Internet.Historial.Cantidad < 5)
            return new(Nivel.Midiendo, null, "Midiendo…", "Juntando las primeras muestras.");

        // Ahora mismo: sin enlace, o dos segundos seguidos sin internet.
        int seguidos = Internet.Historial.PerdidosSeguidos();
        if (Pc.Historial.Ultimo == false || seguidos >= 2)
        {
            var donde = Pc.Historial.Ultimo == false ? Pc : Culpable(Enumerable.Range(0, seguidos).ToList());
            return new(Nivel.Grave, donde.Tramo, "Sin internet", Explicar(donde, ahora: true));
        }

        // Último minuto: con 2 o más paquetes perdidos (uno suelto es ruido).
        double perdida = Internet.Historial.PorcentajePerdida(Ventana);
        if (perdida >= 2)
        {
            var malos = Enumerable.Range(0, Math.Min(Ventana, Internet.Historial.Cantidad))
                .Where(i => Internet.Historial.Resultado(i) == false).ToList();
            var donde = Culpable(malos);
            var nivel = perdida >= 20 ? Nivel.Grave : Nivel.Aviso;
            return new(nivel, donde.Tramo, $"Pérdida {Porcentaje(perdida)}", Explicar(donde, ahora: false));
        }

        var (dnsPerdidas, dnsTotal) = Dns.Historial.Perdida(VentanaDns);
        if (dnsTotal >= 3 && dnsPerdidas >= 2)
            return new(Nivel.Aviso, Tramo.Dns, "Falla el DNS",
                $"Hay conexión, pero el DNS ({string.Join(", ", _servidoresDns)}) no respondió {dnsPerdidas} de las últimas {dnsTotal} " +
                "consultas: las páginas pueden no cargar. Si sigue, reinicia el router.");

        if (Internet.Historial.Latencia(Ventana) is double latencia && latencia > 150)
        {
            var lenta = new[] { RouterIntermedio, RouterPrincipal }
                .FirstOrDefault(n => n.Aplica && !n.NoContestaPing && n.Historial.Latencia(Ventana) > 50);
            return new(Nivel.Aviso, lenta?.Tramo ?? Tramo.Proveedor, "Internet lento",
                lenta is not null
                    ? $"Internet tarda {latencia:0} ms y la demora ya empieza en el {lenta.Nombre.ToLowerInvariant()} ({lenta.Ip}): tu red está saturada (alguna descarga o copia)."
                    : $"Internet tarda {latencia:0} ms (lo normal es menos de 60) y tus routers responden rápido: la demora es de tu conexión.");
        }

        if (Lol?.Reciente(TimeSpan.FromSeconds(30)) is { } lol)
            return new(Nivel.Aviso, null, lol.EsCorte ? "Microcorte en LoL" : "Lag en LoL", ExplicarLol(lol), lol.Donde);

        if (_erroresMinuto >= 3)
            return new(Nivel.Aviso, Tramo.Pc, "Errores de la tarjeta",
                $"La tarjeta de red tuvo {_erroresMinuto} paquetes con error en el último minuto: revisa el cable o el puerto.");

        return new(Nivel.Bien, null, "Todo bien", "Sin pérdida en el último minuto: tu PC, tus routers y tu conexión responden.");
    }

    private string Explicar(Nodo n, bool ahora) => n.Tramo switch
    {
        Tramo.Pc => ahora
            ? "Tu PC no tiene enlace de red: revisa el cable, el puerto o la tarjeta, y que el router o switch al que se conecta esté encendido."
            : "Tu PC perdió el enlace de red por momentos: revisa el cable, el puerto o el controlador de la tarjeta de red.",
        Tramo.RouterIntermedio =>
            $"Tu PC tiene enlace pero no llega al router intermedio ({n.Ip}): es ese router o el cable hasta él. Reinícialo o cambia el cable.",
        Tramo.RouterPrincipal => RouterIntermedio.Aplica
            ? $"El router intermedio responde y el principal ({n.Ip}) no: es el router principal o el cable entre los dos. Reinícialo o revisa ese cable."
            : $"Tu PC tiene enlace pero el router ({n.Ip}) no responde: es el router o el cable hasta él. Reinícialo o revisa ese cable.",
        Tramo.Proveedor =>
            $"Tus routers responden, pero se corta al salir a tu proveedor ({n.Ip}): es la línea, el módem o el proveedor. Si sigue, llama al proveedor.",
        _ => Proveedor.Aplica && !Proveedor.NoContestaPing
            ? "Tus routers y tu proveedor responden; se corta más adelante, en la red del proveedor. Si sigue, llama al proveedor."
            : "Tus routers responden pero no llega a internet: es tu conexión (la línea, el módem o el proveedor). Si sigue, llama al proveedor.",
    };

    private static string ExplicarLol(EventoLol e)
    {
        string que = e.EsCorte
            ? $"La partida perdió contacto {MedicionLol.Segundos(e.DuracionMs)} a las {e.Inicio:HH:mm:ss}."
            : e.EnCurso
                ? $"El ping a LoL está en {e.PicoMs} ms (lo normal es {e.NormalMs}) desde las {e.Inicio:HH:mm:ss}."
                : $"El ping a LoL subió de {e.NormalMs} a {e.PicoMs} ms durante {MedicionLol.Segundos(e.DuracionMs)} a las {e.Inicio:HH:mm:ss}.";
        string quien = e.Donde.StartsWith("tu red")
            ? e.TraficoMbps >= 50
                ? $" Fue en tu red y esta PC bajaba {e.TraficoMbps:0} Mbps: una descarga o un video."
                : " Fue en tu red: ¿alguien descarga o ve videos? Si sigue, reinicia ese router."
            : e.Donde.StartsWith("tu proveedor")
                ? " No es tu PC ni tu red: es tu proveedor."
                : " No es tu conexión: es Riot.";
        return que + quien;
    }

    public static string Porcentaje(double p) =>
        p < 0.05 ? "0 %" : p.ToString(p < 10 ? "0.#" : "0", Es) + " %";

    // ── Cortes ──────────────────────────────────────────────────────────────────────

    /// <summary>
    /// Un corte empieza con el primer segundo sin internet (o sin enlace) y termina con tres segundos seguidos bien. Se
    /// anota en el registro con su duración y el tramo donde fue si se perdieron 2 segundos o más (un paquete suelto
    /// perdido no es un corte: se ve en la pérdida). El DNS se anota aparte, con 2 consultas fallidas o más.
    /// </summary>
    private void SeguirCortes()
    {
        var ahora = DateTime.Now;
        bool falla = Pc.Historial.Ultimo == false || Internet.Historial.Ultimo == false;
        if (falla)
        {
            _corte ??= new Corte(ahora, _tick);
            _corte.Fin = ahora;
            _corte.Perdidos++;
            _seguidosBien = 0;
        }
        else if (_corte is not null && ++_seguidosBien >= 3)
        {
            if (_corte.Perdidos >= 2)
            {
                _corte.Donde = DondeFue(_corte);
                Registro.Agregar(_corte, NombreDe(_corte.Donde), DetalleDe(_corte.Donde));
                UltimoCorte = _corte;
            }

            _corte = null;
        }

        if (_tick % 5 != 1 || Dns.Historial.Ultimo is null) return;
        if (Dns.Historial.Ultimo == false && Internet.Historial.Ultimo == true)
        {
            _corteDns ??= new Corte(ahora, _tick) { Donde = Tramo.Dns };
            _corteDns.Fin = ahora;
            _corteDns.Perdidos++;
        }
        else if (_corteDns is not null && Dns.Historial.Ultimo == true)
        {
            if (_corteDns.Perdidos >= 2)
            {
                Registro.Agregar(_corteDns, NombreDe(Tramo.Dns), $"el DNS {string.Join(", ", _servidoresDns)} no respondía");
                UltimoCorte = _corteDns;
            }

            _corteDns = null;
        }
    }

    /// <summary>Dónde fue un corte que acaba de terminar: sus segundos van de hace 3 intentos hasta su comienzo.</summary>
    private Tramo DondeFue(Corte c)
    {
        int desde = _seguidosBien, hasta = (int)(_tick - c.Tick);
        var malos = Enumerable.Range(desde, Math.Max(0, hasta - desde + 1))
            .Where(i => Internet.Historial.Resultado(i) == false || Pc.Historial.Resultado(i) == false).ToList();
        return Culpable(malos).Tramo;
    }

    /// <summary>Dónde, con las palabras de siempre: tu PC, tu red (y cuál router), tu conexión o el DNS.</summary>
    public string NombreDe(Tramo t) => t switch
    {
        Tramo.Pc => "tu PC",
        Tramo.RouterIntermedio => "tu red (router intermedio)",
        Tramo.RouterPrincipal => RouterIntermedio.Aplica ? "tu red (router principal)" : "tu red (router)",
        Tramo.Proveedor or Tramo.Internet => "tu conexión (proveedor)",
        _ => "el DNS",
    };

    private string DetalleDe(Tramo t) => t switch
    {
        Tramo.Pc => "la tarjeta de red perdió el enlace",
        Tramo.RouterIntermedio => $"no respondía {RouterIntermedio.Ip}",
        Tramo.RouterPrincipal => $"no respondía {RouterPrincipal.Ip}",
        Tramo.Proveedor => $"no respondía el proveedor {Proveedor.Ip}",
        Tramo.Internet => "los routers respondían, internet no",
        _ => "",
    };

    /// <summary>Resumen en texto para copiar (por ejemplo, para el proveedor).</summary>
    public string Diagnostico()
    {
        var sb = new StringBuilder();
        sb.AppendLine($"Monitor de red · {DateTime.Now:dd/MM/yyyy HH:mm:ss} · midiendo desde las {Desde:HH:mm}");
        sb.AppendLine($"Ruta: {Ruta}");
        sb.AppendLine($"Estado: {Veredicto.Titulo}. {Veredicto.Texto}");
        if (Veredicto.Donde is { } donde && Veredicto.Nivel is Nivel.Aviso or Nivel.Grave) sb.AppendLine($"Dónde: {NombreDe(donde)}");
        foreach (var n in Nodos.Where(n => n.Aplica))
        {
            int ventana = n.Tramo == Tramo.Dns ? VentanaDns : Ventana;
            var lat = n.Historial.Latencia(ventana);
            sb.AppendLine($"  {n.Nombre,-18} {n.Detalle,-34} pérdida último minuto {Porcentaje(n.Historial.PorcentajePerdida(ventana)),6}" +
                          $" · última hora {Porcentaje(n.Historial.PorcentajePerdida(n.Tramo == Tramo.Dns ? 720 : 3600)),6}" +
                          $" · {(lat is null ? "sin respuesta" : $"{lat:0} ms")}{(n.NoContestaPing ? " · no contesta ping" : "")}");
        }

        sb.AppendLine($"Cortes de hoy: {Registro.CortesDeHoy()}" +
                      (UltimoCorte is { } c ? $" · el último a las {c.Inicio:HH:mm:ss}, {c.Segundos} s, en {NombreDe(c.Donde)}" : ""));
        sb.Append(Lol?.Diagnostico());
        return sb.ToString();
    }
}

/// <summary>Los cortes en un CSV (se abre con Excel): %LOCALAPPDATA%\MonitorRed\cortes.csv. En las pruebas no se escribe:
/// se cuentan solo los cortes (fingidos) de esa prueba.</summary>
public sealed class RegistroCortes(bool soloLectura)
{
    private readonly ArchivoCsv _csv = new(Path.Combine(Configuracion.Carpeta, "cortes.csv"),
        "fecha;inicio;fin;segundos;intentos perdidos;donde;detalle");
    private DateTime _dia;
    private int _deHoy = -1;
    private int _dePrueba;

    public string Archivo => _csv.Archivo;

    public void Agregar(Corte c, string donde, string detalle)
    {
        _deHoy = -1;
        if (soloLectura)
        {
            _dePrueba++;
            return;
        }

        _csv.Anotar($"{c.Inicio:dd/MM/yyyy};{c.Inicio:HH:mm:ss};{c.Fin:HH:mm:ss};{c.Segundos};{c.Perdidos};{donde};{detalle}");
    }

    /// <summary>Escribe los cortes que esperaban porque el archivo estaba ocupado (abierto en Excel).</summary>
    public void Reintentar() => _csv.Reintentar();

    /// <summary>Abre una copia del registro (el original queda libre); null si todavía no hubo cortes.</summary>
    public string? AbrirCopia() => _csv.AbrirCopia();

    /// <summary>Cuántos cortes van hoy (se cuenta de nuevo solo si se anotó uno o cambió el día).</summary>
    public int CortesDeHoy()
    {
        if (soloLectura) return _dePrueba;
        if (_deHoy >= 0 && _dia == DateTime.Today) return _deHoy;
        _dia = DateTime.Today;
        var hoy = _dia.ToString("dd/MM/yyyy");
        _deHoy = _csv.Filas().Count(l => l.StartsWith(hoy, StringComparison.Ordinal));
        return _deHoy;
    }
}
