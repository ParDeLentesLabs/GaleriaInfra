using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using System.Text.RegularExpressions;

namespace MonitorRed;

/// <summary>Un salto de ping o un microcorte en el camino a la partida de LoL: cuándo, cuánto y dónde fue.</summary>
public sealed record EventoLol(DateTime Inicio, int DuracionMs, bool EsCorte, int NormalMs, int PicoMs, string Donde,
    double TraficoMbps, bool EnCurso = false);

/// <summary>Una partida terminada según el registro de red del propio juego, cruzado con lo medido en el camino.</summary>
public sealed record PartidaLol(DateTime Inicio, DateTime Fin, int PingNormal, int Saltos, int PingMaximo, int Perdidos,
    string Resumen);

/// <summary>Lo que la ventana necesita para pintar la fila de LoL (una copia, tomada con el candado).</summary>
public sealed record EstadoLol(bool Instalado, bool Intensivo, bool EnPartida, string Detalle, string Ruta, byte[] Segundos,
    double Perdida, int? Mediana, int Normal, EventoLol? Ultimo, int EventosHoy, PartidaLol? UltimaPartida);

/// <summary>Un tramo del camino a la partida: a quién se le pregunta y lo que contestó en cada instante y cada segundo.</summary>
internal sealed class SondaLol(string lugar)
{
    /// <summary>Cómo se nombra el lugar en el veredicto: «tu red (router principal)».</summary>
    public string Lugar { get; } = lugar;
    public IPAddress? Ip { get; set; }

    /// <summary>Mayor que 0: un ping al servidor de la partida que muere en ese salto (sigue el camino exacto del juego).</summary>
    public int Ttl { get; set; }

    /// <summary>Una conversación UDP fija (consultas DNS): como el tráfico del juego, que los routers no demoran.</summary>
    public bool Udp { get; init; }

    public bool Activa => Ip is not null;

    /// <summary>Por instante: demora en ms, -1 perdido, -2 no se envió.</summary>
    public int[] Rtt { get; } = Enumerable.Repeat(-2, MedicionLol.Anillo).ToArray();

    /// <summary>Por segundo (historia de 2 horas): mediana en ms, -1 todo perdido, -2 sin medir.</summary>
    public int[] Seg { get; } = Enumerable.Repeat(-2, MedicionLol.Historia).ToArray();

    /// <summary>Lo normal: la mediana de las medianas por segundo de los últimos 10 minutos.</summary>
    public int Normal { get; set; }

    public List<int> Muestras { get; } = [];
    public int Enviadas { get; set; }

    public UdpClient? Socket { get; set; }

    public bool Alto(int ms, int margen) => ms == -1 || (ms >= 0 && Normal > 0 && ms >= Normal + margen);
}

/// <summary>
/// La línea de LoL: mide el camino que usan los paquetes de la partida (LAN, servidores en Miami) 10 veces por segundo
/// mientras el juego o su cliente están abiertos (y una vez por segundo si no), para ver microcortes de 0,2 s y saltos
/// de ping, y decir dónde fueron: tu red, tu proveedor, su enlace internacional o Riot. Al terminar cada partida lee
/// el registro de red del juego y lo cruza con lo medido. Corre en su propio hilo, no en el de la ventana.
/// </summary>
public sealed class MedicionLol
{
    public const int PorSegundo = 10;
    internal const int Anillo = 1024;           // instantes guardados (102 s)
    internal const int Historia = 7200;         // segundos guardados (2 h) para cruzar con el registro del juego
    private const int Atraso = 12;              // un instante se cierra 1,2 s después de enviado
    private const int MargenDestino = 60;       // ms por encima de lo normal que cuentan como salto
    private const int MargenCadena = 40;
    private static readonly byte[] Carga = new byte[32];
    private static readonly CultureInfo Es = CultureInfo.GetCultureInfo("es-PE");
    private static readonly Regex IpPuerto = new(@"\b(\d{1,3}(?:\.\d{1,3}){3})[: ](\d{4,5})\b", RegexOptions.Compiled);

    private readonly Configuracion _config;
    private readonly string? _simular;
    private readonly object _candado = new();
    private readonly Stopwatch _reloj = Stopwatch.StartNew();

    // Los tramos, siempre los mismos papeles (cambian las direcciones si cambia la ruta).
    private readonly SondaLol _intermedio = new("tu red (router intermedio)");
    private readonly SondaLol _principal = new("tu red (router principal)");
    private readonly SondaLol _proveedor = new("tu proveedor (su primer equipo)");
    private readonly SondaLol _salida = new("tu proveedor (en el país)");
    private readonly SondaLol _destino = new("tu proveedor (enlace a Miami)");
    private readonly SondaLol _riot = new("Riot (su red Lima–Miami)");
    private readonly SondaLol _referencia = new("internet en general") { Udp = true };
    private readonly SondaLol[] _todas;
    private readonly SondaLol[] _cadena;

    private readonly ArchivoCsv _registro = new(Path.Combine(Configuracion.Carpeta, "lol.csv"),
        "fecha;hora;tipo;duración (ms);ping normal (ms);ping máximo (ms);dónde;bajada de esta PC (Mbps)");
    private ArchivoCsv? _segundos;
    private readonly ArchivoCsv _actividad = new(Path.Combine(Configuracion.Carpeta, "lol-actividad.csv"), "fecha;hora;qué pasó", 500);
    private DateTime _diaSegundos;
    private double _traficoSegundo;

