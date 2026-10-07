using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;

namespace MonitorRed;

/// <summary>
/// El gadget: una fila por tramo (punto de color, nombre y dirección, los últimos 60 segundos, pérdida y demora) y abajo
/// dónde está el problema, en palabras. Se arrastra con el mouse; doble clic lo achica; clic derecho para las opciones.
/// </summary>
public partial class MainWindow : Window
{
    private static readonly Brush Verde = Pincel("#22C55E");
    private static readonly Brush Ambar = Pincel("#F59E0B");
    private static readonly Brush Rojo = Pincel("#EF4444");
    private static readonly Brush Gris = Pincel("#475569");
    private static readonly Brush SinDato = Pincel("#1E293B");
    private static readonly Brush TextoClaro = Pincel("#F1F5F9");
    private static readonly Brush TextoTenue = Pincel("#64748B");
    private static readonly Brush Linea = Pincel("#1AFFFFFF");

    /// <summary>Colores por nivel: fondo y texto de la pastilla, fondo de la caja del veredicto.</summary>
    private static readonly Dictionary<Nivel, (Brush Fondo, Brush Texto, Brush Caja)> Tonos = new()
    {
        [Nivel.Midiendo] = (Pincel("#26475569"), Pincel("#CBD5E1"), Pincel("#14475569")),
        [Nivel.Bien] = (Pincel("#2622C55E"), Pincel("#4ADE80"), Pincel("#1422C55E")),
        [Nivel.Aviso] = (Pincel("#33F59E0B"), Pincel("#FBBF24"), Pincel("#1FF59E0B")),
        [Nivel.Grave] = (Pincel("#40EF4444"), Pincel("#F87171"), Pincel("#2BEF4444")),
    };

    /// <summary>Las columnas de cada fila: punto, nombre, últimos 60 segundos, pérdida y demora (iguales a los títulos).</summary>
    private static readonly GridLength[] Columnas =
        [new(16), new(1, GridUnitType.Star), new(124), new(46), new(36)];

    private const int Ticks = 60;

    private readonly Opciones _opciones;
    private readonly Configuracion _config = Configuracion.Cargar();
    private readonly Medicion _medicion;
    private readonly MedicionLol _lol;
    private readonly Fila? _filaLol;
    private readonly CancellationTokenSource _cancelar = new();
    private readonly List<Fila> _filas = [];
    private bool _ubicarAbajo;

    private sealed record Fila(Nodo Nodo, Grid Raiz, Ellipse Punto, TextBlock Nombre, TextBlock Detalle,
        Rectangle[] Tiras, TextBlock Perdida, TextBlock Demora);

    public MainWindow(Opciones opciones)
    {
        InitializeComponent();
        _opciones = opciones;
        _config.SoloLectura = opciones.EsPrueba;
        if (opciones.EsPrueba && opciones.Grande) _config.Compacto = false;
        _medicion = new Medicion(_config, opciones.Simular);
        _lol = new MedicionLol(_config, opciones.SimularLol);
        if (_lol.Instalado) _medicion.Lol = _lol;

        Topmost = _config.SiempreVisible && !opciones.EsPrueba;
        MenuSiempreVisible.IsChecked = _config.SiempreVisible;
        MenuInicio.IsChecked = Configuracion.AbrirAlIniciar;

        foreach (var nodo in _medicion.Nodos)
        {
            // Separadores: tu PC | tu red (los routers) | afuera (tu conexión, internet y DNS).
            if (nodo.Tramo is Tramo.RouterIntermedio or Tramo.Proveedor)
                Filas.Children.Add(new Border { Height = 1, Background = Linea, Margin = new Thickness(16, 3, 0, 3) });
            _filas.Add(CrearFila(nodo));
        }

        if (_lol.Instalado)
        {
            Filas.Children.Add(new Border { Height = 1, Background = Linea, Margin = new Thickness(16, 3, 0, 3) });
            _filaLol = CrearFila(new Nodo(Tramo.Internet, "LoL · LAN",
                "Tu partida de League of Legends (LAN, servidores en Miami). Con el juego abierto se mide 10 veces por segundo " +
                "el camino de los paquetes de la partida hasta el último equipo que contesta antes de Riot, y se avisa cada " +
                "microcorte (desde 0,2 s) o salto de ping, con el lugar donde fue. Al terminar cada partida se lee el " +
                "registro de red del juego y se cruza con lo medido."));
        }

        TxtResumen3.Visibility = _lol.Instalado ? Visibility.Visible : Visibility.Collapsed;

        AplicarCompacto();
        Ubicar();
        Refrescar();
        _medicion.Actualizado += Refrescar;
        Loaded += AlCargar;
        SizeChanged += AlCambiarTamaño;
        Closing += (_, _) =>
        {
            _cancelar.Cancel();
            GuardarPosicion();
        };
    }

