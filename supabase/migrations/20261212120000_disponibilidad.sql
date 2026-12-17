-- =============================================================================
-- Disponibilidad y consultas públicas
--
-- - privado.horarios_libres hace todo el cálculo. Lo usan las consultas de esta
--   migración y también crear_reserva (siguiente migración): lo que se ofrece
--   y lo que se acepta salen de la misma lógica.
-- - Las funciones de privado reciben "ahora" como parámetro. Las RPC públicas
--   les pasan now(); los tests, una fecha fija, para no depender del día en que
--   se corren. Por eso las de privado no se exponen: con un "ahora" falso se
--   saltearía la anticipación mínima.
-- - Las RPC públicas son SECURITY DEFINER (anon no lee tablas) con search_path
--   vacío, y cada una tiene su GRANT explícito y figura en la lista blanca de
--   supabase/tests/database/01_seguridad.test.sql.
-- - Los errores para el cliente llevan el mensaje en castellano (listo para
--   mostrar) y un código estable en HINT, para que el frontend sepa qué hacer.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Constantes del producto
-- ---------------------------------------------------------------------------
-- Siempre el nombre IANA y nunca un offset fijo: Paraguay ya cambió sus reglas
-- de horario de verano, y un offset escrito a mano correría los turnos.
create function privado.zona_horaria()
returns text
language sql
immutable
set search_path = ''
as $$ select 'America/Asuncion' $$;

-- ---------------------------------------------------------------------------
-- Validaciones compartidas
-- ---------------------------------------------------------------------------
-- Valida la lista de servicios y devuelve la duración total del bloque. El
-- orden de la lista es el orden en que el peluquero los hace.
create function privado.duracion_servicios(p_servicio_ids bigint[])
returns integer
language plpgsql
stable
set search_path = ''
as $$
declare
  v_encontrados integer;
  v_duracion integer;
begin
  if p_servicio_ids is null
     or cardinality(p_servicio_ids) = 0
     or array_ndims(p_servicio_ids) <> 1
     or array_position(p_servicio_ids, null) is not null then
    raise exception using
      message = 'Elige al menos un servicio.',
      hint = 'servicios_invalidos';
  end if;

  if (select count(distinct s) from unnest(p_servicio_ids) as s) <> cardinality(p_servicio_ids) then
    raise exception using
      message = 'Elegiste el mismo servicio más de una vez.',
      hint = 'servicios_invalidos';
  end if;

  select count(*), sum(s.duracion_min)
  into v_encontrados, v_duracion
  from public.servicios s
  where s.id = any (p_servicio_ids) and s.activo;

  if v_encontrados <> cardinality(p_servicio_ids) then
    raise exception using
      message = 'Alguno de los servicios que elegiste ya no está disponible. Vuelve a elegirlos.',
      hint = 'servicio_no_disponible';
  end if;

  return v_duracion;
end;
$$;

-- Sin peluquero = "Cualquiera disponible". Si viene uno, tiene que estar activo.
create function privado.validar_peluquero(p_peluquero_id bigint)
returns void
language plpgsql
stable
set search_path = ''
as $$
begin
  if p_peluquero_id is not null and not exists (
    select 1 from public.peluqueros p where p.id = p_peluquero_id and p.activo
  ) then
    raise exception using
      message = 'Ese peluquero ya no está disponible. Elige otro.',
      hint = 'peluquero_no_disponible';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Cálculo de horarios libres
