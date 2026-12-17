-- =============================================================================
-- Reservas públicas: crear, ver y cancelar
--
-- Mismas convenciones que la migración de disponibilidad: la lógica vive en
-- privado y recibe "ahora" como parámetro; las RPC públicas son envoltorios
-- SECURITY DEFINER que le pasan now(). Errores con mensaje para el cliente y
-- código estable en HINT.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Constantes y utilidades
-- ---------------------------------------------------------------------------
-- Regla del producto, no de cada peluquería: por eso no está en configuracion.
-- Si cambia, cambiar también el mensaje de privado.cancelar_reserva.
create function privado.plazo_cancelacion()
returns interval
language sql
immutable
set search_path = ''
as $$ select interval '3 hours' $$;

-- Lleva un celular paraguayo escrito de cualquier forma habitual a E.164
-- (+5959XXXXXXXX). Devuelve null si no es un celular válido.
-- Acepta: 0981 123 456 · 981123456 · +595 981 123 456 · 595981123456 ·
-- 00595981123456 · +595 0981 123 456 · con espacios, guiones, puntos o paréntesis.
create function privado.normalizar_telefono(p_telefono text)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  v text := regexp_replace(coalesce(p_telefono, ''), '[[:space:]().-]', '', 'g');
begin
  -- Prefijo internacional explícito (+595 o 00595).
  v := regexp_replace(v, '^(\+|00)595', '');
  -- 595 sin "+": solo si lo que sigue es un celular completo, para no
  -- confundirlo con un número local.
  if v ~ '^5959[0-9]{8}$' then
    v := substr(v, 4);
  end if;
  -- El 0 del formato nacional (0981…).
  v := regexp_replace(v, '^0', '');

  return case when v ~ '^9[0-9]{8}$' then '+595' || v end;
end;
$$;

-- Lo que ve el cliente de su reserva. A propósito no incluye el teléfono ni
-- ids internos de la reserva o del cliente.
create function privado.resumen_reserva(p_reserva_id bigint)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select jsonb_build_object(
    'estado', r.estado,
    'inicio', r.inicio,
    'fin', r.fin,
    'fecha', to_char(r.inicio at time zone privado.zona_horaria(), 'YYYY-MM-DD'),
    'hora_inicio', to_char(r.inicio at time zone privado.zona_horaria(), 'HH24:MI'),
    'hora_fin', to_char(r.fin at time zone privado.zona_horaria(), 'HH24:MI'),
    'cliente', c.nombre,
    'peluquero', jsonb_build_object('id', p.id, 'nombre', p.nombre),
    'servicios', s.lista,
    'duracion_total_min', s.duracion,
    'total_gs', s.total,
    'cancelada_en', r.cancelada_en,
    'cancelada_por', r.cancelada_por
  )
  from public.reservas r
  join public.clientes c on c.id = r.cliente_id
  join public.peluqueros p on p.id = r.peluquero_id
  cross join lateral (
    -- Duración y precio son los copiados al reservar, no los actuales.
    select
      jsonb_agg(jsonb_build_object(
        'nombre', sv.nombre,
        'duracion_min', rs.duracion_min,
        'precio_gs', rs.precio_gs
      ) order by rs.orden) as lista,
      sum(rs.duracion_min)::integer as duracion,
      sum(rs.precio_gs)::bigint as total
    from public.reserva_servicios rs
    join public.servicios sv on sv.id = rs.servicio_id
    where rs.reserva_id = r.id
  ) s
  where r.id = p_reserva_id;
$$;

-- Un token mal escrito y uno que no existe dan el mismo error: así no se
-- puede distinguir uno del otro probando.
create function privado.id_por_token(p_token text)
returns bigint
language plpgsql
stable
set search_path = ''
as $$
declare
  v_token text := lower(btrim(coalesce(p_token, '')));
  v_id bigint;
begin
  if v_token ~ '^[0-9a-f]{64}$' then
    select r.id into v_id from public.reservas r where r.token_cancelacion = v_token;
  end if;

  if v_id is null then
    raise exception using
      message = 'No encontramos esa reserva. Revisa que el enlace esté completo.',
      hint = 'token_invalido';
  end if;

  return v_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Crear reserva