    private void Ubicar()
    {
        WindowStartupLocation = WindowStartupLocation.Manual;
        if (_opciones.EsPrueba)
        {
            // Las pruebas no se ven en el escritorio: la ventana queda fuera de la pantalla y se captura de ahí.
            Left = -20000;
            Top = -20000;
            ShowActivated = false;
            return;
        }

        if (_config.X is double x && _config.Y is double y
            && x > SystemParameters.VirtualScreenLeft - 50 && x < SystemParameters.VirtualScreenLeft + SystemParameters.VirtualScreenWidth - 80
            && y > SystemParameters.VirtualScreenTop - 20 && y < SystemParameters.VirtualScreenTop + SystemParameters.VirtualScreenHeight - 60)
        {
            Left = x;
            Top = y;
            return;
        }

        // La primera vez va abajo a la derecha, sobre el reloj; la altura se sabe al cargar.
        var area = SystemParameters.WorkArea;
        Left = area.Right - Width;
        Top = area.Bottom - 420;
        Opacity = 0;
        _ubicarAbajo = true;
    }

    private async void AlCargar(object sender, RoutedEventArgs e)
    {
        if (_ubicarAbajo)
        {
            Top = SystemParameters.WorkArea.Bottom - ActualHeight;
            Opacity = 1;
            _ubicarAbajo = false;
            GuardarPosicion();
        }

        var medir = _medicion.EmpezarAsync(_cancelar.Token);
        var medirLol = Task.Run(() => _lol.EmpezarAsync(_cancelar.Token));
        if (!_opciones.EsPrueba) return;

        await Task.Delay(TimeSpan.FromSeconds(_opciones.Segundos));
        try
        {
            if (_opciones.Partida is { } registro) _lol.AnalizarRegistro(registro);
            Refrescar();
            UpdateLayout();
            if (_opciones.Diagnostico is { } archivo) File.WriteAllText(archivo, _medicion.Diagnostico(), new UTF8Encoding(true));
            if (_opciones.Captura is { } imagen) Capturar(imagen);
        }
        catch (Exception ex)
        {
            // Una prueba que falla igual se cierra (si no, el proceso quedaría abierto fuera de la pantalla).
            Bitacora.Anotar(ex);
        }

        _cancelar.Cancel();
        await medir;
        await medirLol;
        Close();
    }

    /// <summary>En la mitad de abajo de la pantalla, al achicarse o agrandarse queda fijo el borde de abajo.</summary>
    private void AlCambiarTamaño(object sender, SizeChangedEventArgs e)
    {
        if (!e.HeightChanged || e.PreviousSize.Height <= 0 || _ubicarAbajo || _opciones.EsPrueba) return;
        var area = SystemParameters.WorkArea;
        if (Top + e.PreviousSize.Height / 2 > area.Top + area.Height / 2) Top -= e.NewSize.Height - e.PreviousSize.Height;
    }

    // ── Filas ───────────────────────────────────────────────────────────────────────

    private Fila CrearFila(Nodo nodo)
    {
        var grid = new Grid { Margin = new Thickness(0, 2, 0, 2), Background = Brushes.Transparent, ToolTip = nodo.Ayuda };
        foreach (var ancho in Columnas) grid.ColumnDefinitions.Add(new ColumnDefinition { Width = ancho });

        var punto = new Ellipse { Width = 9, Height = 9, Fill = SinDato, HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Center };
        var nombre = new TextBlock { Foreground = TextoClaro, FontWeight = FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis };
        var detalle = new TextBlock { Foreground = TextoTenue, FontSize = 10.5, TextTrimming = TextTrimming.CharacterEllipsis };
        var textos = new StackPanel { Margin = new Thickness(0, 0, 8, 0), VerticalAlignment = VerticalAlignment.Center };
        textos.Children.Add(nombre);
        textos.Children.Add(detalle);

        var lienzo = new Canvas { Width = Ticks * 2, Height = 14, HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Center };
        var tiras = new Rectangle[Ticks];
        for (int i = 0; i < Ticks; i++)
        {
            tiras[i] = new Rectangle { Width = 2, Height = 14, Fill = SinDato };
            Canvas.SetLeft(tiras[i], i * 2);
            lienzo.Children.Add(tiras[i]);
        }

        var perdida = Numero();
        var demora = Numero();
        Grid.SetColumn(textos, 1);
        Grid.SetColumn(lienzo, 2);
        Grid.SetColumn(perdida, 3);
        Grid.SetColumn(demora, 4);
        grid.Children.Add(punto);
        grid.Children.Add(textos);
        grid.Children.Add(lienzo);
        grid.Children.Add(perdida);
        grid.Children.Add(demora);
        Filas.Children.Add(grid);
        return new Fila(nodo, grid, punto, nombre, detalle, tiras, perdida, demora);
    }