-- ---------------------------------------------------------------------------
-- Una fila por cada inicio posible y cada peluquero libre durante todo el
-- bloque. Sin validaciones: las hacen quienes la llaman.
create function privado.horarios_libres(
  p_fecha date,
  p_duracion_min integer,
  p_peluquero_id bigint,
  p_ahora timestamptz
)
returns table (inicio timestamptz, peluquero_id bigint)
language sql
stable
set search_path = ''
as $$
  with
  conf as (
    select c.intervalo_grilla_min, c.anticipacion_minima_min, c.dias_a_futuro
    from public.configuracion c
  ),
  dia as (
    -- El día local como intervalo de instantes reales.
    select
      p_fecha::timestamp at time zone privado.zona_horaria() as desde,
      (p_fecha + 1)::timestamp at time zone privado.zona_horaria() as hasta,
      (p_ahora at time zone privado.zona_horaria())::date as hoy
  ),
  candidatos as (
    select p.id
    from public.peluqueros p
    where p.activo and (p_peluquero_id is null or p.id = p_peluquero_id)
  ),
  -- Horario del día de cada peluquero. range_agg une las franjas pegadas
  -- (8–12 y 12–16 quedan como 8–16), así un bloque puede cruzar ese límite;
  -- un horario partido de verdad (8–12 y 14–19) queda con su hueco.
  franjas as (
    select
      h.peluquero_id,
      range_agg(tstzrange(
        (p_fecha + h.hora_inicio) at time zone privado.zona_horaria(),
        (p_fecha + h.hora_fin) at time zone privado.zona_horaria(),
        '[)'
      )) as rangos
    from public.horarios h
    join candidatos c on c.id = h.peluquero_id
    cross join dia d
    cross join conf
    where h.dia_semana = extract(isodow from p_fecha)
      -- Ni días pasados ni más allá de lo que se permite reservar.
      and p_fecha between d.hoy and d.hoy + conf.dias_a_futuro
    group by h.peluquero_id
  ),
  -- Lo que no se puede ofrecer: bloqueos del peluquero o de todo el local,
  -- y sus reservas no canceladas.
  ocupado as (
    select o.peluquero_id, range_agg(o.rango) as rangos
    from (
      select c.id as peluquero_id, tstzrange(b.inicio, b.fin, '[)') as rango
      from candidatos c
      join public.bloqueos b on b.peluquero_id is null or b.peluquero_id = c.id
      cross join dia d
      where tstzrange(b.inicio, b.fin, '[)') && tstzrange(d.desde, d.hasta, '[)')
      union all
      select r.peluquero_id, tstzrange(r.inicio, r.fin, '[)')
      from public.reservas r
      join candidatos c on c.id = r.peluquero_id
      cross join dia d
      where r.estado <> 'cancelada'
        and tstzrange(r.inicio, r.fin, '[)') && tstzrange(d.desde, d.hasta, '[)')
    ) o
    group by o.peluquero_id
  ),
  -- Tramos libres: el horario menos lo ocupado.
  tramos as (
    select f.peluquero_id, unnest(f.rangos - coalesce(o.rangos, '{}'::tstzmultirange)) as tramo
    from franjas f
    left join ocupado o on o.peluquero_id = f.peluquero_id
  )
  select s.inicio, t.peluquero_id
  from tramos t
  cross join dia d
  cross join conf
  cross join lateral generate_series(
    -- Los inicios van alineados a la grilla contando desde la medianoche
    -- local (:00, :15, :30…), aunque el tramo libre empiece fuera de ella
    -- (por ejemplo, después de un servicio de 20 minutos).
    d.desde + make_interval(mins => (
      ceil(extract(epoch from lower(t.tramo) - d.desde) / 60 / conf.intervalo_grilla_min)
      * conf.intervalo_grilla_min
    )::integer),
    -- El bloque completo tiene que terminar dentro del tramo.
    upper(t.tramo) - make_interval(mins => p_duracion_min),
    make_interval(mins => conf.intervalo_grilla_min)
  ) as s (inicio)
  -- La anticipación mínima también descarta las horas ya pasadas de hoy.
  where s.inicio >= p_ahora + make_interval(mins => conf.anticipacion_minima_min);
$$;

-- Horarios de un día con los peluqueros que pueden atender cada uno.
create function privado.disponibilidad(
  p_fecha date,
  p_servicio_ids bigint[],
  p_peluquero_id bigint,
  p_ahora timestamptz
)
returns table (inicio timestamptz, hora text, peluquero_ids bigint[])
language plpgsql
stable
set search_path = ''
as $$
declare
  v_duracion integer := privado.duracion_servicios(p_servicio_ids);
