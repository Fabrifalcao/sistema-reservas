# CLAUDE.md — Sistema de reservas de turnos para peluquerías

Leer este archivo completo al inicio de cada sesión. La sección **Estado actual** (al final) se actualiza al cerrar cada sprint.

## Qué es

Sistema de reservas de turnos para peluquerías que se vende como producto **white-label**: cada peluquería recibe su propia copia (su propio proyecto de Supabase y su propio deploy). Entre una copia y otra solo cambia la marca (nombre, logo, colores, contacto).

## Contexto del producto

- Mercado: peluquerías de **Paraguay**. Idioma: **castellano**. Los textos al cliente van con **tú** ("elige otro horario").
- Moneda: **guaraníes como enteros** (sin decimales), formato `Gs. 50.000` (punto como separador de miles).
- Zona horaria: **America/Asuncion**. Usar siempre el nombre IANA, **nunca un offset fijo** (Paraguay cambió sus reglas de horario de verano; un offset fijo rompe fechas). Desde octubre de 2024 es UTC-3 todo el año: la base necesita datos de zona horaria actualizados, y un test lo verifica (Sprint 2).
- El cliente final reserva **sin crear cuenta**: nombre + número de WhatsApp (formato `+595`).
- El pago es en el local. **No hay pagos online.**
- Hay varios peluqueros, cada uno con su horario semanal (puede tener **horario partido**, p. ej. 8–12 y 14–19). En un mismo horario puede haber tantos turnos simultáneos como peluqueros disponibles.
- Servicios con duración configurable (normalmente 30–45 min) y precio editable por el dueño.
- Un cliente puede reservar **varios servicios en un turno**: se suman las duraciones y los realiza **un mismo peluquero de forma consecutiva**, solo si hay uno libre durante todo el bloque.
- El cliente elige peluquero o **"Cualquiera disponible"**. Con "Cualquiera disponible", el sistema asigna al peluquero **menos cargado del día**, entre los que estén libres durante todo el bloque:
  - "Menos cargado" = menos minutos reservados ese día (sin contar canceladas).
  - Desempate: menos reservas; después, menor `orden`. **Todos los peluqueros hacen todos los servicios.**
- Un peluquero con bloqueo (día completo o franja) no ofrece horarios en ese período: si el cliente lo elige, ese día aparece desactivado en su calendario, y "Cualquiera disponible" no lo tiene en cuenta.
- Cancelación: el cliente puede cancelar **hasta 3 horas antes** del turno mediante un **enlace único con token**.
- Notificaciones por WhatsApp: confirmación al reservar y recordatorio el día del turno (Sprint 5).
- Panel del dueño con login: agenda, servicios, peluqueros y horarios, bloqueos/feriados/vacaciones, clientes, estadísticas.

## Stack (no cambiar sin consultar al usuario)

- **Frontend:** HTML, CSS y JavaScript puros. Sin frameworks ni bundler. ES modules nativos. `supabase-js` desde CDN con **versión fijada** (nunca `@latest` ni rango).
- **Backend:** Supabase — Postgres, Auth (solo para el dueño/admin), RLS, funciones SQL (RPC), Edge Functions (Deno), pg_cron.
- **Supabase CLI:** todo cambio de base de datos va como **migración** en `supabase/migrations`. Nada de cambios manuales en el panel de Supabase.
- **Deploy del frontend:** hosting estático (Netlify, Vercel o Cloudflare Pages; a definir en Sprint 6).

## Reglas de arquitectura y seguridad

- El rol `anon` **no lee ni escribe tablas directamente**. El público usa solo funciones RPC `SECURITY DEFINER` con validación completa:
  - consultar disponibilidad,
  - crear reserva,
  - ver/cancelar reserva por token.
  Nunca exponer datos de otros clientes. (Las funciones `SECURITY DEFINER` llevan `set search_path` fijo para evitar secuestro de esquema.)
