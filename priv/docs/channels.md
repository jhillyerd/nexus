# Inter-Bot Channels

Bots can delegate work to other bots over dedicated child DM threads called **channels**.

## Tools

- **`list_bots`** — lists bots currently eligible to receive messages (`allow_inbound = true`) along with their descriptions.
- **`bot_message`** — sends a message to a target bot by name or ID and returns its reply as a tool result in the caller's turn.

Both tools are included in the default bot toolset (unless the bot specifies an explicit toolset without them or is chat-only).

## Channel Identity & Isolation

- Each `(parent_thread_id, target_bot_id)` pair maps to **one** dedicated child DM thread.
- Parallel parent threads get separate channels to the same target bot — they do not share transcripts or block each other.
- Channels are second-class threads: they do not appear in the main sidebar (inspect them from the parent thread's info pane) and do not run utility title/tag generation (their title is the target bot's name).
- If the parent thread belongs to a **project**, child channels spawned from it inherit the project's shared workspace (`projects/<slug>`).

## Guardrails & Lifecycle

- **Opt-in inbound:** a bot only accepts `bot_message` when `allow_inbound` is enabled.
- **Hop limit:** `NEXUS_MAX_BOT_HOPS` (default `4`) caps nested delegation chains (`A → B → C → ...`) to prevent loops.
- **Archive cascade:** archiving a parent thread recursively archives all descendant channels in Postgres (without killing in-flight turns). Both archived senders and archived targets refuse new `bot_message` deliveries. Restoring the parent restores its channels.
- **Delete cascade:** deleting a parent thread stops and deletes the entire descendant channel subtree.
