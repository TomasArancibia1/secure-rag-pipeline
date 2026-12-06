-- =============================================================================
-- 02-search-functions.sql
-- Permission-aware search functions (RPCs) used by the n8n workflows.
-- Requires 01-extensions-and-tables.sql. Idempotent.
--
-- PERMISSION MODEL
--   * Callers never send their role. The role is derived from the JWT that
--     PostgREST verified: auth.uid() -> perfiles.niveles.
--   * No JWT / anon key only  -> auth.uid() is NULL -> only {abierto} chunks.
--   * Logged-in user          -> {abierto} + the levels stored in perfiles.
--   * Search functions run as the CALLER (security invoker), so the RLS policy
--     in 03 is a second, independent barrier. The WHERE clauses below repeat
--     the filter on purpose (defense in depth).
--   * "parecido" is cosine similarity in [-1, 1] (1 = identical). Workflows
--     compare it with umbralRespuesta / umbralTrampa.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- niveles_visibles(): the access levels the current caller may read.
-- SECURITY DEFINER only so that it can read perfiles (which clients cannot
-- list). It exposes nothing but the caller's OWN levels.
-- The public level name "abierto" is defined here and in workflow 01/03.
-- -----------------------------------------------------------------------------
create or replace function public.niveles_visibles()
returns text[]
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select array['abierto']::text[]
         || coalesce(
              (select array_agg(lower(btrim(n)))
                 from public.perfiles p, unnest(p.niveles) n
                where p.id = auth.uid()
                  and length(btrim(n)) > 0),
              '{}'::text[]);
$$;

revoke all on function public.niveles_visibles() from public;
grant execute on function public.niveles_visibles() to anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- buscar_trozos: pure vector search (used by workflow 04, the evaluation).
--   consulta           embedding as JSON text, e.g. '[0.12,-0.03,...]' (768 numbers)
--   cuantos            how many chunks (clamped to 1..20)
--   filtro_documento   exact document name, '' = no filter
--   filtro_seccion     exact section title, '' = no filter
-- -----------------------------------------------------------------------------
drop function if exists public.buscar_trozos(text, integer, text, text);

create function public.buscar_trozos(
  consulta         text,
  cuantos          integer default 3,
  filtro_documento text    default '',
  filtro_seccion   text    default ''
)
returns table (
  id       bigint,
  archivo  text,
  pagina   integer,
  seccion  text,
  texto    text,
  parecido double precision
)
language plpgsql
stable
security invoker
set search_path = public, extensions, pg_temp
as $$
#variable_conflict use_column
declare
  q vector(768) := consulta::vector(768);
  n integer     := least(greatest(coalesce(cuantos, 3), 1), 20);
begin
  return query
  select t.id, t.archivo, t.pagina, t.seccion, t.texto,
         (1 - (t.embedding <=> q))::double precision as parecido
    from public.trozos t
   where t.acceso && public.niveles_visibles()
     and (coalesce(filtro_documento, '') = '' or t.archivo = filtro_documento)
     and (coalesce(filtro_seccion,   '') = '' or t.seccion = filtro_seccion)
   order by t.embedding <=> q
   limit n;
end;
$$;

-- -----------------------------------------------------------------------------
-- buscar_trozos_mixta: hybrid search (vector + keyword), used by workflow 02.
--   consulta        embedding as JSON text (768 numbers)
--   texto_pregunta  the question text (keyword side; truncated to 500 chars)
--   cuantos         how many chunks (clamped to 1..20)
-- Candidates = top vector hits UNION top keyword hits. Ranking score =
-- 0.7 * cosine similarity + 0.3 * normalised keyword rank. The returned
-- "parecido" stays the pure cosine similarity so thresholds keep their meaning.
-- Keyword search uses the 'simple' text configuration (no stemming, any language).
-- -----------------------------------------------------------------------------
drop function if exists public.buscar_trozos_mixta(text, text, integer);