    private IPAddress? _servidor;
    private bool _redescubrir = true;
    private DateTime _ultimaRuta = DateTime.MinValue;
    private string _detalle = "buscando el camino a LoL…";
    private string _ruta = "";

    private long _tick;
    private readonly bool[] _enviado = new bool[Anillo];
    private readonly DateTime[] _hora = new DateTime[Anillo];
    private readonly double[] _trafico = new double[Anillo];
    private NetworkInterface? _nic;
    private long _rxPrevio = -1, _msPrevio;

    private readonly DateTime[] _horaSeg = new DateTime[Historia];
    private readonly byte[] _estadoSeg = new byte[Historia];   // 0 sin medir, 1 bien, 2 salto o pérdida suelta, 3 corte
    private long _seg;
    private int _perdidasEnSegundo;
    private bool _corteEnSegundo;

    private int _perdidasSeguidas;
    private long _inicioPerdidas;
    private int _altos, _bajosSeguidos, _picoAlto;
    private long _inicioAlto;
    private readonly List<EventoLol> _eventos = [];
    private PartidaLol? _ultimaPartida;

    private readonly Dictionary<ushort, (int Slot, long Desde)> _dnsPendientes = [];
    private ushort _dnsId = 1;

    private bool _instalado, _intensivo, _enPartida;
    private string? _carpetaLol;
    private DateTime _inicioPartida;
    private string? _carpetaPartida;
    private DateTime? _esperarRegistroDesde;

    public MedicionLol(Configuracion config, string? simular)
    {
        _config = config;
        _simular = simular;
        _todas = [_intermedio, _principal, _proveedor, _salida, _destino, _riot, _referencia];
        _cadena = [_intermedio, _principal, _proveedor, _salida];
        _carpetaLol = BuscarCarpetaLol();
        _instalado = _carpetaLol is not null || simular is not null;
    }

    public bool Instalado => _instalado;

    /// <summary>Abre una copia del registro de LoL (el original queda libre); null si todavía no hay nada.</summary>
    public string? AbrirRegistro() => _registro.AbrirCopia();

    /// <summary>Prueba (<c>--partida netlog.txt</c>): analiza el registro de una partida ya jugada, como al terminar una.</summary>
    public PartidaLol? AnalizarRegistro(string netlog)
    {
        var p = AnalizarPartida(netlog);
        lock (_candado) _ultimaPartida = p;
        return p;
    }

    // ── Ciclo ───────────────────────────────────────────────────────────────────────

