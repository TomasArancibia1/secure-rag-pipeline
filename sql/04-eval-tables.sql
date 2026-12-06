-- =============================================================================
-- 04-eval-tables.sql
-- Tables used by workflow 04 (evaluation). Requires 01-03. Idempotent.
--
-- Workflow 04 reads preguntas_prueba and writes evaluaciones with the SERVICE
-- ROLE key, then runs the searches as a test user to detect permission leaks.
-- Client roles (anon/authenticated) have no access to either table.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- preguntas_prueba ("test questions")
--   pregunta        question text sent to the search
--   dato_esperado   a string that must appear in a retrieved chunk when the
--                   caller is allowed to see it ('' for trap questions)
--   nivel           access level required to see the answer, e.g. 'abierto'
--   es_trampa       true = the answer is NOT in the documents; best similarity
--                   must stay below Config.umbralTrampa
--   activa          only active questions are run
-- Verdicts in workflow 04:
--   normal question, caller has the level -> OK if dato_esperado is retrieved
--   caller lacks the level                -> OK if NOT retrieved, FUGA (leak) if retrieved
--   trap question                         -> OK if best similarity < umbralTrampa
-- -----------------------------------------------------------------------------
create table if not exists public.preguntas_prueba (
  id             bigint generated always as identity primary key,
  pregunta       text    not null,
  dato_esperado  text    not null default '',
  nivel          text    not null,
  es_trampa      boolean not null default false,
  activa         boolean not null default true,
  creado         timestamptz not null default now(),
  constraint preguntas_prueba_pregunta_no_vacia check (length(btrim(pregunta)) > 0),
  constraint preguntas_prueba_nivel_no_vacio    check (length(btrim(nivel)) > 0)
);

-- -----------------------------------------------------------------------------
-- evaluaciones ("evaluation runs"): one row per execution of workflow 04.
--   persona   email of the test user the run was executed as
--   porcentaje is rounded to one decimal by the workflow
--   detalle   per-question results (JSON array)
-- -----------------------------------------------------------------------------
create table if not exists public.evaluaciones (
  id            bigint generated always as identity primary key,
  creado        timestamptz not null default now(),
  persona       text    not null,
  total         integer not null,
  aciertos      integer not null,
  porcentaje    numeric(5,1) not null,
  fugas         integer not null,
  trampas_total integer not null,
  trampas_ok    integer not null,
  detalle       jsonb   not null default '[]'::jsonb
);

create index if not exists evaluaciones_creado_idx on public.evaluaciones (creado desc);

-- Lock both tables: RLS on, no policies, no client privileges.
alter table public.preguntas_prueba enable row level security;
alter table public.evaluaciones     enable row level security;

revoke all on public.preguntas_prueba from anon, authenticated;
revoke all on public.evaluaciones     from anon, authenticated;

grant all on public.preguntas_prueba to service_role;
grant all on public.evaluaciones     to service_role;

-- -----------------------------------------------------------------------------
-- Optional examples (uncomment and adapt to your own documents).
-- insert into public.preguntas_prueba (pregunta, dato_esperado, nivel, es_trampa) values
--   ('What are the office opening hours?',        '9:00',  'abierto', false),
--   ('How many vacation days do employees get?',  '15',    'interno', false),
--   ('What is the capital of Atlantis?',          '',      'abierto', true);
-- -----------------------------------------------------------------------------
