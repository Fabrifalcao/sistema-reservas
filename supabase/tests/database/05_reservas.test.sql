-- =============================================================================
-- Crear reserva: validaciones, doble reserva, "Cualquiera disponible",
-- límite por teléfono, honeypot y datos copiados.
--
-- Corre con `npx supabase@3.4.0 test db`, dentro de una transacción que se
-- deshace. "Ahora" fijo: domingo 6 de enero de 2030, 20:00 en Asunción.
-- =============================================================================
begin;
create extension if not exists pgtap with schema extensions;
select plan(27);

-- -----------------------------------------------------------------------------
-- Datos propios del test
-- -----------------------------------------------------------------------------
update public.peluqueros set activo = false;
update public.servicios set activo = false;
update public.configuracion set
  intervalo_grilla_min = 15,
  anticipacion_minima_min = 60,
  dias_a_futuro = 30,
  max_reservas_activas_por_telefono = 2;

insert into public.peluqueros (nombre, orden) values ('Alfa', 1), ('Beta', 2), ('Gama', 3);
insert into public.servicios (nombre, duracion_min, precio_gs, activo) values
  ('S30', 30, 50000, true),
  ('S60', 60, 90000, true),
  ('Viejo', 30, 10000, false);
insert into public.clientes (nombre, telefono) values ('Cliente Carga', '+595900009299');

create temporary table t as
select
  (select id from public.peluqueros where nombre = 'Alfa') as a,
  (select id from public.peluqueros where nombre = 'Beta') as b,
  (select id from public.peluqueros where nombre = 'Gama') as c,
  (select id from public.servicios where nombre = 'S30') as s30,
  (select id from public.servicios where nombre = 'S60') as s60,
  (select id from public.servicios where nombre = 'Viejo') as viejo,
  (select id from public.clientes where telefono = '+595900009299') as cliente_carga;

-- Los tres trabajan de lunes a sábado, de 9 a 18.
insert into public.horarios (peluquero_id, dia_semana, hora_inicio, hora_fin)
select p, d, time '09:00', time '18:00'
from t, unnest(array[t.a, t.b, t.c]) as p, generate_series(1, 6) as d;

-- Guarda lo que devuelve cada reserva, para revisarlo después.
create temporary table creadas (clave text primary key, datos jsonb);

-- -----------------------------------------------------------------------------
-- Atajos
-- -----------------------------------------------------------------------------
create or replace function pg_temp.hl(texto text) returns timestamptz
language sql immutable
as $$ select texto::timestamp at time zone 'America/Asuncion' $$;

-- Reserva con el "ahora" fijo del test. inicio en hora local de Asunción.
create or replace function pg_temp.reservar(
  p_nombre text,
  p_telefono text,
  p_servicios bigint[],
  p_inicio text,
  p_peluquero bigint default null,
  p_sitio_web text default null
) returns jsonb
language sql
as $$
  select privado.crear_reserva(
    p_nombre, p_telefono, p_servicios, pg_temp.hl(p_inicio), p_peluquero, p_sitio_web,
    pg_temp.hl('2030-01-06 20:00')
  )
$$;

-- Turno ya existente, cargado directo en la tabla, para armar la carga del día.
create or replace function pg_temp.ocupar(
  p_peluquero bigint,
  p_inicio text,
  p_minutos integer,
  p_cancelada boolean default false
) returns void
language sql
as $$
  insert into public.reservas (cliente_id, peluquero_id, inicio, fin, estado, cancelada_en, cancelada_por)
  select
    t.cliente_carga, p_peluquero, pg_temp.hl(p_inicio),
    pg_temp.hl(p_inicio) + make_interval(mins => p_minutos),
    case when p_cancelada then 'cancelada' else 'confirmada' end::public.estado_reserva,
    case when p_cancelada then now() end,
    case when p_cancelada then 'local'::public.actor_cancelacion end
  from t
