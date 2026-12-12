// =============================================================================
// Prueba de reservas simultáneas contra la API LOCAL (uso interno, no se publica).
//
// Los tests pgTAP corren en una sola conexión, así que no pueden probar dos
// pedidos que llegan exactamente a la vez. Este script los manda en paralelo,
// como lo harían dos clientes reales, y comprueba que la base no deje pasar
// más turnos de los que hay.
//
// Uso, con Supabase local levantado:
//   node herramientas/prueba-concurrencia.mjs
//
// Crea reservas de prueba (teléfonos +595 900…, que no son de nadie) y al
// final las cancela. `npx supabase@3.4.0 db reset` deja la base como nueva.
// =============================================================================
import config from '../config.js';

const { url, publishableKey } = config.supabase;

// Nunca contra la base de una peluquería real.
if (!/^http:\/\/(127\.0\.0\.1|localhost)(:\d+)?$/.test(url)) {
  console.error(`Este script solo corre contra Supabase local, y config.js apunta a ${url}.`);
  process.exit(1);
}

async function rpc(nombre, cuerpo) {
  const respuesta = await fetch(`${url}/rest/v1/rpc/${nombre}`, {
    method: 'POST',
    headers: { apikey: publishableKey, 'Content-Type': 'application/json' },
    body: JSON.stringify(cuerpo),
  });
  const datos = await respuesta.json();
  return respuesta.ok
    ? { ok: true, datos }
    : { ok: false, codigo: datos.hint ?? datos.code, mensaje: datos.message };
}

function sumarDias(fecha, dias) {
  const d = new Date(`${fecha}T00:00:00Z`);
  d.setUTCDate(d.getUTCDate() + dias);
  return d.toISOString().slice(0, 10);
}

// Teléfono de prueba distinto en cada pedido, para no chocar con el límite
// de reservas activas por teléfono.
function telefonoDePrueba() {
  return `+595900${String(Math.floor(Math.random() * 1e6)).padStart(6, '0')}`;
}

const catalogo = await rpc('obtener_catalogo', {});
if (!catalogo.ok) {
  console.error('No se pudo leer el catálogo:', catalogo.mensaje);
  process.exit(1);
}
const servicio = catalogo.datos.servicios[0];

// El horario de los próximos 7 días con más peluqueros libres a la vez.
async function horarioMasLibre() {
  let mejor = null;
  for (let i = 1; i <= 7; i++) {
    const fecha = sumarDias(catalogo.datos.hoy, i);
    const r = await rpc('obtener_disponibilidad', { fecha, servicio_ids: [servicio.id] });
    if (!r.ok) throw new Error(r.mensaje);
    for (const h of r.datos) {
      if (!mejor || h.peluquero_ids.length > mejor.peluquero_ids.length) mejor = { fecha, ...h };
    }
  }
  return mejor;
}

function reservar(inicio, peluqueroId = null) {
  return rpc('crear_reserva', {
    nombre: 'Prueba Concurrencia',
    telefono: telefonoDePrueba(),
    servicio_ids: [servicio.id],
    inicio,
    peluquero_id: peluqueroId,
  });
}

const tokens = [];
let fallas = 0;

function comprobar(condicion, descripcion) {
  console.log(`${condicion ? 'ok  ' : 'FALLA'} ${descripcion}`);
  if (!condicion) fallas++;
}

// --- 1. Dos clientes eligen el mismo peluquero y el mismo horario a la vez ---
const h1 = await horarioMasLibre();
const peluquero = h1.peluquero_ids[0];
const prueba1 = await Promise.all([reservar(h1.inicio, peluquero), reservar(h1.inicio, peluquero)]);
tokens.push(...prueba1.filter((r) => r.ok).map((r) => r.datos.token));

console.log(`\n1. Mismo peluquero, ${h1.fecha} ${h1.hora}, 2 pedidos simultáneos`);
comprobar(prueba1.filter((r) => r.ok).length === 1, 'entra exactamente una reserva');
comprobar(
  prueba1.filter((r) => !r.ok).every((r) => r.codigo === 'horario_ocupado'),
  'la otra recibe "horario_ocupado"',
);

// --- 2. "Cualquiera disponible" con más pedidos que peluqueros libres ---
const h2 = await horarioMasLibre();
const libres = h2.peluquero_ids.length;
const pedidos = libres + 2;
const prueba2 = await Promise.all(Array.from({ length: pedidos }, () => reservar(h2.inicio)));
const aceptadas = prueba2.filter((r) => r.ok);
tokens.push(...aceptadas.map((r) => r.datos.token));
const asignados = new Set(aceptadas.map((r) => r.datos.peluquero.id));

console.log(`\n2. "Cualquiera disponible", ${h2.fecha} ${h2.hora}: ${libres} peluqueros libres, ${pedidos} pedidos simultáneos`);
comprobar(aceptadas.length === libres, `entran ${libres} reservas (una por peluquero libre)`);
comprobar(asignados.size === aceptadas.length, 'cada una va a un peluquero distinto');
comprobar(
  prueba2.filter((r) => !r.ok).every((r) => r.codigo === 'horario_ocupado'),
  'las demás reciben "horario_ocupado"',
);

// --- Limpieza ---
const cancelaciones = await Promise.all(tokens.map((token) => rpc('cancelar_reserva', { token })));
console.log(`\nLimpieza: ${cancelaciones.filter((r) => r.ok).length} de ${tokens.length} reservas de prueba canceladas.`);

console.log(fallas === 0 ? '\nTodo bien.' : `\n${fallas} comprobaciones fallaron.`);
process.exit(fallas === 0 ? 0 : 1);
