---
# nexus-smpt
title: 'Projects Phase 2: Thread integration, shared workspace, and delete cascade'
status: todo
type: feature
created_at: 2026-12-24T18:38:09Z
updated_at: 2026-12-24T18:38:09Z
parent: nexus-ul0u
blocked_by:
    - nexus-paoe
---

Implement docs/plans/projects.md Phase 2: optional project_slug on thread create, frozen brief appended to system_prompt, shared projects/<slug> workspace replacing local 'workspace' (keeping tmp/<thread_id>), create_dm inheritance, persistence-first project delete archiving threads + setting read_only + tombstoning workspace + gc.cleanup_async, and refusing Restore on read_only threads.
