/* Monitor de seguridad de Galería — PWA sin dependencias.
 * Datos: /monitor/datos/todo.json, con los dos servidores. Lo arma el recolector de dev una vez por minuto en un
 * segundo fijo y dice cuándo estará el próximo: la app lo pide justo entonces (con la cuenta regresiva a la vista)
 * y anota qué trajo cada actualización. nginx solo lo entrega si el token es de un SuperAdmin (lo comprueba contra
 * la API de Galería). */
'use strict';

const VERSION = '1.2.0 (06/10/2026)';
const GOOGLE_CLIENT_ID = '309885123100-fpe3vduhuqhcnrhb3h5akobn3vqau3ej.apps.googleusercontent.com';
const SERVIDORES = [
  { id: 'dev', nombre: 'Desarrollo', ip: '38.250.161.89' },
  { id: 'qa', nombre: 'QA', ip: '149.34.48.63' },
];
const CLAVE_TOKEN = 'monitor.token';
const CLAVE_COPIA = 'monitor.copia';
const MARGEN_MS = 2500;                          // se pide un poco después de la hora que anuncia el servidor
const REINTENTOS_MS = [3000, 4000, 6000, 10000]; // si al pedir todavía no estaban los datos nuevos
const ESPERA_ERROR_MS = 30000;                   // sin conexión o servidor atrasado
const COPIA_CADA_MS = 5 * 60000;                 // copia en el dispositivo para verla sin conexión
const HISTORIAL_MAX = 12;

const TIPOS = {
  ssh_fallido: { nombre: 'Intento SSH', plural: 'Intentos SSH' },
  ssh_escaneo: { nombre: 'Escaneo SSH', plural: 'Escaneos SSH' },
  firewall: { nombre: 'Bloqueo de firewall', plural: 'Bloqueos de firewall' },
  web: { nombre: 'Web sospechosa', plural: 'Web sospechosa' },
  baneo: { nombre: 'Baneo', plural: 'Baneos' },
  desbaneo: { nombre: 'Fin de baneo', plural: 'Fin de baneo' },
  sql_fallido: { nombre: 'Login SQL fallido', plural: 'Logins SQL fallidos' },
  app_fallo: { nombre: 'Ingreso rechazado (app)', plural: 'Rechazos en la app' },
  app_ok: { nombre: 'Ingreso a la app', plural: 'Ingresos a la app' },
  app_http: { nombre: 'Pedido de login (app)', plural: 'Pedidos de login' },
  ssh_ingreso: { nombre: 'Ingreso SSH', plural: 'Ingresos SSH' },
};
const ATAQUES = ['ssh_fallido', 'ssh_escaneo', 'firewall', 'web', 'baneo', 'sql_fallido', 'app_fallo'];
const VENTANAS = { '24h': '24 horas', '7d': '7 días', '30d': '30 días' };

const estado = {
  token: null,
  datos: {},
  desdeCopia: false,
  escrito: 0,          // cuándo armó el servidor los datos que se ven (s)
  proximo: 0,          // cuándo dijo que estarán los próximos (s, reloj del servidor)
  proximaConsulta: 0,  // cuándo vuelve a pedir la app (ms, reloj de este equipo)
  inicioEspera: 0,     // desde cuándo corre la cuenta regresiva (ms), para la barra
  avanceAnterior: 0,
  desfase: 0,          // reloj del servidor menos el de este equipo (ms)
  reintento: 0,
  cargando: false,
  abortar: null,
  reloj: null,
  ultimaOk: 0,
  avisoListo: 0,       // hasta cuándo se muestra «✓ Actualizado»
  resumen: '',
  historial: [],
  ultimaCopia: 0,
  marca: {},           // por servidor: hora del evento más nuevo antes de la última actualización
  nuevos: {},          // por servidor: qué llegó en la última actualización ({ total, porTipo })
  resaltar: false,
  servidor: guardado('monitor.servidor', 'dev'),
  ventana: guardado('monitor.ventana', '24h'),
  ocultosGrafico: new Set(),
  tiposEventos: new Set(Object.keys(TIPOS).filter((t) => t !== 'app_http')),
  busqueda: '',
  instalar: null,
};

/* ------------------------------------------------------------------------------------------ utilidades */

