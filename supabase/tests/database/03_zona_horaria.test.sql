-- =============================================================================
-- Zona horaria: la base tiene que conocer las reglas actuales de Paraguay.
--
-- Desde octubre de 2024, Paraguay es UTC-3 todo el año (ya no cambia la hora
-- en invierno). Si estos tests fallan, la base tiene datos de zona horaria
-- desactualizados y en invierno todos los turnos se correrían una hora:
-- actualizar la imagen de Postgres antes de seguir.
-- =============================================================================
begin;
create extension if not exists pgtap with schema extensions;
select plan(3);

select is(
  '2026-07-15 12:00 America/Asuncion'::timestamptz,
  '2026-07-15 15:00+00'::timestamptz,
  'En invierno (julio), las 12:00 de Asunción son las 15:00 UTC'
);

select is(
  '2027-01-15 12:00 America/Asuncion'::timestamptz,
  '2027-01-15 15:00+00'::timestamptz,
  'En verano (enero), las 12:00 de Asunción también son las 15:00 UTC'
);

select is(
  privado.zona_horaria(),
  'America/Asuncion',
  'Las funciones usan el nombre IANA de la zona, no un offset fijo'
);

select * from finish();
rollback;
