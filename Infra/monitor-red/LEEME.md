# Monitor de red (gadget de escritorio)

Una ventanita siempre a mano que mide cada segundo la pérdida de paquetes en cada tramo entre tu PC e internet y dice
**dónde está el problema**: en tu PC, en tu red (router intermedio o router principal) o en tu conexión (el proveedor).

Se abre con el acceso directo **«Monitor de red»** del escritorio. Abrirlo de nuevo no duplica la ventana.

## Qué muestra

| Fila | Qué se mide | Si se corta aquí… |
|---|---|---|
| Tu PC | Que la tarjeta de red tenga enlace y dirección (y errores de la tarjeta) | Tu PC, su cable o el equipo al que se conecta |
| Router intermedio | Ping a la puerta de enlace (hoy 192.168.0.1) | Ese router o el cable hasta él |
| Router principal | Ping al router que sale a internet (hoy 192.168.1.1) | El router principal o el cable entre los dos |
| Tu conexión | El primer equipo del proveedor (hoy 10.115.222.20), medido como traceroute | La línea, el módem o el proveedor |
| Internet | Ping a 1.1.1.1 y 8.8.8.8 (basta con que conteste uno) | Más allá: la red del proveedor |
| DNS | Una consulta a www.google.com cada 5 segundos, directa al servidor DNS | Las páginas no cargan aunque haya conexión |

Cada fila tiene una tira con los últimos 60 segundos (verde: respondió; ámbar: lento; rojo: se perdió; gris: ese equipo
no contesta pings, lo que no es una falla), la pérdida del último minuto y la demora en milisegundos.

Abajo: el veredicto en palabras, la pérdida a internet del último minuto y de la última hora, y los cortes de hoy.

## Cómo decide dónde está el problema

Los routers y el proveedor se descubren solos con un traceroute (sin permisos de administrador) al abrirlo, cuando
cambia la red y cada 10 minutos. Durante un corte no se vuelve a buscar la ruta (saldría cortada); si el gadget arranca
con internet caído, usa la última ruta buena que encontró con la misma puerta de enlace.

Cuando internet deja de responder, el problema está en **el primer tramo, de adentro hacia afuera, que tampoco
respondió en esos mismos segundos** (al menos la mitad de ellos y bastante más que cuando internet andaba bien, para no
culpar a un equipo que descarta pings por su cuenta). Si todos tus equipos responden, es la red del proveedor.

- **Sin internet**: dos segundos seguidos sin respuesta de internet (o la tarjeta sin enlace).
- **Pérdida X %**: 2 o más paquetes perdidos en el último minuto (uno suelto es ruido). Ámbar hasta 20 %, rojo desde ahí.
- **Falla el DNS**: hay conexión pero el DNS no respondió 2 o más de las últimas consultas.
- **Internet lento**: más de 150 ms; si la demora ya empieza en tus routers, tu red está saturada.

Cada corte de 2 segundos o más (desde el primer segundo sin internet hasta tres seguidos bien; un paquete suelto
perdido no cuenta como corte, pero se ve en la pérdida) queda en `%LOCALAPPDATA%\MonitorRed\cortes.csv` (se abre con
Excel): fecha, inicio, fin, segundos, intentos perdidos y dónde fue. Sirve para mostrarle al proveedor cuándo se cortó y
que no era tu red. Los cortes del DNS se anotan aparte, desde 2 consultas fallidas seguidas.

## La línea de LoL (LAN)

Si League of Legends está instalado aparece una fila más, **LoL · LAN**, que mide el camino de los paquetes de la
partida (servidores de LAN, en Miami):

- **Intensiva:** con el cliente o la partida abiertos, 10 mediciones por segundo en cada tramo (1 por segundo si LoL
  está cerrado). Detecta **microcortes desde 0,2 s** (2 sondas seguidas perdidas) y **saltos de ping** (2 segundos o
  más con la mediana 60 ms por encima de lo normal).
- **El camino:** el servidor de la partida lo anota el juego en su registro (`Logs\GameLogs\<partida>\*_r3dlog.txt`,
  hoy `192.207.0.8`). No contesta pings, así que se mide con pings que mueren en cada salto hacia él (como un
  traceroute): tus routers, el primer equipo del proveedor, el último antes del enlace internacional y el último que
  contesta (Miami, ~65 ms). Además, un router de Riot en Miami por su propia red (`104.160.151.149`, por Lima y
  Bogotá) y una conversación UDP fija a `8.8.8.8` como referencia.
- **Dónde fue:** el primer tramo, de adentro hacia afuera, que también falló en esos mismos instantes (o segundos, para
  los saltos): tu red (router intermedio o principal), tu proveedor (su primer equipo, su red en el país o su enlace a
  Miami). En el veredicto: «Lag en LoL» o «Microcorte en LoL» con el lugar, y si esta PC estaba bajando mucho en ese
  momento (una descarga o un video).
