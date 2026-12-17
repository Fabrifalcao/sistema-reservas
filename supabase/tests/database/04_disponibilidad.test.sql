-- =============================================================================
-- Disponibilidad: horarios partidos, bloqueos, reservas, cierre, anticipación
-- y días a futuro.
--
-- Corre con `npx supabase@3.4.0 test db`, dentro de una transacción que se
-- deshace. Usa fechas fijas de 2030 y un "ahora" fijo (domingo 6 de enero de
-- 2030, 20:00 en Asunción), así no depende del día en que se corre.
-- =============================================================================
begin;
create extension if not exists pgtap with schema extensions;
select plan(26);

-- -----------------------------------------------------------------------------
-- Datos propios del test
-- -----------------------------------------------------------------------------
-- Dentro de esta transacción solo cuentan los peluqueros y servicios del test.
update public.peluqueros set activo = false;
update public.servicios set activo = false;
update public.configuracion set
  intervalo_grilla_min = 15,
  anticipacion_minima_min = 60,
  dias_a_futuro = 30,
  max_reservas_activas_por_telefono = 2;

insert into public.peluqueros (nombre, orden, activo) values
  ('Partido', 1, true),
  ('Corrido', 2, true),
  ('Pegado', 3, true),
  ('Inactivo', 4, false);

insert into public.servicios (nombre, duracion_min, precio_gs, activo) values
  ('S20', 20, 30000, true),
  ('S30', 30, 50000, true),
  ('S45', 45, 70000, true),
  ('Viejo', 30, 10000, false);

insert into public.clientes (nombre, telefono) values ('Cliente Disponibilidad', '+595900009401');

create temporary table t as
select
  (select id from public.peluqueros where nombre = 'Partido') as partido,
  (select id from public.peluqueros where nombre = 'Corrido') as corrido,
  (select id from public.peluqueros where nombre = 'Pegado') as pegado,
  (select id from public.peluqueros where nombre = 'Inactivo') as inactivo,
  (select id from public.servicios where nombre = 'S20') as s20,
  (select id from public.servicios where nombre = 'S30') as s30,
  (select id from public.servicios where nombre = 'S45') as s45,
  (select id from public.servicios where nombre = 'Viejo') as viejo,
  (select id from public.clientes where telefono = '+595900009401') as cliente;

-- Partido: lunes a sábado 8–12 y 14–19. Corrido: lunes a sábado 9–18.
-- Pegado: solo los lunes, en dos franjas que se tocan (8–12 y 12–16).
-- Inactivo: tiene horario, pero no debe aparecer.
insert into public.horarios (peluquero_id, dia_semana, hora_inicio, hora_fin)
select t.partido, d, time '08:00', time '12:00' from t, generate_series(1, 6) as d;
insert into public.horarios (peluquero_id, dia_semana, hora_inicio, hora_fin)
select t.partido, d, time '14:00', time '19:00' from t, generate_series(1, 6) as d;
insert into public.horarios (peluquero_id, dia_semana, hora_inicio, hora_fin)
select t.corrido, d, time '09:00', time '18:00' from t, generate_series(1, 6) as d;
insert into public.horarios (peluquero_id, dia_semana, hora_inicio, hora_fin)
select t.pegado, 1, time '08:00', time '12:00' from t;
insert into public.horarios (peluquero_id, dia_semana, hora_inicio, hora_fin)
select t.pegado, 1, time '12:00', time '16:00' from t;
insert into public.horarios (peluquero_id, dia_semana, hora_inicio, hora_fin)
select t.inactivo, 1, time '08:00', time '19:00' from t;

-- Lunes 14: una reserva de 20 minutos de Corrido y otra cancelada.
insert into public.reservas (cliente_id, peluquero_id, inicio, fin)
select t.cliente, t.corrido, '2030-01-14 10:00 America/Asuncion', '2030-01-14 10:20 America/Asuncion' from t;
insert into public.reservas (cliente_id, peluquero_id, inicio, fin, estado, cancelada_en, cancelada_por)
select t.cliente, t.corrido, '2030-01-14 15:00 America/Asuncion', '2030-01-14 15:30 America/Asuncion',
  'cancelada'::public.estado_reserva, now(), 'cliente'::public.actor_cancelacion
from t;

-- Lunes 14: bloqueo de franja de Partido. Martes 15: Partido de vacaciones.
-- Miércoles 16: feriado de todo el local.
insert into public.bloqueos (peluquero_id, tipo, inicio, fin, motivo) values
  ((select partido from t), 'bloqueo', '2030-01-14 15:00 America/Asuncion', '2030-01-14 17:00 America/Asuncion', 'Trámite'),
  ((select partido from t), 'vacaciones', '2030-01-15 00:00 America/Asuncion', '2030-01-16 00:00 America/Asuncion', 'Vacaciones'),
  (null, 'feriado', '2030-01-16 00:00 America/Asuncion', '2030-01-17 00:00 America/Asuncion', 'Feriado');