create function public.buscar_trozos_mixta(
  consulta       text,
  texto_pregunta text,
  cuantos        integer default 3
)
returns table (
  id       bigint,
  archivo  text,
  pagina   integer,
  seccion  text,
  texto    text,
  parecido double precision,
  puntaje  double precision
)
language plpgsql
stable
security invoker
set search_path = public, extensions, pg_temp
as $$
#variable_conflict use_column
declare
  q     vector(768) := consulta::vector(768);
  n     integer     := least(greatest(coalesce(cuantos, 3), 1), 20);
  terms text;
  tsq   tsquery;
begin
  -- OR-query from the question's words (letters/digits only, so it is safe to cast).
  select string_agg(w, ' | ')
    into terms
    from (select distinct w
            from regexp_split_to_table(
                   lower(regexp_replace(left(coalesce(texto_pregunta, ''), 500),
                                        '[^[:alnum:]]+', ' ', 'g')),
                   '\s+') as w
           where length(w) > 2
           limit 32) s;

  if terms is not null then
    tsq := to_tsquery('simple', terms);
  end if;

  return query
  with vec as (
    select t.id
      from public.trozos t
     where t.acceso && public.niveles_visibles()
     order by t.embedding <=> q
     limit n * 4
  ),
  kw as (
    select t.id
      from public.trozos t
     where tsq is not null
       and t.fts @@ tsq
       and t.acceso && public.niveles_visibles()
     order by ts_rank_cd(t.fts, tsq) desc
     limit n * 4
  ),
  cand as (
    select v.id from vec v
    union
    select k.id from kw k
  ),
  scored as (
    select t.id, t.archivo, t.pagina, t.seccion, t.texto,
           (1 - (t.embedding <=> q))::double precision as sim,
           case when tsq is null then 0::double precision
                else ts_rank_cd(t.fts, tsq)::double precision end as kwr
      from cand c
      join public.trozos t on t.id = c.id
     where t.acceso && public.niveles_visibles()
  )
  select s.id, s.archivo, s.pagina, s.seccion, s.texto,
         s.sim as parecido,
         (0.7 * s.sim
          + 0.3 * coalesce(s.kwr / nullif(max(s.kwr) over (), 0), 0))::double precision as puntaje
    from scored s
   order by puntaje desc, s.id
   limit n;
end;
$$;

-- -----------------------------------------------------------------------------
-- archivos_en_base_con_acceso: inventory used by workflow 03 (sync).
-- Returns, per document: union of its access levels, how many distinct access
-- sets its chunks carry (variantes > 1 = inconsistent) and the chunk count.
-- SERVICE ROLE ONLY: it reveals every document name and level.
-- -----------------------------------------------------------------------------
drop function if exists public.archivos_en_base_con_acceso();

create function public.archivos_en_base_con_acceso()
returns table (
  archivo   text,
  acceso    text[],
  variantes integer,
  trozos    bigint
)
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with claves as (
    select t.archivo,
           (select string_agg(x, '+' order by x) from unnest(t.acceso) x) as clave
      from public.trozos t
  ),
  resumen as (
    select c.archivo,
           count(*)                  as trozos,
           count(distinct c.clave)   as variantes
      from claves c
     group by c.archivo
  ),
  niveles as (
    select t.archivo, array_agg(distinct a order by a) as acceso
      from public.trozos t, unnest(t.acceso) a
     group by t.archivo
  )
  select r.archivo, n.acceso, r.variantes::integer, r.trozos
    from resumen r
    join niveles n using (archivo)
   order by r.archivo;
$$;

-- Execute grants: search functions for anon + authenticated + service role;
-- the inventory function for the service role only.
revoke all on function public.buscar_trozos(text, integer, text, text)        from public;
revoke all on function public.buscar_trozos_mixta(text, text, integer)        from public;
revoke all on function public.archivos_en_base_con_acceso()                   from public, anon, authenticated;

grant execute on function public.buscar_trozos(text, integer, text, text)     to anon, authenticated, service_role;
grant execute on function public.buscar_trozos_mixta(text, text, integer)     to anon, authenticated, service_role;
grant execute on function public.archivos_en_base_con_acceso()                to service_role;