- Impedir turnos superpuestos **a nivel de base de datos** con un **exclusion constraint** (`btree_gist` + `tstzrange`) por peluquero sobre reservas no canceladas, **además** de validar dentro de la función.
- Todas las fechas en `timestamptz`.
- La **service role key / Secret key (`sb_secret_…`) jamás** va en el frontend ni en el repositorio. Los secretos van en variables de entorno de Supabase.
- Antiabuso en la reserva pública: **campo honeypot** y **límite de reservas activas por número de teléfono**.
- Nombres de dominio en castellano (`reservas`, `peluqueros`, `servicios`…). Comentarios que expliquen **el porqué** de la lógica no obvia.
- **Mobile-first** (la mayoría reservará desde el celular) y **accesible**: contraste WCAG AA, foco visible, `label` en todos los inputs.
- Las páginas de **uso interno** (guías, pruebas, utilidades de desarrollo) van en `herramientas/`. El cliente nunca debe poder verlas, así que esa carpeta no se publica en el deploy.

### Marca (white-label)

Todo lo específico de una peluquería vive **solo** en dos archivos:

| Archivo | Contenido |
|---|---|
| `config.js` | nombre, logo, WhatsApp, dirección, redes, URL y Publishable key de Supabase (`publishableKey`, la antigua "anon key") |
| `css/styles.css` → bloque **ZONA DE MARCA** al inicio | variables CSS: colores, tipografías (incluido el `@import` de Google Fonts), radios, sombras |

- `css/styles.css` es el **único archivo CSS** del proyecto. Debajo de la zona de marca van los estilos genéricos, que solo usan variables (nunca colores ni fuentes literales).
- Los archivos de imagen del logo/favicon van en `assets/marca/` y se referencian **desde `config.js`**; ningún HTML ni JS los nombra directamente.
- **Ningún otro archivo** puede contener datos de una peluquería concreta. Los textos de las páginas se leen de `config.js`.
- Lo que es del producto y no de la marca (zona horaria, moneda, prefijo +595, regla de 3 horas) va en el código, no en `config.js`.

## Modelo de datos

Migraciones en `supabase/migrations/`, en este orden: `seguridad_base` → `esquema` → `rls` → `disponibilidad` → `reservas_publicas`.

| Tabla | Contenido |
|---|---|
| `peluqueros` | nombre, activo, orden. Con reservas no se borran: se desactivan |
| `servicios` | nombre, descripción, duración (múltiplo de 5), precio en Gs., activo, orden |
| `horarios` | franjas semanales por peluquero, en `time` local. Varias el mismo día = horario partido; sin superposición |
| `bloqueos` | bloqueo / feriado / vacaciones en `timestamptz`. Sin peluquero = todo el local |
| `clientes` | nombre (el último usado) y teléfono `+5959XXXXXXXX` único |
| `reservas` | cliente, peluquero, `asignacion_automatica` (true = "Cualquiera disponible"), inicio/fin, estado, token de cancelación (64 hex), datos de cancelación. Exclusion constraint contra solapamientos |
| `reserva_servicios` | servicios de la reserva en orden, con duración y precio **copiados al reservar** |
| `configuracion` | una sola fila: grilla (15 min), anticipación mínima (60 min), días a futuro (30), reservas activas por teléfono (2) |
| `administradores` | usuarios de Auth que pueden usar el panel |

**Detalles del esquema:**
- Enums:
  - `estado_reserva`: `confirmada`, `cancelada`, `completada`, `ausente`;
  - `actor_cancelacion`: `cliente`, `local`;
  - `tipo_bloqueo`: `bloqueo`, `feriado`, `vacaciones`.
- Los días de la semana siguen ISO: 1 = lunes … 7 = domingo.
- La regla de cancelar hasta 3 horas antes es del producto: va en el código, no en `configuracion`.
- El esquema `privado` guarda funciones auxiliares (`es_admin()`, triggers) y toda la lógica de disponibilidad y reservas. La API REST no lo publica.

**API pública (RPC, Sprint 2).** Las usa la página pública:

| Función | Devuelve |
|---|---|
| `obtener_catalogo()` | servicios y peluqueros activos, `hoy` (según la base) y `dias_a_futuro` |
| `obtener_disponibilidad(fecha, servicio_ids, peluquero_id?)` | cada horario (`inicio`, `hora` local) con los `peluquero_ids` libres durante todo el bloque |
| `obtener_dias_disponibles(desde, hasta, servicio_ids, peluquero_id?)` | las fechas con al menos un horario (rango máximo de 62 días) |
| `crear_reserva(nombre, telefono, servicio_ids, inicio, peluquero_id?, sitio_web?)` | un resumen y el `token`. `sitio_web` es el honeypot |
| `obtener_reserva_por_token(token)` | el resumen, `puede_cancelar` y `cancelable_hasta` |
| `cancelar_reserva(token)` | el resumen de la reserva cancelada |