    private static TextBlock Numero()
    {
        var t = new TextBlock { Foreground = TextoClaro, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center };
        Typography.SetNumeralAlignment(t, FontNumeralAlignment.Tabular);
        return t;
    }

    /// <summary>Demora a partir de la cual el tramo se pinta ámbar. Los routers caseros atienden los pings con el
    /// procesador y a veces los demoran hasta 90 ms sin que eso afecte al tráfico (medido el 03/10 con UDP fijo).</summary>
    private static int Lento(Tramo t) => t switch
    {
        Tramo.RouterIntermedio or Tramo.RouterPrincipal => 100,
        Tramo.Proveedor => 120,
        Tramo.Internet => 150,
        Tramo.Dns => 300,
        _ => int.MaxValue,
    };

    private void Refrescar()
    {
        foreach (var f in _filas) RefrescarFila(f);

        var v = _medicion.Veredicto;
        var (fondo, texto, caja) = Tonos[v.Nivel];
        string? donde = v.Nivel is not (Nivel.Aviso or Nivel.Grave) ? null
            : v.Lugar ?? (v.Donde is { } t ? _medicion.NombreDe(t) : null);
        Pastilla.Background = fondo;
        TxtEstado.Foreground = texto;
        TxtEstado.Text = v.Titulo;
        Caja.Background = caja;
        TxtTitulo.Text = donde is null ? v.Titulo : $"Dónde está el problema: {donde}";
        TxtTitulo.ToolTip = TxtTitulo.Text;
        TxtVeredicto.Text = v.Texto;
        TxtVeredicto.ToolTip = v.Texto;

        var internet = _medicion.Internet.Historial;
        string perdidaMinuto = Medicion.Porcentaje(internet.PorcentajePerdida(Medicion.Ventana));
        var latencia = internet.Latencia(Medicion.Ventana);
        TxtSub.Text = !_config.Compacto ? ""
            : donde ?? $"pérdida {perdidaMinuto} · {(latencia is null ? "—" : $"{latencia:0} ms")}";
        TxtNombre.ToolTip = string.IsNullOrEmpty(_medicion.Ruta) ? null : $"Ruta: {_medicion.Ruta}";

        var hora = internet.Cantidad >= 3600 ? "última hora" : $"desde las {_medicion.Desde:HH:mm}";
        TxtResumen1.Text = $"Pérdida a internet: {perdidaMinuto} último minuto · {Medicion.Porcentaje(internet.PorcentajePerdida(3600))} {hora}";
        TxtResumen2.Text = $"Cortes hoy: {_medicion.Registro.CortesDeHoy()}" + (_medicion.UltimoCorte is { } c
            ? $" · el último a las {c.Inicio:HH:mm} ({c.Segundos} s), en {_medicion.NombreDe(c.Donde)}"
            : "");
        if (_filaLol is not null) RefrescarLol(_filaLol, _lol.Estado());
    }