$$;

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
-- Reserva correcta
-- -----------------------------------------------------------------------------
insert into creadas
select 'primera', pg_temp.reservar('Lucía Test', '0900 009 201', array[t.s30], '2030-01-07 09:00', t.a) from t;

select is(
  length((select datos ->> 'token' from creadas where clave = 'primera')),
  64,
  'Crea la reserva y devuelve un token de 64 caracteres'
);

select is(
  (select array[datos -> 'peluquero' ->> 'nombre', datos ->> 'hora_inicio', datos ->> 'hora_fin', datos ->> 'total_gs', datos ->> 'cliente']
   from creadas where clave = 'primera'),
  array['Alfa', '09:00', '09:30', '50000', 'Lucía Test'],
  'El resumen trae peluquero, horario, total y nombre'
);

select ok(
  not ((select datos from creadas where clave = 'primera') ?| array['telefono', 'id', 'cliente_id']),
  'El resumen no incluye el teléfono ni ids internos'
);

select is(
  (select array[r.estado::text, r.asignacion_automatica::text, c.telefono]
   from public.reservas r join public.clientes c on c.id = r.cliente_id
   where r.token_cancelacion = (select datos ->> 'token' from creadas where clave = 'primera')),
  array['confirmada', 'false', '+595900009201'],
  'Queda confirmada, con el peluquero elegido por el cliente y el teléfono normalizado'
);

update public.servicios set precio_gs = 99999 where id = (select s30 from t);

select is(
  (select rs.precio_gs from public.reserva_servicios rs join public.reservas r on r.id = rs.reserva_id
   where r.token_cancelacion = (select datos ->> 'token' from creadas where clave = 'primera')),
  50000,
  'La reserva conserva el precio de cuando se hizo, aunque después cambie'
);

insert into creadas
select 'dos_servicios', pg_temp.reservar('Pedro Test', '0900 009 202', array[t.s60, t.s30], '2030-01-07 10:00', t.b) from t;

select is(
  (select array[
     datos -> 'servicios' -> 0 ->> 'nombre', datos -> 'servicios' -> 1 ->> 'nombre',
     datos ->> 'duracion_total_min', datos ->> 'hora_fin']
   from creadas where clave = 'dos_servicios'),
  array['S60', 'S30', '90', '11:30'],
  'Varios servicios: los hace el mismo peluquero en el orden elegido y se suman las duraciones'
);

-- -----------------------------------------------------------------------------
-- Doble reserva y horarios inválidos
-- -----------------------------------------------------------------------------
select is(
  pg_temp.codigo_error($$select pg_temp.reservar('Otro', '0900 009 203', array[(select s30 from t)], '2030-01-07 09:00', (select a from t))$$),
  'horario_ocupado',
  'Doble reserva: rechaza el mismo horario con el mismo peluquero'
);

select is(
  pg_temp.codigo_error($$select pg_temp.reservar('Otro', '0900 009 203', array[(select s30 from t)], '2030-01-07 09:15', (select a from t))$$),
  'horario_ocupado',
  'Rechaza un horario que se superpone en parte con otra reserva'
);

select is(
  pg_temp.codigo_error($$select pg_temp.reservar('Otro', '0900 009 203', array[(select s30 from t)], '2030-01-07 09:40', (select c from t))$$),
  'horario_ocupado',
  'Rechaza un inicio fuera de la grilla de horarios'
);

select is(
  pg_temp.codigo_error($$select pg_temp.reservar('Otro', '0900 009 203', array[(select s30 from t)], '2030-01-04 10:00', (select c from t))$$),
  'horario_ocupado',
  'Rechaza un horario en el pasado'
);

select is(
  pg_temp.codigo_error($$select pg_temp.reservar('Otro', '0900 009 203', array[(select s60 from t)], '2030-01-07 17:30', (select c from t))$$),
  'horario_ocupado',
  'Rechaza un bloque que terminaría después del cierre'
);

