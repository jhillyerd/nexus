---
# nexus-4lh4
title: 'Auth P1b: /setup, /login, /logout, cookie sessions, and HTTP/WS role enforcement'
status: completed
type: task
priority: high
created_at: 2026-12-12T21:16:14Z
updated_at: 2026-12-12T22:02:12Z
parent: nexus-ezjn
blocked_by:
    - nexus-cum2
---

Implement Phase 1 HTTP/WebSocket auth flow and route authorization from docs/plans/auth.md (§1.3–1.4):

- [x] Add Pico-styled GET/POST /setup (permanently closed once any account exists), GET/POST /login (with safe relative next redirect + rate limiting + constant-time unknown-user defense), and POST /logout
- [x] Make /css/pico.min.css public so /setup and /login render offline without auth
- [x] Issue HttpOnly SameSite=Lax session cookies (Secure when configured or behind HTTPS) and add session TTL / secure-cookie config options
- [x] Drop ?token= query-string auth from browser routes and src/nexus/ui/page.gleam
- [x] Enforce role matrix across HTTP routes (admin / member / readonly; members can pair/list/revoke TUI nodes), 303 redirect on unauthenticated browser HTML vs 401 on API/WS, and Origin validation on cookie-authenticated /ws upgrades and mutations
- [x] Keep NEXUS_UI_TOKEN working as an optional Authorization: Bearer admin token on API routes during Phase 1
- [x] Update and expand test/web_routes_test.gleam and test/web_test.gleam

## Summary of Changes

- Added `src/nexus/auth/rate_limit.gleam` (sliding-window login rate limiter + actor) and `src/nexus/ui/auth_page.gleam` (offline Pico-styled `/setup` and `/login` HTML pages).
- Added `NEXUS_SESSION_TTL_DAYS`, `NEXUS_SECURE_COOKIES`, and `NEXUS_PUBLIC_URL` to `src/nexus/config.gleam`, and added expired-session pruning to `persist.boot_sweeps`.
- Removed `?token=` query-string auth from `src/nexus/web.gleam` and `src/nexus/ui/page.gleam`, and made `/css/pico.min.css` public.
- Implemented `GET|POST /setup`, `GET|POST /login`, `POST /logout`, `HttpOnly SameSite=Lax` cookie sessions, `303` browser redirects vs `401` API/WS responses, `Origin` validation on cookie-authenticated `/ws` upgrades and mutations, and `admin`/`member`/`readonly` route authorization while keeping `NEXUS_UI_TOKEN` as an optional `Authorization: Bearer` admin credential.
- Updated and expanded tests in `test/auth_test.gleam`, `test/web_test.gleam`, `test/web_routes_test.gleam`, and `test/config_test.gleam` (1352 passed, 0 failures).