-- -----------------------------------------------------------------------------
-- Atajos
-- -----------------------------------------------------------------------------
-- Instante a partir de una fecha y hora locales de Asunción.
create or replace function pg_temp.hl(texto text) returns timestamptz
language sql immutable
as $$ select texto::timestamp at time zone 'America/Asuncion' $$;

-- Horas libres (HH:MI) de un peluquero en una fecha, para una duración.
create or replace function pg_temp.horas(
  p_fecha date,
  p_duracion integer,
  p_peluquero bigint,
  p_ahora timestamptz default '2030-01-06 20:00 America/Asuncion'
) returns text[]
language sql stable
as $$
  select coalesce(array_agg(to_char(h.inicio at time zone 'America/Asuncion', 'HH24:MI') order by h.inicio), '{}')
  from privado.horarios_libres(p_fecha, p_duracion, p_peluquero, p_ahora) h
$$;

-- Solo las horas de un rango, para comparar un tramo del día.
create or replace function pg_temp.entre(p_horas text[], p_desde text, p_hasta text) returns text[]
language sql immutable
as $$
  select coalesce(array_agg(u.h order by u.n), '{}')
  from unnest(p_horas) with ordinality as u (h, n)
  where u.h between p_desde and p_hasta
$$;

-- Código del error (el HINT) que produce una consulta, o '(sin error)'.
create or replace function pg_temp.codigo_error(consulta text) returns text
language plpgsql
as $$
declare
  v_hint text;
begin
  execute consulta;
  return '(sin error)';
exception when others then
  get stacked diagnostics v_hint = pg_exception_hint;
  return coalesce(nullif(v_hint, ''), sqlstate);
end;
$$;

-- -----------------------------------------------------------------------------
-- Horario partido y cierre
-- -----------------------------------------------------------------------------
select is(
  pg_temp.entre(pg_temp.horas('2030-01-07', 30, (select partido from t)), '11:00', '14:15'),
  array['11:00', '11:15', '11:30', '14:00', '14:15'],
  'Horario partido: no ofrece horarios en el corte del mediodía'
);

select is(
  (select array[h[1], h[cardinality(h)]] from (select pg_temp.horas('2030-01-07', 30, (select partido from t)) as h) x),
  array['08:00', '18:30'],
  'Ofrece desde la apertura hasta el último turno que termina justo al cierre'
);

select is(
  pg_temp.entre(pg_temp.horas('2030-01-07', 45, (select partido from t)), '11:00', '12:00'),
  array['11:00', '11:15'],
  'Un servicio de 45 min no empieza a las 11:30: terminaría después del corte de las 12:00'
);

select is(
  (select max(h) from unnest(pg_temp.horas('2030-01-07', 45, (select partido from t))) as h),
  '18:15',
  'Un servicio que no entra antes del cierre no se ofrece (45 min: último inicio 18:15)'
);

select is(
  (select max(d.hora) from t, privado.disponibilidad('2030-01-07', array[t.s30, t.s45], t.partido, pg_temp.hl('2030-01-06 20:00')) d),
  '17:45',
  'Varios servicios suman sus duraciones (30 + 45 min: último inicio 17:45)'
);

select ok(
  '11:30' = any (pg_temp.horas('2030-01-07', 60, (select pegado from t))),
  'Dos franjas pegadas (8–12 y 12–16) funcionan como una sola: de 11:30 a 12:30 entra'
);

-- -----------------------------------------------------------------------------
-- Reservas existentes
-- -----------------------------------------------------------------------------
select is(
  pg_temp.entre(pg_temp.horas('2030-01-14', 30, (select corrido from t)), '09:00', '11:00'),
  array['09:00', '09:15', '09:30', '10:30', '10:45', '11:00'],
  'Una reserva (10:00–10:20) ocupa su bloque y los inicios siguen la grilla: 10:20 no se ofrece, 10:30 sí'
);

select ok(
  '15:00' = any (pg_temp.horas('2030-01-14', 30, (select corrido from t))),
  'Una reserva cancelada no ocupa lugar'
);

-- -----------------------------------------------------------------------------
-- Bloqueos
-- -----------------------------------------------------------------------------
select is(
  pg_temp.entre(pg_temp.horas('2030-01-14', 30, (select partido from t)), '14:30', '17:00'),
  array['14:30', '17:00'],
  'Un bloqueo de franja (15:00–17:00) quita solo esas horas'
);

select is(
  pg_temp.horas('2030-01-15', 30, (select partido from t)),
  '{}'::text[],
  'Un peluquero de vacaciones no ofrece horarios ese día'
);

select ok(
  cardinality(pg_temp.horas('2030-01-15', 30, (select corrido from t))) > 0,
  'Las vacaciones de un peluquero no afectan a los demás'
);