- Sin `peluquero_id` = "Cualquiera disponible".
- Cada RPC pública es un envoltorio de una función de `privado` que recibe "ahora" como parámetro. Así los tests usan fechas fijas. Por eso las de `privado` no se exponen: con un "ahora" falso se saltearían la anticipación mínima y el plazo de 3 horas.
- Los errores llegan con HTTP 400, un mensaje en castellano listo para mostrar y un código estable en `hint`: `servicios_invalidos`, `servicio_no_disponible`, `peluquero_no_disponible`, `rango_invalido`, `rechazada` (honeypot), `nombre_invalido`, `telefono_invalido`, `horario_invalido`, `limite_por_telefono`, `horario_ocupado`, `token_invalido`, `ya_cancelada`, `no_cancelable` y `fuera_de_plazo`.
- `crear_reserva` acepta el teléfono escrito de las formas habituales (`0981 123 456`, `+595 981…`) y lo normaliza a `+5959XXXXXXXX`. Procesa las reservas de a una con un lock de transacción, para que dos simultáneas no se pisen.

**Regla para toda migración nueva.** Los permisos por defecto de `public` están cerrados: nada queda expuesto sin querer.
- Cada tabla nueva necesita RLS y GRANT explícito a `authenticated`.
- Cada función RPC pública debe cumplir tres cosas:
  - ser `SECURITY DEFINER` con `set search_path = ''`;
  - tener `grant execute … to anon, authenticated` explícito (`authenticated` para que la página pública funcione aunque el dueño tenga la sesión del panel abierta en el mismo navegador);
  - estar en la lista blanca del test `supabase/tests/database/01_seguridad.test.sql`.

  El test falla si `anon` puede ejecutar algo que no está en esa lista, o si una RPC pública no es `SECURITY DEFINER` con `search_path` fijo.

## Dirección de diseño

Base: **`DESIGN.md`** (raíz del repo), una referencia de estilo oscura: lienzo verde azulado profundo, profundidad por capas de superficie **sin sombras**, color muy medido, títulos en un único peso medio con tracking negativo y etiquetas en mayúsculas espaciadas. Se descartó la propuesta inicial de dorado y negro.

Decisiones tomadas en el Sprint 0, que **prevalecen sobre el `.md`** donde difieren:

- **Tipografía: DM Sans** 400/500 (Google Fonts), porque Matter, la fuente del `.md`, no está disponible ahí.
- **Botón primario: degradé aurora con radio de 6 px** y texto `#222`. Va **una sola vez por pantalla**. El `.md` define el botón de tres formas contradictorias. Se descartó la píldora Kelp porque contra el fondo da 1,2:1.
- **Radios:** solo 6 px (botones, campos, opciones) y 16 px (tarjetas).
- **Colores agregados**, porque el `.md` no define estados de formulario:
  - borde de campo `#5E8784`: el borde blanco al 10% del `.md` da 1,34:1 y se necesita 3:1;
  - ocupado `#8FA6A4` (tachado, nunca solo color);
  - error `#FFB3C1` (siempre con texto e ícono);
  - seleccionado: fondo Mist con texto Abyss.
- **Usos restringidos:**
  - Slate `#707777` solo como superficie: como texto da 2,9:1.
  - El degradé bioluminiscente solo como decoración: ningún color de texto pasa en sus dos extremos.
- **Adaptación móvil:**
  - títulos con `clamp()`, como mucho unos 61 px (el `.md` llega a 96 px);
  - etiquetas de 12 px como mínimo (el `.md` usa 10 px);
  - campos con texto de 16 px, para que iOS no haga zoom;
  - zonas táctiles de 48 px, o 44 px en opciones chicas;
  - tarjetas con 16 a 24 px de relleno.
- **Sin la identidad de la marca original** del `.md` (nombre, esfera de partículas): la atmósfera se resuelve con un resplandor radial (`--color-resplandor`).
- **`herramientas/guia-estilos.html` es la referencia viva (uso interno, nunca se publica):** no tiene colores escritos a mano, lee `config.js` y las variables de `styles.css`, y recalcula el contraste WCAG. Al instalar una marca nueva, abrirla y comprobar que todos los pares pasen.