    public async Task EmpezarAsync(CancellationToken ct)
    {
        if (!_instalado) return;
        using var reloj = new PeriodicTimer(TimeSpan.FromMilliseconds(1000 / PorSegundo));
        try
        {
            while (await reloj.WaitForNextTickAsync(ct).ConfigureAwait(false))
            {
                try
                {
                    await UnInstanteAsync().ConfigureAwait(false);
                }
                catch (Exception ex)
                {
                    Bitacora.Anotar(ex);
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
        finally
        {
            foreach (var s in _todas) s.Socket?.Dispose();
        }
    }

    private async Task UnInstanteAsync()
    {
        long n = _tick++;
        if (n % 50 == 0) await RevisarJuegoAsync().ConfigureAwait(false);
        if (_redescubrir || (!_enPartida && DateTime.Now - _ultimaRuta > TimeSpan.FromMinutes(10)))
            await DescubrirAsync().ConfigureAwait(false);

        int a = Slot(n);
        _hora[a] = DateTime.Now;
        _trafico[a] = MedirTrafico();
        _traficoSegundo = Math.Max(_traficoSegundo, _trafico[a]);
        if (n % 100 == 0)
        {
            // Cada 10 s: lo que esperaba porque el archivo estaba ocupado y el detalle por segundo, de a varias filas.
            _registro.Reintentar();
            _segundos?.Reintentar();
        }
        bool enviar = _intensivo || n % PorSegundo == 0;
        _enviado[a] = enviar;
        foreach (var s in _todas)
        {
            s.Rtt[a] = enviar && s.Activa ? -1 : -2;
            if (enviar && s.Activa) Sondear(s, a);
        }

        if (n >= Atraso) Cerrar(n - Atraso);
    }

    private static int Slot(long n) => (int)(n % Anillo);

    private void Sondear(SondaLol s, int slot)
    {
        if (s.Udp)
        {
            ConsultarDns(s, slot);
            return;
        }

        _ = SondearAsync(s, slot);
    }

    private async Task SondearAsync(SondaLol s, int slot)
    {
        var reloj = Stopwatch.StartNew();
        try
        {
            using var ping = new Ping();
            var r = s.Ttl > 0
                ? await ping.SendPingAsync(_servidor!, 1000, Carga, new PingOptions(s.Ttl, true)).ConfigureAwait(false)
                : await ping.SendPingAsync(s.Ip!, 1000, Carga).ConfigureAwait(false);
            bool ok = s.Ttl > 0 ? r.Status is IPStatus.TtlExpired or IPStatus.TimeExceeded or IPStatus.Success : r.Status == IPStatus.Success;
            if (ok) s.Rtt[slot] = s.Ttl > 0 ? (int)reloj.ElapsedMilliseconds : (int)r.RoundtripTime;
        }
        catch (Exception ex) when (ex is PingException or InvalidOperationException or SocketException or NullReferenceException)
        {
        }
    }

    /// <summary>Una consulta DNS por un socket que no cambia (el router la trata como la conversación del juego).</summary>
    private void ConsultarDns(SondaLol s, int slot)
    {
        try
        {
            if (s.Socket is null)
            {
                var udp = new UdpClient(AddressFamily.InterNetwork);
                udp.Connect(new IPEndPoint(s.Ip!, 53));
                s.Socket = udp;
                _ = LeerDnsAsync(s, udp);
            }

            ushort id = _dnsId++;
            if (id == 0) id = _dnsId++;
            lock (_dnsPendientes)
            {
                _dnsPendientes[id] = (slot, _reloj.ElapsedMilliseconds);
                if (_dnsPendientes.Count > 200)
                    foreach (var viejo in _dnsPendientes.Where(p => _reloj.ElapsedMilliseconds - p.Value.Desde > 2000).Select(p => p.Key).ToList())
                        _dnsPendientes.Remove(viejo);
            }

            var pedido = Pedido(id, _config.NombreDns);
            s.Socket.Send(pedido, pedido.Length);
        }
        catch (SocketException)
        {
        }
    }

    private async Task LeerDnsAsync(SondaLol s, UdpClient udp)
    {
        while (true)
        {
            try
            {
                var r = await udp.ReceiveAsync().ConfigureAwait(false);
                if (r.Buffer.Length < 12) continue;
                var id = (ushort)((r.Buffer[0] << 8) | r.Buffer[1]);
                (int Slot, long Desde) p;
                lock (_dnsPendientes)
                {
                    if (!_dnsPendientes.Remove(id, out p)) continue;
                }

                long ms = _reloj.ElapsedMilliseconds - p.Desde;
                if (ms < 1000) s.Rtt[p.Slot] = (int)ms;
            }
            catch (ObjectDisposedException)
            {
                return;
            }
            catch (SocketException)
            {
                await Task.Delay(500).ConfigureAwait(false);
            }
        }
    }

    private static byte[] Pedido(ushort id, string nombre)
    {
        var q = new List<byte> { (byte)(id >> 8), (byte)id, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0 };
        foreach (var parte in nombre.Trim('.').Split('.'))
        {
            q.Add((byte)parte.Length);
            q.AddRange(Encoding.ASCII.GetBytes(parte));
        }

        q.AddRange([0, 0, 1, 0, 1]);
        return q.ToArray();
    }

    /// <summary>Bajada de esta PC en Mbps desde el instante anterior (para ver si un salto coincide con una descarga).</summary>
    private double MedirTrafico()
    {
        if (_nic is null) return 0;
        try
        {
            long rx = _nic.GetIPStatistics().BytesReceived, ms = _reloj.ElapsedMilliseconds;
            double mbps = _rxPrevio >= 0 && ms > _msPrevio ? (rx - _rxPrevio) * 8.0 / (ms - _msPrevio) / 1000.0 : 0;
            _rxPrevio = rx;
            _msPrevio = ms;
            return Math.Max(0, mbps);
        }
        catch (NetworkInformationException)
        {
            return 0;
        }
    }

    // ── El camino ───────────────────────────────────────────────────────────────────

    /// <summary>
    /// Traza el camino hacia el servidor de la partida (el de la última partida, que el juego anota en su registro):
    /// tus routers, el primer equipo del proveedor, el último antes del salto internacional (donde la demora sube de
    /// golpe) y el último que contesta (Miami). El servidor mismo no contesta pings.
    /// </summary>
    private async Task DescubrirAsync()
    {
        _redescubrir = false;
        _ultimaRuta = DateTime.Now;
        _servidor = ServidorDeLaUltimaPartida() ?? Ip(_config.LolServidor) ?? IPAddress.Parse("192.207.0.8");
        var (saltos, demoras) = await TrazarAsync(_servidor, 14).ConfigureAwait(false);

        int afuera = Array.FindIndex(saltos, s => s is not null && !EsDeCasa(s));
        var casa = saltos.Take(afuera < 0 ? saltos.Length : afuera).OfType<IPAddress>().Where(EsDeCasa).ToList();
        int ultimo = Array.FindLastIndex(saltos, s => s is not null);
        int internacional = -1;
        if (afuera >= 0)
            for (int i = afuera + 1; i <= ultimo; i++)
                if (saltos[i] is not null && demoras[i] >= demoras[afuera] + 30)
                {
                    internacional = i;
                    break;
                }

        lock (_candado)
        {
            Poner(_intermedio, casa.Count >= 2 ? casa[0] : null, 0);
            Poner(_principal, casa.Count >= 1 ? casa[^1] : null, 0);
            Poner(_proveedor, afuera >= 0 ? saltos[afuera] : null, afuera + 1);
            int salida = internacional - 1;
            Poner(_salida, salida > afuera && saltos[salida] is { } ip ? ip : null, salida + 1);
            bool contesta = ultimo >= 0 && Equals(saltos[ultimo], _servidor);
            Poner(_destino, ultimo > Math.Max(afuera, 0) ? saltos[ultimo] : null, contesta ? 0 : ultimo + 1);
            if (contesta) _destino.Ip = _servidor;
            _riot.Ip = Ip(_config.LolRiot);
            _referencia.Ip ??= Ip(_config.LolReferencia);
            _nic = Interfaz();
            _detalle = _destino.Activa ? $"servidor {_servidor}" : "no se encontró el camino a LoL";
            _ruta = string.Join(" → ", new[] { _intermedio, _principal, _proveedor, _salida, _destino }
                .Where(x => x.Activa).Select(x => x.Ip!.ToString())) + $" → Riot ({_servidor})";
        }
    }

    private static void Poner(SondaLol s, IPAddress? ip, int ttl)
    {
        s.Ip = ip;
        s.Ttl = ip is null ? 0 : ttl;
    }

    private static async Task<(IPAddress?[] Saltos, int[] Demoras)> TrazarAsync(IPAddress destino, int maxSaltos)
    {
        var saltos = new IPAddress?[maxSaltos];
        var demoras = Enumerable.Repeat(int.MaxValue, maxSaltos).ToArray();
        await Task.WhenAll(Enumerable.Range(1, maxSaltos).Select(async ttl =>
        {
            for (int intento = 0; intento < 3; intento++)
            {
                var reloj = Stopwatch.StartNew();
                try
                {
                    using var ping = new Ping();
                    var r = await ping.SendPingAsync(destino, 1000, Carga, new PingOptions(ttl, true)).ConfigureAwait(false);
                    if (r.Status is IPStatus.TtlExpired or IPStatus.TimeExceeded or IPStatus.Success)
                    {
                        saltos[ttl - 1] ??= r.Address;
                        demoras[ttl - 1] = Math.Min(demoras[ttl - 1], (int)reloj.ElapsedMilliseconds);
                    }
                }
                catch (Exception ex) when (ex is PingException or InvalidOperationException or SocketException)
                {
                }
            }
        })).ConfigureAwait(false);
        int llega = Array.FindIndex(saltos, s => s is not null && s.Equals(destino));
        if (llega >= 0)
            for (int i = llega + 1; i < maxSaltos; i++) saltos[i] = null;
        return (saltos, demoras);
    }

    private static NetworkInterface? Interfaz()
    {
        try
        {
            using var socket = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
            socket.Connect(IPAddress.Parse("8.8.8.8"), 53);
            var local = ((IPEndPoint)socket.LocalEndPoint!).Address;
            return NetworkInterface.GetAllNetworkInterfaces()
                .FirstOrDefault(n => n.GetIPProperties().UnicastAddresses.Any(u => u.Address.Equals(local)));
        }
        catch (SocketException)
        {
            return null;
        }
    }

    private static bool EsDeCasa(IPAddress a)
    {
        var b = a.GetAddressBytes();
        return b.Length == 4 && ((b[0] == 192 && b[1] == 168) || (b[0] == 172 && b[1] is >= 16 and <= 31));
    }

    private static IPAddress? Ip(string? texto) => IPAddress.TryParse(texto, out var ip) ? ip : null;

    // ── El juego: cuándo hay partida, a qué servidor y qué anotó ───────────────────

    private string? BuscarCarpetaLol()
    {
        if (!string.IsNullOrWhiteSpace(_config.LolCarpeta) && Directory.Exists(_config.LolCarpeta)) return _config.LolCarpeta;
        foreach (var nombre in new[] { "LeagueClient", "LeagueClientUx" })
            foreach (var p in Process.GetProcessesByName(nombre))
            {
                using (p)
                {
                    try
                    {
                        if (p.MainModule?.FileName is { } exe && Path.GetDirectoryName(exe) is { } carpeta) return carpeta;
                    }
                    catch (Exception ex) when (ex is System.ComponentModel.Win32Exception or InvalidOperationException)
                    {
                    }
                }
            }

        const string Tipica = @"C:\Riot Games\League of Legends";
        return Directory.Exists(Tipica) ? Tipica : null;
    }

    private static bool Corre(string nombre)
    {
        var lista = Process.GetProcessesByName(nombre);
        foreach (var p in lista) p.Dispose();
        return lista.Length > 0;
    }

    /// <summary>Cada 5 segundos: ¿está abierto el cliente o hay partida? Al empezar una, busca su servidor; al
    /// terminar, espera el registro de red del juego y lo cruza con lo medido.</summary>
    private async Task RevisarJuegoAsync()
    {
        bool partida = _simular is not null ? true : Corre("League of Legends");
        bool cliente = partida || Corre("LeagueClientUx") || Corre("LeagueClient");
        _intensivo = cliente || _simular is not null;

        if (partida && !_enPartida)
        {
            _enPartida = true;
            _inicioPartida = DateTime.Now;
            _carpetaPartida = null;
            Actividad("empieza una partida");
        }
        else if (!partida && _enPartida)
        {
            _enPartida = false;
            _esperarRegistroDesde = DateTime.Now;
            Actividad(_carpetaPartida is null
                ? "termina la partida, pero no se encontró su carpeta de registros: no se puede analizar"
                : $"termina la partida; se espera su registro de red en {Path.GetFileName(_carpetaPartida)}");
        }

        // El juego anota el servidor al empezar: si es otro, se traza el camino de nuevo.
        if (_enPartida && _carpetaPartida is null && _simular is null
            && (CarpetaDeLaPartida(_inicioPartida) ?? CarpetaDeLaPartida(DateTime.Now.AddMinutes(-90))) is { } carpeta)
        {
            _carpetaPartida = carpeta;
            var servidor = ServidorEn(carpeta);
            Actividad($"carpeta de la partida: {Path.GetFileName(carpeta)}; servidor {servidor?.ToString() ?? "todavía no anotado"}");
            if (servidor is not null && !servidor.Equals(_servidor))
            {
                _redescubrir = true;
                if (!_config.SoloLectura)
                {
                    _config.LolServidor = servidor.ToString();
                    _config.Guardar();
                }
            }
        }

        // El registro de red de la partida se escribe al cerrarla.
        if (_esperarRegistroDesde is { } desde && _carpetaPartida is { } c)
        {
            var netlog = Directory.GetFiles(c, "*_netlog.txt").FirstOrDefault();
            if (netlog is not null && new FileInfo(netlog).Length > 0)
            {
                _esperarRegistroDesde = null;
                try
                {
                    var resumen = AnalizarPartida(netlog);
                    if (resumen is not null)
                    {
                        lock (_candado) _ultimaPartida = resumen;
                        Anotar($"{resumen.Inicio:dd/MM/yyyy};{resumen.Inicio:HH:mm:ss};partida;{(int)(resumen.Fin - resumen.Inicio).TotalSeconds * 1000};{resumen.PingNormal};{resumen.PingMaximo};{resumen.Resumen};");
                        Actividad($"partida analizada: ping {resumen.PingNormal} ms, {resumen.Saltos} con lag ({resumen.Resumen})");
                    }
                    else
                    {
                        Actividad($"el registro de red {Path.GetFileName(netlog)} no se pudo leer (formato inesperado)");
                    }
                }
                catch (Exception ex)
                {
                    // Cualquier falla se anota: antes un error aquí no dejaba rastro.
                    Bitacora.Anotar(ex);
                    Actividad($"falló el análisis de la partida: {ex.GetType().Name}: {ex.Message}");
                }
            }
            else if (DateTime.Now - desde > TimeSpan.FromMinutes(3))
            {
                _esperarRegistroDesde = null;
                Actividad("pasaron 3 minutos y el juego no escribió su registro de red: la partida queda sin analizar");
            }
        }

        await Task.CompletedTask.ConfigureAwait(false);
    }

    private string? CarpetaRegistros() => _carpetaLol is null ? null : Path.Combine(_carpetaLol, "Logs", "GameLogs");

    /// <summary>La carpeta de registros de la partida que empezó cerca de <paramref name="inicio"/> (se llaman con la hora).</summary>
    private string? CarpetaDeLaPartida(DateTime inicio)
    {
        if (CarpetaRegistros() is not { } raiz || !Directory.Exists(raiz)) return null;
        return Directory.GetDirectories(raiz)
            .Select(d => (Carpeta: d, Hora: HoraDeCarpeta(d)))
            .Where(x => x.Hora is { } h && h > inicio.AddMinutes(-3))
            .OrderByDescending(x => x.Hora)
            .Select(x => x.Carpeta)
            .FirstOrDefault();
    }

    private IPAddress? ServidorDeLaUltimaPartida()
    {
        if (CarpetaRegistros() is not { } raiz || !Directory.Exists(raiz)) return null;
        var ultima = Directory.GetDirectories(raiz).Where(d => HoraDeCarpeta(d) is not null).OrderByDescending(d => d).FirstOrDefault();
        return ultima is null ? null : ServidorEn(ultima);
    }

    private static DateTime? HoraDeCarpeta(string carpeta) =>
        DateTime.TryParseExact(Path.GetFileName(carpeta), "yyyy-MM-ddTHH-mm-ss", CultureInfo.InvariantCulture, DateTimeStyles.None, out var h)
            ? h
            : null;

    /// <summary>El servidor que anotó el juego en su registro (r3dlog): «ip puerto» de un equipo de internet.</summary>
    private static IPAddress? ServidorEn(string carpeta)
    {
        var r3d = Directory.GetFiles(carpeta, "*_r3dlog.txt").FirstOrDefault();
        if (r3d is null) return null;
        try
        {
            using var f = new FileStream(r3d, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            using var lector = new StreamReader(f);
            foreach (Match m in IpPuerto.Matches(lector.ReadToEnd()))
            {
                if (IPAddress.TryParse(m.Groups[1].Value, out var ip) && ip.AddressFamily == AddressFamily.InterNetwork
                    && !IPAddress.IsLoopback(ip) && !EsDeCasa(ip) && ip.GetAddressBytes()[0] is not (0 or 10 or 127 or 255))
                    return ip;
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
        }

        return null;
    }

    /// <summary>
    /// Lee el registro de red de la partida (una línea cada 10 segundos con la demora que vio el juego y sus paquetes
    /// perdidos), busca los momentos con lag y, para cada uno, mira qué pasaba en el camino en esos mismos segundos.
    /// </summary>
    private PartidaLol? AnalizarPartida(string netlog)
    {
        var lineas = File.ReadAllLines(netlog);
        if (lineas.Length == 0) return null;
        var m = Regex.Match(lineas[0], @"^(\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2})");
        if (!m.Success || !DateTime.TryParseExact(m.Groups[1].Value, "yyyy-MM-ddTHH-mm-ss", CultureInfo.InvariantCulture, DateTimeStyles.None, out var inicio))
            return null;

        var ventanas = new List<(DateTime Hora, int Latencia, int Perdidos)>();
        foreach (var l in lineas)
        {
            var c = l.Split(',');
            if (c.Length < 24 || !long.TryParse(c[0], out var t)) continue;
            if (!int.TryParse(c[6], out var perdidos) || !int.TryParse(c[14], out var latencia)) continue;
            ventanas.Add((inicio.AddMilliseconds(t), latencia, perdidos));
        }

        if (ventanas.Count < 3) return null;
        var normales = ventanas.Select(v => v.Latencia).Where(v => v > 0).OrderBy(v => v).ToList();
        int normal = normales[normales.Count / 2];
        int maximo = normales[^1];
        int perdidosTotal = ventanas.Sum(v => v.Perdidos);

        // Ventanas con lag, juntando las seguidas en un solo episodio.
        var episodios = new List<(DateTime Desde, DateTime Hasta)>();
        foreach (var v in ventanas.Where(v => v.Latencia >= normal + 50 || v.Perdidos > 0))
        {
            var desde = v.Hora.AddSeconds(-10);
            if (episodios.Count > 0 && desde <= episodios[^1].Hasta.AddSeconds(1))
                episodios[^1] = (episodios[^1].Desde, v.Hora);
            else
                episodios.Add((desde, v.Hora));
        }

        var lugares = new Dictionary<string, int>();
        lock (_candado)
        {
            foreach (var (desde, hasta) in episodios)
            {
                string lugar = LugarEntre(desde, hasta);
                lugares[lugar] = lugares.GetValueOrDefault(lugar) + 1;
            }
        }

        string resumen = episodios.Count == 0
            ? "sin lag"
            : string.Join(", ", lugares.OrderByDescending(x => x.Value).Select(x => $"{x.Value} en {x.Key}"));
        return new PartidaLol(inicio, ventanas[^1].Hora, normal, episodios.Count, maximo, perdidosTotal, resumen);
    }

    /// <summary>Dónde estuvo un lag que vio el juego, según lo medido en esos segundos.</summary>
    private string LugarEntre(DateTime desde, DateTime hasta)
    {
        var segundos = new List<int>();
        for (long s = Math.Max(0, _seg - Historia + 1); s < _seg; s++)
        {
            int i = (int)(s % Historia);
            if (_horaSeg[i] >= desde && _horaSeg[i] <= hasta && _destino.Seg[i] != -2) segundos.Add(i);
        }

        if (segundos.Count == 0) return "momentos sin medir";
        double Fraccion(SondaLol s, int margen) => segundos.Count(i => s.Alto(s.Seg[i], margen)) / (double)segundos.Count;
        if (Fraccion(_destino, MargenDestino - 20) >= 0.3)
        {
            foreach (var s in _cadena.Where(s => s.Activa))
                if (Fraccion(s, MargenCadena) >= 0.5) return s.Lugar;
            return _destino.Lugar;
        }

        if (_riot.Activa && Fraccion(_riot, MargenDestino - 20) >= 0.3) return _riot.Lugar;
        return "Riot o la vuelta";
    }

    // ── Cerrar instantes y segundos: microcortes y saltos ───────────────────────────

    private void Cerrar(long n)
    {
        int a = Slot(n);
        Simular(n, a);
        foreach (var s in _todas)
        {
            int v = s.Rtt[a];
            if (v == -2) continue;
            s.Enviadas++;
            if (v >= 0) s.Muestras.Add(v);
        }

        // Microcorte: 2 o más sondas seguidas perdidas en el destino (200 ms o más con 10 por segundo).
        int d = _destino.Rtt[a];
        if (d == -1)
        {
            if (_perdidasSeguidas++ == 0) _inicioPerdidas = n;
            _perdidasEnSegundo++;
            if (_perdidasSeguidas >= 2) _corteEnSegundo = true;
        }
        else if (d >= 0)
        {
            if (_perdidasSeguidas >= 2) CerrarMicrocorte(n);
            _perdidasSeguidas = 0;
        }

        if (n % PorSegundo == PorSegundo - 1) CerrarSegundo(_hora[a], n);
    }

    private void CerrarMicrocorte(long n)
    {
        var lost = new List<long>();
        for (long t = Math.Max(_inicioPerdidas, n - Anillo + Atraso + 1); t < n; t++)
            if (_destino.Rtt[Slot(t)] == -1) lost.Add(t);
        if (lost.Count == 0) return;
        var buenos = new List<long>();
        for (long t = Math.Max(0, Math.Max(_inicioPerdidas - 600, n - Anillo + Atraso + 1)); t < _inicioPerdidas; t++)
            if (_destino.Rtt[Slot(t)] >= 0) buenos.Add(t);

        string lugar = _destino.Lugar;
        foreach (var s in _cadena.Where(s => s.Activa))
        {
            double enMalos = lost.Count(t => s.Rtt[Slot(t)] == -1) / (double)lost.Count;
            double enBuenos = buenos.Count == 0 ? 0 : buenos.Count(t => s.Rtt[Slot(t)] == -1) / (double)buenos.Count;
            if (enMalos >= 0.5 && enMalos - enBuenos >= 0.4)
            {
                lugar = s.Lugar;
                break;
            }
        }

        var inicio = _hora[Slot(lost[0])];
        int ms = (int)(_hora[Slot(n)] - inicio).TotalMilliseconds;
        double trafico = Enumerable.Range(0, (int)Math.Min(Anillo - Atraso, n - lost[0] + 20)).Max(i => _trafico[Slot(n - i)]);
        Registrar(new EventoLol(inicio, Math.Max(ms, 100), true, _destino.Normal, -1, lugar, trafico));
    }

    private void CerrarSegundo(DateTime hora, long n)
    {
        lock (_candado)
        {
            long s = _seg;
            int i = (int)(s % Historia);
            _horaSeg[i] = hora;
            foreach (var sonda in _todas)
            {
                sonda.Seg[i] = sonda.Enviadas == 0 ? -2 : sonda.Muestras.Count == 0 ? -1 : Mediana(sonda.Muestras);
                sonda.Muestras.Clear();
                sonda.Enviadas = 0;
            }

            int med = _destino.Seg[i];
            bool alto = _destino.Normal > 0 && med >= _destino.Normal + MargenDestino;
            _estadoSeg[i] = med == -2 ? (byte)0 : _corteEnSegundo || med == -1 ? (byte)3 : alto || _perdidasEnSegundo > 0 ? (byte)2 : (byte)1;
            _corteEnSegundo = false;
            _perdidasEnSegundo = 0;
            _seg++;
            AnotarSegundo(hora, i);

            // Salto: 2 segundos seguidos o más con la mediana 60 ms por encima de lo normal; termina con 2 normales.
            if (alto)
            {
                if (_altos++ == 0)
                {
                    _inicioAlto = s;
                    _picoAlto = 0;
                }

                _picoAlto = Math.Max(_picoAlto, med);
                _bajosSeguidos = 0;
            }
            else if (_altos > 0 && ++_bajosSeguidos >= 2)
            {
                if (_altos >= 2) CerrarSalto(s - _bajosSeguidos, n, enCurso: false);
                _altos = 0;
                _bajosSeguidos = 0;
            }

            if (s % 15 == 0) CalcularNormales();
        }
    }

    private EventoLol? CerrarSalto(long hasta, long n, bool enCurso)
    {
        var segundos = new List<int>();
        for (long s = Math.Max(_inicioAlto, _seg - Historia + 1); s <= hasta; s++)
        {
            int i = (int)(s % Historia);
            if (_destino.Alto(_destino.Seg[i], MargenDestino)) segundos.Add(i);
        }

        if (segundos.Count == 0) return null;
        var previos = new List<int>();
        for (long s = Math.Max(0, Math.Max(_inicioAlto - 60, _seg - Historia + 1)); s < _inicioAlto; s++)
        {
            int i = (int)(s % Historia);
            if (_destino.Seg[i] >= 0 && !_destino.Alto(_destino.Seg[i], MargenDestino)) previos.Add(i);
        }

        string lugar = _destino.Lugar;
        foreach (var sonda in _cadena.Where(x => x.Activa))
        {
            double enAltos = segundos.Count(i => sonda.Alto(sonda.Seg[i], MargenCadena)) / (double)segundos.Count;
            double antes = previos.Count == 0 ? 0 : previos.Count(i => sonda.Alto(sonda.Seg[i], MargenCadena)) / (double)previos.Count;
            if (enAltos >= 0.5 && enAltos - antes >= 0.4)
            {
                lugar = sonda.Lugar;
                break;
            }
        }

        var inicio = _horaSeg[(int)(_inicioAlto % Historia)].AddSeconds(-1);
        int ms = (int)((hasta - _inicioAlto + 1) * 1000);
        double trafico = Enumerable.Range(0, (int)Math.Min(Anillo - Atraso, (hasta - _inicioAlto + 3) * PorSegundo)).Max(i => _trafico[Slot(n - i)]);
        var ev = new EventoLol(inicio, ms, false, _destino.Normal, _picoAlto, lugar, trafico, enCurso);
        if (!enCurso) Registrar(ev);
        return ev;
    }

    private void Registrar(EventoLol ev)
    {
        lock (_candado)
        {
            _eventos.Add(ev);
            if (_eventos.Count > 500) _eventos.RemoveRange(0, 100);
        }

        Anotar($"{ev.Inicio:dd/MM/yyyy};{ev.Inicio:HH:mm:ss.f};{(ev.EsCorte ? "microcorte" : "salto de ping")};{ev.DuracionMs};{ev.NormalMs};" +
               $"{(ev.PicoMs > 0 ? ev.PicoMs : "")};{ev.Donde};{ev.TraficoMbps.ToString("0", CultureInfo.InvariantCulture)}");
    }

    private void Anotar(string linea)
    {
        if (!_config.SoloLectura) _registro.Anotar(linea);
    }

    private void Actividad(string que)
    {
        if (!_config.SoloLectura) _actividad.Anotar($"{DateTime.Now:dd/MM/yyyy};{DateTime.Now:HH:mm:ss};{que.Replace(';', ',')}");
    }

    /// <summary>
    /// Con el juego o su cliente abiertos, una fila por segundo con la mediana de cada tramo (ms; -1 todo perdido,
    /// -2 sin medir), en lol-segundos-AAAAMMDD.csv (se guardan 7 días): sirve para revisar una partida después, aunque
    /// algo haya fallado al cerrarla.
    /// </summary>
    private void AnotarSegundo(DateTime hora, int i)
    {
        double trafico = _traficoSegundo;
        _traficoSegundo = 0;
        if (_config.SoloLectura || !_intensivo) return;
        if (_segundos is null || hora.Date != _diaSegundos)
        {
            _segundos?.Reintentar();
            _diaSegundos = hora.Date;
            _segundos = new ArchivoCsv(Path.Combine(Configuracion.Carpeta, $"lol-segundos-{hora:yyyyMMdd}.csv"),
                "hora;partida;estado (1 bien, 2 salto o pérdida, 3 corte);destino (ms);riot (ms);8.8.8.8 udp (ms);" +
                "router intermedio (ms);router principal (ms);proveedor (ms);proveedor en el país (ms);bajada de esta PC (Mbps)",
                maxPendientes: 7200);
            BorrarSegundosViejos();
        }

        _segundos.Anotar($"{hora:HH:mm:ss};{(_enPartida ? 1 : 0)};{_estadoSeg[i]};{_destino.Seg[i]};{_riot.Seg[i]};{_referencia.Seg[i]};" +
                         $"{_intermedio.Seg[i]};{_principal.Seg[i]};{_proveedor.Seg[i]};{_salida.Seg[i]};" +
                         trafico.ToString("0.0", CultureInfo.InvariantCulture), escribirYa: false);
    }

    private static void BorrarSegundosViejos()
    {
        try
        {
            foreach (var f in Directory.GetFiles(Configuracion.Carpeta, "lol-segundos-*.csv"))
                if (File.GetLastWriteTime(f) < DateTime.Now.AddDays(-7)) File.Delete(f);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
        }
    }

    private void CalcularNormales()
    {
        foreach (var sonda in _todas)
        {
            var l = new List<int>(600);
            for (long s = Math.Max(0, _seg - 600); s < _seg; s++)
                if (sonda.Seg[(int)(s % Historia)] is >= 0 and var v) l.Add(v);
            if (l.Count >= 10) sonda.Normal = Mediana(l);
        }
    }

    private static int Mediana(List<int> l)
    {
        l.Sort();
        return l[l.Count / 2];
    }

    /// <summary>
    /// Prueba (<c>--simular lol</c>): cada 30 segundos, un microcorte de 0,5 s y un salto de +110 ms durante 4 s en el
    /// camino a Miami. Con <c>lol-red</c>, también se cortan y demoran tus routers (el problema sería tu red).
    /// </summary>
    private void Simular(long n, int a)
    {
        if (_simular is null || n < 150) return;
        long t = n % 300;
        bool corte = t is >= 50 and < 55;
        bool salto = t is >= 150 and < 190;
        if (!corte && !salto) return;
        var afectadas = _simular == "lol-red" ? new[] { _principal, _proveedor, _salida, _destino } : [_destino];
        foreach (var s in afectadas)
        {
            if (s.Rtt[a] == -2) continue;
            if (corte) s.Rtt[a] = -1;
            else if (s.Rtt[a] >= 0) s.Rtt[a] += 110;
        }
    }

    // ── Lo que se muestra ───────────────────────────────────────────────────────────

    /// <summary>Un salto o microcorte de hace menos de <paramref name="dentro"/> (o en curso), para el veredicto.</summary>
    public EventoLol? Reciente(TimeSpan dentro)
    {
        lock (_candado)
        {
            if (_altos >= 2) return CerrarSalto(_seg - 1, Math.Max(0, _tick - Atraso - 1), enCurso: true);
            var ultimo = _eventos.Count > 0 ? _eventos[^1] : null;
            return ultimo is not null && DateTime.Now - ultimo.Inicio.AddMilliseconds(ultimo.DuracionMs) <= dentro ? ultimo : null;
        }
    }

    public EstadoLol Estado()
    {
        lock (_candado)
        {
            var segundos = new byte[60];
            for (int k = 0; k < 60; k++)
            {
                long s = _seg - 60 + k;
                segundos[k] = s < 0 ? (byte)0 : _estadoSeg[(int)(s % Historia)];
            }

            int enviadas = 0, perdidas = 0;
            var medianas = new List<int>();
            for (long s = Math.Max(0, _seg - 60); s < _seg; s++)
            {
                int i = (int)(s % Historia);
                if (_destino.Seg[i] >= 0) medianas.Add(_destino.Seg[i]);
            }

            for (long t = Math.Max(0, _tick - Atraso - 600); t < _tick - Atraso; t++)
            {
                int v = _destino.Rtt[Slot(t)];
                if (v == -2) continue;
                enviadas++;
                if (v == -1) perdidas++;
            }

            var hoy = DateTime.Today;
            string detalle = _intensivo ? $"{_detalle} · 10/s" : $"{_detalle} · 1/s (LoL cerrado)";
            return new EstadoLol(_instalado, _intensivo, _enPartida, detalle, _ruta, segundos,
                enviadas == 0 ? 0 : 100.0 * perdidas / enviadas, medianas.Count == 0 ? null : Mediana(medianas), _destino.Normal,
                _eventos.Count > 0 ? _eventos[^1] : null, _eventos.Count(e => e.Inicio >= hoy), _ultimaPartida);
        }
    }

    public string Diagnostico()
    {
        var e = Estado();
        if (!e.Instalado) return "";
        var sb = new StringBuilder();
        sb.AppendLine($"LoL (LAN): {e.Detalle}");
        lock (_candado)
        {
            foreach (var s in _todas.Where(s => s.Activa))
                sb.AppendLine($"  {s.Lugar,-52} {(s.Udp ? "UDP" : s.Ttl > 0 ? $"salto {s.Ttl}" : "ping")} {s.Ip,-16} normal {s.Normal} ms");
        }

        sb.AppendLine($"  Pérdida último minuto {Medicion.Porcentaje(e.Perdida)} · eventos hoy {e.EventosHoy}");
        if (e.Ultimo is { } u) sb.AppendLine($"  Último: {Texto(u)}");
        if (e.UltimaPartida is { } p)
            sb.AppendLine($"  Última partida {p.Inicio:HH:mm}–{p.Fin:HH:mm}: ping {p.PingNormal} ms, {p.Saltos} momentos con lag (hasta {p.PingMaximo} ms), {p.Perdidos} paquetes perdidos · {p.Resumen}");
        return sb.ToString();
    }

    /// <summary>Un evento en palabras: «salto de ping de 66 a 176 ms durante 4 s a las 18:02:11, en …».</summary>
    public static string Texto(EventoLol e) => e.EsCorte
        ? $"microcorte de {Segundos(e.DuracionMs)} a las {e.Inicio:HH:mm:ss}, en {e.Donde}"
        : $"salto de ping de {e.NormalMs} a {e.PicoMs} ms durante {Segundos(e.DuracionMs)} a las {e.Inicio:HH:mm:ss}, en {e.Donde}";

    public static string Segundos(int ms) =>
        ms < 1000 ? $"{ms} ms" : (ms / 1000.0).ToString(ms < 10000 ? "0.#" : "0", Es) + " s";
}