function guardado(clave, defecto) {
  try { return localStorage.getItem(clave) || defecto; } catch { return defecto; }
}
function guardar(clave, valor) {
  try { localStorage.setItem(clave, valor); } catch { /* sin almacenamiento: no pasa nada */ }
}
function borrar(...claves) {
  try { claves.forEach((c) => localStorage.removeItem(c)); } catch { /* nada */ }
}
const $ = (sel) => document.querySelector(sel);
const esc = (v) => String(v ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const nf = new Intl.NumberFormat('es-PE');
const num = (n) => nf.format(Number(n) || 0);
const fFecha = new Intl.DateTimeFormat('es-PE', { timeZone: 'America/Lima', day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit', hour12: false });
const fDia = new Intl.DateTimeFormat('es-PE', { timeZone: 'America/Lima', day: '2-digit', month: '2-digit' });
const fDiaLargo = new Intl.DateTimeFormat('es-PE', { timeZone: 'America/Lima', day: '2-digit', month: '2-digit', year: 'numeric' });
const fHora = new Intl.DateTimeFormat('es-PE', { timeZone: 'America/Lima', hour: '2-digit', minute: '2-digit', hour12: false });
const fHoraSeg = new Intl.DateTimeFormat('es-PE', { timeZone: 'America/Lima', hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false });
const fecha = (ts) => (ts ? fFecha.format(new Date(ts * 1000)) : '—');
const horaSeg = (ts) => (ts ? fHoraSeg.format(new Date(ts * 1000)) : '—');

function hace(ts) {
  if (!ts) return '—';
  const s = Math.max(0, Math.round(Date.now() / 1000 - ts));
  if (s < 60) return `hace ${s} s`;
  if (s < 3600) return `hace ${Math.round(s / 60)} min`;
  if (s < 86400) return `hace ${Math.round(s / 3600)} h`;
  const d = Math.round(s / 86400);
  return `hace ${d} ${d === 1 ? 'día' : 'días'}`;
}
function duracion(s) {
  return s < 60 ? `${s} s` : `${Math.floor(s / 60)} min ${String(s % 60).padStart(2, '0')} s`;
}
/** Nombre del país en español a partir del código (el servidor solo manda el nombre si no es un país). */
let paises = null;
function nombrePais(cc, nombre) {
  if (nombre || !cc || cc === '--') return nombre || '';
  try {
    paises = paises || new Intl.DisplayNames(['es'], { type: 'region' });
    return paises.of(cc) || cc;
  } catch {
    return cc;
  }
}
function celdaFecha(ts) {
  return `<td class="fecha">${esc(fecha(ts))}<small>${esc(hace(ts))}</small></td>`;
}
/* Los despliegues a dev y QA entran por SSH desde máquinas de GitHub Actions, con una IP distinta (y de cualquier país)
 * cada vez. El servidor marca «github» en los ingresos SSH que vienen de ahí (ver recolector.py); la marca no prueba
 * que sea un despliegue nuestro, porque el rango es de Azure y lo comparten otros clientes: hay que cotejar la hora. */
const OCTOCAT = '<svg viewBox="0 0 16 16" width="12" height="12" aria-hidden="true" focusable="false"><path fill="currentColor" d="M8 0c4.42 0 8 3.58 8 8a8.013 8.013 0 0 1-5.45 7.59c-.4.08-.55-.17-.55-.38 0-.27.01-1.13.01-2.2 0-.75-.25-1.23-.54-1.48 1.78-.2 3.65-.88 3.65-3.95 0-.88-.31-1.59-.82-2.15.08-.2.36-1.02-.08-2.12 0 0-.67-.22-2.2.82-.64-.18-1.32-.27-2-.27-.68 0-1.36.09-2 .27-1.53-1.03-2.2-.82-2.2-.82-.44 1.1-.16 1.92-.08 2.12-.51.56-.82 1.28-.82 2.15 0 3.06 1.86 3.75 3.64 3.95-.23.2-.44.55-.51 1.07-.46.21-1.61.55-2.33-.66-.15-.24-.6-.83-1.23-.82-.67.01-.27.38.01.53.34.19.73.9.82 1.13.16.45.68 1.31 2.69.94 0 .67.01 1.3.01 1.49 0 .21-.15.45-.55.38A7.995 7.995 0 0 1 0 8c0-4.42 3.58-8 8-8Z"/></svg>';
const AVISO_GITHUB = 'Entró desde una máquina de GitHub Actions (rango de IP que publica GitHub): es lo normal cuando se publica a dev o QA. ' +
  'Ese rango es de Azure y lo comparten otros clientes, así que cotéjalo con la hora del despliegue en GitHub Actions.';
function marcaOrigen(origen) {
  return origen === 'github' ? `<span class="origen origen-github" title="${esc(AVISO_GITHUB)}">${OCTOCAT}GitHub Actions</span>` : '';
}
function celdaIp(ip, pais, etiqueta, origen) {
  if (!ip) return '<td>—</td>';
  const [cc, nombre] = pais || [];
  const lugar = nombrePais(cc, nombre);
  return `<td><span class="ip">${esc(ip)}</span>${etiqueta ? `<span class="etiqueta-ip">${esc(etiqueta)}</span>` : ''}${marcaOrigen(origen)}` +
    `${lugar ? `<span class="pais">${esc(cc && cc !== '--' && cc !== lugar ? `${cc} · ${lugar}` : lugar)}</span>` : ''}</td>`;
}
function tipo(t) {
  return `<span class="tipo t-${esc(t)}">${esc(TIPOS[t]?.nombre || t)}</span>`;
}
function vacio(columnas, texto) {
  return `<tbody><tr><td class="vacio" colspan="${columnas}">${esc(texto)}</td></tr></tbody>`;
}
function datosServidor() {
  return estado.datos[estado.servidor];
}
/** Filas que llegaron en la última actualización: marca fija hasta la siguiente y un destello al aparecer. */
function claseNueva(ts) {
  const marca = estado.marca[estado.servidor];
  if (marca == null || ts <= marca) return '';
  return estado.resaltar ? 'nuevo destello' : 'nuevo';
}

/* ------------------------------------------------------------------------------------------------ sesión */

function contenidoToken(t) {
  try {
    const b64 = t.split('.')[1].replace(/-/g, '+').replace(/_/g, '/');
    const bytes = Uint8Array.from(atob(b64.padEnd(b64.length + ((4 - (b64.length % 4)) % 4), '=')), (c) => c.charCodeAt(0));
    return JSON.parse(new TextDecoder().decode(bytes));
  } catch {
    return null;
  }
}
function tokenUtil(t) {
  const p = t && contenidoToken(t);
  return !!(p && p.token_type === 'access' && p.exp * 1000 > Date.now() + 60000);
}

async function postJson(url, cuerpo, token) {
  const r = await fetch(url, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', ...(token ? { Authorization: `Bearer ${token}` } : {}) },
    body: JSON.stringify(cuerpo ?? {}),
  });
  let d = null;
  try { d = await r.json(); } catch { /* sin cuerpo */ }
  if (!r.ok || (d && d.success === false)) {
    const texto = d?.message || d?.mensaje || (r.status === 401 ? 'Correo o contraseña incorrectos.' : `No se pudo entrar (error ${r.status}).`);
    throw new Error(texto);
  }
  return d;
}

async function terminarIngreso(preToken) {
  const sel = await postJson('/api/auth/select-empresa', {}, preToken);
  const empresas = sel?.empresasDisponibles || [];
  if (!empresas.length) throw new Error('Tu usuario no tiene ninguna galería asignada.');
  const id = empresas[0].empresaId ?? empresas[0].EmpresaId;
  const conf = await postJson('/api/auth/confirmar-empresa', { empresaId: id }, preToken);
  if (!conf?.token) throw new Error('No se pudo completar el ingreso.');
  return conf.token;
}

async function entrar(token) {
  estado.token = token;
  guardar(CLAVE_TOKEN, token);
  mostrarMensaje('');
  const ok = await cargarDatos('ingreso');
  if (ok) mostrarTablero();
}

/** Al salir no queda nada en el dispositivo: ni el token ni la copia de los datos. */
function salir(mensaje) {
  estado.token = null;
  borrar(CLAVE_TOKEN, CLAVE_COPIA);
  pararReloj();
  if (estado.abortar) estado.abortar.abort();
  Object.assign(estado, { datos: {}, escrito: 0, proximo: 0, proximaConsulta: 0, historial: [], marca: {}, nuevos: {}, ultimaOk: 0, reintento: 0 });
  mostrarIngreso(mensaje);
}

function mostrarMensaje(texto) {
  const m = $('#ingresoMensaje');
  m.textContent = texto || '';
  m.hidden = !texto;
}

function mostrarIngreso(mensaje) {
  $('#tablero').hidden = true;
  $('#detalle').hidden = true;
  $('#ingreso').hidden = false;
  mostrarMensaje(mensaje || '');
  let compartido = null;
  try { compartido = localStorage.getItem('authToken'); } catch { /* nada */ }
  const boton = $('#usarSesion');
  boton.hidden = !tokenUtil(compartido);
  boton.onclick = () => entrar(compartido);
  cargarGoogle();
}

function mostrarTablero() {
  $('#ingreso').hidden = true;
  $('#tablero').hidden = false;
  renderTodo();
  pintarHistorial();
  iniciarReloj();
}

let googleCargado = false;
function cargarGoogle() {
  if (googleCargado) return;
  googleCargado = true;
  const s = document.createElement('script');
  s.src = 'https://accounts.google.com/gsi/client';
  s.async = true;
  s.onload = () => {
    try {
      window.google.accounts.id.initialize({
        client_id: GOOGLE_CLIENT_ID,
        callback: async (resp) => {
          try {
            const r = await postJson('/api/auth/google', { credential: resp.credential });
            await entrar(await terminarIngreso(r.token));
          } catch (e) {
            mostrarMensaje(e.message);
          }
        },
      });
      const oscuro = window.matchMedia('(prefers-color-scheme: dark)').matches;
      window.google.accounts.id.renderButton($('#botonGoogle'), {
        theme: oscuro ? 'filled_black' : 'outline', size: 'large', text: 'signin_with', locale: 'es', width: 300,
      });
    } catch { $('#botonGoogle').hidden = true; }
  };
  s.onerror = () => { $('#botonGoogle').textContent = 'Google no está disponible sin conexión.'; };
  document.head.appendChild(s);
}

/* ------------------------------------------------------------------------------------------------- datos */

class ErrorSesion extends Error {}

/** Diferencia entre el reloj del servidor (cabecera Date, sin milisegundos) y el de este equipo. Solo se corrige
 *  si pasa de 2 s: así la cuenta regresiva no se adelanta ni se atrasa aunque el equipo tenga mal la hora. */
function ajustarReloj(cabecera) {
  const servidor = Date.parse(cabecera || '');
  if (!Number.isFinite(servidor)) return;
  const d = servidor + 500 - Date.now();
  estado.desfase = Math.abs(d) > 2000 ? d : 0;
}
const aLocal = (segundosServidor) => segundosServidor * 1000 - estado.desfase;

async function pedirTodo() {
  const controlador = new AbortController();
  estado.abortar = controlador;
  const tope = setTimeout(() => controlador.abort(), 20000);
  try {
    const r = await fetch('datos/todo.json', { headers: { Authorization: `Bearer ${estado.token}` }, cache: 'no-store', signal: controlador.signal });
    if (r.status === 401) throw new ErrorSesion('Tu sesión venció. Vuelve a entrar.');
    if (r.status === 403) throw new ErrorSesion('Este monitor solo lo puede ver el SuperAdmin.');
    if (r.status === 404) throw new Error('el servidor todavía no armó los datos');
    if (!r.ok) throw new Error(`el servidor respondió ${r.status}`);
    ajustarReloj(r.headers.get('Date'));
    return await r.json();
  } finally {
    clearTimeout(tope);
    estado.abortar = null;
  }
}

/** Pide los datos. origen: «automática» (la cuenta regresiva llegó a cero), «manual» (botón Actualizar),
 *  «inicio» o «ingreso». Devuelve si hay datos para mostrar. */
async function cargarDatos(origen = 'automática') {
  if (estado.cargando || !estado.token) return false;
  estado.cargando = true;
  $('#refrescar').disabled = true;
  pintarSincro();
  let todo = null;
  let error = null;
  try {
    todo = await pedirTodo();
  } catch (e) {
    error = e;
  } finally {
    estado.cargando = false;
    $('#refrescar').disabled = false;
  }
  if (error instanceof ErrorSesion) {
    salir(error.message);
    return false;
  }
  const ahora = Date.now();
  if (error) {
    if (!Object.keys(estado.datos).length) cargarCopia();
    const hay = Object.keys(estado.datos).length > 0;
    const texto = error.name === 'AbortError' ? 'El servidor no respondió a tiempo.' : `No se pudieron traer los datos (${error.message}).`;
    anotar('error', texto, origen);
    if (origen === 'manual') anunciar(texto);
    programar(ahora + ESPERA_ERROR_MS);
    const aviso = $('#avisoConexion');
    aviso.hidden = !hay;
    aviso.textContent = estado.desdeCopia
      ? 'No se pudo actualizar: se muestran los últimos datos guardados en este dispositivo.'
      : `No se pudo actualizar: se siguen viendo los datos de las ${horaSeg(estado.escrito)}.`;
    if (!hay) mostrarMensaje(error.message.includes('todavía') ? 'Todavía no hay datos: el recolector los arma en menos de un minuto.' : 'Sin conexión con el servidor.');
    if (hay && !$('#tablero').hidden) renderTodo();
    pintarSincro();
    return hay;
  }
  $('#avisoConexion').hidden = true;
  if (todo.escrito !== estado.escrito || estado.desdeCopia) {
    const cambios = aplicar(todo);
    estado.reintento = 0;
    estado.ultimaOk = ahora;
    estado.avisoListo = ahora + 5000;
    estado.resumen = resumenCorto(cambios);
    anotar('nuevo', `Datos de las ${horaSeg(todo.escrito)} · ${textoCambios(cambios)}`, origen);
    if (origen === 'manual') anunciar(`Datos actualizados. ${textoCambios(cambios)}`);
    guardarCopia(todo);
    if (!$('#tablero').hidden) renderTodo();
    programarSiguiente(ahora);
  } else if (origen === 'automática' && estado.reintento < REINTENTOS_MS.length) {
    // Todavía no estaban: se vuelve a mirar en unos segundos, sin anotarlo.
    programar(ahora + REINTENTOS_MS[estado.reintento++]);
  } else if (origen === 'automática') {
    estado.reintento = 0;
    anotar('atrasado', `El servidor no armó datos nuevos: los últimos son de las ${horaSeg(todo.escrito)}.`, origen);
    programar(ahora + ESPERA_ERROR_MS);
  } else {
    anotar('igual', `Sin cambios: los datos de las ${horaSeg(todo.escrito)} siguen siendo los últimos.`, origen);
    if (origen === 'manual') anunciar('Sin cambios desde la última actualización.');
    if (estado.proximaConsulta <= ahora) programarSiguiente(ahora);
  }
  pintarSincro();
  return true;
}

/** La próxima consulta: cuando el servidor dijo que estarán los datos, más un margen. Si esa hora ya pasó (el
 *  recolector está atrasado), en 30 segundos. */
function programarSiguiente(ahora) {
  const siguiente = aLocal(estado.proximo || estado.escrito + 60) + MARGEN_MS;
  programar(siguiente > ahora + 3000 ? siguiente : ahora + ESPERA_ERROR_MS);
}
function programar(ms) {
  estado.proximaConsulta = ms;
  estado.inicioEspera = Date.now();
}

function aplicar(todo, desdeCopia = false) {
  const cambios = {};
  for (const s of SERVIDORES) {
    const antes = estado.datos[s.id];
    const despues = todo?.servidores?.[s.id];
    if (!despues) continue;
    if (!antes || desdeCopia || estado.desdeCopia) {
      cambios[s.id] = null;
      estado.marca[s.id] = null;
      estado.nuevos[s.id] = null;
    } else if (antes.generado === despues.generado) {
      cambios[s.id] = { igual: true };
    } else {
      const desde = antes.eventos?.[0]?.[0] || 0;
      const llegaron = (despues.eventos || []).filter((e) => e[0] > desde);
      const porTipo = {};
      llegaron.forEach((e) => { porTipo[e[1]] = (porTipo[e[1]] || 0) + 1; });
      for (const e of despues.ingresos || []) if (e[0] > desde && e[1] === 'app_ok') porTipo.app_ok = (porTipo.app_ok || 0) + 1;
      cambios[s.id] = { total: llegaron.length, porTipo, lleno: llegaron.length >= (despues.eventos || []).length };
      estado.marca[s.id] = desde;
      estado.nuevos[s.id] = cambios[s.id];
    }
    estado.datos[s.id] = despues;
  }
  estado.escrito = todo?.escrito || 0;
  estado.proximo = todo?.proximo || 0;
  estado.desdeCopia = desdeCopia;
  estado.resaltar = !desdeCopia;
  return cambios;
}

function textoCambios(cambios) {
  const partes = [];
  for (const s of SERVIDORES) {
    const c = cambios?.[s.id];
    if (c === undefined) continue;
    if (c === null) partes.push(`${s.nombre}: primera carga`);
    else if (c.igual) partes.push(`${s.nombre}: sin datos nuevos`);
    else if (!c.total) partes.push(`${s.nombre}: sin eventos nuevos`);
    else partes.push(`${s.nombre}: +${num(c.total)}${c.lleno ? ' o más' : ''} ${c.total === 1 ? 'evento' : 'eventos'}`);
  }
  return partes.join(' · ') || 'sin datos';
}
function resumenCorto(cambios) {
  const total = SERVIDORES.reduce((s, x) => s + (cambios?.[x.id]?.total || 0), 0);
  if (SERVIDORES.every((x) => cambios?.[x.id] === null)) return 'primera carga';
  return total ? `+${num(total)} ${total === 1 ? 'evento nuevo' : 'eventos nuevos'}` : 'sin eventos nuevos';
}

function anotar(tipoAnotacion, texto, origen) {
  estado.historial.unshift({ t: Date.now(), tipo: tipoAnotacion, texto, origen });
  if (estado.historial.length > HISTORIAL_MAX) estado.historial.length = HISTORIAL_MAX;
  pintarHistorial();
}
function anunciar(texto) {
  $('#anuncio').textContent = texto;
}

/** Copia para ver sin conexión: como mucho una vez cada 5 minutos (escribir 160 KB por minuto no hace falta). */
function guardarCopia(todo) {
  if (Date.now() - estado.ultimaCopia < COPIA_CADA_MS) return;
  estado.ultimaCopia = Date.now();
  guardar(CLAVE_COPIA, JSON.stringify(todo));
}
function cargarCopia() {
  try {
    const todo = JSON.parse(guardado(CLAVE_COPIA, 'null'));
    if (!todo?.servidores) return false;
    aplicar(todo, true);
    return true;
  } catch {
    return false;
  }
}

/* ------------------------------------------------- cuenta regresiva y rastro de las actualizaciones */

function iniciarReloj() {
  if (estado.reloj || !estado.token) return;
  estado.reloj = setInterval(latido, 1000);
  latido();
}
function pararReloj() {
  clearInterval(estado.reloj);
  estado.reloj = null;
}
/** Una vez por segundo y solo con la pestaña a la vista: pide cuando toca y mueve el contador. */
function latido() {
  if (!estado.token || $('#tablero').hidden) return;
  if (!estado.cargando && Date.now() >= estado.proximaConsulta) {
    cargarDatos();
    return;
  }
  pintarSincro();
}

function pintarSincro() {
  const caja = $('#sincro');
  const ahora = Date.now();
  const faltan = Math.max(0, Math.ceil((estado.proximaConsulta - ahora) / 1000));
  const ultimo = estado.historial[0];
  let clase = 'esperando';
  let texto;
  if (estado.cargando) {
    clase = 'cargando';
    texto = 'Actualizando…';
  } else if (ahora < estado.avisoListo) {
    clase = 'listo';
    texto = `✓ Actualizado · ${estado.resumen}`;
  } else if (estado.reintento > 0) {
    clase = 'cargando';
    texto = 'Esperando los datos nuevos…';
  } else if (ultimo && (ultimo.tipo === 'error' || ultimo.tipo === 'atrasado')) {
    clase = ultimo.tipo;
    texto = `${ultimo.tipo === 'error' ? 'No se pudo actualizar' : 'El servidor no actualizó'} · reintento en ${duracion(faltan)}`;
  } else {
    texto = `Próxima actualización en ${duracion(faltan)}`;
  }
  caja.className = `sincro ${clase}`;
  $('#sincroTexto').textContent = texto;
  $('#sincroUltima').textContent = estado.ultimaOk ? `Última: ${fHoraSeg.format(new Date(estado.ultimaOk))}` : '';
  // Barra fina bajo la cabecera: se llena hasta la próxima consulta (y vuelve a cero sin animación).
  const barra = $('#sincroAvance');
  const total = Math.max(1, estado.proximaConsulta - estado.inicioEspera);
  const avance = clase === 'cargando' || clase === 'listo' ? 1 : Math.min(1, Math.max(0, (ahora - estado.inicioEspera) / total));
  barra.parentElement.className = `sincro-linea ${clase}`;
  if (avance < estado.avanceAnterior) {
    barra.style.transition = 'none';
    barra.style.transform = `scaleX(${avance})`;
    void barra.offsetWidth;
    barra.style.transition = '';
  } else {
    barra.style.transform = `scaleX(${avance})`;
  }
  estado.avanceAnterior = avance;
  pintarActualizado();
}

function pintarActualizado() {
  const d = datosServidor();
  const p = $('#actualizado');
  if (!d) {
    p.textContent = 'Sin datos de este servidor todavía.';
    return;
  }
  p.className = `actualizado${Date.now() / 1000 - d.generado > 180 ? ' viejo' : ''}`;
  p.innerHTML = `<span class="punto"></span>${esc(d.nombre)} · datos de las ${esc(horaSeg(d.generado))} (${esc(hace(d.generado))})` +
    (estado.desdeCopia ? ' · guardados en este dispositivo' : '');
}

function pintarHistorial() {
  const lista = $('#historialLista');
  if (!estado.historial.length) {
    lista.innerHTML = '<li class="h-vacio">Todavía no hubo actualizaciones.</li>';
    return;
  }
  const iconos = { nuevo: '✓', igual: '=', atrasado: '!', error: '×' };
  lista.innerHTML = estado.historial.map((h) => `<li class="h-${h.tipo}"><span class="h-icono" aria-hidden="true">${iconos[h.tipo]}</span>` +
    `<span><b>${esc(fHoraSeg.format(new Date(h.t)))}</b>${h.origen === 'manual' ? ' <span class="h-origen">· a pedido</span>' : ''}` +
    `<span class="h-texto">${esc(h.texto)}</span></span></li>`).join('');
}

function alternarHistorial(abrir) {
  const panel = $('#historial');
  const mostrar = abrir ?? panel.hidden;
  panel.hidden = !mostrar;
  $('#verHistorial').setAttribute('aria-expanded', String(mostrar));
}

/* --------------------------------------------------------------------------------------------- gráficos */

function pasoBonito(maximo, marcas = 4) {
  if (maximo <= 0) return 1;
  const bruto = maximo / marcas;
  const pot = 10 ** Math.floor(Math.log10(bruto));
  const n = bruto / pot;
  return (n <= 1 ? 1 : n <= 2 ? 2 : n <= 5 ? 5 : 10) * pot;
}

/** Barras apiladas. columnas: [{ t, valores: {tipo: n}, marca: n }], tipos en el orden de apilado. */
function barras({ columnas, tipos, etiqueta, cadaEtiqueta = 1, alto = 220, ancho = 760, marcaTexto = '' }) {
  const izq = 44, der = 10, arriba = 10, abajo = 34;
  const totales = columnas.map((c) => tipos.reduce((s, t) => s + (c.valores[t] || 0), 0));
  const maximo = Math.max(0, ...totales);
  if (!columnas.length || maximo === 0) {
    return `<svg viewBox="0 0 ${ancho} ${alto}" role="img" aria-label="Sin actividad en el período"><text class="vacio" x="${ancho / 2}" y="${alto / 2}" text-anchor="middle">Sin actividad en el período</text></svg>`;
  }
  const paso = pasoBonito(maximo);
  const tope = Math.ceil(maximo / paso) * paso;
  const h = alto - arriba - abajo;
  const w = (ancho - izq - der) / columnas.length;
  const y = (v) => arriba + h - (v / tope) * h;
  let svg = `<svg viewBox="0 0 ${ancho} ${alto}" role="img" aria-label="Gráfico de actividad">`;
  for (let v = 0; v <= tope; v += paso) {
    svg += `<line class="rejilla" x1="${izq}" x2="${ancho - der}" y1="${y(v)}" y2="${y(v)}"/>`;
    svg += `<text x="${izq - 6}" y="${y(v) + 4}" text-anchor="end">${num(v)}</text>`;
  }
  columnas.forEach((c, i) => {
    const x = izq + i * w + Math.max(1, w * 0.12);
    const bw = Math.max(1, w * 0.76);
    let base = 0;
    for (const t of tipos) {
      const v = c.valores[t] || 0;
      if (!v) continue;
      const y1 = y(base + v);
      const alto1 = y(base) - y1;
      svg += `<rect class="f-${t}" x="${x.toFixed(1)}" y="${y1.toFixed(1)}" width="${bw.toFixed(1)}" height="${Math.max(1, alto1).toFixed(1)}" rx="1.5"><title>${esc(etiqueta(c.t, true))} · ${esc(TIPOS[t]?.plural || t)}: ${num(v)}</title></rect>`;
      base += v;
    }
    if (c.marca) {
      const cx = x + bw / 2;
      svg += `<path class="f-ssh_ingreso" d="M${cx - 4},${arriba + h + 9} L${cx + 4},${arriba + h + 9} L${cx},${arriba + h + 3} Z"><title>${esc(etiqueta(c.t, true))} · ${num(c.marca)} ${esc(marcaTexto)}</title></path>`;
    }
    if (i % cadaEtiqueta === 0) {
      svg += `<text x="${(x + bw / 2).toFixed(1)}" y="${alto - 8}" text-anchor="middle">${esc(etiqueta(c.t))}</text>`;
    }
  });
  return svg + '</svg>';
}

/* ------------------------------------------------------------------------------------------- dibujado */

function renderTodo() {
  renderPestanas();
  const d = datosServidor();
  if (!d) {
    pintarActualizado();
    return;
  }
  pintarActualizado();
  renderComparacion();
  renderDefensas(d);
  renderKpis(d);
  renderGrafico(d);
  renderIps(d);
  renderListas(d);
  renderIngresos(d);
  renderEventos(d);
  renderBaneos(d);
  renderPuertos(d);
  renderSql(d);
  renderApp(d);
  renderTrafico(d);
  renderServidor(d);
  $('#pieVersion').textContent = `Monitor ${VERSION} · ${d.nombre} (${d.ip}) generado el ${fecha(d.generado)}`;
  estado.resaltar = false;
}

function renderPestanas() {
  const cont = $('#pestanasServidor');
  cont.innerHTML = SERVIDORES.map((s) =>
    `<button type="button" role="tab" data-servidor="${s.id}" aria-selected="${s.id === estado.servidor}">${esc(s.nombre)}</button>`).join('');
  document.querySelectorAll('#pestanasVentana button').forEach((b) => b.setAttribute('aria-checked', String(b.dataset.ventana === estado.ventana)));
}

function sumaAtaques(k) {
  return (k?.ssh_intentos || 0) + (k?.ssh_escaneos || 0) + (k?.firewall || 0) + (k?.web || 0) + (k?.app_fallo || 0) + (k?.sql_fallidos || 0);
}

function renderComparacion() {
  $('#comparacion').innerHTML = SERVIDORES.map((s) => {
    const d = estado.datos[s.id];
    if (!d) return `<button type="button" class="comp" data-servidor="${s.id}"><span class="comp-nombre">${esc(s.nombre)} <small>${esc(s.ip)}</small></span><span class="comp-cifras">Sin datos todavía</span></button>`;
    const k = d.kpi?.[estado.ventana] || {};
    const nuevos = estado.nuevos[s.id]?.total || 0;
    return `<button type="button" class="comp" data-servidor="${s.id}" aria-current="${s.id === estado.servidor}">
      <span class="comp-nombre">${esc(d.nombre)} <small>${esc(d.ip)}</small></span>
      <span class="comp-cifras">
        <span><b>${num(sumaAtaques(k))}</b>ataques</span>
        <span><b>${num(d.baneadas_ahora?.length || 0)}</b>IP baneadas ahora</span>
        <span><b>${num((k.ssh_ingresos || 0) + (k.app_ok || 0))}</b>ingresos</span>
        <span>${esc(VENTANAS[estado.ventana])} · datos de las ${esc(horaSeg(d.generado))}${nuevos ? ` · <span class="comp-nuevos">+${num(nuevos)} en la última actualización</span>` : ''}</span>
      </span></button>`;
  }).join('');
}

function defensa(nivel, titulo, texto) {
  const icono = { ok: '✓', alerta: '!', peligro: '×' }[nivel];
  return `<div class="defensa ${nivel}"><span class="icono" aria-hidden="true">${icono}</span><div><b>${esc(titulo)}</b><span>${esc(texto)}</span></div></div>`;
}

function renderDefensas(d) {
  const s = d.sistema || {};
  const serv = s.servicios || {};
  const puertos = d.puertos || [];
  const cerrados = puertos.filter((p) => p.estado === 'cerrado');
  const abiertos = puertos.filter((p) => p.estado === 'abierto a internet').map((p) => p.puerto);
  const extra = abiertos.filter((p) => ![22, 80, 443].includes(p));
  const descartados = Object.values(d.firewall?.descartados || {}).reduce((a, b) => a + b, 0);
  const sql = puertos.find((p) => p.puerto === 1433);
  const certs = d.certificados || [];
  const minCert = certs.length ? Math.min(...certs.map((c) => c.dias)) : null;
  const resp = d.respaldos || {};
  const ultimoResp = resp.ultimo?.ts;
  const edadDatos = Date.now() / 1000 - d.generado;
  const act = d.actualizaciones || {};
  const items = [
    d.firewall?.activo
      ? defensa('ok', 'Firewall activo', `${cerrados.length} puertos cerrados · ${num(descartados)} paquetes descartados`)
      : defensa('peligro', 'Firewall apagado', 'galeria-firewall no está activo'),
    serv.fail2ban === 'active'
      ? defensa('ok', 'fail2ban activo', `${num(d.baneadas_ahora?.length || 0)} IP baneadas ahora`)
      : defensa('peligro', 'fail2ban apagado', 'Nadie banea a los que prueban claves'),
    s.ssh?.clave_permitida === false
      ? defensa('ok', 'SSH solo con llave', 'No acepta contraseñas')
      : defensa('alerta', 'SSH acepta contraseña', 'Pendiente pasarlo a solo llave'),
    sql && sql.estado !== 'abierto a internet'
      ? defensa('ok', 'SQL Server cerrado', `Solo el servidor y las IP permitidas · ${num(sql.descartados)} descartados`)
      : defensa('peligro', 'SQL Server expuesto', 'El 1433 responde desde internet'),
    extra.length
      ? defensa('alerta', 'Puertos abiertos de más', extra.join(', '))
      : defensa('ok', 'Abiertos solo 22, 80 y 443', 'SSH y nginx'),
    (act.seguridad || 0) > 0
      ? defensa('alerta', `${num(act.seguridad)} parches de seguridad`, `${num(act.total)} actualizaciones pendientes`)
      : defensa('ok', 'Sistema al día', act.total != null ? `${num(act.total)} actualizaciones pendientes` : 'Sin dato'),
    minCert == null
      ? defensa('alerta', 'Certificados', 'Sin dato')
      : defensa(minCert > 20 ? 'ok' : minCert > 7 ? 'alerta' : 'peligro', 'Certificados HTTPS', `El próximo vence en ${minCert} días`),
    !resp.programado
      ? defensa('alerta', 'Respaldo sin programar', ultimoResp ? `Último: ${fDiaLargo.format(new Date(ultimoResp * 1000))} (manual)` : 'No se encontró ninguno')
      : defensa(ultimoResp && Date.now() / 1000 - ultimoResp < 2 * 86400 ? 'ok' : 'alerta', 'Respaldo programado', ultimoResp ? `Último: ${fecha(ultimoResp)}` : 'Sin archivos'),
    edadDatos < 180
      ? defensa('ok', 'Recolector al día', `Corrió a las ${horaSeg(d.generado)}`)
      : defensa('alerta', 'Datos atrasados', `El recolector no corre desde ${fecha(d.generado)}`),
  ];
  $('#defensas').innerHTML = items.join('');

  const alertas = [];
  for (const a of d.avisos || []) alertas.push(['alerta', `Recolector: ${a}`]);
  const k24 = d.kpi?.['24h'] || {};
  if ((k24.sql_fallidos || 0) > 0) alertas.push(['peligro', `${num(k24.sql_fallidos)} intentos de entrar al SQL Server en las últimas 24 horas.`]);
  // Por SSH se entra con llave (la PC y los despliegues de GitHub); un ingreso con contraseña es el raro.
  const conClave = (d.ingresos || []).filter((e) => e[1] === 'ssh_ingreso' && Date.now() / 1000 - e[0] < 86400 && /^password/.test(e[5] || ''));
  if (conClave.length) alertas.push(['peligro', `${conClave.length} ${conClave.length === 1 ? 'ingreso' : 'ingresos'} por SSH con contraseña en las últimas 24 horas: revísalos en «Ingresos».`]);
  $('#alertas').innerHTML = alertas.map(([n, t]) => `<li class="${n}">${esc(t)}</li>`).join('');
  $('#estadoNota').textContent = `${d.nombre} · ${d.ip}`;
}

function renderKpis(d) {
  const k = d.kpi?.[estado.ventana] || {};
  const v = VENTANAS[estado.ventana];
  // «+N»: lo que llegó en la última actualización (solo en 24 horas; 7 y 30 días se recalculan cada tanto).
  const llegaron = estado.ventana === '24h' ? estado.nuevos[estado.servidor]?.porTipo || {} : {};
  const tiles = [
    ['var(--c-ssh)', k.ssh_intentos, 'Intentos por SSH', `${num(k.usuarios_probados)} usuarios distintos`, ['ssh_fallido']],
    ['var(--c-escaneo)', k.ssh_escaneos, 'Escaneos de SSH', 'Conectan y se van sin probar', ['ssh_escaneo']],
    ['var(--c-firewall)', k.firewall, 'Bloqueos del firewall', 'Puertos cerrados (anotados)', ['firewall']],
    ['var(--c-baneo)', k.baneos, 'Baneos de fail2ban', `${num(d.baneadas_ahora?.length || 0)} siguen baneadas`, ['baneo']],
    ['var(--c-web)', k.web, 'Pedidos web sospechosos', 'Rutas de ataque, IP directa…', ['web']],
    ['var(--c-sql)', k.sql_fallidos, 'Logins SQL fallidos', 'Debe quedar en 0 con el firewall', ['sql_fallido']],
    ['var(--c-app)', k.app_fallo, 'Ingresos rechazados (app)', `${num(k.app_http)} pedidos de login en total`, ['app_fallo']],
    ['var(--c-ingreso)', (k.ssh_ingresos || 0) + (k.app_ok || 0), 'Ingresos',
      `${num(k.ssh_ingresos)} SSH${k.ssh_ingresos_github ? ` (${num(k.ssh_ingresos_github)} de GitHub)` : ''} · ${num(k.app_ok)} a la app`, ['ssh_ingreso', 'app_ok']],
    ['var(--tinta-2)', k.ips_atacantes, 'IP atacantes distintas', `En ${v}`, []],
  ];
  $('#kpis').innerHTML = tiles.map(([color, valor, etiqueta, sub, tipos]) => {
    const mas = tipos.reduce((s, t) => s + (llegaron[t] || 0), 0);
    return `<div class="kpi" style="--color:${color}">${mas ? `<span class="delta" title="Llegaron en la última actualización">+${num(mas)}</span>` : ''}` +
      `<div class="valor">${num(valor)}</div><div class="etiqueta">${esc(etiqueta)}</div><div class="sub">${esc(sub)}</div></div>`;
  }).join('');
  const nota = $('#kpisNota');
  nota.hidden = estado.ventana === '24h' || !k.calculado;
  if (!nota.hidden) nota.textContent = `Las cifras de ${v} se recalculan cada ${estado.ventana === '7d' ? 10 : 20} minutos (cambian poco y son las consultas más pesadas): estas son de las ${horaSeg(k.calculado)}.`;
}

function renderGrafico(d) {
  const porHora = estado.ventana === '24h';
  const serie = porHora ? (d.serie_horas || []).slice(-24) : (d.serie_dias || []).slice(estado.ventana === '7d' ? -7 : -30);
  const tipos = ATAQUES.filter((t) => !estado.ocultosGrafico.has(t));
  const columnas = serie.map((c) => ({ t: c.t, valores: c, marca: (c.ssh_ingreso || 0) + (c.app_ok || 0) }));
  const etiqueta = porHora
    ? (t, largo) => (largo ? fFecha.format(new Date(t * 1000)) : `${fHora.format(new Date(t * 1000)).slice(0, 2)}h`)
    : (t, largo) => (largo ? fDiaLargo.format(new Date(t * 1000)) : fDia.format(new Date(t * 1000)));
  $('#grafico').innerHTML = barras({ columnas, tipos, etiqueta, cadaEtiqueta: porHora ? 2 : estado.ventana === '7d' ? 1 : 3, marcaTexto: 'ingresos (▲)' });
  $('#leyenda').innerHTML = ATAQUES.map((t) =>
    `<button type="button" class="t-${t}" data-grafico="${t}" aria-pressed="${!estado.ocultosGrafico.has(t)}"><span class="muestra"></span>${esc(TIPOS[t].plural)}</button>`).join('') +
    '<span class="nota">▲ = hubo ingresos</span>';
  $('#actividadNota').textContent = porHora ? 'Por hora, últimas 24 horas' : `Por día, últimos ${estado.ventana === '7d' ? 7 : 30} días`;
}

function mezcla(tipos) {
  const total = Object.values(tipos || {}).reduce((a, b) => a + b, 0) || 1;
  const mapa = { ssh: 'ssh_fallido', escaneo: 'ssh_escaneo', firewall: 'firewall', web: 'web', app: 'app_fallo', sql: 'sql_fallido' };
  return `<div class="mezcla" aria-hidden="true">${Object.entries(tipos || {}).filter(([, n]) => n).map(([k, n]) =>
    `<span class="t-${mapa[k]}" style="width:${((n / total) * 100).toFixed(1)}%"></span>`).join('')}</div>`;
}

function textoTipos(tipos) {
  const nombres = { ssh: 'SSH', escaneo: 'escaneo', firewall: 'firewall', web: 'web', app: 'app', sql: 'SQL' };
  return Object.entries(tipos || {}).filter(([, n]) => n).map(([k, n]) => `${nombres[k]} ${num(n)}`).join(' · ');
}

function renderIps(d) {
  const filas = d.top_ips?.[estado.ventana] || [];
  if (!filas.length) { $('#tablaIps').innerHTML = vacio(6, 'Nadie atacó en este período.'); return; }
  $('#tablaIps').innerHTML = `<thead><tr><th>IP</th><th class="num">Veces</th><th>Qué hizo</th><th>Usuarios probados</th><th>Última vez</th><th>Estado</th></tr></thead><tbody>` +
    filas.map((f) => {
      const estadoIp = f.baneada ? '<span class="estado-pill peligro">Baneada ahora</span>'
        : f.baneos ? `<span class="estado-pill alerta">Baneada ${num(f.baneos)} ${f.baneos === 1 ? 'vez' : 'veces'}</span>`
          : f.etiqueta ? '<span class="estado-pill ok">Conocida</span>' : '<span class="estado-pill neutro">Libre</span>';
      return `<tr class="clic" tabindex="0" data-ip="${esc(f.ip)}">${celdaIp(f.ip, f.pais, f.etiqueta)}<td class="num">${num(f.n)}</td>` +
        `<td><span class="detalle-texto">${esc(textoTipos(f.tipos))}</span>${mezcla(f.tipos)}</td>` +
        `<td class="detalle-texto mono">${esc((f.usuarios || []).join(', ') || (f.puertos?.length ? `puertos ${f.puertos.join(', ')}` : '—'))}</td>` +
        `${celdaFecha(f.ultima)}<td>${estadoIp}</td></tr>`;
    }).join('') + '</tbody>';
}

function listaBarras(elemento, filas, nombre, color, vacioTexto) {
  if (!filas?.length) { $(elemento).innerHTML = `<p class="sin-datos">${esc(vacioTexto)}</p>`; return; }
  const max = Math.max(...filas.map((f) => f.n));
  $(elemento).innerHTML = filas.slice(0, 12).map((f) => `<div class="barra-item" style="--color:${color}">
    <span class="nombre" title="${esc(nombre(f))}">${esc(nombre(f))}</span><span class="cuanto">${num(f.n)}${f.ips != null ? ` · ${num(f.ips)} IP` : ''}</span>
    <span class="riel"><span style="width:${((f.n / max) * 100).toFixed(1)}%"></span></span></div>`).join('');
}

function renderListas(d) {
  listaBarras('#usuarios', d.usuarios_ssh?.[estado.ventana], (f) => f.usuario, 'var(--c-ssh)', 'Nadie probó usuarios en este período.');
  listaBarras('#puertosAtacados', d.puertos_atacados?.[estado.ventana], (f) => `${f.puerto} · ${servicioPuerto(d, f.puerto)}`, 'var(--c-firewall)', 'Sin bloqueos anotados en este período.');
  listaBarras('#rutasWeb', d.rutas_web?.[estado.ventana], (f) => f.ruta, 'var(--c-web)', 'Sin pedidos sospechosos en este período.');
}

function servicioPuerto(d, puerto) {
  const p = (d.puertos || []).find((x) => x.puerto === puerto);
  return (p?.servicio || p?.proceso || '').split(';')[0] || 'sin servicio';
}

function renderIngresos(d) {
  const filas = d.ingresos || [];
  if (!filas.length) { $('#tablaIngresos').innerHTML = vacio(5, 'Sin ingresos registrados.'); return; }
  $('#tablaIngresos').innerHTML = '<thead><tr><th>Cuándo</th><th>Por</th><th>Quién</th><th>Desde</th><th>Cómo</th></tr></thead><tbody>' +
    filas.map((e) => {
      const [ts, t, ip, usuario, , detalle, cc, pais, etiqueta, origen] = e;
      const por = t === 'ssh_ingreso' ? 'Servidor (SSH)' : 'Aplicación';
      return `<tr class="${claseNueva(ts)}">${celdaFecha(ts)}<td>${tipo(t)}<span class="pais">${esc(por)}</span></td><td class="mono">${esc(usuario || '—')}</td>` +
        `${celdaIp(ip, [cc, pais], etiqueta, origen)}<td class="detalle-texto">${esc(detalle || '')}</td></tr>`;
    }).join('') + '</tbody>';
}

function renderEventos(d) {
  const todos = d.eventos || [];
  const cuenta = {};
  todos.forEach((e) => { cuenta[e[1]] = (cuenta[e[1]] || 0) + 1; });
  const tiposPresentes = Object.keys(TIPOS).filter((t) => cuenta[t]);
  $('#filtrosTipo').innerHTML = tiposPresentes.map((t) =>
    `<button type="button" class="t-${t}" data-filtro="${t}" aria-pressed="${estado.tiposEventos.has(t)}"><span class="muestra"></span>${esc(TIPOS[t].plural)} <span class="n">${num(cuenta[t])}</span></button>`).join('');
  const q = estado.busqueda.trim().toLowerCase();
  const filas = todos.filter((e) => estado.tiposEventos.has(e[1]) &&
    (!q || [e[2], e[3], e[5], e[7], e[8], e[9] === 'github' ? 'GitHub Actions' : ''].some((v) => String(v || '').toLowerCase().includes(q))));
  const nuevos = estado.nuevos[estado.servidor]?.total || 0;
  $('#eventosNota').textContent = `${num(filas.length)} de ${num(todos.length)} eventos guardados (los más recientes)` +
    (nuevos ? ` · ${num(nuevos)} llegaron en la última actualización (marcados a la izquierda)` : '');
  if (!filas.length) { $('#tablaEventos').innerHTML = vacio(5, 'Ningún evento con esos filtros.'); return; }
  $('#tablaEventos').innerHTML = '<thead><tr><th>Cuándo</th><th>Qué</th><th>IP</th><th>Usuario o puerto</th><th>Detalle</th></tr></thead><tbody>' +
    filas.map((e) => {
      const [ts, t, ip, usuario, puerto, detalle, cc, pais, etiqueta, origen] = e;
      const clases = `${ip ? 'clic' : ''} ${claseNueva(ts)}`.trim();
      return `<tr class="${clases}" ${ip ? `tabindex="0" data-ip="${esc(ip)}"` : ''}>${celdaFecha(ts)}<td>${tipo(t)}</td>${celdaIp(ip, [cc, pais], etiqueta, origen)}` +
        `<td class="mono">${esc(usuario || (puerto && ['firewall', 'sql_fallido'].includes(t) ? `puerto ${puerto}` : '') || '—')}</td>` +
        `<td class="detalle-texto">${esc(detalle || '')}</td></tr>`;
    }).join('') + '</tbody>';
}

function renderBaneos(d) {
  const ahora = new Set((d.baneadas_ahora || []).map((b) => b.ip));
  $('#baneadasNota').textContent = `${num(ahora.size)} IP baneadas ahora`;
  const filas = d.baneos || [];
  if (!filas.length) { $('#tablaBaneos').innerHTML = vacio(4, 'Sin baneos registrados.'); return; }
  $('#tablaBaneos').innerHTML = '<thead><tr><th>Cuándo</th><th>Qué</th><th>IP</th><th>Regla</th></tr></thead><tbody>' +
    filas.map((e) => {
      const [ts, t, ip, , , detalle, cc, pais, etiqueta] = e;
      const sigue = t === 'baneo' && ahora.has(ip) ? ' <span class="estado-pill peligro">sigue</span>' : '';
      return `<tr class="clic ${claseNueva(ts)}" tabindex="0" data-ip="${esc(ip)}">${celdaFecha(ts)}<td>${tipo(t)}${sigue}</td>${celdaIp(ip, [cc, pais], etiqueta)}<td class="detalle-texto">${esc(detalle || '')}</td></tr>`;
    }).join('') + '</tbody>';
}

function renderPuertos(d) {
  const filas = d.puertos || [];
  if (!filas.length) { $('#tablaPuertos').innerHTML = vacio(4, 'Sin dato.'); return; }
  const pill = { 'abierto a internet': 'alerta', cerrado: 'ok', 'solo el servidor': 'neutro' };
  $('#tablaPuertos').innerHTML = '<thead><tr><th class="num">Puerto</th><th>Qué es</th><th>Estado</th><th class="num">Descartados</th></tr></thead><tbody>' +
    filas.map((p) => `<tr><td class="num mono">${esc(p.puerto)}</td><td class="detalle-texto">${esc(p.servicio || nombreProceso(p))}</td>` +
      `<td><span class="estado-pill ${pill[p.estado] || 'neutro'}">${esc(p.estado)}</span></td><td class="num">${p.estado === 'cerrado' ? num(p.descartados) : '—'}</td></tr>`).join('') + '</tbody>';
}

function nombreProceso(p) {
  const conocidos = { 22: 'SSH', 80: 'nginx (HTTP)', 443: 'nginx (HTTPS)', 53: 'DNS local' };
  return conocidos[p.puerto] || p.proceso || '';
}

function renderSql(d) {
  const s = d.sql || {};
  const k24 = d.kpi?.['24h'] || {};
  const conexiones = s.conexiones || [];
  const sesiones = conexiones.reduce((a, c) => a + c.n, 0);
  $('#sqlNota').textContent = s.desde ? `Registro desde el ${s.desde.split('-').reverse().join('/')}` : '';
  $('#sqlResumen').innerHTML = [
    ['peligro', num(s.total), 'logins fallidos en toda la historia'],
    [(k24.sql_fallidos || 0) > 0 ? 'peligro' : 'ok', num(k24.sql_fallidos), 'en las últimas 24 horas'],
    ['', s.ultimo ? hace(s.ultimo) : (s.ultimo_dia ? s.ultimo_dia.split('-').reverse().join('/') : 'ninguno'), 'el último intento'],
    ['', num(sesiones), `sesiones abiertas ahora (${num(conexiones.length)} orígenes)`],
  ].map(([n, v, t]) => `<div class="dato ${n}"><b>${esc(v)}</b><span>${esc(t)}</span></div>`).join('');
  const dias = (s.dias || []).map((x) => ({ t: Date.parse(`${x.dia}T12:00:00Z`) / 1000, valores: { sql_fallido: x.n } }));
  $('#sqlGrafico').innerHTML = barras({
    columnas: dias, tipos: ['sql_fallido'], alto: 170,
    etiqueta: (t, largo) => (largo ? fDiaLargo.format(new Date(t * 1000)) : fDia.format(new Date(t * 1000))),
    cadaEtiqueta: Math.max(1, Math.ceil(dias.length / 12)),
  });
  const ips = s.top_ips || [];
  $('#tablaSqlIps').innerHTML = ips.length
    ? '<thead><tr><th>IP</th><th class="num">Intentos</th></tr></thead><tbody>' +
      ips.map((f) => `<tr class="clic" tabindex="0" data-ip="${esc(f.ip)}">${celdaIp(f.ip, f.pais, f.etiqueta)}<td class="num">${num(f.n)}</td></tr>`).join('') + '</tbody>'
    : vacio(2, 'Sin intentos registrados.');
  $('#tablaSqlConexiones').innerHTML = conexiones.length
    ? '<thead><tr><th>Desde</th><th>Login</th><th>Programa</th><th>Base</th><th class="num">Sesiones</th></tr></thead><tbody>' +
      conexiones.map((c) => `<tr><td><span class="ip">${esc(c.ip)}</span>${esc(origenSql(c.ip)) ? `<span class="etiqueta-ip">${esc(origenSql(c.ip))}</span>` : ''}</td>` +
        `<td class="mono">${esc(c.login)}</td><td class="detalle-texto">${esc(c.programa || '—')}</td><td>${esc(c.base)}</td><td class="num">${num(c.n)}</td></tr>`).join('') + '</tbody>'
    : vacio(5, s.conexiones === null ? 'No se pudo consultar.' : 'Nadie conectado.');
}

function origenSql(ip) {
  if (/^172\.(1[6-9]|2\d|3[01])\./.test(ip)) return 'contenedor del servidor (API)';
  if (ip === 'local' || ip === '<local machine>' || ip.startsWith('127.')) return 'el propio servidor';
  const d = datosServidor();
  if ((d?.firewall?.permitidas || []).some((p) => p.ip === ip)) return 'PC de desarrollo';
  return '';
}

function renderApp(d) {
  const filas = d.app_intentos || [];
  if (!filas.length) { $('#tablaApp').innerHTML = vacio(4, 'Sin pedidos de ingreso registrados.'); return; }
  $('#tablaApp').innerHTML = '<thead><tr><th>Cuándo</th><th>Resultado</th><th>Quién</th><th>Desde</th></tr></thead><tbody>' +
    filas.map((e) => {
      const [ts, t, ip, usuario, , detalle, cc, pais, etiqueta] = e;
      let resultado;
      if (t === 'app_http') {
        const codigo = Number((detalle || '').split('→ ')[1]);
        const via = (detalle || '').split(' →')[0];
        resultado = codigo === 200 ? `<span class="estado-pill ok">Aceptado</span> <span class="pais">${esc(via)}</span>`
          : `<span class="estado-pill alerta">Rechazado (${codigo || '?'})</span> <span class="pais">${esc(via)}</span>`;
      } else {
        resultado = t === 'app_ok' ? `<span class="estado-pill ok">Entró</span> <span class="pais">${esc(detalle || '')}</span>`
          : `<span class="estado-pill peligro">Rechazado</span> <span class="pais">${esc(detalle || '')}</span>`;
      }
      return `<tr class="${claseNueva(ts)}">${celdaFecha(ts)}<td>${resultado}</td><td class="mono">${esc(usuario || '—')}</td>${celdaIp(ip, [cc, pais], etiqueta)}</tr>`;
    }).join('') + '</tbody>';
}

function renderTrafico(d) {
  const porHora = {};
  for (const f of d.trafico || []) {
    const c = porHora[f.t] || (porHora[f.t] = { t: f.t, valores: { s2: 0, s3: 0, s4: 0, s5: 0 } });
    c.valores.s2 += f.s2; c.valores.s3 += f.s3; c.valores.s4 += f.s4; c.valores.s5 += f.s5;
  }
  const columnas = Object.values(porHora).sort((a, b) => a.t - b.t);
  const total = columnas.reduce((a, c) => a + c.valores.s2 + c.valores.s3 + c.valores.s4 + c.valores.s5, 0);
  const errores = columnas.reduce((a, c) => a + c.valores.s4 + c.valores.s5, 0);
  $('#traficoNota').textContent = total ? `${num(total)} pedidos · ${((errores / total) * 100).toFixed(1)} % con error` : '';
  TIPOS.s2 = { plural: 'Correctos (2xx)' }; TIPOS.s3 = { plural: 'Redirecciones (3xx)' }; TIPOS.s4 = { plural: 'Rechazados (4xx)' }; TIPOS.s5 = { plural: 'Errores del servidor (5xx)' };
  $('#traficoGrafico').innerHTML = barras({
    columnas, tipos: ['s2', 's3', 's4', 's5'], alto: 170,
    etiqueta: (t, largo) => (largo ? fFecha.format(new Date(t * 1000)) : `${fHora.format(new Date(t * 1000)).slice(0, 2)}h`),
    cadaEtiqueta: 4,
  });
}

function renderServidor(d) {
  const s = d.sistema || {};
  const dias = Math.floor((s.encendido_seg || 0) / 86400);
  const mem = s.memoria || {};
  const disco = s.disco || {};
  const act = d.actualizaciones || {};
  const certs = (d.certificados || []).slice().sort((a, b) => a.dias - b.dias);
  const resp = d.respaldos?.ultimo;
  const carga = (s.carga || [])[0] ?? 0;
  $('#servidorNota').textContent = `Kernel ${s.kernel || '—'} · ${s.nucleos || '?'} núcleos`;
  $('#servidor').innerHTML = [
    ['', `${dias} días`, 'encendido sin reiniciar'],
    [carga > (s.nucleos || 1) ? 'alerta' : 'ok', (s.carga || []).map((x) => x.toFixed(2)).join(' / '), 'carga (1, 5 y 15 min)'],
    [mem.libre_mb < 400 ? 'alerta' : '', `${num(mem.libre_mb)} MB`, `memoria libre de ${num(mem.total_mb)} MB`],
    [disco.libre_gb < 5 ? 'alerta' : '', `${disco.libre_gb ?? '—'} GB`, `disco libre de ${disco.total_gb ?? '—'} GB`],
    [(act.seguridad || 0) > 0 ? 'alerta' : 'ok', num(act.seguridad), `parches de seguridad pendientes (${num(act.total)} en total)`],
    ['', certs[0] ? `${certs[0].dias} días` : '—', certs[0] ? `vence el certificado de ${certs[0].dominio}` : 'certificados'],
    [resp ? '' : 'alerta', resp ? fDiaLargo.format(new Date(resp.ts * 1000)) : 'ninguno', resp ? `último respaldo (${resp.tam_mb} MB, ${resp.donde})` : 'último respaldo'],
  ].map(([n, v, t]) => `<div class="dato ${n}"><b>${esc(v)}</b><span>${esc(t)}</span></div>`).join('');
  const conts = d.contenedores || [];
  $('#tablaContenedores').innerHTML = conts.length
    ? '<thead><tr><th>Contenedor</th><th>Estado</th><th>Imagen</th><th>Puertos</th></tr></thead><tbody>' +
      conts.map((c) => `<tr><td class="mono">${esc(c.nombre)}</td><td><span class="estado-pill ${c.activo ? 'ok' : 'neutro'}">${esc(c.estado)}</span></td>` +
        `<td class="detalle-texto">${esc(c.imagen)}</td><td class="detalle-texto mono">${esc(c.puertos || '—')}</td></tr>`).join('') + '</tbody>'
    : vacio(4, 'Sin dato.');
}

/* ------------------------------------------------------------------------------------- detalle de una IP */

function abrirDetalle(ip) {
  const d = datosServidor();
  if (!d || !ip) return;
  const resumen = Object.keys(VENTANAS).map((v) => (d.top_ips?.[v] || []).find((f) => f.ip === ip)).find(Boolean)
    || (d.sql?.top_ips || []).find((f) => f.ip === ip) || {};
  const eventos = (d.eventos || []).filter((e) => e[2] === ip);
  const primero = eventos[0] || [];
  const [cc, nombre] = resumen.pais || [primero[6], primero[7]];
  const lugar = nombrePais(cc, nombre);
  const baneada = (d.baneadas_ahora || []).find((b) => b.ip === ip);
  const deGithub = [...eventos, ...(d.ingresos || [])].some((e) => e[2] === ip && e[9] === 'github');
  $('#detalleTitulo').textContent = ip;
  const datos = [
    [lugar ? `${cc && cc !== '--' && cc !== lugar ? `${cc} · ` : ''}${lugar}` : 'Desconocido', 'país'],
    [resumen.n != null ? num(resumen.n) : num(eventos.length), resumen.n != null ? 'eventos en el período más largo' : 'eventos guardados'],
    [resumen.primera ? fecha(resumen.primera) : (eventos.length ? fecha(eventos[eventos.length - 1][0]) : '—'), 'la primera vez'],
    [resumen.ultima ? fecha(resumen.ultima) : (eventos.length ? fecha(eventos[0][0]) : '—'), 'la última vez'],
    [baneada ? `Sí (${baneada.jails.join(', ')})` : 'No', 'baneada ahora'],
    [resumen.etiqueta || primero[8] || (deGithub ? 'GitHub Actions' : '—'), 'quién es'],
  ];
  let html = `<div class="datos-ip">${datos.map(([v, t]) => `<div class="dato"><b>${esc(v)}</b><span>${esc(t)}</span></div>`).join('')}</div>`;
  if (deGithub) html += `<p class="nota-github">${marcaOrigen('github')} ${esc(AVISO_GITHUB)}</p>`;
  if (resumen.usuarios?.length) html += `<h3>Usuarios que probó</h3><p class="mono detalle-texto">${esc(resumen.usuarios.join(', '))}</p>`;
  if (resumen.puertos?.length) html += `<h3>Puertos cerrados que tocó</h3><p class="mono">${esc(resumen.puertos.join(', '))}</p>`;
  if (resumen.tipos) html += `<h3>Qué hizo</h3><p class="detalle-texto">${esc(textoTipos(resumen.tipos))}</p>${mezcla(resumen.tipos)}`;
  html += `<h3>Eventos (${num(eventos.length)} de los guardados en el monitor)</h3>`;
  html += eventos.length
    ? `<div class="tabla-caja tabla-media"><table class="tabla"><thead><tr><th>Cuándo</th><th>Qué</th><th>Detalle</th></tr></thead><tbody>${eventos.map((e) =>
      `<tr>${celdaFecha(e[0])}<td>${tipo(e[1])}</td><td class="detalle-texto">${esc([e[3], e[5]].filter(Boolean).join(' · '))}</td></tr>`).join('')}</tbody></table></div>`
    : '<p class="sin-datos">No quedan eventos sueltos de esta IP entre los más recientes; los totales de arriba sí la cuentan.</p>';
  $('#detalleCuerpo').innerHTML = html;
  $('#detalle').hidden = false;
  $('#detalle .detalle-panel button[data-cerrar]').focus();
}

function cerrarDetalle() {
  $('#detalle').hidden = true;
}

/* ----------------------------------------------------------------------------------------------- eventos */

function conectar() {
  $('#formIngreso').addEventListener('submit', async (ev) => {
    ev.preventDefault();
    const boton = ev.submitter || $('#formIngreso button');
    boton.disabled = true;
    mostrarMensaje('');
    try {
      const r = await postJson('/api/auth/login', { emailOrUsername: $('#usuario').value.trim(), password: $('#clave').value });
      $('#clave').value = '';
      await entrar(await terminarIngreso(r.token));
    } catch (e) {
      mostrarMensaje(e.message || 'No se pudo entrar.');
    } finally {
      boton.disabled = false;
    }
  });
  $('#refrescar').addEventListener('click', () => cargarDatos('manual'));
  $('#salir').addEventListener('click', () => salir('Saliste del monitor.'));
  $('#verHistorial').addEventListener('click', () => alternarHistorial());
  document.addEventListener('click', (ev) => {
    if (!$('#historial').hidden && !ev.target.closest('#sincro')) alternarHistorial(false);
    const t = ev.target.closest('[data-servidor], [data-ventana], [data-grafico], [data-filtro], [data-ip], [data-cerrar]');
    if (!t) return;
    if (t.dataset.servidor) { estado.servidor = t.dataset.servidor; guardar('monitor.servidor', estado.servidor); renderTodo(); }
    else if (t.dataset.ventana) { estado.ventana = t.dataset.ventana; guardar('monitor.ventana', estado.ventana); renderTodo(); }
    else if (t.dataset.grafico) {
      const g = t.dataset.grafico;
      estado.ocultosGrafico.has(g) ? estado.ocultosGrafico.delete(g) : estado.ocultosGrafico.add(g);
      renderGrafico(datosServidor());
    } else if (t.dataset.filtro) {
      const f = t.dataset.filtro;
      estado.tiposEventos.has(f) ? estado.tiposEventos.delete(f) : estado.tiposEventos.add(f);
      renderEventos(datosServidor());
    } else if (t.dataset.ip) abrirDetalle(t.dataset.ip);
    else if ('cerrar' in t.dataset) cerrarDetalle();
  });
  document.addEventListener('keydown', (ev) => {
    if (ev.key === 'Escape' && !$('#historial').hidden) { alternarHistorial(false); $('#verHistorial').focus(); }
    if (ev.key === 'Escape' && !$('#detalle').hidden) cerrarDetalle();
    if ((ev.key === 'Enter' || ev.key === ' ') && ev.target.matches('tr[data-ip]')) { ev.preventDefault(); abrirDetalle(ev.target.dataset.ip); }
  });
  let espera;
  $('#buscar').addEventListener('input', (ev) => {
    clearTimeout(espera);
    espera = setTimeout(() => { estado.busqueda = ev.target.value; renderEventos(datosServidor()); }, 150);
  });
  // Con la pestaña oculta no corre nada; al volver, si ya tocaba, pide enseguida.
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible') iniciarReloj();
    else pararReloj();
  });
  window.addEventListener('beforeinstallprompt', (ev) => {
    ev.preventDefault();
    estado.instalar = ev;
    $('#instalar').hidden = false;
  });
  $('#instalar').addEventListener('click', async () => {
    if (!estado.instalar) return;
    estado.instalar.prompt();
    await estado.instalar.userChoice;
    estado.instalar = null;
    $('#instalar').hidden = true;
  });
}

async function iniciar() {
  conectar();
  if ('serviceWorker' in navigator) navigator.serviceWorker.register('sw.js').catch(() => {});
  borrar('monitor.cache.dev', 'monitor.cache.qa'); // copias de la versión 1.0 (una por servidor): ya no se usan
  const propio = guardado(CLAVE_TOKEN, null);
  if (!tokenUtil(propio)) {
    borrar(CLAVE_COPIA);
    mostrarIngreso(propio ? 'Tu sesión venció. Vuelve a entrar.' : '');
    return;
  }
  estado.token = propio;
  // Con copia, el tablero se ve enseguida y el reloj pide los datos nuevos en el acto.
  if (cargarCopia()) {
    mostrarTablero();
    return;
  }
  const ok = await cargarDatos('inicio');
  if (ok) mostrarTablero();
  else if (estado.token) mostrarIngreso($('#ingresoMensaje').textContent || 'No se pudieron traer los datos.');
}

iniciar();
