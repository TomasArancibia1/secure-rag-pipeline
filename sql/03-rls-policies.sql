-- =============================================================================
-- 03-rls-policies.sql
-- Row Level Security: deny by default, explicit policies, service-role-only
-- write paths. Requires 01 and 02. Idempotent.
--
-- Roles in Supabase / PostgREST:
--   anon           request with only the anon/publishable key (visitor)
--   authenticated  request carrying a user JWT (logged-in user)
--   service_role   server-side key used by n8n for writes; BYPASSES RLS.
--                  Never put it in a browser or a public client.
--
-- Resulting matrix
--   table             anon              authenticated               service_role
--   trozos            SELECT visible    SELECT visible              all
--   perfiles          nothing           SELECT own row              all
--   preguntas_prueba  nothing           nothing                     all
--   evaluaciones      nothing           nothing                     all
--   ("visible" = acceso overlaps niveles_visibles(): public + own levels)
-- No client role has INSERT / UPDATE / DELETE anywhere.
-- =============================================================================

-- 1) RLS on every table. With RLS on and no policy, access is denied.
alter table public.trozos   enable row level security;
alter table public.perfiles enable row level security;

-- The evaluation tables are created in 04. If 04 already ran, lock them here too
-- (04 also enables RLS itself, so the order of 03/04 does not matter).
do $$
begin
  if to_regclass('public.preguntas_prueba') is not null then
    execute 'alter table public.preguntas_prueba enable row level security';
    execute 'revoke all on public.preguntas_prueba from anon, authenticated';
  end if;
  if to_regclass('public.evaluaciones') is not null then
    execute 'alter table public.evaluaciones enable row level security';
    execute 'revoke all on public.evaluaciones from anon, authenticated';
  end if;
end
$$;

-- 2) Table privileges: remove Supabase's permissive defaults, grant the minimum.
revoke all on public.trozos   from anon, authenticated;
revoke all on public.perfiles from anon, authenticated;

grant select on public.trozos   to anon, authenticated;   -- still filtered by RLS below
grant select on public.perfiles to authenticated;          -- own row only (policy below)

grant all on public.trozos   to service_role;
grant all on public.perfiles to service_role;

-- 3) Policies -----------------------------------------------------------------

-- trozos: a caller can read a chunk only if one of its access levels is among
-- the levels the caller holds. A visitor holds only "abierto".
-- (select ...) lets Postgres evaluate the function once per statement.
drop policy if exists trozos_select_visibles on public.trozos;
create policy trozos_select_visibles
  on public.trozos
  for select
  to anon, authenticated
  using (acceso && (select public.niveles_visibles()));

-- perfiles: a logged-in user may read ONLY their own profile.
-- There is deliberately no INSERT/UPDATE policy: users cannot grant themselves levels.
drop policy if exists perfiles_select_propio on public.perfiles;
create policy perfiles_select_propio
  on public.perfiles
  for select
  to authenticated
  using (id = (select auth.uid()));

-- No policy exists for INSERT, UPDATE or DELETE on any table for anon or
-- authenticated, so those operations are denied. Writes happen only with the
-- service role (workflows 01, 03, 05 and the evaluation insert in 04).