- **Al terminar cada partida** lee el registro de red del juego (`*_netlog.txt`: una línea cada 10 s con la demora y
  los paquetes perdidos que vio el juego), junta los momentos con lag y, para cada uno, mira qué pasaba en el camino:
  si todo hasta Miami estaba normal, fue en Riot o en la vuelta.
- Todo queda en `%LOCALAPPDATA%\MonitorRed\lol.csv`.

Lo que se aprendió midiendo la red de esta casa (03/10/2026), y por qué la línea decide así:

- **Los routers caseros demoran sus propios pings** (y el primer paquete de cada conversación nueva) hasta ~90 ms,
  más o menos cada 1,1 s; **no demoran las conversaciones ya establecidas**, como la del juego (medido a la vez con
  ping, UDP con puerto nuevo y UDP con puerto fijo: solo los dos primeros saltaban). Por eso la línea decide los saltos
  con la mediana de cada segundo y los routers se pintan ámbar recién desde 100 ms. Reiniciarlos no cambió nada.
- En las partidas del 03/10 el juego anotó **0 paquetes perdidos** y ping normal de 71 ms, con **saltos parejos a
  ~180 ms durante 10–20 s** (7 en la partida de las 16:30): parecen cambios de ruta, no saturación (que daría un ping
  irregular).
- El juego va a Miami por el enlace internacional del proveedor (Telefónica), no por la entrada de Riot en Lima.

## Uso

- Arrastrar con el mouse para moverlo (recuerda dónde quedó).
- Doble clic (o la flechita) lo achica a una sola línea con el estado y, si hay problema, dónde.
- Clic derecho: achicar, siempre visible (encima de las ventanas), abrir al iniciar Windows, ver el registro de cortes,
  copiar el diagnóstico (texto para mandar al proveedor), volver a buscar los routers y cerrar.

## Archivos

| Archivo | Para qué |
|---|---|
| `Medicion.cs` | Mide (pings, traceroute, DNS), decide dónde está el problema y anota los cortes |
| `Lol.cs` | La línea de LoL: sondeo intensivo del camino a la partida, microcortes, saltos y el registro del juego |
| `MainWindow.xaml(.cs)` | La ventana: filas, tiras, veredicto, menú, modo achicado |
| `Configuracion.cs` | `config.json`, abrir al iniciar Windows y el registro de errores |
| `App.xaml(.cs)` | Arranque, una sola ventana a la vez y las opciones de prueba |
| `icono.py` | Genera `monitor-red.ico` (Pillow) |
| `construir.ps1` | Compila a `app\MonitorRed.exe` y crea el acceso directo del escritorio |

En `%LOCALAPPDATA%\MonitorRed\` quedan `config.json` (posición, opciones y la última ruta), `cortes.csv` y, si algo
raro pasara, `errores.log`. En `config.json` se pueden fijar a mano `routerIntermedio`, `routerPrincipal`, `proveedor`,
`dns` (lista), `internet` (lista) y `nombreDns`; vacíos se descubren solos.

## Compilar

```powershell
powershell -ExecutionPolicy Bypass -File Infra\monitor-red\construir.ps1
```

Usa el .NET 10 Desktop Runtime (ya instalado con el SDK). Si el gadget está abierto lo cierra, compila y lo vuelve a abrir.

## Probar sin mirar el escritorio

```powershell
app\MonitorRed.exe --diagnostico diag.txt 20 --captura gadget.png
app\MonitorRed.exe --captura gadget.png 25 --simular principal
```

- `--captura archivo.png [segundos]`: mide esos segundos (15 por defecto) fuera de la pantalla, guarda una imagen y se cierra.
- `--diagnostico archivo.txt [segundos]`: lo mismo, pero guarda el diagnóstico en texto.
- `--simular pc|intermedio|principal|proveedor|internet|dns`: finge un corte de 5 segundos cada 15 en ese tramo (y en
  los de más afuera, como pasa de verdad) para ver cómo lo explica.
- `--simular lol` / `--simular lol-red`: cada 30 s finge un microcorte de 0,5 s y un salto de +110 ms durante 4 s en
  el camino a LoL (solo en Miami, o también en tus routers) para ver cómo lo atribuye.
- `--partida ruta\al\netlog.txt`: analiza el registro de red de una partida ya jugada, como al terminar una.
- `--grande`: muestra el gadget entero aunque esté achicado.

Las pruebas no escriben nada en `%LOCALAPPDATA%\MonitorRed` (ni la configuración ni los cortes fingidos).
