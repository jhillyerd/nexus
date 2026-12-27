# Context Compaction

Compaction summarizes older messages in a long thread into a compact checkpoint while keeping the full history in Postgres and preserving recent turns verbatim.

## How It Works

- Nexus tracks token usage per thread against its frozen `context_window` (set on the bot or via `NEXUS_DEFAULT_CONTEXT_WINDOW`).
- **KV-cache piggybacking:** compaction runs right after a turn commits (after `NEXUS_COMPACTION_DELAY_MS`, default `1500` ms) while the prompt prefix is still warm in the LLM's KV cache.
- **Cut point & tail:** keeps the most recent `NEXUS_COMPACTION_KEEP_TAIL_PCT`% (default `20`%, clamped `2000..16000` tokens; `4000` tokens when `context_window` is unset) verbatim, summarizes everything before the cut point, and inserts an inline checkpoint divider in the UI.
- **Summary budget:** `NEXUS_COMPACTION_MAX_TOKENS` (default `4096`, further capped to `max(512, context_window / 4)`).

## Three Ways Compaction Triggers

1. **Post-turn auto-compaction:** when `NEXUS_COMPACTION_ENABLED=true` (default) and the thread has a `context_window`, triggers once usage reaches `min(context_window × NEXUS_COMPACTION_THRESHOLD_PCT / 100, context_window − reserve)` (default threshold `80`%). If a new user send arrives during the debounce or while compacting, compaction yields to the user turn.
2. **Manual compaction:** send `/compact` in the composer or click **Compact context** in the thread's info pane (works even when auto-compaction is disabled or `context_window` is unset; refused on archived threads).
3. **Overflow recovery:** if a provider rejects a request for exceeding context length, nexus can recover via compaction even when auto-compaction is disabled.

## Notes

- Setting `NEXUS_COMPACTION_ENABLED=` (blank) **disables** auto-compaction; it does not fall back to `true`.
- Threads without a `context_window` still report token usage, but never auto-compact.
