# Secure RAG Pipeline (n8n, Google Drive, Supabase)

Five n8n workflows that implement a **permission-aware retrieval-augmented Q&A** over documents stored in Google Drive. Chunks and embeddings live in Supabase (pgvector). Each answer is built only from chunks the asker is allowed to read, and it cites its sources. Embeddings and generation can run locally with Ollama, so document text does not have to leave your machine.

## Architecture

```
Google Drive                         n8n                              Supabase (Postgres + pgvector)
 parent folder                                                      
  |- abierto/  (public level)   01 load      extract, clean, chunk,    trozos (text, acceso[], embedding)
  |- interno/  (restricted)  -----------------> embed (Ollama) ------> perfiles (user -> levels)
  '- ...                        03 sync       diff Drive vs DB         RLS + RPC permission filter
                                05 delete     remove one document
 asker (anon or logged in) --> 02 ask         embed question --> RPC buscar_trozos_mixta (filters by auth.uid())
                                              --> prompt with delimited, untrusted chunks --> LLM (Ollama)
                                              --> citation + number check --> answer + sources
                                04 evaluate   test questions as a test user, detects permission leaks
```

| File | Role |
|---|---|
| `workflows/01-load-drive-documents.json` | Reads the Drive folder, extracts text (Google Docs, text PDFs, .md, .txt), chunks, embeds, stores. Replaces a document by name on re-run. |
| `workflows/02-ask-with-permissions.json` | Answers a question using only the chunks the caller may read; returns the sources. |
| `workflows/03-sync-drive-supabase.json` | Compares Drive with the database (level changes, orphans, duplicates, new files); dry run by default. |
| `workflows/04-evaluate-rag.json` | Runs a question set as a test user, scores retrieval, stores the run, optional Telegram alert. |
| `workflows/05-delete-document.json` | Deletes all chunks of one document by exact name. |
| `sql/` | Everything the database needs. See `sql/README.md`. |

Node names and runtime messages inside the workflows are in Spanish; the sticky notes and this documentation are in English.

## Prerequisites

- n8n (self-hosted or cloud) with credentials for Google Drive (OAuth2) and generic Header Auth.
- A Supabase project.
- Ollama reachable from n8n with the models `embeddinggemma` (768 dimensions) and `llama3.2:3b` pulled. Both are plain HTTP nodes and can be pointed at another embeddings/chat API (keep the vector size consistent).
- Optional: a Telegram bot for the evaluation alert.

## Setup

1. **Database.** In the Supabase SQL Editor run `sql/01` to `sql/04` in order (details and tests in `sql/README.md`).
2. **Drive layout.** One parent folder with one subfolder per access level, for example `Abierto` and `Interno`. The lowercased subfolder name is the level; `abierto` is the public level. File names must be unique across subfolders.
3. **Keys.** From Supabase > Project Settings > API keys copy the **anon/publishable** key and the **service role/secret** key.
4. **n8n credentials.** Create:
   - Google Drive OAuth2.
   - Header Auth `Supabase service` (name `apikey`, value = service role key). Used by workflows 01, 03, 05 and by the data-reading/writing nodes of 04.
   - Header Auth `Supabase anon` (name `apikey`, value = anon key). Used by `Login` and the search nodes of 02 and 04.
   - Telegram (optional).
5. **Import** the five JSON files. Select your credentials in every node that has a note about credentials (they ship as `YOUR_CREDENTIAL`).
6. **Replace the placeholders in each workflow's `Config` node.** Every workflow stops at `Revisar Config` with a clear message if one is left unset.

   | Placeholder | Replace with |
   |---|---|
   | `YOUR_SUPABASE_PROJECT` | your project reference (`https://<ref>.supabase.co`) |
   | `YOUR_DRIVE_FOLDER_ID` | ID of the parent Drive folder |
   | `YOUR_EMAIL` / `CHANGE_ME` | email and password of a **test** user, only for local manual runs of workflows 02 (`usarLogin=true`) and 04. Type them in your local n8n at run time; never save, commit or export a workflow containing them |
   | `YOUR_FILE_NAME.md` | exact document name (workflow 05) |
   | `YOUR_TELEGRAM_CHAT_ID` | chat ID (optional) |

   Keep `aplicar=no` and `forzar` empty until you have read the dry-run report of workflow 03. Do not export or share workflows that contain real values.
7. **Load** documents with workflow 01 (`minutos=0` loads everything).
8. **Give access.** Create users in Supabase Authentication and add their levels in `perfiles` (see `sql/README.md`).
9. **Test.** Run workflow 02 with `usarLogin=false` (visitor: only public documents), then as a test user. Add rows to `preguntas_prueba` and run workflow 04; the expected number of leaks is 0.

## Security model