-- ---------------------------------------------------------------------------
-- Sin peluquero = "Cualquiera disponible": se asigna al menos cargado del día.
-- p_sitio_web es el honeypot: un campo oculto que una persona nunca completa.
create function privado.crear_reserva(
  p_nombre text,
  p_telefono text,
  p_servicio_ids bigint[],
  p_inicio timestamptz,
  p_peluquero_id bigint,
  p_sitio_web text,
  p_ahora timestamptz
)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_nombre text := regexp_replace(btrim(coalesce(p_nombre, '')), '[[:space:]]+', ' ', 'g');
  v_telefono text := privado.normalizar_telefono(p_telefono);
  v_duracion integer;
  v_fecha date;
  v_dia_desde timestamptz;
  v_dia_hasta timestamptz;
  v_maximo integer;
  v_activas integer;
  v_candidatos bigint[];
  v_peluquero_id bigint;
  v_cliente_id bigint;
  v_reserva_id bigint;
  v_token text;
begin
  -- Un error y no un éxito fingido: si el autocompletado del navegador llenara
  -- el campo a un cliente real, al menos se entera de que no quedó reservado.
  if btrim(coalesce(p_sitio_web, '')) <> '' then
    raise exception using
      message = 'No pudimos registrar tu reserva. Escríbenos por WhatsApp.',
      hint = 'rechazada';
  end if;

  if char_length(v_nombre) not between 2 and 80 then
    raise exception using
      message = 'Escribe tu nombre (entre 2 y 80 caracteres).',
      hint = 'nombre_invalido';
  end if;

  if v_telefono is null then
    raise exception using
      message = 'El número de WhatsApp no es válido. Escríbelo así: 0981 123 456.',
      hint = 'telefono_invalido';
  end if;

  if p_inicio is null then
    raise exception using
      message = 'Elige un horario.',
      hint = 'horario_invalido';
  end if;

  v_duracion := privado.duracion_servicios(p_servicio_ids);
  perform privado.validar_peluquero(p_peluquero_id);

  -- Las reservas se procesan de a una: si llegan dos a la vez, la segunda
  -- espera acá a que termine la primera, y como esta función es VOLATILE,
  -- cada consulta de abajo ya ve lo que la primera guardó. Así la elección de
  -- "Cualquiera disponible" y el límite por teléfono no se pisan. Para una
  -- peluquería el volumen es bajo y la espera, de milisegundos.
  perform pg_advisory_xact_lock(hashtext('public.crear_reserva'));

  -- Antiabuso: reservas confirmadas y futuras de este teléfono.
  select c.max_reservas_activas_por_telefono into v_maximo from public.configuracion c;

  select count(*) into v_activas
  from public.reservas r
  join public.clientes c on c.id = r.cliente_id
  where c.telefono = v_telefono
    and r.estado = 'confirmada'
    and r.inicio > p_ahora;

  if v_activas >= v_maximo then
    raise exception using
      message = format(
        'Ya tienes %s reservas activas, el máximo permitido. Para reservar otra, cancela una o escríbenos por WhatsApp.',
        v_activas
      ),
      hint = 'limite_por_telefono';
  end if;

  -- El inicio tiene que ser uno de los horarios que se ofrecen: en la grilla,
  -- con la anticipación mínima y con el bloque completo libre.
  v_fecha := (p_inicio at time zone privado.zona_horaria())::date;

  select array_agg(h.peluquero_id) into v_candidatos
  from privado.horarios_libres(v_fecha, v_duracion, p_peluquero_id, p_ahora) h
  where h.inicio = p_inicio;

  if v_candidatos is null then
    raise exception using
      message = 'Ese horario ya no está disponible. Elige otro.',
      hint = 'horario_ocupado';
  end if;

  if p_peluquero_id is not null then
    v_peluquero_id := p_peluquero_id;
  else
    -- "Menos cargado del día": menos minutos reservados (sin canceladas). Se
    -- cuentan minutos y no reservas porque los servicios duran distinto: dos
    -- turnos de 90 minutos ocupan más que tres de 30. Desempate: menos
    -- reservas; después, menor orden.
    v_dia_desde := v_fecha::timestamp at time zone privado.zona_horaria();
    v_dia_hasta := (v_fecha + 1)::timestamp at time zone privado.zona_horaria();

    select c.id into v_peluquero_id
    from unnest(v_candidatos) as c (id)
    join public.peluqueros p on p.id = c.id
    cross join lateral (
      select coalesce(sum(r.fin - r.inicio), interval '0') as ocupado, count(*) as cantidad
      from public.reservas r
      where r.peluquero_id = c.id
        and r.estado <> 'cancelada'
        and r.inicio >= v_dia_desde
        and r.inicio < v_dia_hasta
    ) carga
    order by carga.ocupado, carga.cantidad, p.orden, p.id
    limit 1;
  end if;

  -- El cliente se identifica por su teléfono; se guarda el último nombre usado.
  insert into public.clientes (nombre, telefono)
  values (v_nombre, v_telefono)
  on conflict (telefono) do update set nombre = excluded.nombre
  returning id into v_cliente_id;

  begin
    insert into public.reservas (cliente_id, peluquero_id, asignacion_automatica, inicio, fin)
    values (
      v_cliente_id,
      v_peluquero_id,
      p_peluquero_id is null,
      p_inicio,
      p_inicio + make_interval(mins => v_duracion)
    )
    returning id, token_cancelacion into v_reserva_id, v_token;
  exception
    -- Última defensa: el exclusion constraint de reservas. Con el lock de
    -- arriba no debería pasar, pero si pasa (por ejemplo, el dueño cargó un
    -- turno desde el panel en ese instante), el cliente ve el mismo mensaje.
    when exclusion_violation then
      raise exception using
        message = 'Ese horario ya no está disponible. Elige otro.',
        hint = 'horario_ocupado';
  end;

  -- Duración y precio se copian: si después cambian, la reserva conserva lo
  -- que se acordó.
  insert into public.reserva_servicios (reserva_id, orden, servicio_id, duracion_min, precio_gs)
  select v_reserva_id, x.orden, s.id, s.duracion_min, s.precio_gs
  from unnest(p_servicio_ids) with ordinality as x (servicio_id, orden)
  join public.servicios s on s.id = x.servicio_id;

  return privado.resumen_reserva(v_reserva_id) || jsonb_build_object('token', v_token);