select is_empty(
  $$select * from privado.disponibilidad('2030-01-16', array[(select s30 from t)], null, '2030-01-06 20:00 America/Asuncion')$$,
  'Un feriado del local deja sin horarios a todos los peluqueros'
);

-- -----------------------------------------------------------------------------
-- "Cualquiera disponible"
-- -----------------------------------------------------------------------------
select is(
  (select d.peluquero_ids from t, privado.disponibilidad('2030-01-07', array[t.s30], null, pg_temp.hl('2030-01-06 20:00')) d where d.hora = '09:00'),
  (select array[t.partido, t.corrido, t.pegado] from t),
  'Con "Cualquiera disponible" lista a todos los peluqueros libres, por orden y sin los inactivos'
);

-- -----------------------------------------------------------------------------
-- Anticipación, días pasados y días a futuro
-- -----------------------------------------------------------------------------
select is(
  (pg_temp.horas('2030-01-07', 30, (select corrido from t), pg_temp.hl('2030-01-07 10:10')))[1],
  '11:15',
  'Respeta la anticipación mínima y no ofrece horas pasadas (10:10 + 60 min → 11:15)'
);

select is(
  pg_temp.horas('2030-01-05', 30, (select corrido from t)),
  '{}'::text[],
  'No ofrece días pasados'
);

select is(
  array[
    cardinality(pg_temp.horas('2030-02-05', 30, (select corrido from t))) > 0,
    cardinality(pg_temp.horas('2030-02-06', 30, (select corrido from t))) > 0
  ],
  array[true, false],
  'Ofrece hasta 30 días hacia adelante y no más'
);

select is(
  (select min(h.inicio) from t, privado.horarios_libres('2030-07-15', 30, t.corrido, pg_temp.hl('2030-07-01 08:00')) h),
  '2030-07-15 12:00+00'::timestamptz,
  'En julio, las 09:00 de Asunción se guardan como las 12:00 UTC'
);

-- -----------------------------------------------------------------------------
-- Validaciones
-- -----------------------------------------------------------------------------
select is(
  pg_temp.codigo_error($$select * from privado.disponibilidad('2030-01-07', array[(select s30 from t)], (select inactivo from t), now())$$),
  'peluquero_no_disponible',
  'Rechaza un peluquero inactivo'
);

select is(
  pg_temp.codigo_error($$select * from privado.disponibilidad('2030-01-07', array[(select viejo from t)], null, now())$$),
  'servicio_no_disponible',
  'Rechaza un servicio inactivo'
);

select is(
  pg_temp.codigo_error($$select * from privado.disponibilidad('2030-01-07', array[(select s30 from t), (select s30 from t)], null, now())$$),
  'servicios_invalidos',
  'Rechaza un servicio repetido'
);

select is(
  pg_temp.codigo_error($$select * from privado.disponibilidad('2030-01-07', '{}'::bigint[], null, now())$$),
  'servicios_invalidos',
  'Rechaza una consulta sin servicios'
);

-- -----------------------------------------------------------------------------
-- Días disponibles (calendario)
-- -----------------------------------------------------------------------------
select is(
  array(select d from t, privado.dias_disponibles('2030-01-13', '2030-01-19', array[t.s30], t.partido, pg_temp.hl('2030-01-06 20:00')) as d),
  array['2030-01-14', '2030-01-17', '2030-01-18', '2030-01-19']::date[],
  'Días disponibles: sin el domingo, las vacaciones ni el feriado; con un bloqueo de franja el día sigue disponible'
);

select is(
  array(select d from t, privado.dias_disponibles('2030-01-01', '2030-01-08', array[t.s30], t.corrido, pg_temp.hl('2030-01-06 20:00')) as d),
  array['2030-01-07', '2030-01-08']::date[],
  'Días disponibles: no incluye días pasados'
);

select is(
  pg_temp.codigo_error($$select * from privado.dias_disponibles('2030-01-01', '2030-03-31', array[(select s30 from t)], null, now())$$),
  'rango_invalido',
  'Rechaza un rango de más de 62 días'
);

-- -----------------------------------------------------------------------------
-- Catálogo
-- -----------------------------------------------------------------------------
select is(
  (select array_agg(x.s ->> 'nombre' order by x.n) from jsonb_array_elements(public.obtener_catalogo() -> 'servicios') with ordinality as x (s, n)),
  array['S20', 'S30', 'S45'],
  'El catálogo trae solo los servicios activos'
);

select is(
  (select array_agg(x.p ->> 'nombre' order by x.n) from jsonb_array_elements(public.obtener_catalogo() -> 'peluqueros') with ordinality as x (p, n)),
  array['Partido', 'Corrido', 'Pegado'],
  'El catálogo trae solo los peluqueros activos, por orden'
);

select * from finish();
rollback;