    private void RefrescarFila(Fila f)
    {
        var n = f.Nodo;
        f.Raiz.Visibility = n.Tramo == Tramo.RouterIntermedio && !n.Aplica ? Visibility.Collapsed : Visibility.Visible;
        f.Nombre.Text = n.Nombre;
        f.Detalle.Text = n.NoContestaPing ? $"{n.Detalle} · no contesta ping" : n.Detalle;

        int ventana = n.Tramo == Tramo.Dns ? Medicion.VentanaDns : Medicion.Ventana;
        var (perdidos, total) = n.Historial.Perdida(ventana);
        double p = total == 0 ? 0 : 100.0 * perdidos / total;
        bool cuenta = n.Aplica && !n.NoContestaPing && total > 0;

        f.Perdida.Text = !n.Aplica || total == 0 ? "—" : Medicion.Porcentaje(p);
        f.Perdida.Foreground = !cuenta ? TextoTenue : p >= 20 ? Rojo : p >= 2 ? Ambar : TextoClaro;
        var demora = n.Tramo == Tramo.Pc ? null : n.Historial.Latencia(ventana);
        f.Demora.Text = demora is null ? "—" : $"{demora:0}";
        f.Demora.Foreground = demora > Lento(n.Tramo) ? Ambar : TextoClaro;

        f.Punto.Fill = !cuenta ? Gris
            : n.Historial.PerdidosSeguidos() >= 2 || p >= 20 ? Rojo
            : p >= 2 ? Ambar
            : Verde;

        // Cada tira es un segundo; el DNS se consulta cada 5, así que cada consulta ocupa 5 tiras (el mismo minuto).
        int porMuestra = n.Tramo == Tramo.Dns ? Ticks / Medicion.VentanaDns : 1;
        var ultimos = n.Historial.Ultimos(Ticks / porMuestra).ToList();
        int vacias = Ticks / porMuestra - ultimos.Count;
        for (int i = 0; i < Ticks; i++)
        {
            int k = i / porMuestra - vacias;
            if (k < 0)
            {
                f.Tiras[i].Fill = SinDato;
                continue;
            }

            var (ok, ms) = ultimos[k];
            f.Tiras[i].Fill = !ok ? (n.NoContestaPing ? Gris : Rojo) : ms > Lento(n.Tramo) ? Ambar : Verde;
        }
    }

    /// <summary>La fila de LoL: cada tira es un segundo (verde bien, ámbar salto o paquete perdido, rojo microcorte).</summary>
    private void RefrescarLol(Fila f, EstadoLol e)
    {
        f.Nombre.Text = f.Nodo.Nombre;
        f.Detalle.Text = e.Detalle;
        f.Raiz.ToolTip = $"{f.Nodo.Ayuda}\nCamino: {e.Ruta}";
        bool hayDatos = e.Segundos.Any(x => x > 0);
        f.Perdida.Text = hayDatos ? Medicion.Porcentaje(e.Perdida) : "—";
        f.Perdida.Foreground = !hayDatos ? TextoTenue : e.Perdida >= 5 ? Rojo : e.Perdida >= 1 ? Ambar : TextoClaro;
        f.Demora.Text = e.Mediana is int m ? $"{m}" : "—";
        f.Demora.Foreground = e.Mediana is int x && e.Normal > 0 && x >= e.Normal + 60 ? Ambar : TextoClaro;
        var recientes = e.Segundos.TakeLast(10).ToList();
        f.Punto.Fill = !hayDatos ? Gris : recientes.Contains((byte)3) ? Rojo : recientes.Contains((byte)2) ? Ambar : Verde;
        for (int i = 0; i < Ticks; i++)
            f.Tiras[i].Fill = e.Segundos[i] switch { 1 => Verde, 2 => Ambar, 3 => Rojo, _ => SinDato };

        string linea;
        if (e.UltimaPartida is { } p)
            linea = $"LoL · última partida {p.Inicio:HH:mm}–{p.Fin:HH:mm}: ping {p.PingNormal} ms, " +
                    (p.Saltos == 0 ? "sin lag" : $"{p.Saltos} con lag ({p.Resumen})");
        else if (e.Ultimo is { } u)
            linea = $"LoL hoy: {e.EventosHoy} {(e.EventosHoy == 1 ? "evento" : "eventos")} · el último a las {u.Inicio:HH:mm}, en {u.Donde}";
        else
            linea = e.Intensivo ? "LoL · sin saltos ni microcortes desde que se abrió el juego" : "LoL · se mide fuerte cuando abras el juego";
        TxtResumen3.Text = linea;
        var ayuda = new StringBuilder(linea);
        if (e.Ultimo is { } ultimo) ayuda.Append($"\nÚltimo evento: {MedicionLol.Texto(ultimo)}");
        ayuda.Append("\nTodo queda en %LOCALAPPDATA%\\MonitorRed\\lol.csv.");
        TxtResumen3.ToolTip = ayuda.ToString();
    }

    // ── Ventana y menú ──────────────────────────────────────────────────────────────