end;
$$;

-- ---------------------------------------------------------------------------
-- Ver y cancelar por token
-- ---------------------------------------------------------------------------
create function privado.obtener_reserva_por_token(p_token text, p_ahora timestamptz)
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
declare
  v_id bigint := privado.id_por_token(p_token);
  v_puede_cancelar boolean;
  v_cancelable_hasta timestamptz;
begin
  select
    r.estado = 'confirmada' and p_ahora <= r.inicio - privado.plazo_cancelacion(),
    r.inicio - privado.plazo_cancelacion()
  into v_puede_cancelar, v_cancelable_hasta
  from public.reservas r
  where r.id = v_id;

  return privado.resumen_reserva(v_id) || jsonb_build_object(
    'puede_cancelar', v_puede_cancelar,
    'cancelable_hasta', v_cancelable_hasta
  );
end;
$$;

-- Se puede cancelar con 3 horas de anticipación o más (con 3:00 justas, sí).
create function privado.cancelar_reserva(p_token text, p_ahora timestamptz)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_id bigint := privado.id_por_token(p_token);
  v_estado public.estado_reserva;
  v_inicio timestamptz;
begin
  -- FOR UPDATE: si llegan dos cancelaciones a la vez, la segunda ve la primera.
  select r.estado, r.inicio into v_estado, v_inicio
  from public.reservas r
  where r.id = v_id
  for update;

  if v_estado = 'cancelada' then
    raise exception using
      message = 'Esta reserva ya estaba cancelada.',
      hint = 'ya_cancelada';
  elsif v_estado <> 'confirmada' then
    raise exception using
      message = 'Este turno ya pasó, así que no se puede cancelar.',
      hint = 'no_cancelable';
  end if;

  if p_ahora > v_inicio - privado.plazo_cancelacion() then
    raise exception using
      message = 'Faltan menos de 3 horas para tu turno, así que ya no puedes cancelarlo en línea. Escríbenos por WhatsApp.',
      hint = 'fuera_de_plazo';
  end if;

  update public.reservas
  set estado = 'cancelada', cancelada_en = p_ahora, cancelada_por = 'cliente'
  where id = v_id;

  return privado.resumen_reserva(v_id);
end;
$$;

-- ---------------------------------------------------------------------------
-- RPC públicas
-- ---------------------------------------------------------------------------
create function public.crear_reserva(
  nombre text,
  telefono text,
  servicio_ids bigint[],
  inicio timestamptz,
  peluquero_id bigint default null,
  sitio_web text default null
)
returns jsonb
language sql
security definer
set search_path = ''
as $$
  select privado.crear_reserva($1, $2, $3, $4, $5, $6, now());
$$;

create function public.obtener_reserva_por_token(token text)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select privado.obtener_reserva_por_token($1, now());
$$;

create function public.cancelar_reserva(token text)
returns jsonb
language sql
security definer
set search_path = ''
as $$
  select privado.cancelar_reserva($1, now());
$$;

-- authenticated también, por el mismo motivo que en la migración anterior.
grant execute on function public.crear_reserva(text, text, bigint[], timestamptz, bigint, text) to anon, authenticated;
grant execute on function public.obtener_reserva_por_token(text) to anon, authenticated;
grant execute on function public.cancelar_reserva(text) to anon, authenticated;