- **Permissions are enforced in the database, not in n8n.** The caller's levels are `abierto` plus `perfiles.niveles` for `auth.uid()`, read from the verified JWT. A request with only the anon key sees only public chunks. The caller cannot send or choose a role.
- **Two independent barriers.** The search RPCs filter by level, and RLS on `trozos` applies the same rule. RPCs run as the caller (`security invoker`), so a mistake in one layer does not bypass the other.
- **Deny by default.** RLS is enabled on every table. Clients have no INSERT/UPDATE/DELETE anywhere; `perfiles` is admin-written (a user cannot grant themselves a level); the evaluation tables and `archivos_en_base_con_acceso` are service-role only.
- **Service role key** lives only in n8n credentials, never in a browser or client app. It bypasses RLS by design.
- **Untrusted documents.** Retrieved chunks go to the model inside `<documentos>` delimiters, forged delimiter tags are neutralised, and the system prompt tells the model to ignore any instruction found in them and not to reveal other content. After generation, citations must point to delivered chunks and every number in the answer must appear in them (`modoCita`: `bloquear` by default, or `marcar` / `apagado`). Suspicious chunks (for example "ignore previous instructions") are reported in `alertaInyeccion`.
- **Safe deletes.** Every DELETE/PATCH uses an explicit PostgREST operator (`eq.` or `in.(...)`), refuses empty filters, and escapes quotes in names. Workflow 03 does not apply anything unless `aplicar=si`, and it stops on an empty Drive result, on a parent folder without level subfolders, or on a mass change (`forzar=si` overrides these on purpose). It reads the Supabase inventory in pages of 200 with a keyset cursor (`archivo=gt.<last name>`, so rows removed or added during the read cannot shift the pages; it is not a snapshot, and a document added mid-run under an earlier name is simply picked up by the next run; keep the project's API max rows at 200 or more; the default is 1000) and always inventories ALL Drive files, so a partial listing never turns existing documents into orphans.

### What is NOT protected

- **Prompt injection is mitigated, not solved.** A small local model can still be steered by crafted text. Do not put untrusted authors' documents in a level that others can query, and do not give the model tools.
- **Answers are checked for citations and numbers, not for truth.**
- **Within a level, everyone sees everything.** Levels are coarse labels from folder names; there is no per-document or per-user ACL, and Drive sharing permissions are not mirrored. Whoever can write in a Drive subfolder decides which level a file gets.
- **Data at rest.** Chunk text and embeddings are stored in clear in Supabase. If you use a hosted LLM instead of local Ollama, retrieved text leaves your machine.
- **No rate limiting, audit log or abuse detection.** Questions are capped at 500 characters, nothing more.
- **Test login is for manual runs only.** Workflow 02 refuses any trigger other than the manual one unless the request carries the requester's own Supabase JWT (`Authorization: Bearer <jwt>`); the shared test user is never used for webhooks or chats. The test password is a Config value (not an n8n credential): use a throwaway low-privilege user and do not save or export the workflow with it.
- **Workflow 03 matches by file name, not Drive ID.** If a different file takes over a name, its old text could inherit the new file's level. A level change is applied in place only when it narrows access (a public document moving to a restricted level) or when `permitirAmpliarAcceso=si`; any other change deletes that document's chunks (listed in `retenidos`) and it must be re-loaded with workflow 01. A file with no level folder, or gone from Drive, is deleted from the index too. Using Drive file IDs would remove the residual same-name risk and is not implemented.
- Embeddings of public chunks are readable by anyone with the anon key (the rows are public by definition).

## Limitations

- Supported inputs: Google Docs, PDFs with a text layer, `.md`, `.txt`. No OCR, no Sheets.
- Re-loading a document is delete-then-insert and not atomic: if the run fails in between, the document is missing until you run workflow 01 again. The insert is not retried automatically, because a retry after a lost response could store the same chunks twice.
- Chunking is simple (about 800 characters, split by markdown headings).
- File names must be unique across subfolders (workflow 01 stops on duplicates).
- Approximate (HNSW) search with a permission filter can return fewer than `K` results for users with little visible content.
- Workflow 04 evaluates vector retrieval (`buscar_trozos`), not the hybrid search used by workflow 02, and does not grade the generated text.
- Prompts, the refusal sentence (`No lo sé, eso no está en mis documentos.`) and runtime error messages are in Spanish. Translate them together: the citation check matches that sentence.

MIT licensed. Shared as-is.

---

# Secure RAG Pipeline (ES)

Cinco flujos de n8n que cargan documentos de Google Drive a Supabase (pgvector), responden preguntas **según los permisos de quien pregunta** y **citando las fuentes**, sincronizan con Drive, evalúan y borran. Puede correr 100 % local con Ollama.

Pasos mínimos: (1) ejecuta `sql/01` a `sql/04` en el SQL Editor de Supabase (ver `sql/README.md`); (2) crea en Drive una carpeta madre con una subcarpeta por nivel de acceso (`Abierto`, `Interno`...); (3) crea las credenciales en n8n (Drive, Header Auth con la clave service role y otra con la clave anon); (4) importa los flujos y reemplaza los `YOUR_*` / `CHANGE_ME` del nodo `Config` (cada flujo se detiene con un mensaje claro si falta alguno); (5) carga con el flujo 01, asigna niveles a los usuarios en la tabla `perfiles` y prueba con el flujo 02 y el flujo 04.

Seguridad: los permisos se aplican en la base de datos (RPC + RLS) a partir del JWT; un visitante sin login solo ve lo público. Los fragmentos recuperados se tratan como datos no confiables, pero la inyección de instrucciones se mitiga, no se elimina. Los niveles son etiquetas gruesas por carpeta y no replican los permisos de Drive. Los textos y mensajes de ejecución de los flujos están en español.
