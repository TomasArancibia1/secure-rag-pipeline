# SQL for Supabase

> Run 01 to 04 in one sitting: the tables created by 01 only become protected once 03 enables row level security.

Four idempotent scripts (safe to re-run, they never drop data). Run them in the Supabase **SQL Editor**, in this order:

| # | File | What it creates |
|---|---|---|
| 1 | `01-extensions-and-tables.sql` | `vector` extension, tables `trozos` (chunks + embedding `vector(768)` + `acceso text[]`) and `perfiles` (user -> access levels), indexes (HNSW, GIN) |
| 2 | `02-search-functions.sql` | RPCs `buscar_trozos`, `buscar_trozos_mixta` (permission-filtered search), `archivos_en_base_con_acceso` (service role only), helper `niveles_visibles()` |
| 3 | `03-rls-policies.sql` | RLS on every table, deny by default, read policies, no client writes |
| 4 | `04-eval-tables.sql` | `preguntas_prueba`, `evaluaciones` (used by workflow 04), locked to the service role |

Table and column names are Spanish because the workflows send exactly those names through the REST API. Do not rename them without editing the workflows.

## Permission model in one paragraph

Access levels are plain lowercase text labels. Workflow 01 derives a chunk's level from its Drive subfolder name (`Interno` becomes `interno`); `abierto` is the public level. A caller's levels are computed **inside the database**: `abierto` plus whatever `perfiles.niveles` holds for `auth.uid()`. A request with only the anon key has no `auth.uid()`, so it only sees `abierto`. The same filter is applied twice: in the RPCs and by the RLS policy on `trozos`. Only the service role (n8n write nodes) can insert, update or delete, and only an admin can write `perfiles`.

## Test permission isolation with two users

1. Run scripts 01 to 04.
2. In **Authentication > Users** create two test users: `user-a@example.com` and `user-b@example.com` (use throwaway passwords). Copy their UUIDs.
3. Give user A one restricted level. User B gets no profile at all:

```sql
insert into public.perfiles (id, email, niveles)
values ('<USER_A_UUID>', 'user-a@example.com', '{interno}')
on conflict (id) do update set niveles = excluded.niveles;
```

4. Insert two sample chunks (one public, one restricted) with a dummy embedding:

```sql
insert into public.trozos (archivo, seccion, texto, acceso, embedding) values
  ('public-note.md',   'Opening hours', 'Opening hours: 9:00 to 18:00.',       '{abierto}', array_fill(0.1::real, array[768])::vector),
  ('internal-note.md', 'Vacation',      'Employees get 15 vacation days.',     '{interno}', array_fill(0.1::real, array[768])::vector);
```

5. Simulate each caller inside a transaction (the SQL editor runs as an admin, so we switch role and claims by hand). Expected rows are in the comments:

```sql
-- Visitor (anon key only): expect only public-note.md
begin;
set local role anon;
select set_config('request.jwt.claims', '{"role":"anon"}', true);
select archivo from public.buscar_trozos_mixta(array_fill(0.1::real, array[768])::vector::text, 'vacation days', 5);
rollback;

-- User A (level interno): expect public-note.md AND internal-note.md
begin;
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"<USER_A_UUID>","role":"authenticated"}', true);
select archivo from public.buscar_trozos_mixta(array_fill(0.1::real, array[768])::vector::text, 'vacation days', 5);
rollback;

-- User B (no profile): expect only public-note.md
begin;
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"<USER_B_UUID>","role":"authenticated"}', true);
select archivo from public.buscar_trozos(array_fill(0.1::real, array[768])::vector::text, 5, '', '');
rollback;
```

6. Optionally repeat from outside the database with the real REST API (replace the placeholders):

```bash
curl -s "https://YOUR_SUPABASE_PROJECT.supabase.co/rest/v1/rpc/buscar_trozos" \
  -H "apikey: <ANON_KEY>" -H "Content-Type: application/json" \
  -d '{"consulta":"[0.1,0.1,...768 numbers...]","cuantos":5,"filtro_documento":"","filtro_seccion":""}'
```
Add `-H "Authorization: Bearer <USER_A_ACCESS_TOKEN>"` to call it as user A.

## Minimal verification queries

```sql
-- 1. RLS is enabled on every table (expect relrowsecurity = true on all four rows)
select relname, relrowsecurity
from pg_class
where relnamespace = 'public'::regnamespace
  and relname in ('trozos','perfiles','preguntas_prueba','evaluaciones');

-- 2. Policies present (expect trozos_select_visibles and perfiles_select_propio only)
select tablename, policyname, cmd, roles from pg_policies where schemaname = 'public' order by 1, 2;

-- 3. Function privileges (expect anon = false and authenticated = false on the inventory function)
select p.proname,
       has_function_privilege('anon', p.oid, 'execute')          as anon,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated,
       has_function_privilege('service_role', p.oid, 'execute')  as service_role
from pg_proc p
where p.pronamespace = 'public'::regnamespace
  and p.proname in ('buscar_trozos','buscar_trozos_mixta','archivos_en_base_con_acceso','niveles_visibles');

-- 4. Clients cannot write (expect an error: permission denied / row-level security)
begin;
set local role anon;
insert into public.trozos (archivo, texto, acceso, embedding)
values ('x.md', 'x', '{abierto}', array_fill(0.1::real, array[768])::vector);
rollback;

-- 5. A user cannot grant themselves a level (expect an error)
begin;
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"<USER_B_UUID>","role":"authenticated"}', true);
insert into public.perfiles (id, niveles) values ('<USER_B_UUID>', '{interno}');
rollback;
```

Also run **Advisors > Security** in the Supabase dashboard after installing.

## Clean up the test data

```sql
delete from public.trozos where archivo in ('public-note.md', 'internal-note.md');
delete from public.perfiles where email in ('user-a@example.com', 'user-b@example.com');
```

## Notes and limits

- **Embedding size.** `vector(768)` matches Ollama `embeddinggemma`. For another model change the size in `01`, in the `vector(768)` casts in `02`, and `DIM` in workflow 01. Re-embed all documents.
- **Approximate search and filtering.** The HNSW index is approximate and the permission filter is applied after the index scan, so a user with very few visible chunks can get fewer than `cuantos` results. For large corpora raise `hnsw.ef_search` or partition by level.
- **Levels are text conventions.** A typo in a folder name creates a new level that nobody holds, so those documents stay invisible (fail closed).
- **Keyword search** uses the `simple` text configuration (no stemming), so it works in any language but is plain.
- **Never use `user_metadata`** from the JWT for levels: users can edit it. Levels live in `perfiles`, which only an admin can write.