    private void Panel_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ClickCount == 2)
        {
            CambiarCompacto();
            return;
        }

        if (e.ButtonState != MouseButtonState.Pressed) return;
        try
        {
            DragMove();
            GuardarPosicion();
        }
        catch (InvalidOperationException)
        {
        }
    }

    private void BtnAchicar_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        e.Handled = true;
        CambiarCompacto();
    }

    private void BtnCerrar_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        e.Handled = true;
        Close();
    }

    private void CambiarCompacto()
    {
        _config.Compacto = !_config.Compacto;
        _config.Guardar();
        AplicarCompacto();
        Refrescar();
    }

    /// <summary>Achicado queda solo el encabezado: el estado y, si hay un problema, dónde está.</summary>
    private void AplicarCompacto()
    {
        bool chico = _config.Compacto;
        Cuerpo.Visibility = chico ? Visibility.Collapsed : Visibility.Visible;
        TxtNombre.Text = chico ? "Red" : "Monitor de red";
        BtnAchicar.Text = chico ? "" : "";
        BtnAchicar.ToolTip = chico ? "Agrandar (doble clic)" : "Achicar (doble clic)";
        MenuCompacto.IsChecked = chico;
    }

    private void GuardarPosicion()
    {
        if (_opciones.EsPrueba || _ubicarAbajo) return;
        _config.X = Left;
        _config.Y = Top;
        _config.Guardar();
    }

    private void MenuCompacto_Click(object sender, RoutedEventArgs e) => CambiarCompacto();

    private void MenuSiempreVisible_Click(object sender, RoutedEventArgs e)
    {
        Topmost = MenuSiempreVisible.IsChecked;
        _config.SiempreVisible = Topmost;
        _config.Guardar();
    }

    private void MenuInicio_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            Configuracion.AbrirAlIniciar = MenuInicio.IsChecked;
        }
        catch (Exception ex) when (ex is UnauthorizedAccessException or System.Security.SecurityException or IOException)
        {
            MessageBox.Show(this, $"No se pudo cambiar el inicio con Windows: {ex.Message}", "Monitor de red");
        }

        MenuInicio.IsChecked = Configuracion.AbrirAlIniciar;
    }

    // Se abre una copia: Excel bloquea el archivo que abre y el gadget no podría seguir anotando.
    private void MenuRegistro_Click(object sender, RoutedEventArgs e)
    {
        if (_medicion.Registro.AbrirCopia() is null)
            MessageBox.Show(this, "Todavía no hubo cortes: el registro se crea con el primero.", "Monitor de red");
    }

    private void MenuRegistroLol_Click(object sender, RoutedEventArgs e)
    {
        if (_lol.AbrirRegistro() is null)
            MessageBox.Show(this, "Todavía no hubo saltos, microcortes ni partidas analizadas.", "Monitor de red");
    }

    private void MenuCopiar_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            Clipboard.SetText(_medicion.Diagnostico());
        }
        catch (ExternalException)
        {
            MessageBox.Show(this, "El portapapeles está ocupado por otro programa; prueba de nuevo.", "Monitor de red");
        }
    }

    private void MenuRedescubrir_Click(object sender, RoutedEventArgs e) => _medicion.Redescubrir();

    private void MenuCerrar_Click(object sender, RoutedEventArgs e) => Close();

    /// <summary>Guarda una imagen del gadget (para probarlo sin mirar el escritorio), sobre un fondo como el de Windows.</summary>
    private void Capturar(string archivo)
    {
        var tamaño = new Size(Raiz.ActualWidth, Raiz.ActualHeight);
        const double escala = 2;
        var imagen = new RenderTargetBitmap((int)(tamaño.Width * escala), (int)(tamaño.Height * escala), 96 * escala, 96 * escala, PixelFormats.Pbgra32);
        var fondo = new DrawingVisual();
        using (var dc = fondo.RenderOpen()) dc.DrawRectangle(Pincel("#2D3A4B"), null, new Rect(tamaño));
        imagen.Render(fondo);
        imagen.Render(Raiz);
        var png = new PngBitmapEncoder();
        png.Frames.Add(BitmapFrame.Create(imagen));
        using var salida = File.Create(archivo);
        png.Save(salida);
    }

    private static Brush Pincel(string color)
    {
        var b = (SolidColorBrush)new BrushConverter().ConvertFromString(color)!;
        b.Freeze();
        return b;
    }
}
