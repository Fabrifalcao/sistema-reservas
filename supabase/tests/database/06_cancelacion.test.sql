-- =============================================================================
-- Ver y cancelar una reserva por token: plazo de 3 horas, estados y tokens
-- inválidos.
--
-- Corre con `npx supabase@3.4.0 test db`, dentro de una transacción que se
-- deshace. Las reservas se crean con un "ahora" fijo (domingo 6 de enero de
-- 2030, 20:00 en Asunción) y cada consulta usa el "ahora" que le toca probar.
-- =============================================================================
begin;
create extension if not exists pgtap with schema extensions;
select plan(13);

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

insert into public.peluqueros (nombre) values ('Peluquero Cancelación');
insert into public.servicios (nombre, duracion_min, precio_gs) values ('S30', 30, 50000);

create temporary table t as
select
  (select id from public.peluqueros where nombre = 'Peluquero Cancelación') as p,
  (select id from public.servicios where nombre = 'S30' and activo) as s30;

insert into public.horarios (peluquero_id, dia_semana, hora_inicio, hora_fin)
select t.p, d, time '09:00', time '18:00' from t, generate_series(1, 6) as d;

create or replace function pg_temp.hl(texto text) returns timestamptz
language sql immutable
as $$ select texto::timestamp at time zone 'America/Asuncion' $$;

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

-- Tokens de cada reserva del test.
create temporary table tokens (clave text primary key, token text);

insert into tokens
select clave, (privado.crear_reserva(
  'Cliente Cancela', telefono, array[t.s30], pg_temp.hl(inicio), t.p, null, pg_temp.hl('2030-01-06 20:00')
)) ->> 'token'
from t, (values
  ('lunes_12', '0900 009 301', '2030-01-07 12:00'),
  ('lunes_15', '0900 009 302', '2030-01-07 15:00'),
  ('martes_10', '0900 009 303', '2030-01-08 10:00')
) as v (clave, telefono, inicio);

-- -----------------------------------------------------------------------------
-- Ver la reserva
-- -----------------------------------------------------------------------------
select is(
  (privado.obtener_reserva_por_token((select token from tokens where clave = 'lunes_12'), pg_temp.hl('2030-01-07 08:59'))) ->> 'puede_cancelar',
  'true',
  'A 3h01 del turno, se puede cancelar'
);

select is(
  (privado.obtener_reserva_por_token((select token from tokens where clave = 'lunes_12'), pg_temp.hl('2030-01-07 09:01'))) ->> 'puede_cancelar',
  'false',
  'A 2h59 del turno, ya no se puede cancelar'
);

select ok(
  (select r ->> 'cliente' = 'Cliente Cancela' and r -> 'servicios' -> 0 ->> 'nombre' = 'S30' and not (r ? 'telefono')
   from (select privado.obtener_reserva_por_token((select token from tokens where clave = 'lunes_12'), pg_temp.hl('2030-01-07 08:00')) as r) x),
  'Con el token se ve el nombre y los servicios, pero no el teléfono'
);

-- -----------------------------------------------------------------------------
-- Cancelar: plazo de 3 horas
-- -----------------------------------------------------------------------------
select is(
  pg_temp.codigo_error(format(
    'select privado.cancelar_reserva(%L, %L)',
    (select token from tokens where clave = 'lunes_12'), pg_temp.hl('2030-01-07 09:01')
  )),
  'fuera_de_plazo',
  'A 2h59 del turno, la cancelación se rechaza'
);

select is(
  (privado.cancelar_reserva((select token from tokens where clave = 'lunes_12'), pg_temp.hl('2030-01-07 08:59'))) ->> 'estado',
  'cancelada',
  'A 3h01 del turno, la cancelación se acepta'
);

select is(
  (select array[r.estado::text, r.cancelada_por::text, (r.cancelada_en = pg_temp.hl('2030-01-07 08:59'))::text]
   from public.reservas r where r.token_cancelacion = (select token from tokens where clave = 'lunes_12')),
  array['cancelada', 'cliente', 'true'],
  'Queda registrado que la canceló el cliente y cuándo'
);

select ok(
  pg_temp.hl('2030-01-07 12:00') in (
    select h.inicio from t, privado.horarios_libres('2030-01-07', 30, t.p, pg_temp.hl('2030-01-06 20:00')) h
  ),
  'El horario cancelado vuelve a estar disponible'
);

select is(
  pg_temp.codigo_error(format(
    'select privado.cancelar_reserva(%L, %L)',
    (select token from tokens where clave = 'lunes_12'), pg_temp.hl('2030-01-07 08:59')
  )),
  'ya_cancelada',
  'No se puede cancelar dos veces'
);

select is(
  (privado.cancelar_reserva((select token from tokens where clave = 'lunes_15'), pg_temp.hl('2030-01-07 12:00'))) ->> 'estado',
  'cancelada',
  'Con 3 horas justas, todavía se puede cancelar'
);

-- -----------------------------------------------------------------------------
-- Estados que no se cancelan y tokens inválidos
-- -----------------------------------------------------------------------------
update public.reservas set estado = 'completada'
where token_cancelacion = (select token from tokens where clave = 'martes_10');

select is(
  pg_temp.codigo_error(format(
    'select privado.cancelar_reserva(%L, %L)',
    (select token from tokens where clave = 'martes_10'), pg_temp.hl('2030-01-06 20:00')
  )),
  'no_cancelable',
  'Un turno completado no se puede cancelar'
);

select is(
  pg_temp.codigo_error($$select privado.obtener_reserva_por_token('abc123', now())$$),
  'token_invalido',
  'Un token mal formado da un error claro'
);

select is(
  pg_temp.codigo_error(format('select privado.cancelar_reserva(%L, now())', repeat('0', 64))),
  'token_invalido',
  'Un token bien formado que no existe da el mismo error'
);

select is(
  (privado.obtener_reserva_por_token(
    ' ' || upper((select token from tokens where clave = 'martes_10')) || ' ', pg_temp.hl('2030-01-06 20:00')
  )) ->> 'estado',
  'completada',
  'Tolera espacios y mayúsculas en el token (enlaces copiados a mano)'
);

select * from finish();
rollback;
