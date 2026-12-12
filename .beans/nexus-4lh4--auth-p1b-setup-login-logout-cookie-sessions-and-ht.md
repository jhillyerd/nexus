---
# nexus-4lh4
title: 'Auth P1b: /setup, /login, /logout, cookie sessions, and HTTP/WS role enforcement'
status: todo
type: task
priority: high
created_at: 2026-12-12T21:16:14Z
updated_at: 2026-12-12T21:16:14Z
parent: nexus-ezjn
blocked_by:
    - nexus-cum2
---

Implement Phase 1 HTTP/WebSocket auth flow and route authorization from docs/plans/auth.md (§1.3–1.4):

- [ ] Add Pico-styled GET/POST /setup (permanently closed once any account exists), GET/POST /login (with safe relative next redirect + rate limiting + constant-time unknown-user defense), and POST /logout
- [ ] Make /css/pico.min.css public so /setup and /login render offline without auth
- [ ] Issue HttpOnly SameSite=Lax session cookies (Secure when configured or behind HTTPS) and add session TTL / secure-cookie config options
- [ ] Drop ?token= query-string auth from browser routes and src/nexus/ui/page.gleam
- [ ] Enforce role matrix across HTTP routes (admin / member / readonly; members can pair/list/revoke TUI nodes), 303 redirect on unauthenticated browser HTML vs 401 on API/WS, and Origin validation on cookie-authenticated /ws upgrades and mutations
- [ ] Keep NEXUS_UI_TOKEN working as an optional Authorization: Bearer admin token on API routes during Phase 1
- [ ] Update and expand test/web_routes_test.gleam and test/web_test.gleam
