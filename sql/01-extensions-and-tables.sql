-- =============================================================================
-- 01-extensions-and-tables.sql
-- Secure RAG Pipeline: extension, core tables and indexes.
--
-- Run order: 01 -> 02 -> 03 -> 04 (SQL Editor of your Supabase project).
-- Idempotent: safe to run more than once. It never drops data.
--
-- What the n8n workflows need from this file:
--   trozos   ("chunks")  written by workflow 01 (insert), 03 (patch/delete),
--                         05 (delete); read through the RPCs in 02.
--   perfiles ("profiles") maps an authenticated user to the access levels
--                         they are allowed to read. Written only by an admin
--                         (service role / SQL editor), never by the client.
--
-- Naming note: table and column names are in Spanish because the workflows
-- send exactly these names over the REST API. Do not rename them without
-- editing the workflows.
-- =============================================================================

-- pgvector (vector similarity). On Supabase it lives in the "extensions" schema.
create extension if not exists vector with schema extensions;

-- -----------------------------------------------------------------------------
-- trozos: one row per text chunk of a document.
--   archivo   document name exactly as in Drive (workflows treat it as the key)
--   pagina    page number, currently always NULL (reserved for PDF pages)
--   seccion   nearest markdown heading, '' when the chunk has none
--   texto     chunk text (section title + body, ~800 characters)
--   acceso    access levels allowed to read this chunk (derived from the Drive
--             subfolder name, e.g. {abierto} or {interno}). Never empty.
--   embedding 768 dimensions = Ollama model "embeddinggemma". If you change the
--             embedding model, change this dimension AND DIM in workflow 01.
--   fts       generated full-text vector used by the hybrid search (02).
-- -----------------------------------------------------------------------------
create table if not exists public.trozos (
  id         bigint generated always as identity primary key,
  archivo    text not null,
  pagina     integer,
  seccion    text not null default '',
  texto      text not null,
  acceso     text[] not null,
  embedding  vector(768) not null,
  creado     timestamptz not null default now(),
  fts        tsvector generated always as (
               to_tsvector('simple', coalesce(seccion, '') || ' ' || coalesce(texto, ''))
             ) stored,
  constraint trozos_archivo_no_vacio check (length(btrim(archivo)) > 0),
  constraint trozos_texto_no_vacio   check (length(btrim(texto)) > 0),
  constraint trozos_acceso_no_vacio  check (cardinality(acceso) > 0)
);

comment on table  public.trozos is 'Document chunks with embedding and access levels. Read only through RPCs / RLS; written only with the service role.';
comment on column public.trozos.acceso is 'Access levels (lowercase slugs) allowed to read the chunk. The public level is "abierto".';

-- Indexes
create index if not exists trozos_archivo_idx    on public.trozos (archivo);
create index if not exists trozos_acceso_gin_idx on public.trozos using gin (acceso);
create index if not exists trozos_fts_gin_idx    on public.trozos using gin (fts);
-- Approximate nearest neighbour search (cosine distance).
create index if not exists trozos_embedding_hnsw_idx
  on public.trozos using hnsw (embedding vector_cosine_ops);

-- -----------------------------------------------------------------------------
-- perfiles: which restricted levels each user may read, on top of "abierto".
--   niveles   lowercase slugs, e.g. {interno} or {interno,directivo}.
--             Empty array = the user only sees public ("abierto") chunks.
-- Only the service role or the SQL editor may write here. Clients get no
-- INSERT/UPDATE/DELETE (see 03), so a user can never grant themselves a level.
-- -----------------------------------------------------------------------------
create table if not exists public.perfiles (
  id      uuid primary key references auth.users (id) on delete cascade,
  email   text,
  niveles text[] not null default '{}',
  creado  timestamptz not null default now()
);

comment on table public.perfiles is 'Maps auth.users to the restricted access levels they may read. Admin-written only.';