-- -----------------------------------------------------------------------------
-- "Cualquiera disponible": 3 peluqueros y uno bloqueado ese día
-- -----------------------------------------------------------------------------
insert into public.bloqueos (peluquero_id, tipo, inicio, fin, motivo) values
  ((select c from t), 'vacaciones', '2030-01-08 00:00 America/Asuncion', '2030-01-09 00:00 America/Asuncion', 'Vacaciones');

insert into creadas select 'cualquiera_1', pg_temp.reservar('Uno', '0900 009 211', array[t.s30], '2030-01-08 10:00') from t;
insert into creadas select 'cualquiera_2', pg_temp.reservar('Dos', '0900 009 212', array[t.s30], '2030-01-08 10:00') from t;

select is(
  (select array_agg(r.peluquero_id order by r.peluquero_id) from public.reservas r where r.inicio = pg_temp.hl('2030-01-08 10:00')),
  (select array[t.a, t.b] from t),
  'Con uno de 3 peluqueros bloqueado, entran 2 turnos simultáneos y ninguno va al bloqueado'
);

select ok(
  (select bool_and(r.asignacion_automatica) from public.reservas r where r.inicio = pg_temp.hl('2030-01-08 10:00')),
  'Las asignadas con "Cualquiera disponible" quedan con asignacion_automatica = true'
);

select is(
  pg_temp.codigo_error($$select pg_temp.reservar('Tres', '0900 009 213', array[(select s30 from t)], '2030-01-08 10:00')$$),
  'horario_ocupado',
  'El tercer turno simultáneo se rechaza: no queda ningún peluquero libre'
);

select is(
  pg_temp.codigo_error($$select pg_temp.reservar('Tres', '0900 009 213', array[(select s30 from t)], '2030-01-08 10:00', (select c from t))$$),
  'horario_ocupado',
  'Tampoco se puede elegir directamente al peluquero bloqueado'
);

-- -----------------------------------------------------------------------------
-- "Menos cargado del día"
-- -----------------------------------------------------------------------------
-- Lunes 14. Alfa: 2 turnos de 60 (120 min). Beta: 3 de 30 (90 min). Gama: 1 de 180.
select pg_temp.ocupar(t.a, '2030-01-14 09:00', 60) from t;
select pg_temp.ocupar(t.a, '2030-01-14 10:00', 60) from t;
select pg_temp.ocupar(t.b, '2030-01-14 09:00', 30) from t;
select pg_temp.ocupar(t.b, '2030-01-14 09:30', 30) from t;
select pg_temp.ocupar(t.b, '2030-01-14 10:00', 30) from t;
select pg_temp.ocupar(t.c, '2030-01-14 09:00', 180) from t;
insert into creadas select 'por_minutos', pg_temp.reservar('Minutos', '0900 009 221', array[t.s30], '2030-01-14 15:00') from t;

select is(
  (select datos -> 'peluquero' ->> 'nombre' from creadas where clave = 'por_minutos'),
  'Beta',
  'Gana el que tiene menos minutos reservados, aunque tenga más turnos'
);

-- Lunes 21. Alfa: 2 turnos de 30 (60 min). Beta: 1 de 60 (60 min). Gama: 1 de 90.
select pg_temp.ocupar(t.a, '2030-01-21 09:00', 30) from t;
select pg_temp.ocupar(t.a, '2030-01-21 09:30', 30) from t;
select pg_temp.ocupar(t.b, '2030-01-21 09:00', 60) from t;
select pg_temp.ocupar(t.c, '2030-01-21 09:00', 90) from t;
insert into creadas select 'por_cantidad', pg_temp.reservar('Cantidad', '0900 009 222', array[t.s30], '2030-01-21 15:00') from t;

select is(
  (select datos -> 'peluquero' ->> 'nombre' from creadas where clave = 'por_cantidad'),
  'Beta',
  'Con los mismos minutos, gana el que tiene menos turnos'
);

-- Lunes 28. Alfa tiene un turno cancelado de 120 min; nadie más tiene nada.
select pg_temp.ocupar(t.a, '2030-01-28 09:00', 120, true) from t;
insert into creadas select 'por_orden', pg_temp.reservar('Orden', '0900 009 223', array[t.s30], '2030-01-28 15:00') from t;

