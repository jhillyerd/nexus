---
# nexus-7aal
title: Deploy compose stack for try-nexus
status: completed
type: task
priority: normal
created_at: 2026-12-20T23:09:34Z
updated_at: 2026-12-20T23:09:34Z
---

One-command docker compose deployment for people wanting to try nexus, kept separate from the dev environment (dev compose singleton on 5433 untouched).

## Todo
- [x] Add docker-compose.deploy.yml (nexus-deploy project, internal db network, named volumes)
- [x] Add deploy/Dockerfile (nix build of the packaged server)
- [x] Add deploy/deploy.env.example + gitignore deploy.env
- [x] Add .dockerignore to trim the build context
- [x] Document in docs/deploy.md + README quickstart pointer
- [x] Verify: build, migrate, boot, /setup redirect

## Summary of Changes
- New docker-compose.deploy.yml: separate  compose project — Postgres (no host port, internal network) + server container, named volumes  / . Dev compose (project , nexus-db on 127.0.0.1:5433) is untouched.
- New deploy/Dockerfile: builds  inside nixos/nix (flakes enabled), flattens the output to /opt/nexus; NEXUS_MIGRATIONS_DIR points at the packaged migrations.
- New deploy/deploy.env.example (NEXUS_ENCRYPTION_KEY, NEXUS_PG_PASSWORD); deploy.env gitignored.
- New .dockerignore limiting the build context to package inputs (src/, priv/, sql/migrations/, test/, nix/, flake files).
- New docs/deploy.md (setup, upgrade, sandbox/proxy/secret notes) + README quickstart pointer.
- Verified end to end: image builds, container boots, migrations apply via , server answers with a /setup redirect on a fresh database.
