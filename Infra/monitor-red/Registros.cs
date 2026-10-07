using System.Diagnostics;
using System.IO;
using System.Text;

namespace MonitorRed;

/// <summary>
/// Un registro CSV que no pierde filas si el archivo está ocupado. Excel bloquea el archivo que tiene abierto: el
/// 03/10/2026 se perdieron así los cortes y los eventos de LoL de toda una noche. Las filas esperan en memoria y se
/// escriben apenas se pueda; para mirarlo se abre una copia, así el original nunca queda bloqueado.
/// </summary>
public sealed class ArchivoCsv(string archivo, string cabecera, int maxPendientes = 2000)
{
    private readonly List<string> _pendientes = [];
    private readonly object _candado = new();

    public string Archivo { get; } = archivo;

    public int Pendientes
    {
        get
        {
            lock (_candado) return _pendientes.Count;
        }
    }

    /// <summary>Anota una fila. Con <paramref name="escribirYa"/> en falso queda para la próxima escritura (para
    /// los registros de cada segundo, que se escriben de a varias filas).</summary>
    public void Anotar(string linea, bool escribirYa = true)
    {
        lock (_candado)
        {
            _pendientes.Add(linea);
            if (_pendientes.Count > maxPendientes) _pendientes.RemoveRange(0, _pendientes.Count - maxPendientes);
            if (escribirYa) Escribir();
        }
    }

    /// <summary>Escribe lo que esté esperando (las mediciones lo llaman cada tanto).</summary>
    public void Reintentar()
    {
        lock (_candado)
        {
            if (_pendientes.Count > 0) Escribir();
        }
    }

    private void Escribir()
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(Archivo)!);
            using var f = new FileStream(Archivo, FileMode.Append, FileAccess.Write, FileShare.Read);
            bool nuevo = f.Length == 0;
            using var w = new StreamWriter(f, new UTF8Encoding(encoderShouldEmitUTF8Identifier: true));
            if (nuevo) w.WriteLine(cabecera);
            foreach (var l in _pendientes) w.WriteLine(l);
            w.Flush();
            _pendientes.Clear();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            // Ocupado (por ejemplo, abierto en Excel): las filas siguen esperando.
        }
    }

    /// <summary>Las filas del archivo más las que esperan, leídas sin bloquearlo (Excel puede tenerlo abierto).</summary>
    public List<string> Filas()
    {
        var filas = new List<string>();
        lock (_candado)
        {
            try
            {
                if (File.Exists(Archivo))
                {
                    using var f = new FileStream(Archivo, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
                    using var r = new StreamReader(f, Encoding.UTF8, detectEncodingFromByteOrderMarks: true);
                    while (r.ReadLine() is { } l) filas.Add(l);
                }
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
            }

            if (filas.Count == 0) filas.Add(cabecera);
            filas.AddRange(_pendientes);
        }

        return filas;
    }

    /// <summary>Abre en Excel (o el programa de los .csv) una copia con todo lo anotado; null si todavía no hay filas.</summary>
    public string? AbrirCopia()
    {
        var filas = Filas();
        if (filas.Count <= 1) return null;
        var copia = Path.Combine(Path.GetTempPath(), $"{Path.GetFileNameWithoutExtension(Archivo)} {DateTime.Now:yyyy-MM-dd HH.mm.ss}.csv");
        File.WriteAllLines(copia, filas, new UTF8Encoding(encoderShouldEmitUTF8Identifier: true));
        Process.Start(new ProcessStartInfo(copia) { UseShellExecute = true });
        return copia;
    }
}