begin
  perform privado.validar_peluquero(p_peluquero_id);

  return query
    select
      h.inicio,
      to_char(h.inicio at time zone privado.zona_horaria(), 'HH24:MI'),
      array_agg(h.peluquero_id order by p.orden, p.id)
    from privado.horarios_libres(p_fecha, v_duracion, p_peluquero_id, p_ahora) h
    join public.peluqueros p on p.id = h.peluquero_id
    group by h.inicio
    order by h.inicio;
end;
$$;

-- Días con al menos un horario libre, para deshabilitar el resto en el
-- calendario. El rango se limita para que nadie pida años de cálculo.
create function privado.dias_disponibles(
  p_desde date,
  p_hasta date,
  p_servicio_ids bigint[],
  p_peluquero_id bigint,
  p_ahora timestamptz
)
returns setof date
language plpgsql
stable
set search_path = ''
as $$
declare
  v_duracion integer;
begin
  if p_desde is null or p_hasta is null or p_hasta < p_desde or p_hasta - p_desde > 61 then
    raise exception using
      message = 'El rango de fechas no es válido (como mucho 62 días).',
      hint = 'rango_invalido';
  end if;

  v_duracion := privado.duracion_servicios(p_servicio_ids);
  perform privado.validar_peluquero(p_peluquero_id);

  return query
    select p_desde + g.i
    from generate_series(0, p_hasta - p_desde) as g (i)
    where exists (
      select 1 from privado.horarios_libres(p_desde + g.i, v_duracion, p_peluquero_id, p_ahora)
    )
    order by 1;
end;
$$;

-- ---------------------------------------------------------------------------
-- RPC públicas
-- ---------------------------------------------------------------------------
-- Lo que la página pública necesita para empezar: servicios y peluqueros
-- activos, la fecha de hoy según la base (no según el reloj del celular) y
-- hasta cuántos días adelante se puede reservar.
create function public.obtener_catalogo()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'servicios', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', s.id,
        'nombre', s.nombre,
        'descripcion', s.descripcion,
        'duracion_min', s.duracion_min,
        'precio_gs', s.precio_gs
      ) order by s.orden, s.id)
      from public.servicios s
      where s.activo
    ), '[]'::jsonb),
    'peluqueros', coalesce((
      select jsonb_agg(jsonb_build_object('id', p.id, 'nombre', p.nombre) order by p.orden, p.id)
      from public.peluqueros p
      where p.activo
    ), '[]'::jsonb),
    'hoy', (now() at time zone privado.zona_horaria())::date,
    'dias_a_futuro', (select c.dias_a_futuro from public.configuracion c)
  );
$$;

-- Sin peluquero_id = "Cualquiera disponible".
create function public.obtener_disponibilidad(
  fecha date,
  servicio_ids bigint[],
  peluquero_id bigint default null
)
returns table (inicio timestamptz, hora text, peluquero_ids bigint[])
language sql
stable
security definer
set search_path = ''
as $$
  select * from privado.disponibilidad($1, $2, $3, now());
$$;

create function public.obtener_dias_disponibles(
  desde date,
  hasta date,
  servicio_ids bigint[],
  peluquero_id bigint default null
)
returns setof date
language sql
stable
security definer
set search_path = ''
as $$
  select * from privado.dias_disponibles($1, $2, $3, $4, now());
$$;

-- authenticated también: si el dueño tiene la sesión del panel abierta en el
-- mismo navegador, la página pública hace las llamadas con ese rol.
grant execute on function public.obtener_catalogo() to anon, authenticated;
grant execute on function public.obtener_disponibilidad(date, bigint[], bigint) to anon, authenticated;
grant execute on function public.obtener_dias_disponibles(date, date, bigint[], bigint) to anon, authenticated;