## Entorno de desarrollo

- Una sola PC con Windows 10 Pro.
- **Docker Desktop** se usa para la base local de Supabase (`npx supabase@3.4.0 start`).
- **Puertos locales de Supabase: 443xx** (API 44321, DB 44322, Studio 44323, Mailpit 44324), no los 543xx por defecto: en Windows, Hyper-V/WSL2 reserva bloques aleatorios de puertos dentro de 49152-65535 y bloqueaba los 543xx. No volver a los valores por defecto. El motivo está explicado en `supabase/config.jsonc`.
- **Analytics desactivado** en local: en Windows exige exponer el daemon de Docker sin TLS y, si no, el contenedor `vector` queda en bucle.
- En el mismo Docker corre otro proyecto del usuario (`global-exchange`, trabajo de la facultad). **Nunca** usar `docker system/container/volume prune` ni tocar recursos `global-exchange*`.
- Supabase CLI vía `npx supabase@3.4.0 …` (no está instalada global). **Siempre con la versión fija**, también en la documentación: sin versión, `npx` puede bajar otra que lea distinto `config.jsonc`. La v3.4.0 usa `supabase/config.jsonc` en vez de `config.toml`.
- El frontend se sirve con cualquier servidor estático (los ES modules no funcionan con `file://`), por ejemplo `npx serve .`.
- Comandos de base (los puede correr Claude):
  - `npx supabase@3.4.0 db reset` recrea la base local: aplica las migraciones y el seed, y **borra los datos locales**.
  - `npx supabase@3.4.0 test db` corre los tests pgTAP de `supabase/tests/database/`.
  - Los cambios de `config.jsonc` en la sección `auth` solo se aplican con `stop` + `start`.
- Admin local creado por el seed: `admin@onix.test` / `onix-local`. Solo para desarrollo.

## Estructura de carpetas

```
sistema-reservas/
├── index.html          # Reserva pública (Sprint 3)
├── cancelar.html       # Ver/cancelar reserva por token (Sprint 3)
├── DESIGN.md           # Referencia de estilo base (ver "Dirección de diseño")
├── SPRINTS.md          # Guía detallada de cada sprint (uso interno, no se publica)
├── config.js           # MARCA: datos de la peluquería + Supabase URL/Publishable key
├── admin/              # Login y panel del dueño (Sprint 4)
├── css/styles.css      # Único CSS. ZONA DE MARCA arriba + estilos genéricos
├── js/
│   ├── lib/            # Cliente Supabase, formato de Gs./fechas/teléfono, utilidades
│   └── admin/          # Lógica del panel
├── assets/marca/       # Logo y favicon de la peluquería (referenciados desde config.js)
├── herramientas/       # USO INTERNO, no se publica: guía de estilos (guia-estilos.html + .js) y prueba de concurrencia (prueba-concurrencia.mjs)
├── supabase/           # config.jsonc, migrations/, seed.sql, tests/database/ (pgTAP), functions/ (Sprint 5)
├── CLAUDE.md
└── README.md
```

## Forma de trabajo

- Se trabaja por **sprints**. No avanzar a otro sprint hasta que el usuario lo pida.
- Al inicio de cada sprint:
  1. Leer su guía completa en **`SPRINTS.md`**, incluidas sus "Notas acordadas".
  2. Presentar un **plan breve**.
  3. **Esperar aprobación** antes de escribir código.
- Al terminar cada sprint: **resumen** de lo hecho, **pasos para probarlo manualmente** y una **propuesta de mensaje de commit**.
- **Los commits los hace siempre el usuario.** Claude no ejecuta `git commit`, `push`, `merge` ni `rebase`, ni ofrece hacerlo.
- **Ramas:**
  - `main` no se toca: no se hace merge a `main`.
  - Todo el trabajo va a `develop`.
  - Para cada sprint, el usuario crea una rama propia desde `develop` y, al cerrar el sprint, la integra en `develop`.
  - Antes de escribir código de un sprint, Claude verifica en qué rama está. Si sigue en `develop` o en `main`, se lo recuerda al usuario antes de empezar.