select is(
  (select datos -> 'peluquero' ->> 'nombre' from creadas where clave = 'por_orden'),
  'Alfa',
  'Las canceladas no cuentan y, con empate total, gana el de menor orden'
);

-- -----------------------------------------------------------------------------
-- Límite de reservas activas por teléfono (2 en la configuración del test)
-- -----------------------------------------------------------------------------
insert into creadas select 'limite_1', pg_temp.reservar('Límite', '0900 009 231', array[t.s30], '2030-01-09 09:00') from t;
insert into creadas select 'limite_2', pg_temp.reservar('Límite', '0900 009 231', array[t.s30], '2030-01-10 09:00') from t;

select is(
  pg_temp.codigo_error($$select pg_temp.reservar('Límite', '0900 009 231', array[(select s30 from t)], '2030-01-11 09:00')$$),
  'limite_por_telefono',
  'Rechaza una tercera reserva activa del mismo teléfono'
);

update public.reservas set estado = 'cancelada', cancelada_en = now(), cancelada_por = 'cliente'
where token_cancelacion = (select datos ->> 'token' from creadas where clave = 'limite_1');

select is(
  pg_temp.codigo_error($$select pg_temp.reservar('Límite Nuevo', '+595 900 009 231', array[(select s30 from t)], '2030-01-11 09:00')$$),
  '(sin error)',
  'Al cancelar una, el mismo teléfono puede volver a reservar'
);

select is(
  (select array[count(*)::text, min(nombre)] from public.clientes where telefono = '+595900009231'),
  array['1', 'Límite Nuevo'],
  'El cliente se identifica por teléfono: no se duplica y se guarda el último nombre'
);

-- -----------------------------------------------------------------------------
-- Antiabuso y validaciones
-- -----------------------------------------------------------------------------
select is(
  pg_temp.codigo_error($$select pg_temp.reservar('Robot', '0900 009 241', array[(select s30 from t)], '2030-01-09 10:00', null, 'https://spam.example')$$),
  'rechazada',
  'Honeypot: si el campo oculto viene completo, no se crea la reserva'
);

select is(
  pg_temp.codigo_error($$select pg_temp.reservar('Fijo', '021 123 456', array[(select s30 from t)], '2030-01-09 10:00')$$),
  'telefono_invalido',
  'Rechaza un teléfono que no es un celular paraguayo'
);

select is(
  pg_temp.codigo_error($$select pg_temp.reservar('  A ', '0900 009 242', array[(select s30 from t)], '2030-01-09 10:00')$$),
  'nombre_invalido',
  'Rechaza un nombre de menos de 2 caracteres'
);

select is(
  pg_temp.codigo_error($$select pg_temp.reservar('Viejo', '0900 009 243', array[(select viejo from t)], '2030-01-09 10:00')$$),
  'servicio_no_disponible',
  'Rechaza un servicio inactivo'
);

select is(
  array[
    privado.normalizar_telefono('0981 123-456'),
    privado.normalizar_telefono('981123456'),
    privado.normalizar_telefono('+595 981 123 456'),
    privado.normalizar_telefono('595981123456'),
    privado.normalizar_telefono('00595 981 123 456'),
    privado.normalizar_telefono('+595 0981 123 456'),
    privado.normalizar_telefono('(0981) 123.456')
  ],
  array_fill('+595981123456'::text, array[7]),
  'Normaliza las formas habituales de escribir un celular a +5959XXXXXXXX'
);

select is(
  array_remove(array[
    privado.normalizar_telefono('021 123 456'),
    privado.normalizar_telefono('0981 12345'),
    privado.normalizar_telefono('0981 1234567'),
    privado.normalizar_telefono('+54 911 1234 5678'),
    privado.normalizar_telefono(''),
    privado.normalizar_telefono(null)
  ], null),
  '{}'::text[],
  'Rechaza fijos, números incompletos o largos, otros países y vacíos'
);

select * from finish();
rollback;
