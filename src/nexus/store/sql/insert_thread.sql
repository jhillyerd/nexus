-- A new thread row + its frozen toolset manifest in ONE statement
-- (plugin-api plan Phase 2): the manifest rows ride a CTE off the
-- inserted thread's id, so a half-thread (row without manifest) can
-- never exist. Created/last_active from the registry's epoch seconds;
-- message_count is the transcript length (1 = system prompt).
-- provider_id is frozen at creation with the model (contract rule 2).
-- The manifest arrives as ONE json array param ($12) — a transport
-- encoding only; the stored columns stay TEXT (jsonb normalizes, which
-- would break the byte-identical hydration contract). Entries:
-- [{"seq":N,"name":"<qualified>","description":"...","schema_json":...|"null"}]
-- in envelope order; schema_json null = a plain in-process name.
-- bot_id is provenance only (bots plan P1): the '' sentinel inserts
-- NULL (see insert_bot.sql). workspace_root (environments plan Phase 1)
-- is the RESOLVED root frozen at creation for env-carrying threads; the
-- '' sentinel inserts NULL (the same nullif pattern as bot_id).
-- parent_thread_id (bot-channels plan, #123) links a DM channel to its
-- parent thread; the '' sentinel inserts NULL (ordinary threads). The
-- FK + the partial unique index thread_channel enforce the identity.
-- tags_manual is '{}' literally and tags_source is left to its column
-- default 'auto' (utility-tags plan §3.5): a new thread has no tags and
-- an open auto path.
-- workspace_id ($17), tmp_workspace_id ($18), workspace_rel_path ($19),
-- and tmp_rel_path ($20) persist the thread's managed workspace rows
-- atomically with the thread row ('' sentinels insert NULL / skip workspace
-- rows).
-- context_window ($21) freezes the thread's optional token budget (>= 4096;
-- 0 sentinel inserts NULL). last_context_tokens ($22) seeds any known token
-- count (>= 0; -1 sentinel inserts NULL).
-- workspace_net ($23) and workspace_domains ($24) freeze the bot's workspace
-- egress policy onto the thread at creation.
-- project_slug ($25) freezes optional project membership onto the thread at
-- creation ('' sentinel inserts NULL); read_only defaults to false.
-- When $25 is non-empty, `live_project` takes a `FOR SHARE` row lock on the
-- non-deleted project row to serialize with `delete_project` (`FOR NO KEY
-- UPDATE`), preventing a racing insert from landing an unarchived writable
-- thread after soft-deletion. Returning `new_thread.id` lets `persist.gleam`
-- surface a 0-row result as an explicit error.
with live_project as (
  select slug
  from project
  where slug = nullif($25, '')
    and deleted_at is null
  for share
),
new_thread as (
  insert into thread (id, provider_id, title, title_source, model, system_prompt, pinned, tags, tags_manual, created_at, last_active_at, message_count, bot_id, workspace_root, parent_thread_id, workspace_id, tmp_workspace_id, context_window, last_context_tokens, workspace_net, workspace_domains, project_slug)
  select $1, $2, $3, $4, $5, $6, $7, $8, '{}', to_timestamp($9), to_timestamp($9), $10, nullif($11, ''), nullif($13, ''), nullif($16, ''), nullif($17, ''), nullif($18, ''), nullif($21::int, 0), nullif($22::int, -1), $23, $24::text[], nullif($25, '')
  where $25 = ''
     or exists (select 1 from live_project)
  returning id
),
ws_main as (
  insert into workspace (id, kind, root, rel_path, thread_id, bot_id, created_at)
  select $17, 'thread', $13, $19, new_thread.id, null, to_timestamp($9)
  from new_thread
  where $17 <> ''
    and $13 <> ''
    and $19 <> ''
    -- Linking to an existing live bot workspace (unscoped threads) or matching
    -- live project workspace (project threads) skips inserting a new 'thread'
    -- row while keeping workspace_pkey strict for duplicate thread workspaces,
    -- cross-project mismatches, or tombstoned rows.
    and not exists (
      select 1 from workspace w
      where w.id = $17
        and w.deleted_at is null
        and (
          (w.kind = 'bot' and nullif($25, '') is null)
          or (w.kind = 'project' and w.project_slug = nullif($25, ''))
        )
    )
),
ws_tmp as (
  insert into workspace (id, kind, root, rel_path, thread_id, bot_id, created_at)
  select $18, 'tmp', $13, $20, new_thread.id, null, to_timestamp($9)
  from new_thread
  where $18 <> '' and $13 <> '' and $20 <> ''
),
manifest as (
  insert into thread_toolset (thread_id, seq, name, description, schema_json)
  select
    new_thread.id,
    e.seq,
    e.name,
    e.description,
    e.schema_json
  from new_thread,
       json_to_recordset($12::json)
         as e(seq int, name text, description text, schema_json text)
),
-- Skills Phase 1 (`docs/plans/skills.md`): frozen per-thread skill bindings,
-- persisted atomically with the thread row and toolset manifest. Entries:
-- [{"name":"...","source":"db"|"builtin"|"disk","skill_id":"sk1"|null}]
skills as (
  insert into thread_skill (thread_id, name, source, skill_id)
  select
    new_thread.id,
    s.name,
    s.source,
    s.skill_id
  from new_thread,
       json_to_recordset($26::json)
         as s(name text, source text, skill_id text)
),
-- Environments plan Phase 1: the creation-time roster row, persisted
-- in the SAME statement so the write-behind watermark (seeded from
-- message_count, which counts it) matches the stored rows from the
-- first insert — the row is seq 0 under the watermark's
-- transcript-index-to-seq mapping (system prompt rides the column,
-- never a row). ''-sentinel content = no roster row.
roster as (
  insert into thread_message (thread_id, seq, role, content, reasoning, created_at, author, hop_depth)
  select new_thread.id, 0, 'user', $14, NULL, to_timestamp(nullif($15, 0::bigint)), 'system', 0
  from new_thread
  where $14 <> ''
  on conflict (thread_id, seq) do nothing
)
select id from new_thread