- Si algo es ambiguo o hay un riesgo, **preguntar** en lugar de suponer.

## Roadmap

La guía detallada de cada sprint está en `SPRINTS.md`.

- **Sprint 0** — Setup del proyecto y dirección de diseño
- **Sprint 1** — Esquema de base de datos, RLS y datos de prueba
- **Sprint 2** — Lógica de disponibilidad, reservas y cancelación (funciones SQL + tests)
- **Sprint 3** — Página pública de reserva
- **Sprint 4** — Panel del dueño
- **Sprint 4B** — Estadísticas del negocio (se realiza junto al Sprint 4)
- **Sprint 5** — WhatsApp: confirmación, recordatorio y cancelación
- **Sprint 6** — Pulido, auditoría de seguridad, deploy y kit de instalación para nuevos clientes
  - Ojo en el deploy: publicar **solo los archivos públicos**. No deben quedar accesibles `CLAUDE.md`, `DESIGN.md`, `README.md`, `SPRINTS.md`, `INSTALAR-NUEVO-CLIENTE.md`, `supabase/` ni `herramientas/`.
  - En cada proyecto de la nube:
    - desactivar el registro de cuentas en el panel de Supabase;
    - crear la cuenta del dueño y su fila en `administradores`;
    - **nunca** correr `seed.sql`, que es solo para desarrollo.

## Estado actual

**Sprint 0 — cerrado** (commit `2cb0927` en `develop`). Incluyó la estructura del proyecto, CLAUDE.md, Supabase local, `config.js`, la dirección de diseño, `css/styles.css` con componentes y la guía de estilos interna.

**Sprint 1 — cerrado** (commit `cc2637b`, integrado en `develop` con el PR #1, merge `a5adfc4`). Incluyó:

- las migraciones `seguridad_base`, `esquema` y `rls` (ver "Modelo de datos");
- los permisos por defecto de `public` cerrados (resuelve `auto_expose_new_tables`) y RLS solo para administradores;
- el registro de cuentas desactivado en local (`enable_signup: false`);
- `reservas.asignacion_automatica`, que distingue el peluquero elegido por el cliente del asignado con "Cualquiera disponible";
- `supabase/seed.sql`:
  - Ónix con 4 peluqueros (uno con horario partido), 7 servicios y 8 clientes;
  - un feriado, unas vacaciones y un bloqueo;
  - unas 30 reservas con fechas relativas a hoy;
  - el admin local;
- 41 tests pgTAP en verde (17 de seguridad y 24 de restricciones);
- comprobaciones por la API real: el anónimo queda rechazado en las tablas, el registro de cuentas está bloqueado y el admin inicia sesión y ve los datos;
- las guías de los Sprints 2 a 6 en `SPRINTS.md`, con los agregados del usuario.

**Sprint 2 — terminado, pendiente de que el usuario lo pruebe y haga el commit** (rama `feature/sprint2-logica-general`). Incluyó:

- las migraciones `disponibilidad` y `reservas_publicas`, con las 6 RPC públicas (ver "API pública");
- `obtener_catalogo()`, agregada con acuerdo del usuario porque la página del Sprint 3 la necesita y `anon` no lee tablas;
- 119 tests pgTAP en verde:

  | Archivo | Tests |
  |---|---|
  | `01_seguridad` (ampliado) | 26 |
  | `02_restricciones` | 24 |
  | `03_zona_horaria` | 3 |
  | `04_disponibilidad` | 26 |
  | `05_reservas` | 27 |
  | `06_cancelacion` | 13 |

- `herramientas/prueba-concurrencia.mjs`, que comprueba por la API local que las reservas simultáneas no superen los peluqueros libres.

Decisiones del Sprint 2:
- **Grilla:** los inicios se alinean a la grilla desde la medianoche local (:00, :15…), aunque un tramo libre empiece fuera de ella.
- **Franjas:** las que están pegadas (8–12 y 12–16) se unen. En un horario partido de verdad, el bloque no cruza el corte del mediodía.
- **Plazo de cancelación:** con 3:00 horas justas todavía se puede cancelar.
- **Honeypot:** si viene completo, la reserva se rechaza con un error, no con un éxito fingido.
- **Límite por teléfono:** cuenta las reservas confirmadas y futuras.
