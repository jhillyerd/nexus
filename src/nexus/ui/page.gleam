//// The M3 page shell: server-rendered HTML hosting the Lustre server
//// component. The page carries no client-side application code — just the
//// prebuilt Lustre client runtime, a `<lustre-server-component>` element
//// whose `route` points at the WebSocket transport, and four tiny static
//// scripts (see `indicator_js`, `thread_js`, `autoscroll_js`, and
//// `timestamps_js`).
////
//// The bearer token (when auth is on) is echoed into the route's query
//// string server-side, mirroring the M2 `?token=` convention: the token
//// never enters JavaScript. The same query string carries the
//// client-supplied last-selected thread back to the server (per-client
//// runtimes: `thread_js` persists it and re-supplies it on connect so a
//// reload re-opens the same thread). `thread_js` also mirrors the
//// selection into the address bar (`/threads/<id>`, served by the same
//// shell — see the router) via the history API, so a thread has a
//// shareable RESTful URL, and walks back/forward through the thread
//// history on `popstate` — see its doc comment.

import gleam/string

/// `route` attribute for the component element. Browser auth rides the
/// `HttpOnly` session cookie (docs/plans/completed/auth.md §1.4), never a URL token.
pub fn ws_route() -> String {
  "/ws"
}

/// `src` for the Lustre client runtime.
pub fn runtime_src() -> String {
  "/lustre/runtime.mjs"
}

/// `href` for the vendored Pico stylesheet. The stylesheet sits before the
/// inline `<style>` in the head: the client runtime adopts document
/// stylesheets in document order into the shadow root, so Pico is the
/// baseline and `css()` overrides it.
pub fn pico_href() -> String {
  "/css/pico.min.css"
}

pub fn html() -> String {
  string.concat([
    "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n"
      <> "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1, viewport-fit=cover\">\n"
      <> "<title>nexus</title>\n"
      <> "<link rel=\"stylesheet\" href=\""
      <> pico_href(),
    "\">\n<style>\n",
    css(),
    "</style>\n<script type=\"module\" src=\"",
    runtime_src(),
    "\"></script>\n"
      <> "</head>\n<body>\n"
      <> "<lustre-server-component route=\"",
    ws_route(),
    "\"></lustre-server-component>\n<script>\n",
    indicator_js(),
    "\n",
    thread_js(),
    "\n",
    autoscroll_js(),
    "\n",
    timestamps_js(),
    "\n",
    combobox_js(),
    "\n",
    settings_tabs_js(),
    "\n",
    pairing_js(),
    "\n",
    inline_focus_js(),
    "\n",
    dialog_js(),
    "\n",
    settings_editor_js(),
    "\n",
    shortcuts_js(),
    "\n",
    composer_placeholder_js(),
    "\n</script>\n</body>\n</html>\n",
  ])
}

/// The connection dot lives in the component's server-rendered view, but a
/// dropped backend can never deliver the "off" render — there is no socket
/// left to send it on, so the browser would keep the last green frame
/// forever (the M2 hand-written client set it red on stream error, and that
/// behaviour was lost in the Lustre migration). Only the browser knows its
/// own connection state, so this static script mirrors the client runtime's
/// own transport events — `lustre:close` / `lustre:connect` dispatched on the
/// host element — onto the `#status` dot inside its (open) shadow root, its
/// text twin `#status-label` (ui-polish F8: "connected"/"offline"), and
/// `#app[data-offline="true"]` (Wave 6 F11: reveals `#offline-banner` above
/// `#composer` and visually indicates sends are paused). Offline also
/// STANDS THE COMPOSER DOWN: `#send` is disabled (flagged
/// `data-offline-send` so a reconnect restores it only if the flag survived
/// the remount — a mid-stream button the server rendered disabled is left
/// alone) and the composer's `submit` is blocked at capture phase INSIDE
/// the shadow root — `submit` is not composed, so a document-level listener
/// can never observe the composer (OCR Wave 6); keyboard-Enter into `#input`
/// keeps its document-level guard (keydown IS composed). A reconnect
/// remounts the full server view, which resets all of it to truth. Also
/// delegates `[data-offline-reload]` clicks to `location.reload()`. The
/// script is static and token-free; auth still rides the query string.
fn indicator_js() -> String {
  "(function () {\n"
  <> "  'use strict';\n"
  <> "  var host = document.querySelector('lustre-server-component');\n"
  <> "  if (!host) return;\n"
  <> "  var setStatus = function (live) {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    var app = root && root.getElementById('app');\n"
  <> "    var dot = root && root.getElementById('status');\n"
  <> "    var label = root && root.getElementById('status-label');\n"
  <> "    var send = root && root.getElementById('send');\n"
  <> "    if (app) {\n"
  <> "      if (live) app.removeAttribute('data-offline');\n"
  <> "      else app.setAttribute('data-offline', 'true');\n"
  <> "    }\n"
  <> "    if (dot) {\n"
  <> "      dot.className = live ? 'dot live' : 'dot off';\n"
  <> "      dot.textContent = live ? '●' : '○';\n"
  <> "    }\n"
  <> "    if (label) {\n"
  <> "      label.textContent = live ? 'connected' : 'offline';\n"
  <> "    }\n"
  <> "    if (send) {\n"
  <> "      if (live) {\n"
  <> "        if (send.getAttribute('data-offline-send') === 'true') {\n"
  <> "          send.removeAttribute('data-offline-send');\n"
  <> "          send.disabled = false;\n"
  <> "        }\n"
  <> "      } else if (!send.disabled) {\n"
  <> "        send.disabled = true;\n"
  <> "        send.setAttribute('data-offline-send', 'true');\n"
  <> "      }\n"
  <> "    }\n"
  <> "    var settingsCtls = root ? root.querySelectorAll('#settings-page button, #settings-page input, #settings-page select, #settings-page textarea') : [];\n"
  <> "    for (var i = 0; i < settingsCtls.length; i++) {\n"
  <> "      var ctl = settingsCtls[i];\n"
  <> "      if (live) {\n"
  <> "        if (ctl.getAttribute('data-offline-disabled') === 'true') {\n"
  <> "          ctl.removeAttribute('data-offline-disabled');\n"
  <> "          ctl.disabled = false;\n"
  <> "        }\n"
  <> "      } else if (!ctl.disabled) {\n"
  <> "        ctl.disabled = true;\n"
  <> "        ctl.setAttribute('data-offline-disabled', 'true');\n"
  <> "      }\n"
  <> "    }\n"
  <> "  };\n"
  <> "  var isOffline = function () {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    var app = root && root.getElementById('app');\n"
  <> "    return !!(app && app.getAttribute('data-offline') === 'true');\n"
  <> "  };\n"
  <> "  document.addEventListener('click', function (e) {\n"
  <> "    var el = e.composedPath ? e.composedPath()[0] : e.target;\n"
  <> "    if (!el || !el.closest) return;\n"
  <> "    if (el.closest('[data-offline-reload]')) {\n"
  <> "      e.preventDefault();\n"
  <> "      location.reload();\n"
  <> "    }\n"
  <> "  });\n"
  <> "  document.addEventListener('keydown', function (e) {\n"
  <> "    if (!isOffline() || e.key !== 'Enter' || e.shiftKey || e.isComposing) return;\n"
  <> "    var el = e.composedPath ? e.composedPath()[0] : e.target;\n"
  <> "    if (el && el.id === 'input') {\n"
  <> "      e.preventDefault();\n"
  <> "      e.stopImmediatePropagation();\n"
  <> "    }\n"
  <> "  }, true);\n"
  <> "  // 'submit' is NOT composed — it never crosses the shadow boundary — so\n"
  <> "  // the guard must live INSIDE the root (the same convention as the\n"
  <> "  // keydown guards): a document-level listener can never observe the\n"
  <> "  // composer's submission, leaving button-activated and IME submits to\n"
  <> "  // slip through while offline (OCR Wave 6). Capture on the root also\n"
  <> "  // preempts lustre's own element-level bubble listener. The root is\n"
  <> "  // attached by the DEFERRED runtime, so reading host.shadowRoot at\n"
  <> "  // script time gets null — install on lustre:mount/lustre:connect\n"
  <> "  // (thread_js's attach convention), retrying immediately; addEventListener\n"
  <> "  // dedupes the same callback, so repeat calls stay single-guard (cubic).\n"
  <> "  var attachGuard = function () {\n"
  <> "    var shadow = host.shadowRoot;\n"
  <> "    if (!shadow || shadow.__nexusSubmitGuard) return;\n"
  <> "    shadow.__nexusSubmitGuard = true;\n"
  <> "    shadow.addEventListener('submit', function (e) {\n"
  <> "      if (!isOffline()) return;\n"
  <> "      var form = e.target;\n"
  <> "      if (\n"
  <> "        form &&\n"
  <> "        (form.id === 'composer' ||\n"
  <> "          (form.classList && form.classList.contains('provider-form')) ||\n"
  <> "          (form.closest && form.closest('#settings-page')))\n"
  <> "      ) {\n"
  <> "        e.preventDefault();\n"
  <> "        e.stopImmediatePropagation();\n"
  <> "      }\n"
  <> "    }, true);\n"
  <> "  };\n"
  <> "  host.addEventListener('lustre:mount', attachGuard);\n"
  <> "  host.addEventListener('lustre:connect', attachGuard);\n"
  <> "  attachGuard();\n"
  <> "  host.addEventListener('lustre:close', function () { setStatus(false); });\n"
  <> "  host.addEventListener('lustre:connect', function () { setStatus(true); });\n"
  <> "})();"
}

/// Per-client runtime break: each /ws connection owns its model, so a
/// reload must tell the fresh runtime which thread to re-open — and a
/// thread should have a shareable URL. This static script is the only
/// client-side keeper of that state. Storage is `sessionStorage` —
/// per-tab and reload-surviving, so one tab's selection never leaks into
/// another tab's restore (a brand-new tab falls back to the server's
/// auto-selection). Before the runtime module loads (it is deferred; this
/// classic script runs during parsing) it appends the chosen thread to
/// the `route` attribute's query string — the PAGE url names the thread
/// (the RESTful `/threads/<id>` path the router serves the shell at, or
/// a legacy `?thread=` query from links shared before the path form) and
/// that wins over storage: a pasted or bookmarked link is an explicit
/// instruction, and a reload of an address-bar url restores exactly it.
/// With neither, the stored last-selected thread is used (a plain
/// reload of `/`); the winner is stored too, so a later reload without
/// the url naming it restores the same thread. Once the component renders, the script mirrors the
/// server-rendered `#layout[data-selected]` into storage AND into the
/// address bar: the boot auto-selection rewrites the load's history
/// entry (`replaceState`; the entry is stamped at script start), every
/// later switch pushes a fresh entry, a selection the url already names
/// (a pasted link that opened) rewrites the stamped entry in place —
/// upgrading a legacy query link to the path form — so the NEXT switch
/// pushes instead of displacing it, and `popstate` walks back/forward
/// by clicking the named thread's sidebar row — the client runtime
/// forwards a synthetic click exactly like a real one, and a row the tag
/// filter or the archived toggle currently hides is un-hidden first. A
/// deselection (archive, New) writes storage only: the no-thread state
/// owns no history entry, and the URL keeps naming the tab's last
/// thread. On `lustre:close` it re-syncs the route's `thread` parameter
/// with the CURRENT selection so a reconnect without a reload re-opens
/// what this tab is looking at, not what it opened at load. The observer
/// attaches on `lustre:mount` — not just `lustre:connect`: connect fires
/// at socket-open, before the first server render mounts the shadow root
/// (a connect-only attach bails and never retries, leaving the mirror
/// dead), while mount already carries the flags-rendered selection.
/// The script is static, token-free, and never touches the rendered
/// DOM — auth still rides the query string.
fn thread_js() -> String {
  "(function () {\n"
  <> "  'use strict';\n"
  <> "  var host = document.querySelector('lustre-server-component');\n"
  <> "  if (!host) return;\n"
  <> "  var read = function () {\n"
  <> "    try { return sessionStorage.getItem('nexus.thread'); } catch (e) { return null; }\n"
  <> "  };\n"
  <> "  var write = function (id) {\n"
  <> "    try {\n"
  <> "      if (id) sessionStorage.setItem('nexus.thread', id);\n"
  <> "      else sessionStorage.removeItem('nexus.thread');\n"
  <> "    } catch (e) {}\n"
  <> "  };\n"
  <> "  var currentId = function () {\n"
  <> "    var layout = host.shadowRoot && host.shadowRoot.getElementById('layout');\n"
  <> "    return layout ? (layout.getAttribute('data-selected') || '') : null;\n"
  <> "  };\n"
  <> "  var inSettings = function () {\n"
  <> "    var layout = host.shadowRoot && host.shadowRoot.getElementById('layout');\n"
  <> "    return !!(layout && layout.classList.contains('settings-mode'));\n"
  <> "  };\n"
  <> "  // The thread id the address bar reflects right now, read from the\n"
  <> "  // page url: the RESTful /threads/<id> path is the primary form; a\n"
  <> "  // legacy ?thread= query (links shared before the path form) is\n"
  <> "  // still honored so old links keep working. Either way the url is\n"
  <> "  // an explicit instruction and outranks the stored selection.\n"
  <> "  var threadFromLocation = function () {\n"
  <> "    var url = new URL(location.href);\n"
  <> "    var seg = url.pathname.split('/');\n"
  <> "    if (seg.length >= 3 && seg[1] === 'threads' && seg[2] !== '') {\n"
  <> "      try { return decodeURIComponent(seg[2]); } catch (e) { return seg[2]; }\n"
  <> "    }\n"
  <> "    return url.searchParams.get('thread') || '';\n"
  <> "  };\n"
  <> "  var urlId = threadFromLocation();\n"
  <> "  // Normalize the server-rendered relative route (`/ws`) to an explicit\n"
  <> "  // `ws:`/`wss:` URL before Lustre's runtime upgrades the custom element.\n"
  <> "  // Lustre resolves relative routes via `new URL(next, location.href)` and\n"
  <> "  // passes that `http:`/`https:` URL straight to `new WebSocket(...)` for\n"
  <> "  // the default `ws` method; Chrome <= 113 and older WebViews/Safari throw\n"
  <> "  // DOMException on `http:`/`https:` WebSocket schemes.\n"
  <> "  var wsUrl = function (raw) {\n"
  <> "    var u = new URL(raw, location.href);\n"
  <> "    if (u.protocol === 'https:') u.protocol = 'wss:';\n"
  <> "    else if (u.protocol === 'http:') u.protocol = 'ws:';\n"
  <> "    return u;\n"
  <> "  };\n"
  <> "  // Pre-connect: append this tab's chosen thread to the ws route —\n"
  <> "  // the page url's param when present (shareable links, and a\n"
  <> "  // reload of an address-bar url), else the stored last-selected\n"
  <> "  // thread (a plain reload of `/`). The winner is stored too, so a\n"
  <> "  // later reload without the param restores the same thread. The\n"
  <> "  // attribute is final before the element upgrades, so the runtime\n"
  <> "  // connects once, with the thread in hand.\n"
  <> "  var wanted = urlId || read();\n"
  <> "  if (wanted) write(wanted);\n"
  <> "  var settingsParam = (new URL(location.href)).searchParams.get('settings') || '';\n"
  <> "  var route = host.getAttribute('route');\n"
  <> "  if (route) {\n"
  <> "    var bootUrl = wsUrl(route);\n"
  <> "    if (wanted) bootUrl.searchParams.set('thread', wanted);\n"
  <> "    if (settingsParam) bootUrl.searchParams.set('settings', settingsParam);\n"
  <> "    try {\n"
  <> "      var tz = Intl.DateTimeFormat().resolvedOptions().timeZone;\n"
  <> "      if (tz) bootUrl.searchParams.set('tz', tz);\n"
  <> "    } catch (e) {}\n"
  <> "    host.setAttribute('route', bootUrl.href);\n"
  <> "  }\n"
  <> "  // Stamp the load's history entry so the FIRST url write REWRITES\n"
  <> "  // it (replaceState) instead of stacking a duplicate: the boot\n"
  <> "  // auto-selection silently swaps the bare `/` for its own address,\n"
  <> "  // and a pasted link's entry is re-marked as the thread it names\n"
  <> "  // once it is live. Every later switch pushes a fresh entry —\n"
  <> "  // that is what makes back/forward walk the thread history.\n"
  <> "  try { history.replaceState({ nexusBoot: true }, ''); } catch (e) {}\n"
  <> "  var writeUrl = function (id) {\n"
  <> "    var url = new URL(location.href);\n"
  <> "    url.pathname = '/threads/' + encodeURIComponent(id);\n"
  <> "    // The path replaces the legacy query form; token and any other\n"
  <> "    // params ride along untouched.\n"
  <> "    url.searchParams.delete('thread');\n"
  <> "    url.searchParams.delete('settings');\n"
  <> "    // Only the stamped load entry may be rewritten; everything\n"
  <> "    // after it appends.\n"
  <> "    var entry = null;\n"
  <> "    try { entry = history.state; } catch (e) {}\n"
  <> "    var rewrite = entry && entry.nexusBoot;\n"
  <> "    try {\n"
  <> "      if (rewrite) {\n"
  <> "        history.replaceState({ nexus: 'thread', thread: id }, '', url.pathname + url.search);\n"
  <> "      } else {\n"
  <> "        history.pushState({ nexus: 'thread', thread: id }, '', url.pathname + url.search);\n"
  <> "      }\n"
  <> "      urlId = id;\n"
  <> "    } catch (e) {}\n"
  <> "  };\n"
  <> "  // The url already names this selection — a pasted-link boot whose\n"
  <> "  // thread opened, or a popstate-driven click landing. The load's\n"
  <> "  // boot stamp must still come OFF (same url, rewritten in place:\n"
  <> "  // upgrade a legacy ?thread= link to the path form here too), or the\n"
  <> "  // NEXT real switch would replace this entry instead of pushing and\n"
  <> "  // the pasted thread would fall out of back/forward.\n"
  <> "  var markOwned = function () {\n"
  <> "    var entry = null;\n"
  <> "    try { entry = history.state; } catch (e) {}\n"
  <> "    if (!(entry && entry.nexusBoot)) return;\n"
  <> "    var url = new URL(location.href);\n"
  <> "    url.pathname = '/threads/' + encodeURIComponent(urlId);\n"
  <> "    url.searchParams.delete('thread');\n"
  <> "    url.searchParams.delete('settings');\n"
  <> "    try {\n"
  <> "      history.replaceState({ nexus: 'thread', thread: urlId }, '', url.pathname + url.search);\n"
  <> "    } catch (e) {}\n"
  <> "  };\n"
  <> "  // Back/forward: the history entry names a thread, so select it by\n"
  <> "  // clicking its sidebar row — the runtime forwards a synthetic\n"
  <> "  // click exactly like a real one, and the server's Select path\n"
  <> "  // (subscribe + replay) runs unchanged. A row the sidebar\n"
  <> "  // currently hides (tag filter, archived hidden) is un-hidden\n"
  <> "  // first: clear the filter, reveal the archive, then click the row\n"
  <> "  // when it renders. Ids are server-generated; the selector escape\n"
  <> "  // is defense in depth.\n"
  <> "  var clickRow = function (id) {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root) return false;\n"
  <> "    var safe = id.replace(/[\"\\\\]/g, '\\\\$&');\n"
  <> "    var row = root.querySelector('.thread-row[data-thread-id=\"' + safe + '\"] .thread-main');\n"
  <> "    if (!row) return false;\n"
  <> "    row.click();\n"
  <> "    return true;\n"
  <> "  };\n"
  <> "  var retry = null;\n"
  <> "  var retryTimer = null;\n"
  <> "  var stopRetry = function () {\n"
  <> "    if (retry) { retry.disconnect(); retry = null; }\n"
  <> "    if (retryTimer) { clearTimeout(retryTimer); retryTimer = null; }\n"
  <> "  };\n"
  <> "  var revealAndClick = function (id, epoch) {\n"
  <> "    // Cancel any older retry FIRST — even when this navigation's\n"
  <> "    // own click succeeds: a stale observer firing on this switch's\n"
  <> "    // re-render would re-click its old id and hijack the newer\n"
  <> "    // navigation (and push a stale url with it).\n"
  <> "    stopRetry();\n"
  <> "    if (clickRow(id)) return;\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root) return;\n"
  <> "    // Un-hide whatever may be hiding it (no-ops when nothing does).\n"
  <> "    var clear = root.getElementById('filter-clear');\n"
  <> "    if (clear) clear.click();\n"
  <> "    var toggle = root.getElementById('show-archived');\n"
  <> "    if (toggle && !toggle.classList.contains('on')) toggle.click();\n"
  <> "    // A missing row is not always a hidden one: the thread list may\n"
  <> "    // still be loading (back/forward right after a reload), or a\n"
  <> "    // re-render may be in flight. Keep retrying until the deadline\n"
  <> "    // whether or not an un-hide click fired — giving up here would\n"
  <> "    // lose the navigation silently.\n"
  <> "    var deadline = Date.now() + 2000;\n"
  <> "    var armedId = currentId();\n"
  <> "    // Expiry acts (it does not merely cancel): an ordinary hidden row\n"
  <> "    // clicks within the window; what NEVER clicks is a channel id\n"
  <> "    // (second-class — no sidebar row exists) or a deleted one. A\n"
  <> "    // silent give-up would lose the navigation permanently, so fall\n"
  <> "    // back to a full load of the entry's url — the load path\n"
  <> "    // resolves any id (Flags.thread + the pane's channel resolution),\n"
  <> "    // at the cost of one reload for exactly the cases the click\n"
  <> "    // cannot serve. It must not fire against a NEWER navigation\n"
  <> "    // decision though: a newer popstate (the epoch moved) or any\n"
  <> "    // selection change since arming (the user clicked another\n"
  <> "    // thread — armedId catches it, since a normal sidebar click\n"
  <> "    // leaves the epoch untouched) stands this attempt down without\n"
  <> "    // reloading.\n"
  <> "    var giveUpOrReload = function () {\n"
  <> "      stopRetry();\n"
  <> "      // A newer popstate means THIS attempt is stale — stand down\n"
  <> "      // without reloading: the armed-id check is not enough, because a\n"
  <> "      // newer navigation can land on the same id for different reasons\n"
  <> "      // (the stale-expiry reload hit exactly this).\n"
  <> "      var current = currentId();\n"
  <> "      if (inSettings()) return;\n"
  <> "      if (epoch !== navEpoch) return;\n"
  <> "      if (current !== null && current !== armedId) return;\n"
  <> "      location.assign(location.href);\n"
  <> "    };\n"
  <> "    retry = new MutationObserver(function () {\n"
  <> "      // Stale-navigation guard BEFORE the deadline: a selection change\n"
  <> "      // since arming means a newer navigation won — this retry is\n"
  <> "      // stale and must not fight it, and must never fire the expiry's\n"
  <> "      // reload against a newer navigation (the designed case —\n"
  <> "      // un-hide, re-render, click — leaves the selection untouched\n"
  <> "      // until this retry's own click lands).\n"
  <> "      // A newer popstate (the navigation epoch moved) means THIS\n"
  <> "      // attempt is stale — stand down without fighting it, and never\n"
  <> "      // fire the expiry's reload against a newer navigation.\n"
  <> "      var current = currentId();\n"
  <> "      if (inSettings()) { stopRetry(); return; }\n"
  <> "      if (epoch !== navEpoch) { stopRetry(); return; }\n"
  <> "      if (current !== null && current !== armedId) { stopRetry(); return; }\n"
  <> "      if (Date.now() > deadline) { giveUpOrReload(); return; }\n"
  <> "      if (clickRow(id)) stopRetry();\n"
  <> "    });\n"
  <> "    retry.observe(root, { childList: true, subtree: true });\n"
  <> "    // Mutations are not guaranteed after arming — and the expiry must\n"
  <> "    // ACT even on a quiet shadow root (a channel navigation's whole\n"
  <> "    // point): the timer runs the same expiry, not a bare cancel.\n"
  <> "    retryTimer = setTimeout(function () {\n"
  <> "      var current = currentId();\n"
  <> "      if (epoch !== navEpoch) { stopRetry(); return; }\n"
  <> "      if (current !== null && current !== armedId) { stopRetry(); return; }\n"
  <> "      giveUpOrReload();\n"
  <> "    }, 2050);\n"
  <> "  };\n"
  <> "  // The navigation epoch: every popstate is a NEWER navigation\n"
  <> "  // decision, so any retry armed for an earlier one stands down —\n"
  <> "  // even when the newer navigation lands on the same id (the armed\n"
  <> "  // id alone cannot tell 'stale' from 'still wanted').\n"
  <> "  var navEpoch = 0;\n"
  <> "  window.addEventListener('popstate', function () {\n"
  <> "    navEpoch += 1;\n"
  <> "    stopRetry();\n"
  <> "    var id = threadFromLocation();\n"
  <> "    urlId = id; // the url is already the state — never rewrite it here\n"
  <> "    if (inSettings()) return;\n"
  <> "    var current = currentId();\n"
  <> "    if (!id || id === current) return;\n"
  <> "    revealAndClick(id, navEpoch);\n"
  <> "  });\n"
  <> "  // Selection mirror: every data-selected change persists into\n"
  <> "  // storage (reconnect/reload restore) and, when it is a REAL\n"
  <> "  // switch — not the popstate-driven click landing, whose id the\n"
  <> "  // url already carries — into the address bar via writeUrl. A\n"
  <> "  // deselection (archive, New) writes storage only: the no-thread\n"
  <> "  // state owns no history entry, and the url keeps naming the\n"
  <> "  // tab's last thread.\n"
  <> "  var lastId = null;\n"
  <> "  var persist = function () {\n"
  <> "    var id = currentId();\n"
  <> "    if (id === null || inSettings()) return;\n"
  <> "    // Ignore unrelated childList mutations while data-selected has not\n"
  <> "    // changed: e.g. a utility title landing during a popstate reload\n"
  <> "    // wait must not overwrite the popped urlId back to the old thread.\n"
  <> "    if (id === lastId) return;\n"
  <> "    lastId = id;\n"
  <> "    write(id);\n"
  <> "    if (id !== '' && id !== urlId) {\n"
  <> "      writeUrl(id);\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    // The no-selection state writes storage only: it owns no history\n"
  <> "    // entry and never touches the url.\n"
  <> "    if (id !== '') markOwned();\n"
  <> "  };\n"
  <> "  // A reconnect (no reload) re-uses the route attribute, so sync it\n"
  <> "  // with the current selection whenever the transport drops: the\n"
  <> "  // next connect then re-opens what this tab is looking at, not\n"
  <> "  // what it opened at load. The attribute is only touched when the\n"
  <> "  // parameter actually changes.\n"
  <> "  var syncRoute = function () {\n"
  <> "    var id = currentId();\n"
  <> "    if (id === null) return;\n"
  <> "    write(id);\n"
  <> "    var route = host.getAttribute('route');\n"
  <> "    if (!route) return;\n"
  <> "    var url = wsUrl(route);\n"
  <> "    var carried = url.searchParams.get('thread') || '';\n"
  <> "    var hadSettings = url.searchParams.has('settings');\n"
  <> "    var clearSettings = hadSettings && !inSettings();\n"
  <> "    if (carried === id && !clearSettings && url.href === route) return;\n"
  <> "    if (id) url.searchParams.set('thread', id);\n"
  <> "    else url.searchParams.delete('thread');\n"
  <> "    if (clearSettings) url.searchParams.delete('settings');\n"
  <> "    host.setAttribute('route', url.href);\n"
  <> "  };\n"
  <> "  var watch = function () {\n"
  <> "    if (!host.shadowRoot || host.__nexusSel) return;\n"
  <> "    host.__nexusSel = true;\n"
  <> "    new MutationObserver(persist).observe(host.shadowRoot, {\n"
  <> "      subtree: true,\n"
  <> "      childList: true,\n"
  <> "      attributeFilter: ['data-selected'],\n"
  <> "    });\n"
  <> "    persist();\n"
  <> "  };\n"
  <> "  host.addEventListener('lustre:close', syncRoute);\n"
  <> "  // Mount, not just connect: connect fires at socket-open, BEFORE the\n"
  <> "  // server's first render mounts the shadow root — a connect-only\n"
  <> "  // attach would bail and never retry, and every later data-selected\n"
  <> "  // change would go unwitnessed (the reload-restore and the url bar\n"
  <> "  // would both go dead). Mount carries the flags-rendered selection\n"
  <> "  // already; connect covers the reconnect-without-reload case.\n"
  <> "  host.addEventListener('lustre:mount', watch);\n"
  <> "  host.addEventListener('lustre:connect', watch);\n"
  <> "})();"
}

/// Auto-follow for the chat log (`#log`): only the browser knows the
/// scroll position and the user's scroll intent, so (like the indicator
/// and thread scripts) a static script owns what the server view
/// cannot. While the log sits near its bottom the latest content is kept
/// in view — every streamed chunk scrolls immediately (`scrollTop =
/// scrollHeight`, no debounce, no overshoot) with one animation-frame
/// follow-up for late layout. An explicit upward gesture (wheel up,
/// touch drag, arrow/page/home keys, or a scrollbar drag — recognized
/// even inside the echo window by the position check in `onScroll`)
/// unpins at once so a quick flick beats the stream; any other scroll
/// re-pins near the bottom. The
/// server renders the inert `#jump-latest` button (`nexus/ui`); this
/// script mirrors the pin state onto its `hidden` attribute and handles
/// clicks by delegation on the shadow root, so the press never
/// round-trips through the server. Opening or switching a thread
/// (`#layout[data-selected]`) or a remount re-opens at the latest
/// message, following again. The script is static and token-free; auth
/// still rides the query string.
///
/// The live thinking block's body is a scroll container of its own
/// (`.reasoning-body`, capped at `40vh` by `css()`), so it follows the
/// same way under its own pin state: past the cap the trace streams in
/// below the BODY's fold while `#log` stops growing, and following
/// `#log` alone left the block parked at the top of its trace with a
/// scrollbar nothing moved. An upward scroll inside the body pauses it
/// (the user is reading back), a scroll back near its end resumes, and
/// a gesture a nested scroll container takes is never read as one
/// against the log.
fn autoscroll_js() -> String {
  "(function () {\n"
  <> "  'use strict';\n"
  <> "  var host = document.querySelector('lustre-server-component');\n"
  <> "  if (!host) return;\n"
  <> "  var THRESHOLD = 80; // px from the bottom that still counts as following\n"
  <> "  var ECHO_MS = 150; // scroll events this soon after our own set are echoes\n"
  <> "  var SELECTOR = 'details.turn.reasoning.live > .reasoning-body';\n"
  <> "  var root = null;\n"
  <> "  var log = null;\n"
  <> "  var body = null;\n"
  <> "  var pinned = true;\n"
  <> "  var lastSet = 0;\n"
  <> "  var lastSetTop = -1;\n"
  <> "  var lastSetHeight = -1;\n"
  <> "  var lastSetClientHeight = -1;\n"
  <> "  var waiting = null;\n"
  <> "  var syncButton = function () {\n"
  <> "    // hidden mirrors the pin: following -> hidden, reading -> shown.\n"
  <> "    var btn = root && root.getElementById('jump-latest');\n"
  <> "    if (btn && btn.hidden !== pinned) btn.hidden = pinned;\n"
  <> "    var want = pinned ? 'true' : 'false';\n"
  <> "    if (log && log.getAttribute('data-pinned') !== want)\n"
  <> "      log.setAttribute('data-pinned', want);\n"
  <> "  };\n"
  <> "  // A scrollTop drop is a scrollbar drag only while the geometry holds\n"
  <> "  // still. Growth never lowers scrollTop, but two layout changes do:\n"
  <> "  // (1) SHRINKAGE — the bubble -> chips -> bubble transition shrinks\n"
  <> "  // twice (live thinking collapses at commit, tool card collapses on\n"
  <> "  // completion), clamping scrollTop when scrollHeight falls; and\n"
  <> "  // (2) CLIENT HEIGHT GROWTH — a taller viewport or shorter composer\n"
  <> "  // lowers maxScrollTop = scrollHeight - clientHeight with scrollHeight\n"
  <> "  // unchanged, clamping scrollTop before any window resize event fires.\n"
  <> "  // A drop explained by either keeps following; only a drop beyond any\n"
  <> "  // clientHeight growth at an unchanged-or-taller scrollHeight unpins.\n"
  <> "  var dragged = function () {\n"
  <> "    var grow =\n"
  <> "      lastSetClientHeight >= 0\n"
  <> "        ? Math.max(0, log.clientHeight - lastSetClientHeight)\n"
  <> "        : 0;\n"
  <> "    return (\n"
  <> "      log.scrollTop < lastSetTop - grow - 4 &&\n"
  <> "      log.scrollHeight >= lastSetHeight - 4\n"
  <> "    );\n"
  <> "  };\n"
  <> "  var toBottom = function () {\n"
  <> "    if (!log) return;\n"
  <> "    // Never yank a position the user moved — see dragged().\n"
  <> "    if (dragged()) {\n"
  <> "      unpin();\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    lastSet = performance.now();\n"
  <> "    log.scrollTop = log.scrollHeight;\n"
  <> "    lastSetTop = log.scrollTop; // read back the CLAMPED position\n"
  <> "    lastSetHeight = log.scrollHeight;\n"
  <> "    lastSetClientHeight = log.clientHeight;\n"
  <> "    requestAnimationFrame(function () {\n"
  <> "      if (!log || !pinned) return;\n"
  <> "      // The frame gap is exactly where a drag lands unseen (its\n"
  <> "      // scroll event may not have fired yet), so the same guard.\n"
  <> "      if (dragged()) {\n"
  <> "        unpin();\n"
  <> "        return;\n"
  <> "      }\n"
  <> "      lastSet = performance.now();\n"
  <> "      log.scrollTop = log.scrollHeight;\n"
  <> "      lastSetTop = log.scrollTop;\n"
  <> "      lastSetHeight = log.scrollHeight;\n"
  <> "      lastSetClientHeight = log.clientHeight;\n"
  <> "    });\n"
  <> "  };\n"
  <> "  // The live thinking block's body (capped at 40vh by nexus/ui/page) is\n"
  <> "  // a scroll container of its own: past the cap the trace streams in\n"
  <> "  // below ITS fold while #log stops growing, so following #log alone\n"
  <> "  // left the block parked at the top of its trace. It follows by the\n"
  <> "  // same rule, with the pin state riding the element: a scroll that\n"
  <> "  // moves it UP from where the last scroll (or our own set) left it\n"
  <> "  // is the user's — growth never lowers scrollTop and the live body\n"
  <> "  // never shrinks, so no browser clamp mimics it — and pauses the\n"
  <> "  // follow; any other scroll re-pins near the bottom. The state dies\n"
  <> "  // with the block at commit and starts clean on the next turn's.\n"
  <> "  var liveBody = function () {\n"
  <> "    if (!body || !body.isConnected || !body.matches(SELECTOR)) {\n"
  <> "      body = root ? root.querySelector(SELECTOR) : null;\n"
  <> "    }\n"
  <> "    return body;\n"
  <> "  };\n"
  <> "  var syncBodyPin = function (el) {\n"
  <> "    var want = el.__nexusPaused ? 'false' : 'true';\n"
  <> "    if (el.getAttribute('data-pinned') !== want)\n"
  <> "      el.setAttribute('data-pinned', want);\n"
  <> "  };\n"
  <> "  var followBody = function (force) {\n"
  <> "    var el = liveBody();\n"
  <> "    if (!el) return;\n"
  <> "    if (force) el.__nexusPaused = false;\n"
  <> "    syncBodyPin(el);\n"
  <> "    if (el.__nexusPaused) return;\n"
  <> "    el.scrollTop = el.scrollHeight;\n"
  <> "    el.__nexusTop = el.scrollTop; // read back the CLAMPED position\n"
  <> "  };\n"
  <> "  var onBodyScroll = function (el) {\n"
  <> "    var top = el.scrollTop;\n"
  <> "    var up = top < (el.__nexusTop || 0) - 4;\n"
  <> "    el.__nexusTop = top;\n"
  <> "    el.__nexusPaused =\n"
  <> "      up || el.scrollHeight - top - el.clientHeight >= THRESHOLD;\n"
  <> "    syncBodyPin(el);\n"
  <> "  };\n"
  <> "  // True when a gesture at `target` will be taken by a nested scroll\n"
  <> "  // container inside #log (the live thinking body, an opened reasoning\n"
  <> "  // or compaction block) rather than reaching the log: chaining hands\n"
  <> "  // #log an upward gesture only once that container is at its top.\n"
  <> "  // `any` widens it to either direction for touch drags, which carry\n"
  <> "  // no direction of their own. `applied` is for WHEEL: a passive\n"
  <> "  // listener runs after the compositor already scrolled, so a\n"
  <> "  // container reading 0 may have just been scrolled TO its top or\n"
  <> "  // have chained the wheel to the log — the log's own position,\n"
  <> "  // pushed to the main thread with the event, tells the two apart.\n"
  <> "  var nestedScroll = function (target, any, applied) {\n"
  <> "    for (var el = target; el && el !== log; el = el.parentElement) {\n"
  <> "      if (el.scrollTop > 0) return true;\n"
  <> "      if (any && el.scrollHeight - el.scrollTop - el.clientHeight > 0)\n"
  <> "        return true;\n"
  <> "      if (applied && el.scrollHeight > el.clientHeight)\n"
  <> "        return !(log.scrollTop < lastSetTop - 4);\n"
  <> "    }\n"
  <> "    return false;\n"
  <> "  };\n"
  <> "  // Forced jumps (open, thread switch, button click) re-pin and\n"
  <> "  // reset the moved-position detector: the fresh content's scrollTop\n"
  <> "  // is not comparable to the previous content's last set.\n"
  <> "  var forceBottom = function () {\n"
  <> "    pinned = true;\n"
  <> "    lastSetTop = -1;\n"
  <> "    lastSetHeight = -1;\n"
  <> "    lastSetClientHeight = -1;\n"
  <> "    toBottom();\n"
  <> "    followBody(true);\n"
  <> "    syncButton();\n"
  <> "  };\n"
  <> "  var onScroll = function () {\n"
  <> "    // Suppress the echo of our own set — unless the position moved\n"
  <> "    // somewhere we never put it: we only ever set the bottom, so a\n"
  <> "    // scrollTop materially below the last set position is a scrollbar\n"
  <> "    // drag (content growth never lowers scrollTop) and must unpin,\n"
  <> "    // echo window or not.\n"
  <> "    if (\n"
  <> "      pinned &&\n"
  <> "      lastSetTop >= 0 &&\n"
  <> "      performance.now() - lastSet < ECHO_MS &&\n"
  <> "      log.scrollTop >= lastSetTop - 4\n"
  <> "    )\n"
  <> "      return;\n"
  <> "    var fromBottom = log.scrollHeight - log.scrollTop - log.clientHeight;\n"
  <> "    pinned = fromBottom < THRESHOLD;\n"
  <> "    // A browser clamp (shrink or clientHeight growth) lands at the new\n"
  <> "    // bottom; refresh the baseline so a later expand or streamed chunk\n"
  <> "    // does not trip dragged() against the pre-clamp lastSetTop.\n"
  <> "    if (pinned && fromBottom <= 4) {\n"
  <> "      lastSetTop = log.scrollTop;\n"
  <> "      lastSetHeight = log.scrollHeight;\n"
  <> "      lastSetClientHeight = log.clientHeight;\n"
  <> "    }\n"
  <> "    syncButton();\n"
  <> "  };\n"
  <> "  var unpin = function () {\n"
  <> "    if (pinned) {\n"
  <> "      pinned = false;\n"
  <> "      syncButton();\n"
  <> "    }\n"
  <> "  };\n"
  <> "  var logReady = function (el) {\n"
  <> "    log = el;\n"
  <> "    if (log.__nexusFollow) return;\n"
  <> "    log.__nexusFollow = true;\n"
  <> "    log.addEventListener('scroll', onScroll, { passive: true });\n"
  <> "    // A gesture a nested scroll container takes (nestedScroll) is\n"
  <> "    // against THAT container, not the log.\n"
  <> "    log.addEventListener(\n"
  <> "      'wheel',\n"
  <> "      function (e) {\n"
  <> "        if (e.deltaY < 0 && !nestedScroll(e.target, false, true))\n"
  <> "          unpin();\n"
  <> "      },\n"
  <> "      { passive: true }\n"
  <> "    );\n"
  <> "    log.addEventListener('touchmove', function (e) {\n"
  <> "      if (!nestedScroll(e.target, true, false)) unpin();\n"
  <> "    }, { passive: true });\n"
  <> "    log.addEventListener('keydown', function (e) {\n"
  <> "      if (\n"
  <> "        (e.key === 'ArrowUp' || e.key === 'PageUp' || e.key === 'Home') &&\n"
  <> "        !nestedScroll(e.target, false, false)\n"
  <> "      )\n"
  <> "        unpin();\n"
  <> "    });\n"
  <> "    // The live body follows on its own pin, independent of the log's:\n"
  <> "    // reading back through the conversation must not freeze the trace.\n"
  <> "    new MutationObserver(function () {\n"
  <> "      if (pinned) toBottom();\n"
  <> "      followBody(false);\n"
  <> "    }).observe(log, {\n"
  <> "      childList: true,\n"
  <> "      subtree: true,\n"
  <> "      characterData: true,\n"
  <> "    });\n"
  <> "    // Track #log's own box size (not only window resize): composer\n"
  <> "    // height changes, offline banners, and viewport resizes can all\n"
  <> "    // change clientHeight before or without a window resize event.\n"
  <> "    if (typeof ResizeObserver !== 'undefined') {\n"
  <> "      new ResizeObserver(function () {\n"
  <> "        if (!log) return;\n"
  <> "        lastSetTop = -1;\n"
  <> "        lastSetHeight = -1;\n"
  <> "        lastSetClientHeight = -1;\n"
  <> "        if (pinned) toBottom();\n"
  <> "      }).observe(log);\n"
  <> "    }\n"
  <> "    forceBottom();\n"
  <> "  };\n"
  <> "  var setup = function () {\n"
  <> "    root = host.shadowRoot;\n"
  <> "    if (!root) return;\n"
  <> "    if (!root.__nexusJump) {\n"
  <> "      root.__nexusJump = true;\n"
  <> "      root.addEventListener('click', function (e) {\n"
  <> "        var t = e.target;\n"
  <> "        if (t && t.closest && t.closest('#jump-latest')) {\n"
  <> "          forceBottom();\n"
  <> "        }\n"
  <> "      });\n"
  <> "      // A thread switch re-renders #log for another conversation:\n"
  <> "      // open it at the latest message, following again.\n"
  <> "      new MutationObserver(function () {\n"
  <> "        forceBottom();\n"
  <> "      }).observe(root, {\n"
  <> "        subtree: true,\n"
  <> "        attributeFilter: ['data-selected'],\n"
  <> "      });\n"
  <> "      // Scroll events do not bubble, but the capture pass through the\n"
  <> "      // shadow root still sees them: that is how the live body's own\n"
  <> "      // position is tracked without re-attaching as blocks come and\n"
  <> "      // go. Only the live body (SELECTOR) — a committed block is static,\n"
  <> "      // so its scroll events are not tracked. (`toggle` does not bubble\n"
  <> "      // either.)\n"
  <> "      root.addEventListener(\n"
  <> "        'scroll',\n"
  <> "        function (e) {\n"
  <> "          var t = e.target;\n"
  <> "          if (t.matches && t.matches(SELECTOR)) onBodyScroll(t);\n"
  <> "        },\n"
  <> "        true\n"
  <> "      );\n"
  <> "      // Reopening the LIVE block shows the trace from its end again\n"
  <> "      // and follows: the close dropped the scroll position, so the\n"
  <> "      // old one is not worth keeping. (A committed block is static;\n"
  <> "      // the user scrolls it freely.)\n"
  <> "      root.addEventListener(\n"
  <> "        'toggle',\n"
  <> "        function (e) {\n"
  <> "          var t = e.target;\n"
  <> "          if (!t || !t.matches) return;\n"
  <> "          if (t.open && t.matches('details.turn.reasoning.live'))\n"
  <> "            followBody(true);\n"
  <> "          if (\n"
  <> "            pinned &&\n"
  <> "            log &&\n"
  <> "            log.contains(t) &&\n"
  <> "            t.matches('details.turn.reasoning.live')\n"
  <> "          ) {\n"
  <> "            lastSetTop = -1;\n"
  <> "            lastSetHeight = -1;\n"
  <> "            lastSetClientHeight = -1;\n"
  <> "            toBottom();\n"
  <> "          }\n"
  <> "        },\n"
  <> "        true\n"
  <> "      );\n"
  <> "      // A viewport resize re-clamps scrollTop, which is not a user\n"
  <> "      // scroll: reset the detector so the next set is not mistaken\n"
  <> "      // for a drag, and re-settle if we were following. The live\n"
  <> "      // body's 40vh cap moves with the viewport, so it gets the same.\n"
  <> "      window.addEventListener('resize', function () {\n"
  <> "        if (!log) return;\n"
  <> "        lastSetTop = -1;\n"
  <> "        lastSetHeight = -1;\n"
  <> "        lastSetClientHeight = -1;\n"
  <> "        if (pinned) toBottom();\n"
  <> "        var el = liveBody();\n"
  <> "        if (el) {\n"
  <> "          el.__nexusTop = -1;\n"
  <> "          followBody(false);\n"
  <> "        }\n"
  <> "      });\n"
  <> "    }\n"
  <> "    var el = root.getElementById('log');\n"
  <> "    if (el) {\n"
  <> "      if (el !== log) logReady(el);\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    if (waiting) return;\n"
  <> "    waiting = new MutationObserver(function () {\n"
  <> "      var found = root && root.getElementById('log');\n"
  <> "      if (found) {\n"
  <> "        waiting.disconnect();\n"
  <> "        waiting = null;\n"
  <> "        logReady(found);\n"
  <> "      }\n"
  <> "    });\n"
  <> "    waiting.observe(root, { childList: true, subtree: true });\n"
  <> "  };\n"
  <> "  host.addEventListener('lustre:mount', setup);\n"
  <> "  host.addEventListener('lustre:connect', setup);\n"
  <> "  setup();\n"
  <> "})();"
}

/// Re-ages the chat log's per-message timestamps (`nexus/ui` `time_stamp`
/// renders `<time data-epoch>` with the server clock's label as its
/// no-JS fallback). The server label is frozen at render time — a tab
/// sitting idle would show "3m ago" forever — so this script recomputes
/// each label from the viewer's clock on a fixed cadence and localizes
/// `title` (the hover tooltip's absolute instant) to the viewer's
/// timezone. A MutationObserver covers the render-time case the cadence
/// misses: messages arrive over the WebSocket AFTER this script's first
/// pass, so without it the server's RFC3339 fallback would sit in every
/// `title` until the next tick — the first hover would show machine
/// format where later hovers show the localized string. Writes only on
/// change: our own textContent writes are shadow-root mutations this
/// very observer watches, so an unconditional write would feed itself
/// forever (the guard makes each refresh quiesce after one settling
/// pass). Static and token-free, like its sibling scripts.
fn timestamps_js() -> String {
  "(function () {\n"
  <> "  'use strict';\n"
  <> "  var host = document.querySelector('lustre-server-component');\n"
  <> "  if (!host) return;\n"
  <> "  var AGE_MS = 30000; // how often labels re-age\n"
  <> "  // Same thresholds as the server's rel_time / age_label (nexus/ui):\n"
  <> "  // compact form ('12m', '3h') for sidebar rows carrying data-compact,\n"
  <> "  // full form ('12m ago') for chat log stamps; negative deltas (clock\n"
  <> "  // skew) read as 'just now', mirroring the server's clamp.\n"
  <> "  var compactLabel = function (ms) {\n"
  <> "    if (ms < 60000) return 'just now';\n"
  <> "    return ms < 3600000 ? Math.floor(ms / 60000) + 'm'\n"
  <> "      : ms < 86400000 ? Math.floor(ms / 3600000) + 'h'\n"
  <> "      : ms < 604800000 ? Math.floor(ms / 86400000) + 'd'\n"
  <> "      : ms < 31536000000 ? Math.floor(ms / 604800000) + 'w'\n"
  <> "      : Math.floor(ms / 31536000000) + 'y';\n"
  <> "  };\n"
  <> "  var label = function (ms) {\n"
  <> "    var compact = compactLabel(ms);\n"
  <> "    return compact === 'just now' ? compact : compact + ' ago';\n"
  <> "  };\n"
  <> "  var expiryLabel = function (ms) {\n"
  <> "    if (ms <= 0) return 'expired ' + label(-ms);\n"
  <> "    if (ms < 60000) return 'expires in <1m';\n"
  <> "    return 'expires in ' + compactLabel(ms);\n"
  <> "  };\n"
  <> "  var refresh = function () {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root) return;\n"
  <> "    var now = Date.now();\n"
  <> "    var times = root.querySelectorAll('time[data-epoch]');\n"
  <> "    for (var i = 0; i < times.length; i++) {\n"
  <> "      var el = times[i];\n"
  <> "      var epoch = parseInt(el.getAttribute('data-epoch'), 10) * 1000;\n"
  <> "      var text = el.hasAttribute('data-future')\n"
  <> "        ? expiryLabel(epoch - now)\n"
  <> "        : el.hasAttribute('data-compact')\n"
  <> "          ? compactLabel(now - epoch)\n"
  <> "          : label(now - epoch);\n"
  <> "      if (el.textContent !== text) el.textContent = text;\n"
  <> "      var title = new Date(epoch).toLocaleString();\n"
  <> "      if (el.getAttribute('title') !== title) el.setAttribute('title', title);\n"
  <> "    }\n"
  <> "    // Pairing-grant expiry countdowns (tui-pairing Phase C): same\n"
  <> "    // tick, same change-guarded writes — the server rendered the\n"
  <> "    // initial label (nexus/ui's expires_in_label, same thresholds).\n"
  <> "    var expiries = root.querySelectorAll('[data-expires]');\n"
  <> "    for (var j = 0; j < expiries.length; j++) {\n"
  <> "      var exp = expiries[j];\n"
  <> "      var left = parseInt(exp.getAttribute('data-expires'), 10) * 1000 - now;\n"
  <> "      var text =\n"
  <> "        left <= 0 ? 'expired'\n"
  <> "        : left < 60000 ? 'expires <1m'\n"
  <> "        : 'expires in ' + Math.floor(left / 60000) + 'm';\n"
  <> "      if (exp.textContent !== text) exp.textContent = text;\n"
  <> "    }\n"
  <> "  };\n"
  <> "  var attached = false;\n"
  <> "  var attach = function () {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root || attached) return;\n"
  <> "    attached = true;\n"
  <> "    new MutationObserver(function () {\n"
  <> "      refresh();\n"
  <> "    }).observe(root, { childList: true, subtree: true });\n"
  <> "  };\n"
  <> "  // The shadow root does not exist until the client runtime mounts;\n"
  <> "  // the mount/connect hooks are the same re-entry points the sibling\n"
  <> "  // scripts use (a crash costs one socket and the browser reconnects\n"
  <> "  // into a fresh runtime — re-attach there too).\n"
  <> "  host.addEventListener('lustre:mount', attach);\n"
  <> "  host.addEventListener('lustre:connect', attach);\n"
  <> "  attach();\n"
  <> "  setInterval(refresh, AGE_MS);\n"
  <> "  refresh();\n"
  <> "})();"
}

/// The pairing URL + copy button (tui-pairing plan Phase C): the info
/// pane's one-time mint display. Two jobs, both static-scripted (the
/// combobox_js delegated-event precedent — the app lives in the open
/// shadow root, so real targets ride composedPath):
///
/// - The displayed URL's base follows the BROWSING origin, not the
///   server's configured bind (a 0.0.0.0 bind or a LAN hostname must
///   not leak into the link the operator copies for a TUI host — the
///   TUI host must reach the same origin the operator is using). The
///   server renders the URL from the boot config as an initial
///   fallback; this script rewrites every `[data-pair-url]` element to
///   location.origin + '/pair/' + code on every mutation, reading the
///   code from the attribute — the URL is never carried as server text
///   beyond that fallback.
/// - The Copy buttons (`[data-pair-copy]` for pairing URLs,
///   `[data-code-copy]` for markdown fenced code blocks, Wave 4 F22, and
///   `[data-tool-copy]` for tool call payload `<pre>` sections, Wave 5 F22)
///   write plain text to the clipboard. Clipboard needs a secure context
///   (https or localhost), so a plain-http LAN origin falls back to the
///   deprecated execCommand path (return-checked — some browsers return
///   false rather than throw). Button feedback is a text swap the next
///   re-render resets.
///
/// Nothing is built from data: the URL is two concatenated strings
/// (the origin is browser state; the code is server-minted base64url
/// set through a Lustre-escaped attribute). Static and token-free — a
/// pairing URL deliberately carries NO token (the code IS the auth).
fn pairing_js() -> String {
  "(function () {\n"
  <> "  'use strict';\n"
  <> "  var host = document.querySelector('lustre-server-component');\n"
  <> "  if (!host) return;\n"
  <> "  var url = function (code) { return location.origin + '/pair/' + code; };\n"
  <> "  var refresh = function () {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root) return;\n"
  <> "    var els = root.querySelectorAll('[data-pair-url]');\n"
  <> "    for (var i = 0; i < els.length; i++) {\n"
  <> "      var full = url(els[i].getAttribute('data-pair-url'));\n"
  <> "      if (els[i].textContent !== full) els[i].textContent = full;\n"
  <> "    }\n"
  <> "  };\n"
  <> "  var flash = function (button) {\n"
  <> "    if (button.__nexusCopyTimer) clearTimeout(button.__nexusCopyTimer);\n"
  <> "    button.textContent = 'Copied ✓';\n"
  <> "    button.__nexusCopyTimer = setTimeout(function () {\n"
  <> "      button.__nexusCopyTimer = null;\n"
  <> "      button.textContent = 'Copy';\n"
  <> "    }, 1500);\n"
  <> "  };\n"
  <> "  var fallback = function (text, button) {\n"
  <> "    var ta = document.createElement('textarea');\n"
  <> "    ta.value = text;\n"
  <> "    ta.style.position = 'fixed';\n"
  <> "    ta.style.opacity = '0';\n"
  <> "    document.body.appendChild(ta);\n"
  <> "    ta.select();\n"
  <> "    try { if (document.execCommand('copy')) flash(button); } catch (e) {}\n"
  <> "    document.body.removeChild(ta);\n"
  <> "    if (typeof button.focus === 'function') button.focus();\n"
  <> "  };\n"
  <> "  var copyText = function (text, button) {\n"
  <> "    if (navigator.clipboard && navigator.clipboard.writeText) {\n"
  <> "      navigator.clipboard.writeText(text).then(\n"
  <> "        function () { flash(button); },\n"
  <> "        function () { fallback(text, button); }\n"
  <> "      );\n"
  <> "    } else { fallback(text, button); }\n"
  <> "  };\n"
  <> "  document.addEventListener('click', function (e) {\n"
  <> "    var el = e.composedPath()[0];\n"
  <> "    if (!el || !el.closest) return;\n"
  <> "    var pairBtn = el.closest('[data-pair-copy]');\n"
  <> "    if (pairBtn) {\n"
  <> "      copyText(url(pairBtn.getAttribute('data-pair-copy')), pairBtn);\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    var codeBtn = el.closest('[data-code-copy]');\n"
  <> "    if (codeBtn) {\n"
  <> "      var block = codeBtn.closest('.code-block');\n"
  <> "      var code = block && block.querySelector('pre > code');\n"
  <> "      if (code) copyText(code.textContent || '', codeBtn);\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    var toolBtn = el.closest('[data-tool-copy]');\n"
  <> "    if (toolBtn) {\n"
  <> "      var sec = toolBtn.closest('.tool-pop-sec');\n"
  <> "      var pre = sec && sec.querySelector('pre');\n"
  <> "      if (pre) copyText(pre.textContent || '', toolBtn);\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    var apiKeyBtn = el.closest('[data-api-key-copy]');\n"
  <> "    if (apiKeyBtn) {\n"
  <> "      var row = apiKeyBtn.closest('.api-key-minted-row');\n"
  <> "      var code = row && row.querySelector('#api-key-minted-value');\n"
  <> "      if (code) copyText(code.textContent || '', apiKeyBtn);\n"
  <> "    }\n"
  <> "  });\n"
  <> "  var attached = false;\n"
  <> "  var attach = function () {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root || attached) return;\n"
  <> "    attached = true;\n"
  <> "    new MutationObserver(function () { refresh(); }).observe(root,\n"
  <> "      { childList: true, subtree: true });\n"
  <> "  };\n"
  <> "  // The shadow root does not exist until the client runtime mounts;\n"
  <> "  // the mount/connect hooks are the same re-entry points the sibling\n"
  <> "  // scripts use (a crash costs one socket and the browser reconnects\n"
  <> "  // into a fresh runtime — re-attach there too).\n"
  <> "  host.addEventListener('lustre:mount', attach);\n"
  <> "  host.addEventListener('lustre:connect', attach);\n"
  <> "  attach();\n"
  <> "  refresh();\n"
  <> "})();"
}

/// Focuses the revealed `<input>` when an inline sidebar editor (Rename or
/// Tags) transitions from `hidden` to visible (Wave 3 F28), maps Escape
/// inside an open inline editor to its Cancel button while returning focus
/// to the row's `.thread-main` button, and provides symmetric focus
/// management + Escape dismiss for inline `.confirm-delete` rows (Settings
/// Wave 2 F11): opening focuses the non-destructive Keep button, and Escape
/// or Keep dismissal returns focus to the row's Delete trigger (or
/// `.thread-main`). Tracks per-element open state so later unrelated
/// shadow-root mutations never steal focus while the user tabs between
/// buttons. Static and token-free.
fn inline_focus_js() -> String {
  "(function () {\n"
  <> "  'use strict';\n"
  <> "  var host = document.querySelector('lustre-server-component');\n"
  <> "  if (!host) return;\n"
  <> "  var isVisible = function (el) {\n"
  <> "    if (!el || el.hidden || (el.closest && el.closest('[hidden]'))) return false;\n"
  <> "    var cs = getComputedStyle(el);\n"
  <> "    if (cs.display === 'none' || cs.visibility === 'hidden') return false;\n"
  <> "    return el.offsetWidth > 0 || el.offsetHeight > 0 || el.getClientRects().length > 0;\n"
  <> "  };\n"
  <> "  var keepButtonOf = function (box) {\n"
  <> "    return box.querySelector('[data-confirm-cancel], button:not(.danger)');\n"
  <> "  };\n"
  <> "  var lastStrip = null;\n"
  <> "  var lastResetForm = null;\n"
  <> "  var confirmReturnTarget = function (box) {\n"
  <> "    var saved = box.__nexusReturnFocus;\n"
  <> "    if (saved && saved.isConnected && !saved.disabled && isVisible(saved)) return saved;\n"
  <> "    var row = box.closest('.bot-row, .provider-row, .thread-row, .user-row, .api-key-row, .account-sessions-actions, .mcp-oauth-connection, .skill-file-item, .schedule-row');\n"
  <> "    if (!row) return null;\n"
  <> "    if (box.getAttribute('data-confirm-return') === 'role') {\n"
  <> "      var roleSel = row.querySelector('.settings-row-actions select');\n"
  <> "      if (roleSel && !roleSel.disabled && isVisible(roleSel)) return roleSel;\n"
  <> "    }\n"
  <> "    // Wave 7 (F6b): the settings rows' Delete trigger carries\n"
  <> "    // danger-quiet; thread rows keep .danger. Either is a valid\n"
  <> "    // return target.\n"
  <> "    var trigger = row.querySelector('.row-controls .ctl.danger')\n"
  <> "      || row.querySelector('.row-controls .ctl.danger-quiet')\n"
  <> "      || row.querySelector('.settings-row-actions .ctl.danger-quiet')\n"
  <> "      || row.querySelector('.mcp-oauth-connection-row .ctl.danger-quiet')\n"
  <> "      || row.querySelector('.skill-file-actions .ctl.danger-quiet')\n"
  <> "      || row.querySelector('#account-sign-out-others')\n"
  <> "      || row.querySelector('.thread-main');\n"
  <> "    return trigger && !trigger.disabled && isVisible(trigger) ? trigger : null;\n"
  <> "  };\n"
  <> "  var sync = function () {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root) return;\n"
  <> "    var forms = root.querySelectorAll('form.inline-editor');\n"
  <> "    for (var i = 0; i < forms.length; i++) {\n"
  <> "      var form = forms[i];\n"
  <> "      var open = !form.hidden;\n"
  <> "      var wasOpen = !!form.__nexusOpen;\n"
  <> "      form.__nexusOpen = open;\n"
  <> "      if (open && !wasOpen) {\n"
  <> "        var input = form.querySelector('input');\n"
  <> "        var row = form.closest('.thread-row');\n"
  <> "        var ae = root.activeElement;\n"
  <> "        var ours =\n"
  <> "          (ae === null && (document.activeElement === document.body || document.activeElement === host)) ||\n"
  <> "          (row !== null && ae !== null && row.contains(ae) && !form.contains(ae));\n"
  <> "        if (input && ours) {\n"
  <> "          input.focus();\n"
  <> "          if (typeof input.select === 'function') input.select();\n"
  <> "        }\n"
  <> "      }\n"
  <> "    }\n"
  <> "    var confirms = root.querySelectorAll('.confirm-delete');\n"
  <> "    for (var j = 0; j < confirms.length; j++) {\n"
  <> "      var box = confirms[j];\n"
  <> "      var cOpen = !box.hidden && isVisible(box);\n"
  <> "      var cWasOpen = !!box.__nexusConfirmOpen;\n"
  <> "      box.__nexusConfirmOpen = cOpen;\n"
  <> "      var cRow = box.closest('.bot-row, .provider-row, .thread-row, .user-row, .api-key-row, .account-sessions-actions, .mcp-oauth-connection, .skill-file-item, .schedule-row');\n"
  <> "      var cAe = root.activeElement;\n"
  <> "      if (cOpen && !cWasOpen) {\n"
  <> "        var cOurs =\n"
  <> "          (cAe === null && (document.activeElement === document.body || document.activeElement === host)) ||\n"
  <> "          (cRow !== null && cAe !== null && cRow.contains(cAe) && !box.contains(cAe));\n"
  <> "        if (cOurs) {\n"
  <> "          box.__nexusReturnFocus =\n"
  <> "            cAe && cRow && cRow.contains(cAe)\n"
  <> "              ? cAe\n"
  <> "              : (cRow && (cRow.querySelector('.row-controls .ctl.danger')\n"
  <> "                || cRow.querySelector('.row-controls .ctl.danger-quiet')\n"
  <> "                || cRow.querySelector('.settings-row-actions .ctl.danger-quiet')\n"
  <> "                || cRow.querySelector('.mcp-oauth-connection-row .ctl.danger-quiet')\n"
  <> "                || cRow.querySelector('.skill-file-actions .ctl.danger-quiet')\n"
  <> "                || cRow.querySelector('.thread-main')));\n"
  <> "          var keepBtn = keepButtonOf(box);\n"
  <> "          if (keepBtn && !keepBtn.disabled) keepBtn.focus();\n"
  <> "        }\n"
  <> "      } else if (!cOpen && cWasOpen) {\n"
  <> "        var ret = confirmReturnTarget(box);\n"
  <> "        box.__nexusReturnFocus = null;\n"
  <> "        var lostFocus =\n"
  <> "          cAe === null || cAe === document.body || cAe === host || box.contains(cAe);\n"
  <> "        if (ret && lostFocus) ret.focus();\n"
  <> "      }\n"
  <> "    }\n"
  // wave7-recritique R3: the dialog discard-confirm strip gets the same
  // safe-action treatment — focus "Keep editing" when it mounts, restore
  // the arming focus (the ✕, the rail tab, the field the user Esc'd from)
  // when it unmounts. Unlike .confirm-delete the strip is conditionally
  // RENDERED, not hidden-toggled, so the close path runs from a
  // closure-held node (it is already detached when this observer fires).
  // This script is emitted BEFORE dialog_js, so on the patch batch that
  // unmounts strip and dialog together (Discard) this restore runs
  // first — that is the pinned order (web_test wave2 pins it). Keep
  // editing restores the arming focus directly. Discard splits: an
  // in-dialog arming target (✕, the Esc'd-from field) is disconnected
  // by then, so the isConnected guard defers to dialog_js's dialog-close
  // return focus; an OUTSIDE target (the rail tab a dirty switch armed
  // from) is still connected and wins deliberately — the user asked for
  // that tab — while dialog_js's own opener restore then no-ops (its
  // opener sits in the now-hidden old tab section) or is skipped by the
  // not-lost guard. Net outcome is identical in either observer order
  // for all current paths; if the emission order ever changes, revisit
  // this branch.
  <> "    var strip = null;\n"
  <> "    var strips = root.querySelectorAll('.discard-confirm');\n"
  <> "    for (var k = 0; k < strips.length; k++) {\n"
  <> "      if (isVisible(strips[k])) { strip = strips[k]; break; }\n"
  <> "    }\n"
  <> "    if (strip) {\n"
  <> "      if (!strip.__nexusOpen) {\n"
  <> "        strip.__nexusOpen = true;\n"
  <> "        var sAe = root.activeElement;\n"
  <> "        if (sAe && !strip.contains(sAe)) strip.__nexusReturnFocus = sAe;\n"
  <> "        // keepButtonOf skips Discard only because Discard carries\n"
  <> "        // .danger — without it the destructive button is the first\n"
  <> "        // button:not(.danger) match and strip mount would focus it.\n"
  <> "        var sKeep = keepButtonOf(strip);\n"
  <> "        if (sKeep && !sKeep.disabled) sKeep.focus();\n"
  <> "      }\n"
  <> "      lastStrip = strip;\n"
  <> "    } else if (lastStrip) {\n"
  <> "      lastStrip.__nexusOpen = false;\n"
  <> "      var sRet = lastStrip.__nexusReturnFocus;\n"
  <> "      lastStrip.__nexusReturnFocus = null;\n"
  <> "      var sAe2 = root.activeElement;\n"
  <> "      var sLost =\n"
  <> "        !sAe2 || sAe2 === document.body || sAe2 === host || lastStrip.contains(sAe2);\n"
  <> "      if (sRet && sRet.isConnected && !sRet.disabled && sLost\n"
  <> "        && isVisible(sRet)) {\n"
  <> "        sRet.focus();\n"
  <> "      }\n"
  <> "      lastStrip = null;\n"
  <> "    }\n"
  <> "    var resetForm = root.querySelector('form.user-reset-pw-form');\n"
  <> "    if (resetForm && isVisible(resetForm)) {\n"
  <> "      if (!resetForm.__nexusOpen) {\n"
  <> "        resetForm.__nexusOpen = true;\n"
  <> "        var rRow = resetForm.closest('.user-row');\n"
  <> "        var rAe = root.activeElement;\n"
  <> "        resetForm.__nexusReturnFocus =\n"
  <> "          (rAe && rRow && rRow.contains(rAe) && !resetForm.contains(rAe))\n"
  <> "            ? rAe\n"
  <> "            : (rRow && rRow.querySelector('[data-reset-pw-trigger]'));\n"
  <> "        var rInput = resetForm.querySelector('input[type=\"password\"], input');\n"
  <> "        if (rInput && !rInput.disabled) rInput.focus();\n"
  <> "      }\n"
  <> "      lastResetForm = resetForm;\n"
  <> "    } else if (lastResetForm) {\n"
  <> "      lastResetForm.__nexusOpen = false;\n"
  <> "      var rRet = lastResetForm.__nexusReturnFocus;\n"
  <> "      lastResetForm.__nexusReturnFocus = null;\n"
  <> "      var rAe2 = root.activeElement;\n"
  <> "      var rLost =\n"
  <> "        !rAe2 || rAe2 === document.body || rAe2 === host || lastResetForm.contains(rAe2);\n"
  <> "      if (rRet && rRet.isConnected && !rRet.disabled && rLost && isVisible(rRet)) {\n"
  <> "        rRet.focus();\n"
  <> "      }\n"
  <> "      lastResetForm = null;\n"
  <> "    }\n"
  <> "  };\n"
  <> "  var isTextInput = function (el) {\n"
  <> "    if (!el) return false;\n"
  <> "    if (el.isContentEditable) return true;\n"
  <> "    var tag = el.tagName ? el.tagName.toUpperCase() : '';\n"
  <> "    if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') return true;\n"
  <> "    return !!(el.closest && el.closest('[contenteditable=\"true\"], [contenteditable=\"\"]'));\n"
  <> "  };\n"
  <> "  document.addEventListener('keydown', function (e) {\n"
  <> "    if (e.key !== 'Escape' || e.defaultPrevented || e.isComposing) return;\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root || root.querySelector('dialog[open]')) return;\n"
  <> "    var t = (e.composedPath && e.composedPath()[0]) || root.activeElement || e.target;\n"
  <> "    if (t && t.closest && (t.closest('.combo-wrap') || t.closest('form.inline-editor:not([hidden])') || t.closest('form.user-reset-pw-form'))) return;\n"
  <> "    var box = t && t.closest ? t.closest('.confirm-delete') : null;\n"
  <> "    if (!box || box.hidden || !isVisible(box)) {\n"
  <> "      if (isTextInput(t)) return;\n"
  <> "      box = null;\n"
  <> "      var row = t && t.closest ? t.closest('.bot-row, .provider-row, .thread-row, .user-row, .api-key-row, .account-sessions-actions, .mcp-oauth-connection, .skill-file-item, .schedule-row') : null;\n"
  <> "      var rowBox = row ? row.querySelector('.confirm-delete:not([hidden])') : null;\n"
  <> "      if (rowBox && isVisible(rowBox)) {\n"
  <> "        box = rowBox;\n"
  <> "      } else {\n"
  <> "        var ae = root.activeElement;\n"
  <> "        var idle = !ae && (document.activeElement === document.body || document.activeElement === host);\n"
  <> "        if (idle) {\n"
  <> "          var all = root.querySelectorAll('.confirm-delete:not([hidden])');\n"
  <> "          for (var i = 0; i < all.length; i++) {\n"
  <> "            if (isVisible(all[i])) { box = all[i]; break; }\n"
  <> "          }\n"
  <> "        }\n"
  <> "      }\n"
  <> "    }\n"
  <> "    if (!box) return;\n"
  <> "    var keep = keepButtonOf(box);\n"
  <> "    if (!keep || keep.disabled) return;\n"
  <> "    e.preventDefault();\n"
  <> "    var ret = confirmReturnTarget(box);\n"
  <> "    keep.click();\n"
  <> "    if (ret) ret.focus();\n"
  <> "  });\n"
  <> "  var attached = false;\n"
  <> "  var attach = function () {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root || attached) return;\n"
  <> "    attached = true;\n"
  <> "    new MutationObserver(sync).observe(root, {\n"
  <> "      childList: true,\n"
  <> "      subtree: true,\n"
  <> "      attributes: true,\n"
  <> "      attributeFilter: ['hidden'],\n"
  <> "    });\n"
  <> "    root.addEventListener('keydown', function (e) {\n"
  <> "      if (e.key !== 'Escape') return;\n"
  <> "      var t = e.target;\n"
  <> "      var form = t && t.closest ? t.closest('form.inline-editor') : null;\n"
  <> "      if (form && !form.hidden) {\n"
  <> "        e.preventDefault();\n"
  <> "        var cancel = form.querySelector('button[type=\"button\"]');\n"
  <> "        var row = form.closest('.thread-row');\n"
  <> "        if (cancel) cancel.click();\n"
  <> "        var main = row && row.querySelector('.thread-main');\n"
  <> "        if (main) main.focus();\n"
  <> "        return;\n"
  <> "      }\n"
  <> "      var resetForm = t && t.closest ? t.closest('form.user-reset-pw-form') : null;\n"
  <> "      if (resetForm && isVisible(resetForm)) {\n"
  <> "        e.preventDefault();\n"
  <> "        var rCancel = resetForm.querySelector('button[type=\"button\"]');\n"
  <> "        var rRow = resetForm.closest('.user-row');\n"
  <> "        var rRet = resetForm.__nexusReturnFocus\n"
  <> "          || (rRow && rRow.querySelector('[data-reset-pw-trigger]'));\n"
  <> "        if (rCancel && !rCancel.disabled) rCancel.click();\n"
  <> "        if (rRet && rRet.isConnected && !rRet.disabled && isVisible(rRet)) rRet.focus();\n"
  <> "      }\n"
  <> "    });\n"
  <> "    sync();\n"
  <> "  };\n"
  <> "  host.addEventListener('lustre:mount', attach);\n"
  <> "  host.addEventListener('lustre:connect', attach);\n"
  <> "  attach();\n"
  <> "})();"
}

/// Modal dialog keyboard & focus management (Wave 5 F1): server-rendered
/// `<dialog open>` overlays (`tool_pop` and `info_pane`) do not go through
/// `showModal()`, so the browser does not automatically trap Tab, dismiss on
/// Escape, or restore focus on close. This static script observes open
/// dialogs inside the component's open shadow root:
/// - remembers the triggering element outside the dialog before opening;
/// - focuses the dialog's first focusable control (`.close`) on open;
/// - traps Tab / Shift+Tab within the topmost open dialog;
/// - triggers `.close.click()` on Escape;
/// - restores focus to the triggering element when the dialog closes.
/// Static and token-free.
fn dialog_js() -> String {
  "(function () {\n"
  <> "  'use strict';\n"
  <> "  var host = document.querySelector('lustre-server-component');\n"
  <> "  if (!host) return;\n"
  <> "  var FOCUSABLE = 'button:not([disabled]), [href], input:not([disabled]), select:not([disabled]), textarea:not([disabled]), summary, [tabindex]:not([tabindex=\"-1\"])';\n"
  <> "  var TRIGGER = 'button, [href], input, select, textarea, summary, [tabindex]';\n"
  <> "  var activeDialog = null;\n"
  <> "  var returnFocus = null;\n"
  <> "  var lastTrigger = null;\n"
  <> "  var topDialog = function (root) {\n"
  <> "    var dlgs = root.querySelectorAll('dialog[open]');\n"
  <> "    return dlgs.length ? dlgs[dlgs.length - 1] : null;\n"
  <> "  };\n"
  <> "  var getFocusables = function (dlg) {\n"
  <> "    return Array.prototype.filter.call(\n"
  <> "      dlg.querySelectorAll(FOCUSABLE),\n"
  <> "      function (el) {\n"
  <> "        if (el.hidden || (el.closest && el.closest('[hidden]'))) return false;\n"
  <> "        var cs = getComputedStyle(el);\n"
  <> "        if (cs.display === 'none' || cs.visibility === 'hidden') return false;\n"
  <> "        return el.offsetWidth > 0 || el.offsetHeight > 0 || el.getClientRects().length > 0;\n"
  <> "      },\n"
  <> "    );\n"
  <> "  };\n"
  <> "  var focusDialog = function (dlg) {\n"
  <> "    var preferred = dlg.querySelector('[data-dialog-autofocus]');\n"
  <> "    if (\n"
  <> "      preferred &&\n"
  <> "      !preferred.hidden &&\n"
  <> "      !preferred.disabled &&\n"
  <> "      !(preferred.closest && preferred.closest('[hidden]'))\n"
  <> "    ) {\n"
  <> "      preferred.focus();\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    var focusables = getFocusables(dlg);\n"
  <> "    if (focusables.length) {\n"
  <> "      focusables[0].focus();\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    if (!dlg.hasAttribute('tabindex')) dlg.setAttribute('tabindex', '-1');\n"
  <> "    dlg.focus();\n"
  <> "  };\n"
  <> "  var sync = function () {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root) return;\n"
  <> "    var current = topDialog(root);\n"
  <> "    if (current && current !== activeDialog) {\n"
  <> "      if (!activeDialog) {\n"
  <> "        var ae = root.activeElement;\n"
  <> "        if (ae && !current.contains(ae) && !(ae.closest && ae.closest('dialog'))) {\n"
  <> "          returnFocus = ae;\n"
  <> "        } else if (lastTrigger && lastTrigger.isConnected && !current.contains(lastTrigger)) {\n"
  <> "          returnFocus = lastTrigger;\n"
  <> "        } else {\n"
  <> "          returnFocus = null;\n"
  <> "        }\n"
  <> "      }\n"
  <> "      activeDialog = current;\n"
  <> "      if (!current.contains(root.activeElement)) focusDialog(current);\n"
  <> "    } else if (!current && activeDialog) {\n"
  <> "      activeDialog = null;\n"
  <> "      var target = returnFocus;\n"
  <> "      returnFocus = null;\n"
  <> "      var aeAfter = root.activeElement;\n"
  <> "      if (\n"
  <> "        target &&\n"
  <> "        target.isConnected &&\n"
  <> "        typeof target.focus === 'function' &&\n"
  <> "        (!aeAfter || aeAfter === document.body || aeAfter === host)\n"
  <> "      ) {\n"
  <> "        target.focus();\n"
  <> "      }\n"
  <> "    }\n"
  <> "  };\n"
  <> "  document.addEventListener('keydown', function (e) {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root) return;\n"
  <> "    var dlg = topDialog(root);\n"
  <> "    if (!dlg) return;\n"
  <> "    if (e.key === 'Escape') {\n"
  <> "      if (e.defaultPrevented) return;\n"
  <> "      e.preventDefault();\n"
  <> "      var closeBtn = dlg.querySelector('.close');\n"
  <> "      if (closeBtn) closeBtn.click();\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    if (e.key === 'Tab') {\n"
  <> "      var focusables = getFocusables(dlg);\n"
  <> "      if (!focusables.length) {\n"
  <> "        e.preventDefault();\n"
  <> "        if (!dlg.hasAttribute('tabindex')) dlg.setAttribute('tabindex', '-1');\n"
  <> "        dlg.focus();\n"
  <> "        return;\n"
  <> "      }\n"
  <> "      var first = focusables[0];\n"
  <> "      var last = focusables[focusables.length - 1];\n"
  <> "      var ae = root.activeElement;\n"
  <> "      if (!ae || !dlg.contains(ae)) {\n"
  <> "        e.preventDefault();\n"
  <> "        (e.shiftKey ? last : first).focus();\n"
  <> "        return;\n"
  <> "      }\n"
  <> "      if (e.shiftKey) {\n"
  <> "        if (ae === first) {\n"
  <> "          e.preventDefault();\n"
  <> "          last.focus();\n"
  <> "        }\n"
  <> "      } else {\n"
  <> "        if (ae === last) {\n"
  <> "          e.preventDefault();\n"
  <> "          first.focus();\n"
  <> "        }\n"
  <> "      }\n"
  <> "    }\n"
  <> "  });\n"
  <> "  var observed = new WeakSet();\n"
  <> "  var attach = function () {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root || observed.has(root)) return;\n"
  <> "    observed.add(root);\n"
  <> "    var rememberTrigger = function (e) {\n"
  <> "      if (activeDialog) return;\n"
  <> "      var t = e.target && e.target.closest ? e.target.closest(TRIGGER) : null;\n"
  <> "      if (t && !t.closest('dialog')) lastTrigger = t;\n"
  <> "    };\n"
  <> "    root.addEventListener('focusin', rememberTrigger, true);\n"
  <> "    root.addEventListener('pointerdown', rememberTrigger, true);\n"
  <> "    new MutationObserver(sync).observe(root, {\n"
  <> "      childList: true,\n"
  <> "      subtree: true,\n"
  <> "      attributes: true,\n"
  <> "      attributeFilter: ['open'],\n"
  <> "    });\n"
  <> "    sync();\n"
  <> "  };\n"
  <> "  host.addEventListener('lustre:mount', attach);\n"
  <> "  host.addEventListener('lustre:connect', attach);\n"
  <> "  attach();\n"
  <> "})();"
}

/// Full-screen inline Settings editor keyboard & focus management (Phase 2):
/// - Autofocuses `[data-editor-autofocus]` (or first focusable form input)
///   when `[data-settings-editor="true"]` mounts, and resets outer
///   `#layout.settings-mode` scroll to top so the editor header is visible.
/// - Restores focus to the trigger when the editor unmounts (unless focus
///   already moved intentionally, e.g. to a settings rail tab).
/// - Moves focus to the first newly `aria-invalid="true"` field (or first
///   focusable descendant for `.tool-picker`) on failed submit.
/// - Handles `Mod+Enter` and `Mod+S` (with `preventDefault()`) to submit the
///   active full-screen editor's form when its submit button is enabled.
/// - Handles `Escape` to trigger the dirty-guarded `[data-editor-back="true"]`
///   action when not inside an open combobox or `<select>`.
/// - Prevents `Enter` inside `.tool-picker-filter` from submitting the form.
/// - Handles `ArrowRight`/`ArrowLeft`/`Home`/`End` across `.editor-tablist`
///   sub-tabs (Bot General / Tools / Workspace).
/// Static and token-free.
fn settings_editor_js() -> String {
  "(function () {\n"
  <> "  'use strict';\n"
  <> "  var host = document.querySelector('lustre-server-component');\n"
  <> "  if (!host) return;\n"
  <> "  var FOCUSABLE = 'input:not([disabled]):not([type=\"hidden\"]), select:not([disabled]), textarea:not([disabled]), button:not([disabled]), [href], summary, [tabindex]:not([tabindex=\"-1\"])';\n"
  <> "  var TRIGGER = 'button, [href], input, select, textarea, summary, [tabindex]';\n"
  <> "  var activeEditor = null;\n"
  <> "  var returnFocus = null;\n"
  <> "  var returnFocusId = '';\n"
  <> "  var returnFocusLabel = '';\n"
  <> "  var lastTrigger = null;\n"
  <> "  var lastTriggerId = '';\n"
  <> "  var lastTriggerLabel = '';\n"
  <> "  var isVisible = function (el) {\n"
  <> "    if (!el || el.hidden || (el.closest && el.closest('[hidden]'))) return false;\n"
  <> "    var cs = getComputedStyle(el);\n"
  <> "    if (cs.display === 'none' || cs.visibility === 'hidden') return false;\n"
  <> "    return el.offsetWidth > 0 || el.offsetHeight > 0 || el.getClientRects().length > 0;\n"
  <> "  };\n"
  <> "  var findEditor = function (root) {\n"
  <> "    var eds = root.querySelectorAll('[data-settings-editor=\"true\"]');\n"
  <> "    for (var i = 0; i < eds.length; i++) {\n"
  <> "      if (isVisible(eds[i])) return eds[i];\n"
  <> "    }\n"
  <> "    return null;\n"
  <> "  };\n"
  <> "  var focusEditor = function (ed) {\n"
  <> "    var preferred = ed.querySelector('[data-editor-autofocus]');\n"
  <> "    if (preferred && !preferred.disabled && isVisible(preferred)) {\n"
  <> "      preferred.focus();\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    var form = ed.querySelector('form');\n"
  <> "    var scope = form || ed;\n"
  <> "    var list = scope.querySelectorAll(FOCUSABLE);\n"
  <> "    for (var i = 0; i < list.length; i++) {\n"
  <> "      if (isVisible(list[i])) { list[i].focus(); return; }\n"
  <> "    }\n"
  <> "  };\n"
  <> "  var resolveReturnFocus = function (root, el, id, label) {\n"
  <> "    if (el && el.isConnected && isVisible(el)) return el;\n"
  <> "    if (id) {\n"
  <> "      var byId = root.getElementById(id);\n"
  <> "      if (byId && isVisible(byId)) return byId;\n"
  <> "    }\n"
  <> "    if (label) {\n"
  <> "      var btns = root.querySelectorAll('button[aria-label]');\n"
  <> "      for (var i = 0; i < btns.length; i++) {\n"
  <> "        if (btns[i].getAttribute('aria-label') === label && isVisible(btns[i])) return btns[i];\n"
  <> "      }\n"
  <> "    }\n"
  <> "    return null;\n"
  <> "  };\n"
  <> "  var sync = function () {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root) return;\n"
  <> "    var current = findEditor(root);\n"
  <> "    if (current && current !== activeEditor) {\n"
  <> "      if (!activeEditor) {\n"
  <> "        var ae = root.activeElement;\n"
  <> "        if (ae && !current.contains(ae)) {\n"
  <> "          returnFocus = ae;\n"
  <> "          returnFocusId = ae.id || '';\n"
  <> "          returnFocusLabel = (ae.getAttribute && ae.getAttribute('aria-label')) || '';\n"
  <> "        } else if (lastTrigger && !current.contains(lastTrigger)) {\n"
  <> "          returnFocus = lastTrigger;\n"
  <> "          returnFocusId = lastTriggerId;\n"
  <> "          returnFocusLabel = lastTriggerLabel;\n"
  <> "        } else {\n"
  <> "          returnFocus = null;\n"
  <> "          returnFocusId = '';\n"
  <> "          returnFocusLabel = '';\n"
  <> "        }\n"
  <> "      }\n"
  <> "      activeEditor = current;\n"
  <> "      var layout = root.getElementById('layout');\n"
  <> "      if (layout && layout.classList.contains('settings-mode')) layout.scrollTop = 0;\n"
  <> "      if (!current.contains(root.activeElement)) focusEditor(current);\n"
  <> "    } else if (!current && activeEditor) {\n"
  <> "      activeEditor = null;\n"
  <> "      var target = resolveReturnFocus(root, returnFocus, returnFocusId, returnFocusLabel);\n"
  <> "      returnFocus = null;\n"
  <> "      returnFocusId = '';\n"
  <> "      returnFocusLabel = '';\n"
  <> "      var aeAfter = root.activeElement;\n"
  <> "      if (\n"
  <> "        target &&\n"
  <> "        typeof target.focus === 'function' &&\n"
  <> "        (!aeAfter || aeAfter === document.body || aeAfter === host)\n"
  <> "      ) {\n"
  <> "        target.focus();\n"
  <> "      }\n"
  <> "    }\n"
  <> "  };\n"
  <> "  document.addEventListener('keydown', function (e) {\n"
  <> "    if (e.isComposing) return;\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root || root.querySelector('dialog[open]')) return;\n"
  <> "    var ed = findEditor(root);\n"
  <> "    if (!ed) return;\n"
  <> "    if (\n"
  <> "      !e.defaultPrevented &&\n"
  <> "      (e.metaKey || e.ctrlKey) &&\n"
  <> "      !e.altKey &&\n"
  <> "      !e.shiftKey &&\n"
  <> "      (e.key === 'Enter' || e.key === 's' || e.key === 'S')\n"
  <> "    ) {\n"
  <> "      if (e.key === 's' || e.key === 'S') e.preventDefault();\n"
  <> "      if (e.repeat) return;\n"
  <> "      var aeMod = root.activeElement;\n"
  <> "      var modFileEd = aeMod && aeMod.closest ? aeMod.closest('#skill-file-editor') : null;\n"
  <> "      if (modFileEd && ed.contains(modFileEd)) {\n"
  <> "        var saveFileBtn = modFileEd.querySelector('#save-skill-file');\n"
  <> "        if (saveFileBtn && !saveFileBtn.disabled) {\n"
  <> "          e.preventDefault();\n"
  <> "          saveFileBtn.click();\n"
  <> "        }\n"
  <> "        return;\n"
  <> "      }\n"
  <> "      var form = ed.querySelector('form.settings-editor-form');\n"
  <> "      var submitBtn =\n"
  <> "        form && form.querySelector('.settings-editor-foot button[type=\"submit\"]');\n"
  <> "      if (form && submitBtn && !submitBtn.disabled) {\n"
  <> "        e.preventDefault();\n"
  <> "        if (typeof form.requestSubmit === 'function') form.requestSubmit(submitBtn);\n"
  <> "        else submitBtn.click();\n"
  <> "      }\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    if (e.key === 'Enter') {\n"
  <> "      var aeEnter = root.activeElement;\n"
  <> "      if (\n"
  <> "        aeEnter &&\n"
  <> "        aeEnter.tagName === 'INPUT' &&\n"
  <> "        aeEnter.closest &&\n"
  <> "        (aeEnter.closest('.tool-picker-filter') || aeEnter.closest('#skill-file-editor'))\n"
  <> "      ) {\n"
  <> "        e.preventDefault();\n"
  <> "        return;\n"
  <> "      }\n"
  <> "    }\n"
  <> "    if (e.key === 'Escape' && !e.repeat && !e.metaKey && !e.ctrlKey && !e.altKey) {\n"
  <> "      if (e.defaultPrevented || ed.querySelector('.combo-list.open')) return;\n"
  <> "      var t = (e.composedPath && e.composedPath()[0]) || root.activeElement || e.target;\n"
  <> "      if (t && t.tagName && t.tagName.toUpperCase() === 'SELECT') return;\n"
  <> "      var fileEd = ed.querySelector('#skill-file-editor');\n"
  <> "      if (fileEd && isVisible(fileEd) && t && fileEd.contains(t)) {\n"
  <> "        var fileItem = fileEd.closest('.skill-file-item');\n"
  <> "        var rowToggle = fileItem && fileItem.querySelector('.skill-file-toggle');\n"
  <> "        var cancelFileBtn = fileEd.querySelector('#cancel-skill-file');\n"
  <> "        if (cancelFileBtn && !cancelFileBtn.disabled) {\n"
  <> "          e.preventDefault();\n"
  <> "          var returnBtn = rowToggle || ed.querySelector('#add-skill-file');\n"
  <> "          if (returnBtn && !returnBtn.disabled) returnBtn.focus();\n"
  <> "          cancelFileBtn.click();\n"
  <> "          return;\n"
  <> "        }\n"
  <> "        if (rowToggle && !rowToggle.disabled) {\n"
  <> "          e.preventDefault();\n"
  <> "          rowToggle.focus();\n"
  <> "          rowToggle.click();\n"
  <> "          return;\n"
  <> "        }\n"
  <> "      }\n"
  <> "      var backBtn = ed.querySelector('[data-editor-back=\"true\"]');\n"
  <> "      if (backBtn && !backBtn.disabled) {\n"
  <> "        e.preventDefault();\n"
  <> "        backBtn.click();\n"
  <> "      }\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    if (\n"
  <> "      e.key === 'ArrowRight' ||\n"
  <> "      e.key === 'ArrowLeft' ||\n"
  <> "      e.key === 'Home' ||\n"
  <> "      e.key === 'End'\n"
  <> "    ) {\n"
  <> "      if (e.altKey || e.ctrlKey || e.metaKey || e.shiftKey) return;\n"
  <> "      var aeTab = root.activeElement;\n"
  <> "      if (aeTab && aeTab.getAttribute && aeTab.getAttribute('role') === 'tab') {\n"
  <> "        var list = aeTab.closest('.editor-tablist[role=\"tablist\"]');\n"
  <> "        if (list && ed.contains(list)) {\n"
  <> "          var tabs = Array.prototype.slice.call(\n"
  <> "            list.querySelectorAll('[role=\"tab\"]:not([disabled])'),\n"
  <> "          );\n"
  <> "          var idx = tabs.indexOf(aeTab);\n"
  <> "          if (idx !== -1 && tabs.length > 1) {\n"
  <> "            e.preventDefault();\n"
  <> "            var nextIdx =\n"
  <> "              e.key === 'ArrowRight'\n"
  <> "                ? (idx + 1) % tabs.length\n"
  <> "                : e.key === 'ArrowLeft'\n"
  <> "                  ? (idx - 1 + tabs.length) % tabs.length\n"
  <> "                  : e.key === 'Home'\n"
  <> "                    ? 0\n"
  <> "                    : tabs.length - 1;\n"
  <> "            tabs[nextIdx].click();\n"
  <> "            tabs[nextIdx].focus();\n"
  <> "            return;\n"
  <> "          }\n"
  <> "        }\n"
  <> "      }\n"
  <> "    }\n"
  <> "  });\n"
  <> "  var observed = new WeakSet();\n"
  <> "  var attach = function () {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root || observed.has(root)) return;\n"
  <> "    observed.add(root);\n"
  <> "    var rememberTrigger = function (e) {\n"
  <> "      if (activeEditor) return;\n"
  <> "      var t = e.target && e.target.closest ? e.target.closest(TRIGGER) : null;\n"
  <> "      if (t && !t.closest('[data-settings-editor=\"true\"]')) {\n"
  <> "        lastTrigger = t;\n"
  <> "        lastTriggerId = t.id || '';\n"
  <> "        lastTriggerLabel = (t.getAttribute && t.getAttribute('aria-label')) || '';\n"
  <> "      }\n"
  <> "    };\n"
  <> "    root.addEventListener('focusin', rememberTrigger, true);\n"
  <> "    root.addEventListener('pointerdown', rememberTrigger, true);\n"
  <> "    new MutationObserver(function (muts) {\n"
  <> "      var r = host.shadowRoot;\n"
  <> "      if (!r) return;\n"
  <> "      var ed = findEditor(r);\n"
  <> "      if (!ed) return;\n"
  <> "      var hit = null;\n"
  <> "      for (var i = 0; i < muts.length; i++) {\n"
  <> "        var m = muts[i];\n"
  <> "        if (\n"
  <> "          m.type === 'attributes' &&\n"
  <> "          m.attributeName === 'aria-invalid' &&\n"
  <> "          m.target.getAttribute &&\n"
  <> "          m.target.getAttribute('aria-invalid') === 'true' &&\n"
  <> "          ed.contains(m.target)\n"
  <> "        ) {\n"
  <> "          hit = m.target;\n"
  <> "          break;\n"
  <> "        }\n"
  <> "      }\n"
  <> "      if (!hit) return;\n"
  <> "      var det = hit.closest ? hit.closest('details') : null;\n"
  <> "      if (det && !det.open) det.open = true;\n"
  <> "      var ae = r.activeElement;\n"
  <> "      if (ae === hit || (ae && hit.contains(ae))) return;\n"
  <> "      var focusTarget = hit.matches && hit.matches(FOCUSABLE)\n"
  <> "        ? hit\n"
  <> "        : hit.querySelector\n"
  <> "          ? hit.querySelector(FOCUSABLE)\n"
  <> "          : null;\n"
  <> "      if (focusTarget && typeof focusTarget.focus === 'function') focusTarget.focus();\n"
  <> "    }).observe(root, {\n"
  <> "      attributes: true,\n"
  <> "      attributeFilter: ['aria-invalid'],\n"
  <> "      subtree: true,\n"
  <> "    });\n"
  <> "    new MutationObserver(sync).observe(root, {\n"
  <> "      childList: true,\n"
  <> "      subtree: true,\n"
  <> "      attributes: true,\n"
  <> "      attributeFilter: ['hidden'],\n"
  <> "    });\n"
  <> "    sync();\n"
  <> "  };\n"
  <> "  host.addEventListener('lustre:mount', attach);\n"
  <> "  host.addEventListener('lustre:connect', attach);\n"
  <> "  attach();\n"
  <> "})();"
}

/// Global operator keyboard shortcuts (Wave 6 F19; Settings polish F13):
/// - `/` (outside inputs) or `Mod+K` (`Cmd+K` / `Ctrl+K`): focus `#tag-filter`
///   (opening the mobile drawer first when `#sidebar` is collapsed);
/// - `Mod+,` (`Cmd+,` / `Ctrl+,`): toggle Settings (`#settings`);
/// - `n` (outside inputs): start a new thread (`#new-thread`);
/// - `i` (outside inputs): open Thread Info (`#info-btn`);
/// - `?` (outside inputs): toggle the compact `#shortcuts-legend` disclosure;
/// - `Escape`: defers to `dialog_js` (open `<dialog>`), `settings_editor_js`
///   (open full-screen Settings editors), `inline_focus_js` (open inline
///   sidebar editors), and `combobox_js` (`.combo-wrap`) so `Escape` is never
///   double-handled; otherwise dismisses the mobile sidebar drawer (restoring
///   focus to `#drawer-toggle`), collapses `#shortcuts-legend` when focused
///   inside it, returns to Chat (`#settings`) when in Settings outside inputs
///   with no active full-screen editor, or clicks `#stop` while
///   streaming/compacting when outside inputs (or in an empty `#input`).
/// Static and token-free.
fn shortcuts_js() -> String {
  "(function () {\n"
  <> "  'use strict';\n"
  <> "  var host = document.querySelector('lustre-server-component');\n"
  <> "  if (!host) return;\n"
  <> "  var pendingObs = null;\n"
  <> "  var pendingTimer = null;\n"
  <> "  var cancelPending = function () {\n"
  <> "    if (pendingObs) { pendingObs.disconnect(); pendingObs = null; }\n"
  <> "    if (pendingTimer) { clearTimeout(pendingTimer); pendingTimer = null; }\n"
  <> "  };\n"
  <> "  var isVisible = function (el) {\n"
  <> "    if (!el || el.hidden) return false;\n"
  <> "    var cs = getComputedStyle(el);\n"
  <> "    if (cs.display === 'none' || cs.visibility === 'hidden') return false;\n"
  <> "    return el.offsetWidth > 0 || el.offsetHeight > 0 || el.getClientRects().length > 0;\n"
  <> "  };\n"
  <> "  var isTyping = function (el) {\n"
  <> "    if (!el) return false;\n"
  <> "    if (el.isContentEditable) return true;\n"
  <> "    var tag = el.tagName ? el.tagName.toUpperCase() : '';\n"
  <> "    if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') return true;\n"
  <> "    return !!(el.closest && el.closest('[contenteditable=\"true\"], [contenteditable=\"\"]'));\n"
  <> "  };\n"
  <> "  var hasActiveSettingsEditor = function (root) {\n"
  <> "    var eds = root.querySelectorAll('[data-settings-editor=\"true\"]');\n"
  <> "    for (var i = 0; i < eds.length; i++) {\n"
  <> "      if (isVisible(eds[i]) && !(eds[i].closest && eds[i].closest('[hidden]'))) return true;\n"
  <> "    }\n"
  <> "    return false;\n"
  <> "  };\n"
  <> "  var waitForVisible = function (root, findEl, action) {\n"
  <> "    cancelPending();\n"
  <> "    var el = findEl();\n"
  <> "    if (el && isVisible(el)) {\n"
  <> "      action(el);\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    var toggle = root.getElementById('drawer-toggle');\n"
  <> "    var layout = root.getElementById('layout');\n"
  <> "    if (!toggle || !layout || layout.classList.contains('drawer-open')) return;\n"
  <> "    toggle.click();\n"
  <> "    pendingObs = new MutationObserver(function () {\n"
  <> "      var target = findEl();\n"
  <> "      if (target && isVisible(target)) {\n"
  <> "        cancelPending();\n"
  <> "        action(target);\n"
  <> "      }\n"
  <> "    });\n"
  <> "    pendingObs.observe(layout, { attributes: true, attributeFilter: ['class'] });\n"
  <> "    pendingTimer = setTimeout(cancelPending, 600);\n"
  <> "  };\n"
  <> "  var focusFilter = function (root) {\n"
  <> "    waitForVisible(\n"
  <> "      root,\n"
  <> "      function () { return root.getElementById('tag-filter'); },\n"
  <> "      function (filter) {\n"
  <> "        filter.focus();\n"
  <> "        if (typeof filter.select === 'function') filter.select();\n"
  <> "      },\n"
  <> "    );\n"
  <> "  };\n"
  <> "  var toggleLegend = function (root) {\n"
  <> "    var legend = root.getElementById('shortcuts-legend');\n"
  <> "    // Direct toggle: the legend lives in the always-rendered sidebar, so\n"
  <> "    // when it is not visible (mobile drawer closed) `?` no-ops — it must\n"
  <> "    // not force the drawer open as a side effect, and no deferred\n"
  <> "    // MutationObserver window can fire after the user has moved on\n"
  <> "    // (OCR Wave 6).\n"
  <> "    if (!legend || !isVisible(legend)) return;\n"
  <> "    legend.open = !legend.open;\n"
  <> "    if (legend.open && typeof legend.scrollIntoView === 'function') {\n"
  <> "      legend.scrollIntoView({ block: 'nearest' });\n"
  <> "    }\n"
  <> "    var summary = legend.querySelector('summary');\n"
  <> "    if (summary && typeof summary.focus === 'function') summary.focus();\n"
  <> "  };\n"
  <> "  document.addEventListener('keydown', function (e) {\n"
  <> "    if (e.isComposing || e.defaultPrevented) return;\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root) return;\n"
  <> "    // Dialogs are owned by dialog_js (Escape + Tab trap); never leak shortcuts behind them.\n"
  <> "    if (root.querySelector('dialog[open]')) return;\n"
  <> "    var t = (e.composedPath && e.composedPath()[0]) || root.activeElement || e.target;\n"
  <> "    var layout = root.getElementById('layout');\n"
  <> "    var inSettings = !!(layout && layout.classList.contains('settings-mode'));\n"
  <> "    if (e.key === 'Escape' && !e.repeat && !e.metaKey && !e.ctrlKey && !e.altKey) {\n"
  <> "      var inlineForm = t && t.closest ? t.closest('form.inline-editor') : null;\n"
  <> "      if (inlineForm && !inlineForm.hidden) return;\n"
  <> "      if (t && t.closest && t.closest('form.user-reset-pw-form')) return;\n"
  <> "      if (t && t.closest && t.closest('.combo-wrap')) return;\n"
  <> "      if (layout && layout.classList.contains('drawer-open')) {\n"
  <> "        e.preventDefault();\n"
  <> "        var closeDrawer = root.getElementById('drawer-close');\n"
  <> "        if (closeDrawer) closeDrawer.click();\n"
  <> "        var toggle = root.getElementById('drawer-toggle');\n"
  <> "        if (toggle && typeof toggle.focus === 'function') toggle.focus();\n"
  <> "        return;\n"
  <> "      }\n"
  <> "      var legend = root.getElementById('shortcuts-legend');\n"
  <> "      if (legend && legend.open && t && legend.contains(t)) {\n"
  <> "        e.preventDefault();\n"
  <> "        legend.open = false;\n"
  <> "        var summary = legend.querySelector('summary');\n"
  <> "        if (summary && typeof summary.focus === 'function') summary.focus();\n"
  <> "        return;\n"
  <> "      }\n"
  <> "      if (inSettings) {\n"
  <> "        if (!hasActiveSettingsEditor(root) && !isTyping(t)) {\n"
  <> "          var settingsBtn = root.getElementById('settings');\n"
  <> "          if (settingsBtn && !settingsBtn.disabled) {\n"
  <> "            e.preventDefault();\n"
  <> "            settingsBtn.click();\n"
  <> "          }\n"
  <> "        }\n"
  <> "        return;\n"
  <> "      }\n"
  <> "      var stopBtn = root.getElementById('stop');\n"
  <> "      if (\n"
  <> "        stopBtn &&\n"
  <> "        !stopBtn.hidden &&\n"
  <> "        !stopBtn.disabled &&\n"
  <> "        (!isTyping(t) || (t && t.id === 'input' && t.value === ''))\n"
  <> "      ) {\n"
  <> "        e.preventDefault();\n"
  <> "        stopBtn.click();\n"
  <> "      }\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    // Mod+, (Cmd+, / Ctrl+,): toggle Settings from anywhere (except open dialogs).\n"
  <> "    if (\n"
  <> "      !e.repeat &&\n"
  <> "      (e.metaKey || e.ctrlKey) &&\n"
  <> "      !e.altKey &&\n"
  <> "      !e.shiftKey &&\n"
  <> "      e.key === ','\n"
  <> "    ) {\n"
  <> "      var toggleSettingsBtn = root.getElementById('settings');\n"
  <> "      if (toggleSettingsBtn && !toggleSettingsBtn.disabled) {\n"
  <> "        e.preventDefault();\n"
  <> "        toggleSettingsBtn.click();\n"
  <> "      }\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    if (inSettings) return;\n"
  <> "    // Mod+K (Cmd+K / Ctrl+K): focus the sidebar thread filter even from #input.\n"
  <> "    if (\n"
  <> "      (e.metaKey || e.ctrlKey) &&\n"
  <> "      !e.altKey &&\n"
  <> "      !e.shiftKey &&\n"
  <> "      e.key &&\n"
  <> "      e.key.toLowerCase() === 'k'\n"
  <> "    ) {\n"
  <> "      e.preventDefault();\n"
  <> "      focusFilter(root);\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    // Single-key non-input shortcuts: never hijack typing or modified chords.\n"
  <> "    if (e.metaKey || e.ctrlKey || e.altKey || isTyping(t)) return;\n"
  <> "    if (e.key === '/') {\n"
  <> "      e.preventDefault();\n"
  <> "      focusFilter(root);\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    if (e.key === 'n' && !e.shiftKey) {\n"
  <> "      var newBtn = root.getElementById('new-thread');\n"
  <> "      if (newBtn && !newBtn.disabled) {\n"
  <> "        e.preventDefault();\n"
  <> "        newBtn.click();\n"
  <> "        requestAnimationFrame(function () {\n"
  <> "          var input = root.getElementById('input');\n"
  <> "          if (input && !input.disabled && typeof input.focus === 'function') input.focus();\n"
  <> "        });\n"
  <> "      }\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    if (e.key === 'i' && !e.shiftKey) {\n"
  <> "      var infoBtn = root.getElementById('info-btn');\n"
  <> "      if (infoBtn && !infoBtn.disabled) {\n"
  <> "        e.preventDefault();\n"
  <> "        infoBtn.click();\n"
  <> "      }\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    if (e.key === '?') {\n"
  <> "      e.preventDefault();\n"
  <> "      toggleLegend(root);\n"
  <> "    }\n"
  <> "  });\n"
  <> "})();"
}

/// Mobile/touch composer placeholder swap: the server-rendered placeholder
/// carries desktop keyboard hints (`Enter · Shift+Enter for a new line`,
/// `(Enter to send)`), while `#input` carries its concise mobile copy in
/// `data-mobile-placeholder` (set alongside `placeholder` in `nexus/ui`,
/// avoiding cross-module string matching). On narrow or coarse-pointer
/// viewports this static helper swaps to `data-mobile-placeholder` and
/// restores the original text if the viewport widens back to desktop.
fn composer_placeholder_js() -> String {
  "(function () {\n"
  <> "  'use strict';\n"
  <> "  var host = document.querySelector('lustre-server-component');\n"
  <> "  if (!host || !window.matchMedia) return;\n"
  <> "  var mq = window.matchMedia('(max-width: 900px), (pointer: coarse)');\n"
  <> "  var sync = function () {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    var input = root && root.getElementById('input');\n"
  <> "    if (!input) return;\n"
  <> "    var mobile = input.getAttribute('data-mobile-placeholder');\n"
  <> "    var cur = input.getAttribute('placeholder') || '';\n"
  <> "    if (mq.matches && mobile !== null) {\n"
  <> "      if (cur !== mobile) {\n"
  <> "        if (cur !== input.__nexusMobilePlaceholder) {\n"
  <> "          input.setAttribute('data-desktop-placeholder', cur);\n"
  <> "        }\n"
  <> "        input.__nexusMobilePlaceholder = mobile;\n"
  <> "        input.setAttribute('placeholder', mobile);\n"
  <> "      }\n"
  <> "    } else {\n"
  <> "      var orig = input.getAttribute('data-desktop-placeholder');\n"
  <> "      if (orig !== null) {\n"
  <> "        if (cur === input.__nexusMobilePlaceholder) {\n"
  <> "          input.setAttribute('placeholder', orig);\n"
  <> "        }\n"
  <> "        input.removeAttribute('data-desktop-placeholder');\n"
  <> "      }\n"
  <> "      input.__nexusMobilePlaceholder = null;\n"
  <> "    }\n"
  <> "  };\n"
  <> "  var attach = function () {\n"
  <> "    var root = host.shadowRoot;\n"
  <> "    if (!root || host.__nexusPlaceholder) return;\n"
  <> "    host.__nexusPlaceholder = true;\n"
  <> "    new MutationObserver(sync).observe(root, {\n"
  <> "      subtree: true,\n"
  <> "      childList: true,\n"
  <> "      attributeFilter: ['placeholder', 'data-mobile-placeholder'],\n"
  <> "    });\n"
  <> "    sync();\n"
  <> "  };\n"
  <> "  if (mq.addEventListener) mq.addEventListener('change', sync);\n"
  <> "  else if (mq.addListener) mq.addListener(sync);\n"
  <> "  host.addEventListener('lustre:mount', attach);\n"
  <> "  host.addEventListener('lustre:connect', attach);\n"
  <> "  attach();\n"
  <> "})();"
}

/// The bot forms' model combobox (ui_settings): the server renders the
/// suggestion list inside the field's `.combo-wrap`; this script gives it
/// native-picker behaviour WITHOUT the browser's datalist popup — open on
/// focus, filter as you type, pick with a click, keyboard-pick with
/// ArrowDown/ArrowUp (Enter/Space activate the focused option), Escape or
/// an outside click closes. Delegated on `document` with `composedPath()`:
/// the app lives in the component's (open) shadow root, so real targets
/// ride the path. Nothing is built from data — the list is
/// server-rendered hostile text; the script only toggles classes and
/// reads `data-value` into the field's value. Static and token-free.
fn combobox_js() -> String {
  "(function () {\n"
  <> "  'use strict';\n"
  <> "  var target = function (e) { return e.composedPath()[0]; };\n"
  <> "  var closest = function (el, sel) {\n"
  <> "    return el && el.closest ? el.closest(sel) : null;\n"
  <> "  };\n"
  <> "  var wrapOf = function (el) { return closest(el, '.combo-wrap'); };\n"
  <> "  var listOf = function (wrap) { return wrap.querySelector('.combo-list'); };\n"
  <> "  var fieldOf = function (wrap) { return wrap.querySelector('input.combo'); };\n"
  <> "  // Wraps the user explicitly closed (pick, Escape, a closing click):\n"
  <> "  // re-render observers must not re-open them until focus or typing\n"
  <> "  // returns to the field.\n"
  <> "  var suppressed = new WeakSet();\n"
  <> "  var closeAll = function () {\n"
  <> "    // The lists live inside the component's shadow root: a plain\n"
  <> "    // document.querySelectorAll would close nothing.\n"
  <> "    document.querySelectorAll('lustre-server-component').forEach(\n"
  <> "      function (h) {\n"
  <> "        var root = h.shadowRoot;\n"
  <> "        if (!root) return;\n"
  <> "        // Route every close through setOpen: the class is not the\n"
  <> "        // only state — the field's aria-expanded and the list's\n"
  <> "        // aria-hidden must reset with it (Wave 4, F13), and a bare\n"
  <> "        // classList.remove would leave both stale across re-renders.\n"
  <> "        root.querySelectorAll('.combo-list.open').forEach(\n"
  <> "          function (l) {\n"
  <> "            var w = closest(l, '.combo-wrap');\n"
  <> "            if (w) setOpen(w, false);\n"
  <> "          },\n"
  <> "        );\n"
  <> "      },\n"
  <> "    );\n"
  <> "  };\n"
  <> "  var setOpen = function (wrap, on) {\n"
  <> "    var l = listOf(wrap);\n"
  <> "    if (!l) return;\n"
  <> "    l.classList.toggle('open', on);\n"
  <> "    l.setAttribute('aria-hidden', on ? 'false' : 'true');\n"
  <> "    // Wave 4 (F13): the field's aria-expanded rides the same transition.\n"
  <> "    // The server renders a CONSTANT aria-expanded=\"false\" (no diff on\n"
  <> "    // re-render), so this client-managed value is never clobbered.\n"
  <> "    var f = fieldOf(wrap);\n"
  <> "    if (f) f.setAttribute('aria-expanded', on ? 'true' : 'false');\n"
  <> "  };\n"
  <> "  // The focus-walked option is the active choice: mirror it into\n"
  <> "  // aria-selected so SR users hear which row Enter will pick.\n"
  <> "  var markSelected = function (l, opt) {\n"
  <> "    l.querySelectorAll('[role=option]').forEach(function (b) {\n"
  <> "      b.setAttribute('aria-selected', b === opt ? 'true' : 'false');\n"
  <> "    });\n"
  <> "  };\n"
  <> "  var filter = function (wrap) {\n"
  <> "    var l = listOf(wrap);\n"
  <> "    if (!l) return;\n"
  <> "    var q = fieldOf(wrap).value.trim().toLowerCase();\n"
  <> "    var hits = 0;\n"
  <> "    l.querySelectorAll('button[data-value]').forEach(function (b) {\n"
  <> "      var hit = q === '' ||\n"
  <> "        b.getAttribute('data-value').toLowerCase().indexOf(q) !== -1;\n"
  <> "      b.classList.toggle('hide', !hit);\n"
  <> "      if (hit) hits += 1;\n"
  <> "    });\n"
  <> "    l.classList.toggle('empty', hits === 0);\n"
  <> "  };\n"
  <> "  var openIfFocused = function (wrap) {\n"
  <> "    var field = fieldOf(wrap);\n"
  <> "    if (wrap.getRootNode().activeElement !== field) return;\n"
  <> "    if (suppressed.has(wrap)) return;\n"
  <> "    setOpen(wrap, true);\n"
  <> "    filter(wrap);\n"
  <> "  };\n"
  <> "  document.addEventListener('focusin', function (e) {\n"
  <> "    var t = target(e);\n"
  <> "    // An option gained focus (the Arrow walk below): announce it.\n"
  <> "    var opt = closest(t, '.combo-list [role=option]');\n"
  <> "    if (opt) {\n"
  <> "      markSelected(opt.closest('.combo-list'), opt);\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    var w = closest(t, '.combo-wrap');\n"
  <> "    if (w && closest(t, 'input.combo')) {\n"
  <> "      // Focus arriving from outside the wrap is a fresh visit —\n"
  <> "      // forget an earlier Escape/pick close. Focus moving WITHIN the\n"
  <> "      // wrap (Escape handing focus back to the field) keeps it.\n"
  <> "      if (e.relatedTarget && !wrapOf(e.relatedTarget)) {\n"
  <> "        suppressed.delete(w);\n"
  <> "      }\n"
  <> "      openIfFocused(w);\n"
  <> "    } else if (!w) {\n"
  <> "      closeAll();\n"
  <> "    }\n"
  <> "  });\n"
  <> "  document.addEventListener('input', function (e) {\n"
  <> "    if (!e.isTrusted) return;\n"
  <> "    var t = target(e);\n"
  <> "    if (t.classList && t.classList.contains('combo')) {\n"
  <> "      var w = wrapOf(t);\n"
  <> "      suppressed.delete(w);\n"
  <> "      openIfFocused(w);\n"
  <> "    }\n"
  <> "  });\n"
  <> "  // Holding focus through the pick: mousedown would otherwise blur the\n"
  <> "  // field and close the list before the click lands.\n"
  <> "  document.addEventListener('mousedown', function (e) {\n"
  <> "    var opt = closest(target(e), '.combo-list button[data-value]');\n"
  <> "    if (opt) e.preventDefault();\n"
  <> "  });\n"
  <> "  document.addEventListener('click', function (e) {\n"
  <> "    var t = target(e);\n"
  <> "    var opt = closest(t, '.combo-list button[data-value]');\n"
  <> "    if (opt) {\n"
  <> "      var w = wrapOf(opt);\n"
  <> "      var field = fieldOf(w);\n"
  <> "      field.value = opt.getAttribute('data-value');\n"
  <> "      // A pick is an explicit choice: keep the list closed even\n"
  <> "      // though focus stays in the field (the re-render observer\n"
  <> "      // respects this; focus or typing clears it). Dispatch an input\n"
  <> "      // event so Lustre updates the server-side model draft (and\n"
  <> "      // context-window hint); the isTrusted guard above keeps our\n"
  <> "      // own listener from re-opening the dropdown.\n"
  <> "      suppressed.add(w);\n"
  <> "      setOpen(w, false);\n"
  <> "      field.dispatchEvent(new Event('input', { bubbles: true, composed: true }));\n"
  <> "      field.focus();\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    if (closest(t, 'input.combo')) {\n"
  <> "      // Always OPEN, never a toggle: focusin has usually opened the\n"
  <> "      // list already and a toggle here would flash it closed.\n"
  <> "      var w = wrapOf(t);\n"
  <> "      suppressed.delete(w);\n"
  <> "      openIfFocused(w);\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    if (!closest(t, '.combo-wrap')) closeAll();\n"
  <> "  });\n"
  <> "  document.addEventListener('keydown', function (e) {\n"
  <> "    var t = target(e);\n"
  <> "    var w = wrapOf(t);\n"
  <> "    if (!w) return;\n"
  <> "    if (e.key === 'Escape') {\n"
  <> "      var openList = listOf(w);\n"
  <> "      if (openList && openList.classList.contains('open')) e.preventDefault();\n"
  <> "      suppressed.add(w);\n"
  <> "      setOpen(w, false);\n"
  <> "      if (t !== fieldOf(w)) fieldOf(w).focus();\n"
  <> "      return;\n"
  <> "    }\n"
  <> "    if (e.key !== 'ArrowDown' && e.key !== 'ArrowUp') return;\n"
  <> "    var l = listOf(w);\n"
  <> "    if (!l) return;\n"
  <> "    var visible = Array.prototype.filter.call(\n"
  <> "      l.querySelectorAll('button[data-value]'),\n"
  <> "      function (b) { return !b.classList.contains('hide'); },\n"
  <> "    );\n"
  <> "    if (!visible.length) return;\n"
  <> "    var idx = visible.indexOf(t.getRootNode().activeElement);\n"
  <> "    e.preventDefault();\n"
  <> "    if (e.key === 'ArrowDown') {\n"
  <> "      (idx === -1\n"
  <> "        ? visible[0]\n"
  <> "        : visible[Math.min(idx + 1, visible.length - 1)]).focus();\n"
  <> "    } else if (idx === -1) {\n"
  <> "      visible[visible.length - 1].focus();\n"
  <> "    } else if (idx === 0) {\n"
  <> "      fieldOf(w).focus();\n"
  <> "    } else {\n"
  <> "      visible[idx - 1].focus();\n"
  <> "    }\n"
  <> "  });\n"
  <> "  // When a (re-)render inserts or updates the list while the field\n"
  <> "  // already holds focus — the alias fetch landed after focusin, say —\n"
  <> "  // re-open it. The observer only ever OPENS; explicit closes mark the\n"
  <> "  // wrap suppressed until focus or typing returns. One observer per\n"
  <> "  // component shadow root, attached when its view mounts.\n"
  <> "  var observed = new WeakSet();\n"
  <> "  document.addEventListener('lustre:mount', function (e) {\n"
  <> "    var root = e.target.shadowRoot;\n"
  <> "    if (!root || observed.has(root)) return;\n"
  <> "    observed.add(root);\n"
  <> "    new MutationObserver(function () {\n"
  <> "      root.querySelectorAll('.combo-wrap').forEach(function (w) {\n"
  <> "        var field = fieldOf(w);\n"
  <> "        if (root.activeElement !== field) return;\n"
  <> "        if (suppressed.has(w)) return;\n"
  <> "        setOpen(w, true);\n"
  <> "        filter(w);\n"
  <> "      });\n"
  <> "    }).observe(root, { childList: true, subtree: true });\n"
  <> "  });\n"
  <> "})();"
}

/// Settings nav arrow-key navigation (Wave 4, F21): the page-level
/// `#settings-nav` tablist gets the same semantics `dialog_js` gives the
/// dialogs' `dlg-tablist` — Arrow/Home/End move focus AND activate, by
/// focusing the next tab and clicking it (the click rides lustre's
/// delegated handler to the server, which re-renders `aria-selected` and
/// the roving tabindex). Both arrow axes work: the rail is vertical on
/// desktop and horizontal in the mobile row, so Up/Down and Left/Right
/// are aliases. The scopes never overlap: this handler matches only tabs
/// under `#settings-nav` (the dialogs' tabs live in `<dialog>` elements
/// outside the nav, where `dialog_js` — gated on an open dialog — owns
/// them), and a document-level listener resolves through the composed
/// path, like `combobox_js`.
fn settings_tabs_js() -> String {
  "(function () {\n"
  <> "  'use strict';\n"
  <> "  var target = function (e) { return e.composedPath()[0]; };\n"
  <> "  document.addEventListener('keydown', function (e) {\n"
  <> "    // Chords belong to the browser and the app (Alt+Left is history\n"
  <> "    // back, Ctrl/Meta+Arrow is word/document motion): the tab walk is\n"
  <> "    // for BARE arrows only.\n"
  <> "    if (e.altKey || e.ctrlKey || e.metaKey || e.shiftKey) return;\n"
  <> "    var t = target(e);\n"
  <> "    var tab = t && t.closest ? t.closest('#settings-nav [role=tab]') : null;\n"
  <> "    if (!tab) return;\n"
  <> "    var list = tab.closest('[role=tablist]');\n"
  <> "    if (!list) return;\n"
  <> "    var tabs = Array.prototype.slice.call(\n"
  <> "      list.querySelectorAll('[role=tab]'),\n"
  <> "    );\n"
  <> "    if (tabs.length < 2) return;\n"
  <> "    var idx = tabs.indexOf(tab);\n"
  <> "    var next = -1;\n"
  <> "    if (e.key === 'ArrowDown' || e.key === 'ArrowRight') {\n"
  <> "      next = (idx + 1) % tabs.length;\n"
  <> "    } else if (e.key === 'ArrowUp' || e.key === 'ArrowLeft') {\n"
  <> "      next = (idx - 1 + tabs.length) % tabs.length;\n"
  <> "    } else if (e.key === 'Home') {\n"
  <> "      next = 0;\n"
  <> "    } else if (e.key === 'End') {\n"
  <> "      next = tabs.length - 1;\n"
  <> "    }\n"
  <> "    if (next === -1 || next === idx) return;\n"
  <> "    e.preventDefault();\n"
  <> "    tabs[next].focus();\n"
  <> "    tabs[next].click();\n"
  <> "  });\n"
  <> "})();"
}

fn css() -> String {
  "
:root { color-scheme: light dark; }
/* Pico tokens tuned to the pre-Pico look: 15px base, 1.45 leading, 8px
   radii, selection blue as primary, compact form fields. This is the
   Pico-first surface (AGENTS.md): prefer a token over a new rule. Both
   token blocks restate at Pico's own theme-rule specificity: its light
   rule is :root:not([data-theme=dark]) and its dark rule (inside the
   prefers-color-scheme media block) is :root:not([data-theme]), both
   (0,2,0) — a plain :root block (0,1,0) silently loses and the primary
   falls back to Pico blue in light mode. The dark mirror below uses
   :not([data-theme=light]) rather than Pico's :not([data-theme]) so an
   explicit data-theme=dark stays on the app blues too; without the
   attribute the two are equivalent, and ours is the later sheet either
   way. */
:root:not([data-theme=dark]), :host(:not([data-theme=dark])) {
  --pico-font-size: 15px;
  --pico-line-height: 1.45;
  --pico-border-radius: 8px;
  --pico-form-element-spacing-vertical: .3rem;
  --pico-form-element-spacing-horizontal: .6rem;
  --pico-primary: #2563eb;
  --pico-primary-background: #2563eb;
  --pico-primary-border: #2563eb;
  --pico-primary-hover: #1d4ed8;
  --pico-primary-hover-background: #1d4ed8;
  --pico-primary-hover-border: #1d4ed8;
  --pico-primary-focus: color-mix(in srgb, #2563eb 35%, transparent);
  --pico-muted-color: #555c6a;
  --nexus-status-ok: #1b7a43;
  --nexus-status-warn: #8a6200;
  --nexus-status-err: #b82d20;
  --nexus-text-title: 1.15rem;
  --nexus-text-brand: 1.05rem;
  --nexus-text-sm: .8rem;
  --nexus-text-meta: .72rem;
  --nexus-text-label: .7rem;
}

/* The bot forms' model combobox (ui_settings): the select-style chevron
   marks the field as offering OUR list — and it never moves or changes:
   the native datalist is gone, so Chrome's autofill-style indicator
   (which swapped style and position on focus) is gone with it.
   autocomplete=off keeps browser history out of the field. */
#app input.combo {
  padding-right: calc(var(--pico-form-element-spacing-horizontal) + 1.5rem);
  background-image: var(--pico-icon-chevron);
  background-position: center right 0.75rem;
  background-size: 1rem auto;
  background-repeat: no-repeat;
}
/* The suggestion list renders INSIDE the wrap, anchored to the field:
   an overlay (absolute) so it covers following fields only while open,
   closable by Escape or an outside click (combobox_js). */
.combo-wrap { position: relative; }
.combo-list { display: none; position: absolute; top: calc(100% + .2rem);
  left: 0; right: 0; z-index: 40; margin: 0; padding: .25rem;
  border: 1px solid color-mix(in srgb, currentColor 20%, transparent);
  border-radius: 10px; background: var(--pico-background-color);
  box-shadow: 0 .35rem 1rem rgba(0, 0, 0, .25); max-height: 12rem;
  overflow-y: auto; }
.combo-list.open { display: block; }
.combo-list.empty { display: none; }
#app .combo-list button { display: block; width: 100%; margin: 0;
  padding: .3rem .55rem; border: 0; border-radius: 7px; background: none;
  color: inherit; font-size: var(--nexus-text-sm); text-align: left; cursor: pointer;
  overflow-wrap: anywhere; }
#app .combo-list button:hover { background:
  color-mix(in srgb, currentColor 10%, transparent); }
/* Wave 4 (F13): keyboard focus inside the popup gets a row highlight —
   the hover tint plus a solid outline drawn INSIDE the row (offset -2px
   keeps the ring on the option; a positive offset would clip against
   the overlay's edges). DOM focus lands here via the Arrow-key walk in
   combobox_js, so :focus (not just :focus-visible) is pinned: the
   programmatic focus() heuristics differ across engines and a missing
   highlight would leave Enter picking an invisible row. This rule is
   the ONLY focus rule for options — the F25 button block below must not
   re-declare the :focus-visible selector, or its later source position
   (equal specificity) would clobber the inset offset back to +2px.
   box-shadow: none clears Pico's translucent focus shadow (F25). */
#app .combo-list button:focus,
#app .combo-list button:focus-visible {
  outline: 2px solid var(--pico-primary);
  outline-offset: -2px;
  background: color-mix(in srgb, currentColor 10%, transparent);
  box-shadow: none;
}
/* The .hide prefix is load-bearing: without #app this (0,2,1) loses to
   #app .combo-list button { display: block } ((1,1,1)) and typing would
   never visually filter the list. */
#app .combo-list button.hide { display: none; }
/* Wave 6 (settings F3): the chevron-less variant. A failed or empty
   model list can never open a dropdown, so the field drops the
   affordance — same padding as any other input, no chevron glyph. */
#app input.combo.combo-plain {
  padding-right: var(--pico-form-element-spacing-horizontal);
  background-image: none;
}
/* Wave 6 (settings F3): the failure hint carries its Retry action on
   the same row — the hint text wraps, the button stays to the right. */
.combo-hint-row {
  display: flex;
  align-items: baseline;
  gap: .5rem;
}
.combo-hint-row small { flex: 1; }
#app .combo-retry { flex: none; font-size: var(--nexus-text-sm); }
@media only screen and (prefers-color-scheme: dark) {
  :root:not([data-theme=light]), :host(:not([data-theme=light])) {
    --pico-primary: #60a5fa;
    --pico-primary-background: #2563eb;
    /* Wave 4 (F25): the border token rides --pico-primary in the dark
       themes. #2563eb at 1px sat at 1.7:1 against the dark background —
       an invisible field boundary AND a sub-3:1 focus border on primary
       buttons; #60a5fa holds 7.5:1. */
    --pico-primary-border: #60a5fa;
    --pico-primary-hover: #93c5fd;
    --pico-primary-hover-background: #1d4ed8;
    --pico-primary-hover-border: #1d4ed8;
    --pico-primary-focus: color-mix(in srgb, #60a5fa 40%, transparent);
    --pico-muted-color: #959fb1;
    --nexus-status-ok: #4cc37b;
    --nexus-status-warn: #e0a82e;
    --nexus-status-err: #f06a5e;
  }
}
:root[data-theme=dark], :host([data-theme=dark]) {
  --pico-font-size: 15px;
  --pico-line-height: 1.45;
  --pico-border-radius: 8px;
  --pico-form-element-spacing-vertical: .3rem;
  --pico-form-element-spacing-horizontal: .6rem;
  --pico-primary: #60a5fa;
  --pico-primary-background: #2563eb;
  --pico-primary-border: #60a5fa;
  --pico-primary-hover: #93c5fd;
  --pico-primary-hover-background: #1d4ed8;
  --pico-primary-hover-border: #1d4ed8;
  --pico-primary-focus: color-mix(in srgb, #60a5fa 40%, transparent);
  --pico-muted-color: #959fb1;
  --nexus-status-ok: #4cc37b;
  --nexus-status-warn: #e0a82e;
  --nexus-status-err: #f06a5e;
  --nexus-text-title: 1.15rem;
  --nexus-text-brand: 1.05rem;
  --nexus-text-sm: .8rem;
  --nexus-text-meta: .72rem;
  --nexus-text-label: .7rem;
}
::selection { background: color-mix(in srgb, var(--pico-primary) 24%, transparent); }
* { box-sizing: border-box; }
html, body { height: 100%; }
/* Font comes from Pico's tokens (--pico-font-size/-line-height/-font-family);
   only the app-shell layout is ours. */
body { margin: 0; display: flex; }
lustre-server-component { display: contents; }
#app { min-width: 100%; height: 100dvh; display: flex; flex-direction: column; }
header { display: flex; align-items: center; gap: .6rem; padding: .5rem 1rem;
  border-bottom: 1px solid color-mix(in srgb, currentColor 15%, transparent); min-width: 0; }
header h1 { font-size: var(--nexus-text-brand); margin: 0; flex-shrink: 0; }
.header-context { display: flex; align-items: center; gap: .5rem; flex: 1 1 auto; min-width: 0; }
#model { min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; flex: 0 1 auto; }
#app header button { font-size: var(--nexus-text-sm); padding: .28rem .7rem; flex-shrink: 0; }
#app #drawer-toggle, #app #drawer-close, .drawer-backdrop { display: none; }
.muted { color: var(--pico-muted-color); font-size: var(--nexus-text-sm); }
/* ui-polish F8: the connection state is one labelled group — dot + text
   twin — pushed right as a unit (the auto margin used to sit on the dot). */
.conn { margin-left: auto; display: inline-flex; align-items: center; gap: .35rem; flex-shrink: 0; }
/* Context-usage pill (context-compaction Phase 1; interactive in Wave 5 F5):
   quiet muted button beside the info button, opening Thread Info on click
   and shifting to an amber warning tint at >= 80% of the configured window. */
#app #context-usage.usage-pill { font-size: var(--nexus-text-meta); padding: .15rem .5rem;
  border-radius: 999px; font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-variant-numeric: tabular-nums; color: var(--pico-muted-color);
  border: 1px solid color-mix(in srgb, currentColor 20%, transparent);
  background: color-mix(in srgb, currentColor 5%, transparent);
  white-space: nowrap; flex-shrink: 0; cursor: pointer; }
#app #context-usage.usage-pill:hover:not(:disabled) { color: var(--pico-color);
  border-color: color-mix(in srgb, currentColor 38%, transparent);
  background: color-mix(in srgb, currentColor 10%, transparent); }
#app #context-usage.usage-pill.warn { color: var(--nexus-status-warn);
  border-color: color-mix(in srgb, var(--nexus-status-warn) 55%, transparent);
  background: color-mix(in srgb, var(--nexus-status-warn) 12%, transparent); }
#app #context-usage.usage-pill.warn:hover:not(:disabled) { color: var(--nexus-status-warn);
  border-color: var(--nexus-status-warn);
  background: color-mix(in srgb, var(--nexus-status-warn) 18%, transparent); }
.dot { font-size: var(--nexus-text-brand); }
.dot.live { color: var(--nexus-status-ok); }
.dot.off { color: var(--nexus-status-err); }
#layout { flex: 1; min-height: 0; display: grid; grid-template-columns: 17rem minmax(0,1fr);
  grid-template-rows: minmax(0,1fr); position: relative; }
  /* ^ the explicit row is not cosmetic: without it the single implicit row
     is content-sized, so a long #log grows the row past the viewport and
     the whole page scrolls instead of #log (measured on desktop; the
     mobile breakpoint below always had explicit rows and never showed
     it). minmax(0,1fr) keeps the row exactly the container height, so
     #chat -> #log-wrap -> #log clamp in sequence and #log scrolls. */
#layout.settings-mode { display: block; overflow-y: auto; }
#layout.settings-mode > aside, #layout.settings-mode > main,
#layout.settings-mode > .drawer-backdrop { display: none; }
aside { overflow-y: auto; padding: .8rem; border-right: 1px solid
  color-mix(in srgb, currentColor 15%, transparent); }
aside h2 { font-size: var(--nexus-text-sm); text-transform: uppercase; letter-spacing: .06em; margin: 0; }
.section-head { display: flex; align-items: center; justify-content: space-between; gap: .5rem; margin-bottom: .6rem; }
.section-actions { display: inline-flex; align-items: center; gap: .25rem; }
#app #new-thread { font-size: var(--nexus-text-sm); padding: .28rem .7rem; }
.filter-row { display: flex; margin-bottom: .45rem; }
.project-filter-row select { width: 100%; margin: 0; height: auto; padding: .3rem .6rem;
  font-size: var(--nexus-text-sm); }
.project-badge { display: inline-flex; align-items: center; font-size: var(--nexus-text-label);
  border: 1px solid color-mix(in srgb, var(--pico-primary) 35%, transparent);
  background: color-mix(in srgb, var(--pico-primary) 8%, transparent);
  color: var(--pico-primary); border-radius: 999px; padding: .04rem .42rem;
  margin-left: .35rem; max-width: 10rem; overflow: hidden; text-overflow: ellipsis;
  white-space: nowrap; vertical-align: middle; }
#app .header-project-badge { margin-left: 0; flex-shrink: 0; }
.read-only-badge { font-size: var(--nexus-text-label); color: var(--pico-muted-color);
  font-style: italic; padding: .1rem .35rem; }
/* The clear × floats INSIDE the input (#107) instead of dangling beside
   it: `.filter-box` is the positioning context, the input reserves the
   glyph's width with padding-right so text never runs under it, and the
   button pins to the input's right edge. #app prefix per the cascade
   traps — it must beat both `#app button` and Pico's `[type=button]`;
   stripping border/background is what makes it read as a glyph, not a
   CTA. Reserving the padding always (not only when × is visible) keeps
   the field from changing width when the glyph appears. */
.filter-box { position: relative; flex: 1; min-width: 0; }
.filter-box input { width: 100%; padding-right: 2.1rem; }
#app .filter-box #filter-clear { position: absolute; top: 50%; right: .2rem;
  transform: translateY(-50%); padding: 0; min-width: 1.75rem; min-height: 1.75rem;
  display: inline-flex; align-items: center; justify-content: center;
  border: none; background: none; font-size: var(--pico-font-size); line-height: 1;
  color: var(--pico-muted-color); }
#app .filter-box #filter-clear:hover { color: var(--pico-color); }
/* Wave 7 re-critique R4: reusable class sibling of #filter-clear for the
   tool picker's `.filter-box` (multiple bot dialogs stay mounted under
   hidden, so an ID would collide). */
#app .filter-box .filter-clear { position: absolute; top: 50%; right: .2rem;
  transform: translateY(-50%); padding: 0; min-width: 1.75rem; min-height: 1.75rem;
  display: inline-flex; align-items: center; justify-content: center;
  border: none; background: none; font-size: var(--pico-font-size); line-height: 1;
  color: var(--pico-muted-color); }
#app .filter-box .filter-clear:hover { color: var(--pico-color); }
.archive-toggle-row { margin: .65rem 0; }
#app .toggle { font-size: var(--nexus-text-sm); padding: .32rem .65rem;
  color: var(--pico-muted-color); }
#app .toggle.on { border-color: var(--pico-primary); color: var(--pico-primary); }
.thread-list { display: flex; flex-direction: column; gap: .55rem; }
.thread-group { display: flex; flex-direction: column; gap: .3rem; }
#app .thread-group-list { list-style: none; margin: 0; padding: 0;
  display: flex; flex-direction: column; gap: .35rem; }
#app .thread-group-list > li { list-style: none; margin: 0; }
.group-label { font-size: var(--nexus-text-label); text-transform: uppercase; letter-spacing: .07em;
  color: var(--pico-muted-color); margin: .5rem 0 .1rem; }
.pinned-group .group-label { color: var(--pico-color); }
/* Wave 3 (F30): `.thread-row` is the single unified card surface — transparent
   hairline at rest, Signal Blue border + 12% tint when `.selected`. The inner
   `button.thread-main` is borderless so there is never a box-in-a-box double
   border. */
.thread-row { display: flex; flex-direction: column; gap: .3rem; border: 1px solid transparent;
  border-radius: 10px; padding: .35rem; }
.thread-row.selected { border-color: var(--pico-primary);
  background: color-mix(in srgb, var(--pico-primary) 12%, transparent); }
/* min-width: 0 is load-bearing: .thread-main is a flex item of the row
   and the title span is a flex item of .thread-main — without it neither
   can shrink below content width and the title ellipsis never engages. */
#app .thread-main { display: flex; flex-direction: column; gap: .12rem; width: 100%;
  padding: .2rem .25rem; border: none; border-radius: 7px; background: transparent;
  color: inherit; text-align: left; min-width: 0; }
#app .thread-main:hover:not(:disabled) { background: transparent; border-color: transparent; }
#app .thread-main:focus-visible { outline: 2px solid var(--pico-primary); outline-offset: 2px; }
/* Wave 3 (F9): titles stay single-line ellipsized across pointer movement so
   hovering never shifts rows below by 35-60px (full title rides `title` tooltip).
   Only explicit selection or keyboard `:focus-within` unwraps the title. */
.thread-title { white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.thread-row.selected .thread-title,
.thread-row:focus-within .thread-title { white-space: normal; overflow-wrap: anywhere; }
@media (hover: hover) {
  .thread-row:not(.selected):hover { background: color-mix(in srgb, var(--pico-primary) 8%, transparent); }
}
.thread-sub { font-size: var(--nexus-text-meta); color: var(--pico-muted-color); overflow-wrap: anywhere; }
.thread-sub time { font-variant-numeric: tabular-nums; }
.tag-chips { display: flex; flex-wrap: wrap; gap: .4rem; }
/* Quiet chip (ui-polish F2): no border by default, so a tagged row reads
   as content rather than as five more buttons; the outline returns on
   hover so the chip is still recognizably clickable. */
#app .tag-chip { font-size: var(--nexus-text-label); padding: .16rem .5rem; border-radius: 999px;
  border-color: transparent; background:
  color-mix(in srgb, currentColor 6%, transparent); }
#app .tag-chip:hover { border-color: color-mix(in srgb, currentColor 35%, transparent); }
.row-controls { display: flex; flex-wrap: wrap; gap: .4rem; }
/* Wave 3 (F9 + F16): thread-row controls stay hidden at rest AND on `:hover`
   so moving the pointer down the sidebar causes 0px vertical reflow jitter.
   Controls appear on `.selected`, keyboard `:focus-within`, or `.row-active`
   (when an inline editor, overflow menu, or delete confirmation is open).
   Scoped to `.thread-row` deliberately: Settings' provider/bot rows share
   `.row-controls` and stay visible at all times. */
.thread-row .row-controls { display: none; }
.thread-row.selected .row-controls,
.thread-row:focus-within .row-controls,
.thread-row.row-active .row-controls { display: flex; }
.row-menu { display: flex; flex-wrap: wrap; gap: .4rem; padding-top: .25rem;
  border-top: 1px solid color-mix(in srgb, currentColor 12%, transparent); }
.row-menu[hidden] { display: none; }
#app .ctl { font-size: var(--nexus-text-label); padding: .22rem .55rem; color: var(--pico-muted-color); }
#app .ctl.row-more-btn.on { border-color: var(--pico-primary); color: var(--pico-primary);
  background: color-mix(in srgb, var(--pico-primary) 8%, transparent); }
/* :not(:disabled) keeps the hover brighten from outranking the
   #app button:disabled dim below ((1,2,0) would beat its (1,1,1) on
   class count): a hovered disabled control — the provider Test button
   mid-test — must stay dimmed, exactly like before the prefix went on. */
#app .ctl:hover:not(:disabled) { color: var(--pico-color); }
#app .ctl.danger, #app button.danger { color: var(--nexus-status-err);
  border-color: color-mix(in srgb, var(--nexus-status-err) 45%, transparent); }
#app .ctl.danger:hover:not(:disabled), #app button.danger:hover:not(:disabled) {
  color: var(--nexus-status-err); border-color: var(--nexus-status-err);
  background: color-mix(in srgb, var(--nexus-status-err) 10%, transparent); }
/* Settings Run 4 (F4): `.ctl.danger-quiet` matches sibling `.ctl` buttons
   at rest on desktop (`--pico-muted-color`) so destructive triggers never
   outrank primary row actions like Edit/Test; danger red appears on
   hover/focus (and at rest on touch via `@media (hover: none)` below). */
#app .ctl.danger-quiet { color: var(--pico-muted-color);
  border-color: color-mix(in srgb, currentColor 25%, transparent); }
#app .ctl.danger-quiet:hover:not(:disabled),
#app .ctl.danger-quiet:focus-visible {
  color: var(--nexus-status-err);
  border-color: color-mix(in srgb, var(--nexus-status-err) 45%, transparent);
  background: color-mix(in srgb, var(--nexus-status-err) 10%, transparent); }
/* Wave 7 re-critique R5: DESIGN.md hover-gating rule — touch devices have no
   hover reveal, so Delete shows its danger ink at rest instead of blending
   into Edit. */
@media (hover: none) {
  #app .ctl.danger-quiet {
    color: var(--nexus-status-err);
    border-color: color-mix(in srgb, var(--nexus-status-err) 45%, transparent);
  }
}
.inline-editor { display: flex; flex-wrap: wrap; gap: .4rem; }
.inline-editor input { flex: 1; min-width: 0; }
#app .inline-editor button { font-size: var(--nexus-text-meta); padding: .22rem .55rem; flex-shrink: 0; }
.inline-editor[hidden], .confirm-delete[hidden] { display: none; }
.confirm-delete { display: flex; flex-wrap: wrap; align-items: center; gap: .4rem;
  font-size: var(--nexus-text-meta); color: var(--nexus-status-err); }
#app .confirm-delete button { font-size: var(--nexus-text-meta); padding: .22rem .55rem; }
/* Wave 6 (settings F5): the referenced provider's confirm — Disable
   instead is the recommended primary (the refusal copy's advice),
   styled as a quiet recommended action, not danger red: nothing here
   destroys anything. */
#app .confirm-delete button.confirm-disable {
  border-color: var(--pico-primary); color: var(--pico-primary); font-weight: 500; }
#app .confirm-delete button.confirm-disable:hover:not(:disabled) {
  background: color-mix(in srgb, var(--pico-primary) 12%, transparent); }
/* Wave 6 (settings F1): the one-step inline discard confirm, rendered
   between the open dialog's header and form when a close attempt lands
   with uncommitted input. Warn-tinted strip; the destructive action
   keeps the shared .danger tint, Keep editing stays quiet.
   (wave7-recritique R3: the tint ships via .danger ON the Discard
   button — there is deliberately no separate .discard-confirm-discard
   rule — and inline_focus_js focuses the safe action on mount.) */
.discard-confirm {
  display: flex; flex-wrap: wrap; align-items: center; gap: .6rem;
  margin: 0; padding: .55rem .8rem;
  border: 1px solid color-mix(in srgb, var(--nexus-status-warn) 45%, transparent);
  border-radius: var(--pico-border-radius);
  background: color-mix(in srgb, var(--nexus-status-warn) 10%, transparent);
  font-size: var(--nexus-text-sm); }
.discard-confirm-msg { font-weight: 500; }
.discard-confirm-actions { display: flex; gap: .4rem; margin-left: auto; }
#app .discard-confirm button { font-size: var(--nexus-text-sm); padding: .26rem .7rem; margin: 0; }
/* COMPOSE-NEW: the bot picker bar sits directly above the entry field
   (the create panel is gone — the bot is picked above the composer).
   When no bots exist, it renders an inline Open Settings button instead
   of a fake <select> option (Wave 4 F27). */
#composer-bot { display: flex; align-items: center; flex-wrap: wrap; gap: .6rem; padding: .55rem .75rem; }
#app #composer-bot { border-top: 1px solid color-mix(in srgb, currentColor 15%, transparent);
  background: color-mix(in srgb, currentColor 3%, transparent); }
#composer-bot label { font-size: var(--nexus-text-sm); color: var(--pico-muted-color); margin: 0; }
#composer-bot select { max-width: 18rem; margin: 0; height: auto; padding: .3rem .6rem; }
#app .open-settings-btn { font-size: var(--nexus-text-sm); padding: .28rem .7rem;
  border-color: var(--pico-primary); color: var(--pico-primary); flex-shrink: 0; }
#app .open-settings-btn:hover:not(:disabled) {
  background: color-mix(in srgb, var(--pico-primary) 12%, transparent);
  border-color: var(--pico-primary); }
/* ui-polish F7, extended with the tab rail: the page is a narrow left
   rail (one button per settings category) beside a body column, and the
   active section keeps the centered 46rem column shape inside that body
   (so the section stays a centered F6-style lane, just offset by the
   rail). The rail buttons are quiet — the `.on` highlight is the only
   state signal, same language as the sidebar's `.toggle`. */
/* Settings Wave 5 (F26): the settings surface lifts the small-text floor
   to 12px — `--nexus-text-meta`/`--nexus-text-label` render at ~10.5px
   against the 15px root, under the readability floor for metadata and
   button captions. The override is SCOPED to `.settings-page` (which
   contains the dialogs too — custom properties inherit through the DOM
   tree, whatever the layout), so the chat transcript's chips and ages
   keep their tighter scale. Headings come back proportional with it:
   the section h2 had collapsed to nearly body size and the dialog h3 to
   a hair above it — 15px body / 16.5px h3 / 19.5px h2 reads as a scale
   again. */
.settings-page { width: 100%; padding: 1.2rem 1.2rem 2.5rem; display: flex; flex-direction: row;
  gap: 1.4rem; max-width: 58rem; margin-inline: auto;
  --nexus-text-meta: .8rem; --nexus-text-label: .8rem; }
/* Wave 5 (F19): the rail sticks while long sections scroll — sticky
   against `#layout.settings-mode`'s scrollport (align-self: flex-start keeps
   the sticky box at its natural height instead of stretching to the
   page's, which is what makes sticky work in a flex row at all). */
.settings-nav { display: flex; flex-direction: column; gap: .3rem; width: 10rem; flex-shrink: 0;
  align-self: flex-start; position: sticky; top: 1.2rem; }
.settings-nav-group { margin: .65rem 0 .1rem; padding: 0 .6rem; }
.settings-nav-group:first-child { margin-top: 0; }
.settings-body { display: flex; flex-direction: column; gap: 1rem; flex: 1; min-width: 0; }
.settings-page section[hidden] { display: none; }
#app .settings-tab { display: flex; align-items: center; justify-content: space-between; gap: .4rem;
  text-align: left; font-size: var(--nexus-text-sm); padding: .32rem .6rem;
  border-color: transparent; background: transparent; color: var(--pico-muted-color); }
#app .settings-tab.on { border-color: var(--pico-primary); color: var(--pico-primary);
  background: color-mix(in srgb, var(--pico-primary) 8%, transparent); }
.settings-page section { display: flex; flex-direction: column; gap: .7rem; width: 100%;
  max-width: 46rem; margin-inline: auto; }
#app .settings-page h2 { margin: 0; font-size: 1.3rem; }
#app .settings-page h3 { margin: 0; font-size: 1rem; }
.settings-sec-head { display: flex; align-items: flex-start; justify-content: space-between;
  gap: .75rem; flex-wrap: wrap; border: none; padding: 0; }
.settings-sec-head > div { flex: 1 1 14rem; min-width: 0; }
.settings-sec-sub { margin: .15rem 0 0; font-size: var(--nexus-text-sm);
  color: var(--pico-muted-color); }
.account-summary, .account-api-keys-box { display: flex; flex-direction: column; gap: .75rem;
  border: 1px solid color-mix(in srgb, currentColor 15%, transparent);
  border-radius: 10px; padding: .85rem 1rem; }
#app details.account-password-box { margin: 0; padding: .85rem 1rem;
  border: 1px solid color-mix(in srgb, currentColor 15%, transparent);
  border-radius: 10px; }
#app details.account-password-box > summary { margin: 0; font-size: 1rem; font-weight: 600;
  color: var(--pico-color); cursor: pointer; }
#app details.account-password-box[open] > summary { margin-bottom: .75rem; }
.account-password-body { display: flex; flex-direction: column; gap: .75rem; }
.account-summary p { margin: 0; display: flex; align-items: center; gap: .4rem; flex-wrap: wrap; }
#account-password-form > div, .api-key-create-fields { display: flex; flex-direction: column; gap: .75rem; }
#app .api-key-create-fields > label { min-width: 0; }
#app #account-panel label, #app #users-panel label { display: flex; flex-direction: column;
  gap: .3rem; margin: 0; font-size: var(--nexus-text-sm); }
#app #account-panel input, #app #account-panel select, #app #users-panel input, #app #users-panel select { margin: 0; }
#app #account-pw-submit, #app #api-key-create-submit { align-self: flex-start; margin-top: .15rem;
  font-size: var(--nexus-text-sm); padding: .3rem .75rem;
  background: var(--pico-primary-background); border-color: var(--pico-primary-border);
  color: var(--pico-primary-inverse); font-weight: 600; }
#app #account-pw-submit:hover:not(:disabled), #app #api-key-create-submit:hover:not(:disabled) {
  background: var(--pico-primary-hover-background); border-color: var(--pico-primary-hover-border); }
@media (min-width: 640px) {
  #app .api-key-create-fields { display: grid;
    grid-template-columns: minmax(0, 1.5fr) minmax(7rem, 1fr) minmax(7rem, 1fr) auto;
    align-items: end; gap: .65rem; }
  #app #api-key-create-submit { align-self: end; margin-top: 0; white-space: nowrap; }
}
.api-key-minted-banner { display: flex; flex-direction: column; gap: .45rem;
  border: 1px solid color-mix(in srgb, var(--pico-primary) 50%, transparent);
  background: color-mix(in srgb, var(--pico-primary) 8%, transparent);
  border-radius: 8px; padding: .7rem .85rem; }
.api-key-minted-banner p { margin: 0; font-size: var(--nexus-text-sm); }
.api-key-minted-row { display: flex; align-items: center; gap: .6rem; flex-wrap: wrap; }
.api-key-minted-row code { word-break: break-all; font-size: var(--nexus-text-sm); }
#app .api-keys-list { list-style: none; margin: 0; padding: 0;
  display: flex; flex-direction: column; gap: .5rem; }
#app .api-key-row { list-style: none; margin: 0; display: flex; flex-direction: column; gap: .35rem;
  border: 1px solid color-mix(in srgb, currentColor 12%, transparent);
  border-radius: 8px; padding: .55rem .75rem; }
.api-key-meta { font-size: var(--nexus-text-meta); }
#app details.user-api-keys { margin: 0; padding: .45rem 0 0; border-bottom: none;
  border-top: 1px solid color-mix(in srgb, currentColor 10%, transparent); }
#app details.user-api-keys > summary { margin: 0; font-size: var(--nexus-text-meta);
  color: var(--pico-muted-color); cursor: pointer; }
#app details.user-api-keys[open] > summary { margin-bottom: .45rem; }
.mcp-oauth-connection { display: flex; flex-direction: column; gap: .5rem;
  padding: .6rem .75rem; border-radius: 8px;
  border: 1px solid color-mix(in srgb, currentColor 15%, transparent); }
.mcp-oauth-connection-row { display: flex; align-items: center; justify-content: space-between;
  gap: .6rem; flex-wrap: wrap; }
.account-sessions-actions { display: flex; align-items: center; gap: .6rem; flex-wrap: wrap; }
.account-sessions-actions form { margin: 0; }
.account-sessions-actions button + .account-logout-form { margin-left: auto; }
#app #account-logout { color: var(--pico-color);
  border-color: color-mix(in srgb, currentColor 25%, transparent); }
#app #account-logout:hover:not(:disabled),
#app #account-logout:focus-visible {
  color: var(--nexus-status-err);
  border-color: color-mix(in srgb, var(--nexus-status-err) 45%, transparent);
  background: color-mix(in srgb, var(--nexus-status-err) 10%, transparent); }
@media (hover: none) {
  #app #account-logout {
    color: var(--nexus-status-err);
    border-color: color-mix(in srgb, var(--nexus-status-err) 45%, transparent); }
}
.account-sessions-actions .confirm-delete { flex-basis: 100%; }
#app #users-list { list-style: none; margin: 0; padding: 0;
  display: flex; flex-direction: column; gap: .6rem; }
#app .user-row { list-style: none; margin: 0; display: flex; flex-direction: column; gap: .55rem;
  border: 1px solid color-mix(in srgb, currentColor 15%, transparent);
  border-radius: 10px; padding: .65rem .85rem; }
.settings-row-main { display: flex; align-items: center; gap: .45rem; flex-wrap: wrap; }
.settings-row-actions { display: flex; align-items: center; gap: .45rem; flex-wrap: wrap; }
#app .settings-row-actions select { width: auto; font-size: var(--nexus-text-sm);
  padding: .22rem 1.8rem .22rem .55rem; }
.user-reset-pw-form > div { display: flex; align-items: flex-end; gap: .5rem; flex-wrap: wrap;
  margin-top: .25rem; }
.user-reset-pw-field { flex: 1 1 14rem; max-width: 20rem; }
.user-reset-pw-actions { display: flex; align-items: center; gap: .45rem; flex-wrap: wrap; }
#app .user-reset-pw-form input { width: 100%; }
#app .settings-page time.ts { display: inline; font-variant-numeric: tabular-nums; }
#app .settings-page .badge { font-size: var(--nexus-text-label); padding: .08rem .45rem;
  border-radius: 999px; background: color-mix(in srgb, currentColor 9%, transparent);
  color: var(--pico-muted-color); }
#app .settings-page .form-error { margin: 0; padding: .5rem .75rem; border-radius: 8px;
  font-size: var(--nexus-text-sm); color: var(--nexus-status-err);
  border: 1px solid color-mix(in srgb, var(--nexus-status-err) 45%, transparent);
  background: color-mix(in srgb, var(--nexus-status-err) 8%, transparent);
  overflow-wrap: anywhere; }
/* Wave 5 (F26): quiet counts beside each rail label — the same mono
   tabular pill the dialogs' tablist carries (.dlg-tab-count), so the
   two tablists read as one language. */
.settings-tab-count { font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: var(--nexus-text-label); font-variant-numeric: tabular-nums;
  padding: .02rem .38rem; border-radius: 999px;
  background: color-mix(in srgb, currentColor 9%, transparent); }
.models-status { font-size: var(--nexus-text-meta); overflow-wrap: anywhere; }
.models-status.loading { color: var(--pico-muted-color); }
.models-status.ok { color: var(--nexus-status-ok); }
.models-status.failed { color: var(--nexus-status-err); }
#app .models-details { margin: 0; }
#app .models-details > summary { margin: 0; cursor: pointer; font-size: var(--nexus-text-meta);
  color: var(--nexus-status-ok); }
#app .models-details-list { margin-top: .3rem; padding: .35rem .5rem; border-radius: 7px;
  border: 1px solid color-mix(in srgb, currentColor 18%, transparent);
  background: color-mix(in srgb, currentColor 4%, transparent); color: var(--pico-color);
  font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: var(--nexus-text-label);
  max-height: 9rem; overflow-y: auto; overflow-wrap: anywhere; }
.settings-error { font-size: var(--nexus-text-sm); color: var(--nexus-status-err); overflow-wrap: anywhere; }
/* Wave 6 (F13): visible bordered alert banner inside SettingsView for
   OpFailed / Settings load failures (never hidden in chat #log). */
#app .settings-alert { width: 100%; max-width: 46rem; margin-inline: auto;
  display: flex; align-items: flex-start; gap: .5rem; padding: .6rem .85rem;
  border-radius: 10px; font-size: var(--nexus-text-sm); color: var(--pico-color);
  border: 1px solid color-mix(in srgb, var(--nexus-status-err) 55%, transparent);
  background: color-mix(in srgb, var(--nexus-status-err) 9%, transparent); }
.settings-alert-msg { flex: 1; min-width: 0; overflow-wrap: anywhere; }
#app #settings-alert-dismiss { padding: .1rem .4rem; border: none; background: none;
  font-size: var(--nexus-text-title); line-height: 1; color: var(--pico-muted-color);
  flex-shrink: 0; }
#app #settings-alert-dismiss:hover { color: var(--pico-color); }
/* Settings Wave 2 (F5): always-mounted polite role=\"status\" live region
   and CRUD confirmation banner. Visually collapsed with sr-only clip (never
   display: none) when empty so screen readers keep observing it without
   adding flex gap to .settings-body. */
.settings-status-region { width: 100%; max-width: 46rem; margin-inline: auto; }
.settings-status-region:empty { position: absolute; width: 1px; height: 1px;
  padding: 0; margin: -1px; overflow: hidden; clip-path: inset(50%);
  white-space: nowrap; border: 0; pointer-events: none; }
#app .settings-status { width: 100%;
  display: flex; align-items: flex-start; gap: .5rem; padding: .6rem .85rem;
  border-radius: 10px; font-size: var(--nexus-text-sm); color: var(--pico-color);
  border: 1px solid color-mix(in srgb, var(--nexus-status-ok) 50%, transparent);
  background: color-mix(in srgb, var(--nexus-status-ok) 9%, transparent); }
.settings-status-glyph { color: var(--nexus-status-ok); font-weight: 700; flex-shrink: 0; }
.settings-status-msg { flex: 1; min-width: 0; overflow-wrap: anywhere; }
#app #settings-status-dismiss { padding: .1rem .4rem; border: none; background: none;
  font-size: var(--nexus-text-title); line-height: 1; color: var(--pico-muted-color);
  flex-shrink: 0; }
#app #settings-status-dismiss:hover { color: var(--pico-color); }
/* ui-polish F7: the row is a card — the visible hairline border is the
   .turn.tool recipe; it used to be transparent (invisible), so rows
   read as bare text plus a button row. */
.provider-row { display: flex; flex-direction: column; gap: .4rem; border: 1px solid
  color-mix(in srgb, currentColor 15%, transparent); border-radius: 10px; padding: .55rem .8rem; }
.provider-main { display: flex; flex-direction: column; gap: .15rem; }
/* The row head: name and badges on one line (F7), base URL below. */
.provider-head { display: flex; align-items: center; gap: .4rem; flex-wrap: wrap; }
.provider-name { overflow-wrap: anywhere; }
.provider-sub { font-size: var(--nexus-text-meta); color: var(--pico-muted-color); overflow-wrap: anywhere; }
/* Settings Run 4 (F2): keep `.provider-sub.muted` at full `--pico-muted-color`
   so 12px defaults lines stay WCAG AA compliant in both light and dark themes
   (mixing muted ink toward the card background dropped contrast to 2.72:1 / 3.34:1).
   Differentiate custom overrides by promoting `.provider-sub.override` to
   full `--pico-color` instead of dimming defaults below AA. */
.provider-sub.muted { color: var(--pico-muted-color); }
.provider-sub.override { color: var(--pico-color); }
/* Wave 5 (F14): identity/meta facts — provider URLs, `provider · model`,
   token counts — read as data, not prose: monospace face and tabular
   figures, riding `.provider-sub` for size, color, and wrap. */
.mono-meta { font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-variant-numeric: tabular-nums; }
/* Wave 5 (F14): the provider list mirrors the bot list's card rhythm —
   the rows used to sit directly on the section's larger gap, so the two
   neighbouring tabs stacked their cards differently. */
.provider-list { display: flex; flex-direction: column; gap: .5rem; }
/* Bot rows are cards too — same recipe as .provider-row above. They had
   no rules at all and rendered as bare text plus a button row beside
   the styled provider cards on the neighbouring tab. */
.bot-row { display: flex; flex-direction: column; gap: .4rem; border: 1px solid
  color-mix(in srgb, currentColor 15%, transparent); border-radius: 10px; padding: .55rem .8rem; }
.bot-list { display: flex; flex-direction: column; gap: .5rem; }
/* Badges ride the .provider-head row now (F7): align-self center keeps
   the pill vertically centered against the name instead of stretching
   (default) or pinning to the row's top edge (flex-start). */
.badge { font-size: var(--nexus-text-label); padding: .05rem .4rem; border-radius: 999px; align-self: center;
  border: 1px solid color-mix(in srgb, currentColor 35%, transparent); background:
  color-mix(in srgb, currentColor 6%, transparent); }
.badge.ok, #app .settings-page .badge.ok { color: var(--nexus-status-ok);
  border-color: color-mix(in srgb, var(--nexus-status-ok) 45%, transparent);
  background: color-mix(in srgb, var(--nexus-status-ok) 8%, transparent); }
.badge.off, #app .settings-page .badge.off { color: var(--nexus-status-warn);
  border-color: color-mix(in srgb, var(--nexus-status-warn) 45%, transparent); }
/* Wave 5 (F14): the unrestricted-network state is a warning, not a
   fact — Ochre (--nexus-status-warn) pill with a faint tint, so a bot
   that can reach the host network is legible at a glance in the row. */
.badge.warn, #app .settings-page .badge.warn { color: var(--nexus-status-warn);
  border-color: color-mix(in srgb, var(--nexus-status-warn) 45%, transparent);
  background: color-mix(in srgb, var(--nexus-status-warn) 8%, transparent); }
.badge.err, #app .settings-page .badge.err { color: var(--nexus-status-err);
  border-color: color-mix(in srgb, var(--nexus-status-err) 45%, transparent);
  background: color-mix(in srgb, var(--nexus-status-err) 8%, transparent); }
/* Wave 5 (F23/F10), unified across all Settings tabs: the section-head
   Add buttons take the header buttons' compact scale
   (#new-thread/.open-settings-btn) instead of the full #app button CTA
   size, and their `.on` state (the add dialog/form is open) tints like
   the active rail tab. */
#app .settings-add-btn { font-size: var(--nexus-text-sm); padding: .28rem .7rem; flex-shrink: 0; }
#app .settings-add-btn.on { border-color: var(--pico-primary); color: var(--pico-primary);
  background: color-mix(in srgb, var(--pico-primary) 8%, transparent); }
/* The add/edit form is a bordered card with a heading (F7) — the add
   form used to be three bare stacked inputs. The heading mirrors the
   sidebar's label language (tiny caps) instead of Pico's h3 scale;
   its spacing is the flex gap, hence margin: 0. */
.provider-form { display: flex; flex-direction: column; gap: .45rem; border: 1px solid
  color-mix(in srgb, currentColor 15%, transparent); border-radius: 10px; padding: .6rem .8rem; }
.provider-form[hidden] { display: none; }
#app .provider-form h3 { margin: 0; font-size: var(--nexus-text-label); font-weight: 600;
  text-transform: uppercase; letter-spacing: .07em; color: var(--pico-muted-color); }
.provider-form input { min-width: 0; }
/* Settings empty-state action row (Bots tab with 0 providers). */
.settings-empty-row { display: flex; flex-wrap: wrap; align-items: center; gap: .6rem; }
.settings-empty-row p { margin: 0; }
/* Settings Phase 2 (F1, F5, F11, F16): shared full-screen inline editor view
   inside `.settings-page section`, scrolling on `#layout.settings-mode` with
   zero height cap and zero modal chrome. Header bar (Back + h2 + entity pill +
   optional 7px-radius sub-tabs), 2-column desktop form grids, and sticky bottom
   action bar with monospace config summary + Cancel/Save. #app-prefix per
   AGENTS.md cascade trap 2. */
#app .settings-editor { display: flex; flex-direction: column; gap: .85rem; width: 100%; }
#app .settings-editor-head { display: flex; flex-direction: column; align-items: stretch; gap: .45rem;
  padding: 0 0 .7rem;
  border-bottom: 1px solid color-mix(in srgb, currentColor 14%, transparent); }
#app .settings-editor-head.has-tabs { padding-bottom: 0; }
#app .settings-editor-nav { display: flex; align-items: center; }
#app .settings-editor-back { display: inline-flex; align-items: center; gap: .35rem;
  padding: .22rem .55rem; margin: 0 0 0 -.55rem; border-color: transparent; background: transparent;
  color: var(--pico-muted-color); font-size: var(--nexus-text-sm); font-weight: 500; }
#app .settings-editor-back:hover:not(:disabled) { color: var(--pico-color);
  background: color-mix(in srgb, currentColor 6%, transparent); border-color: transparent; }
#app .settings-editor-title-row { display: flex; align-items: center; gap: .55rem; flex-wrap: wrap; min-width: 0; }
#app .settings-editor-entity { font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: var(--nexus-text-meta); padding: .08rem .5rem; border-radius: 999px;
  border: 1px solid color-mix(in srgb, currentColor 18%, transparent);
  background: color-mix(in srgb, currentColor 4%, transparent);
  color: var(--pico-muted-color); overflow: hidden; text-overflow: ellipsis;
  white-space: nowrap; max-width: 18rem; }
#app .editor-tablist { display: flex; align-items: center; gap: .15rem; overflow-x: auto;
  scrollbar-width: none; margin-bottom: -1px; margin-top: .2rem; }
#app .editor-tablist::-webkit-scrollbar { display: none; }
#app .editor-tab { appearance: none; border: none; border-bottom: 2px solid transparent;
  border-radius: 7px 7px 0 0; background: transparent; margin: 0;
  padding: .42rem .72rem .48rem; font-size: var(--nexus-text-sm); font-weight: 500;
  color: var(--pico-muted-color); display: inline-flex; align-items: center; gap: .38rem;
  white-space: nowrap; }
#app .editor-tab:hover { color: var(--pico-color);
  background: color-mix(in srgb, currentColor 5%, transparent); border-color: transparent;
  border-bottom-color: transparent; }
#app .editor-tab[aria-selected='true'] { color: var(--pico-primary); font-weight: 600;
  border-bottom-color: var(--pico-primary); }
#app .editor-tab[aria-selected='true']:hover { border-bottom-color: var(--pico-primary); }
#app .editor-tab:focus:not(:focus-visible) { box-shadow: none; }
#app .editor-tab-count { font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: var(--nexus-text-label); font-variant-numeric: tabular-nums;
  padding: .02rem .38rem; border-radius: 999px;
  background: color-mix(in srgb, currentColor 9%, transparent); }
#app .editor-tab-count.warn { color: var(--nexus-status-warn);
  background: color-mix(in srgb, var(--nexus-status-warn) 14%, transparent); }
#app .editor-tab-err { font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: var(--nexus-text-label); font-weight: 700; color: var(--nexus-status-err); }
#app .settings-editor > form.settings-editor-form { border: none; border-radius: 0; padding: 0; gap: 0; }
#app .settings-editor-body { padding: .15rem 0 1rem; display: flex; flex-direction: column; gap: .8rem; }
#app .editor-tabpanel { display: flex; flex-direction: column; gap: .8rem; flex-shrink: 0; }
#app .editor-tabpanel[hidden] { display: none; }
#app .form-grid-2 { display: grid; grid-template-columns: 1fr; gap: .75rem; }
#app .form-grid-2 > .form-field { min-width: 0; }
@media (min-width: 640px) {
  #app .form-grid-2 { grid-template-columns: repeat(2, minmax(0, 1fr)); gap: .75rem .9rem; }
}
#app .form-field { display: flex; flex-direction: column; gap: .25rem; min-width: 0; }
#app .form-field > label,
#app .workspace-field > label { font-size: var(--nexus-text-sm); font-weight: 500;
  color: var(--pico-color); }
#app .req-mark { font-size: var(--nexus-text-label); font-weight: 400;
  color: var(--pico-muted-color); }
#app .settings-editor textarea { resize: vertical; min-height: 4.5rem; flex: 0 0 auto; }
#app .settings-editor textarea.bot-system-prompt { min-height: 7rem; }
#app .mono-input { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: var(--nexus-text-sm); line-height: 1.5; }
#app .settings-editor h3.skill-sub-heading { margin: 0; font-size: var(--nexus-text-sm); font-weight: 500; text-transform: none; letter-spacing: normal; color: var(--pico-color); }
#app .skill-files-head { display: flex; align-items: center; justify-content: space-between; flex-wrap: wrap; gap: .5rem; }
#app .skill-file-panel .row-controls button,
#app .skill-file-new-panel .row-controls button { font-size: var(--nexus-text-sm); padding: .36rem .8rem; }
#app #save-skill-file { background: var(--pico-primary-background); border-color: var(--pico-primary-border); color: var(--pico-primary-inverse); font-weight: 600; }
#app #save-skill-file:hover:not(:disabled) { background: var(--pico-primary-hover-background); border-color: var(--pico-primary-hover-border); }
#app .skill-file-item > .confirm-delete { padding: .45rem .7rem; border-top: 1px solid color-mix(in srgb, currentColor 12%, transparent); }
#app .skill-file-list { display: flex; flex-direction: column; border: 1px solid color-mix(in srgb, currentColor 15%, transparent); border-radius: 10px; overflow: hidden; }
#app .skill-file-item + .skill-file-item { border-top: 1px solid color-mix(in srgb, currentColor 12%, transparent); }
#app .skill-file-row { display: flex; align-items: center; justify-content: space-between; gap: .5rem; padding: .45rem .7rem; }
#app .skill-file-item.is-open > .skill-file-row { background: color-mix(in srgb, currentColor 5%, transparent); }
#app .skill-file-toggle { flex: 1 1 auto; min-width: 0; display: inline-flex; align-items: center; gap: .65rem; background: none; border: none; padding: .15rem 0; margin: 0; text-align: left; color: var(--pico-color); font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: var(--nexus-text-sm); font-weight: 600; cursor: pointer; }
#app .skill-file-toggle:hover { color: var(--pico-primary); }
#app .skill-file-chev { font-size: .8em; opacity: .7; width: 1rem; margin-right: .1rem; text-align: center; flex-shrink: 0; }
#app .skill-file-path-label { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
#app .skill-file-actions { display: inline-flex; align-items: center; gap: .35rem; flex-shrink: 0; }
#app .skill-file-panel { border-top: 1px solid color-mix(in srgb, currentColor 12%, transparent); padding: .7rem; display: flex; flex-direction: column; gap: .6rem; background: color-mix(in srgb, currentColor 3%, transparent); }
#app .skill-file-new-panel { border: 1px solid color-mix(in srgb, currentColor 15%, transparent); border-radius: 10px; padding: .75rem; display: flex; flex-direction: column; gap: .6rem; background: color-mix(in srgb, currentColor 3%, transparent); }
#app .skill-file-panel .checkbox-field,
#app .skill-file-new-panel .checkbox-field { display: flex; align-items: center; gap: .45rem; cursor: pointer; }
#app .skill-file-pre { margin: 0; padding: .75rem; max-height: 26rem; overflow: auto; white-space: pre-wrap; overflow-wrap: anywhere; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: var(--nexus-text-meta); line-height: 1.5; border: 1px solid color-mix(in srgb, currentColor 14%, transparent); border-radius: 8px; background: var(--pico-code-background-color); color: var(--pico-color); }
#app .skill-file-pre:focus-visible { outline: 2px solid var(--pico-primary); outline-offset: 2px; }
#app .workspace-fieldset { display: flex; flex-direction: column; gap: .6rem; margin: 0;
  padding: .65rem .75rem .75rem; border-radius: 10px;
  border: 1px solid color-mix(in srgb, currentColor 15%, transparent); }
#app .workspace-fieldset legend { font-size: var(--nexus-text-label); font-weight: 600;
  text-transform: uppercase; letter-spacing: .07em; color: var(--pico-muted-color);
  padding: 0 .3rem; }
#app .workspace-field { display: flex; flex-direction: column; gap: .25rem; }
#app .workspace-domains-wrap[hidden] { display: none; }
#app .workspace-host-warn { padding: .5rem .65rem; border-radius: 8px;
  font-size: var(--nexus-text-sm); color: var(--pico-color);
  border: 1px solid color-mix(in srgb, var(--nexus-status-warn) 45%, transparent);
  background: color-mix(in srgb, var(--nexus-status-warn) 9%, transparent); }
#app .workspace-host-warn strong { color: var(--nexus-status-warn); }
#app .settings-editor-foot { position: sticky; bottom: 0; z-index: 5;
  display: flex; align-items: center; justify-content: space-between;
  gap: .75rem; padding: .75rem 0; margin-top: .25rem;
  border-top: 1px solid color-mix(in srgb, currentColor 14%, transparent);
  background: var(--pico-background-color); }
#app .settings-editor-summary { font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: var(--nexus-text-meta); color: var(--pico-muted-color);
  overflow: hidden; text-overflow: ellipsis; white-space: nowrap; min-width: 0; }
#app .settings-editor-summary-compact { display: none;
  font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: var(--nexus-text-meta); color: var(--pico-muted-color);
  overflow: hidden; text-overflow: ellipsis; white-space: nowrap; min-width: 0; }
#app .settings-editor-actions { display: flex; align-items: center; gap: .45rem;
  margin-left: auto; flex-shrink: 0; }
#app .settings-editor-foot button { font-size: var(--nexus-text-sm); padding: .36rem .8rem; }
#app .settings-editor-foot button[type='submit'] { background: var(--pico-primary-background);
  border-color: var(--pico-primary-border); color: var(--pico-primary-inverse);
  font-weight: 600; }
#app .settings-editor-foot button[type='submit']:hover:not(:disabled) {
  background: var(--pico-primary-hover-background);
  border-color: var(--pico-primary-hover-border); }
/* Field margins inside the cards are already zero: the app-wide
   `#app select, #app textarea, #app input, #app label { margin: 0 }`
   rule below outranks Pico's. What still leaked into the cards were
   BUTTON margins (Pico gives every button a 1rem bottom margin) and
   the input+small hint's -.75rem pull-up, which clipped it under the
   input's border. Zero those so the flex gap rules the rhythm (the
   hint keeps Pico's width:100% block). */
#app .provider-form button { margin: 0; }
#app .provider-form small { display: block; margin: 0; }
#app .provider-form small.field-error { color: var(--nexus-status-err); }
#app .provider-form small.settings-warn-inline { color: var(--nexus-status-warn);
  font-size: var(--nexus-text-meta); }
#app .context-window-hint-row { display: flex; align-items: center; gap: .5rem; flex-wrap: wrap; }
#app .provider-form .context-window-hint-row small.context-window-hint { width: auto;
  display: inline; margin: 0; }
#app .context-window-use { font-size: var(--nexus-text-label); padding: .15rem .5rem; margin: 0;
  border-color: color-mix(in srgb, var(--pico-primary) 45%, transparent); color: var(--pico-primary); }
#app .context-window-use:hover:not(:disabled) { border-color: var(--pico-primary);
  background: color-mix(in srgb, var(--pico-primary) 10%, transparent); color: var(--pico-primary); }
.provider-row p.settings-error { margin: 0; }
.provider-form-buttons { display: flex; gap: .3rem; }
/* Settings -> Schedules layout (F2): flat bordered rows, clamped prompts,
   scrollable run history table, and Signal Blue primary CTAs matching
   nexus's Operator's Bench primitives. */
#app #add-schedule.settings-add-btn {
  background: var(--pico-primary-background);
  border-color: var(--pico-primary-border);
  color: var(--pico-primary-inverse); font-weight: 600; }
#app .schedule-row h3.provider-name { margin: 0; font-size: inherit; font-weight: 700;
  line-height: inherit; color: inherit; }
#app .schedule-row .project-badge { margin-left: 0; }
#app .schedule-prompt { margin: 0; display: -webkit-box; -webkit-line-clamp: 2;
  -webkit-box-orient: vertical; overflow: hidden; overflow-wrap: anywhere; }
#app .schedule-footer { display: flex; flex-direction: column; gap: .4rem;
  padding-top: .4rem;
  border-top: 1px solid color-mix(in srgb, currentColor 12%, transparent); }
#app .schedule-history-toggle { align-self: flex-start;
  display: inline-flex; align-items: center; gap: .35rem;
  margin: 0; padding: .2rem .5rem;
  background: transparent;
  border: 1px solid color-mix(in srgb, currentColor 18%, transparent);
  border-radius: var(--pico-border-radius);
  font-size: var(--nexus-text-label); font-weight: 500;
  color: var(--pico-muted-color); }
@media (hover: hover) {
  #app #add-schedule.settings-add-btn:hover:not(:disabled) {
    background: var(--pico-primary-hover-background);
    border-color: var(--pico-primary-hover-border); }
  #app .schedule-history-toggle:hover:not(:disabled) {
    color: var(--pico-color);
    border-color: color-mix(in srgb, currentColor 32%, transparent);
    background: color-mix(in srgb, currentColor 6%, transparent); }
}
#app .schedule-history-toggle[aria-expanded='true'] {
  color: var(--pico-primary);
  border-color: color-mix(in srgb, var(--pico-primary) 45%, transparent);
  background: color-mix(in srgb, var(--pico-primary) 8%, transparent); }
#app .schedule-runs { display: flex; flex-direction: column; gap: .4rem;
  padding-top: .2rem; }
#app .schedule-runs h4 { margin: 0; font-size: var(--nexus-text-label); font-weight: 600;
  text-transform: uppercase; letter-spacing: .07em; color: var(--pico-muted-color); }
#app .schedule-runs p { margin: 0; }
#app .schedule-runs-wrap { overflow-x: auto; max-width: 100%; }
#app .schedule-runs-table { width: 100%; margin: 0; font-size: var(--nexus-text-meta);
  border-collapse: collapse; font-variant-numeric: tabular-nums; }
#app .schedule-runs-table th, #app .schedule-runs-table td {
  padding: .3rem .45rem; text-align: left; vertical-align: middle;
  border-bottom: 1px solid color-mix(in srgb, currentColor 10%, transparent);
  background: transparent; }
#app .schedule-runs-table th { font-size: var(--nexus-text-label); font-weight: 600;
  color: var(--pico-muted-color); white-space: nowrap; }
#app .schedule-runs-table tbody tr:last-child td { border-bottom: none; }
#app .schedule-run-notes { display: flex; flex-direction: column;
  align-items: flex-start; gap: .25rem; }
#app .schedule-run-err { margin: 0; font-size: var(--nexus-text-meta);
  line-height: 1.35; overflow-wrap: anywhere; }
#app .schedule-cron-presets { display: flex; flex-wrap: wrap; gap: .3rem; }
#app .schedule-preset-btn[aria-pressed='true'] {
  color: var(--pico-primary);
  border-color: color-mix(in srgb, var(--pico-primary) 45%, transparent);
  background: color-mix(in srgb, var(--pico-primary) 8%, transparent); }
#app .schedule-editor label.checkbox-field { display: flex; align-items: center;
  gap: .45rem; cursor: pointer; font-size: var(--nexus-text-sm); }
/* Wave 5 (F26): the old compact button override is gone — these divs
   sit on the editor foot, so `#app .settings-editor-foot button` (sm = the
   12px floor, roomier padding) is the one typography owner. */
/* The bot forms' tool and MCP server pickers (issues #121, #162, #248):
   Pico fieldsets inside the bot editor's `.settings-editor-body`.
   Checkboxes, switches, borders, and focus rings are Pico's; only the
   layout is patched. Lists flow at full height without nested scrollbars
   so the tools and MCP server toggles scroll together on the page. */
.tool-picker { display: flex; flex-direction: column; gap: .35rem; margin: 0;
  padding: .45rem .55rem; border-radius: 10px; }
#app .tool-picker[aria-invalid='true'] { border: 1px solid var(--pico-form-element-invalid-border-color); }
.tool-picker legend { font-size: var(--nexus-text-label); font-weight: 600; text-transform: uppercase;
  letter-spacing: .07em; color: var(--pico-muted-color); padding: 0 .25rem; }
.tool-picker-controls { display: flex; align-items: center; gap: .3rem; flex-wrap: wrap; }
.tool-picker-filter { display: flex; }
#app .tool-picker-controls button { font-size: var(--nexus-text-label); padding: .15rem .5rem; margin: 0; }
.tool-picker-count { margin-left: auto; font-variant-numeric: tabular-nums; }
#app .tool-picker-warn { padding: .42rem .6rem; border-radius: 8px;
  font-size: var(--nexus-text-meta); color: var(--nexus-status-warn);
  border: 1px solid color-mix(in srgb, var(--nexus-status-warn) 45%, transparent);
  background: color-mix(in srgb, var(--nexus-status-warn) 9%, transparent); }
/* The Custom switch's row (fold control, issue #121): flex so the
   Pico switch track and its label sit on one line. */
.tool-picker-switch { display: flex; align-items: center; gap: .45rem; }
/* Wave 7 (F2): the collapsed preview of the default set — readable
   without flipping Custom, mutating nothing. The chips reuse the row's
   .info-tools/.tool-chip language. */
.tool-defaults-preview { margin: 0; }
#app .tool-defaults-preview > summary {
  font-size: var(--nexus-text-sm); color: var(--pico-muted-color);
  cursor: pointer; user-select: none; }
#app .tool-defaults-preview[open] > summary { margin-bottom: .45rem; }
#app .tool-defaults-preview .info-tools { margin-top: .1rem; }
.tool-picker-list { display: flex; flex-direction: column; gap: .35rem; }
@media (min-width: 640px) {
  .tool-picker-list { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: .4rem .85rem; }
  .tool-picker-group-label, .tool-picker-list > .muted { grid-column: 1 / -1; }
}
.tool-picker-group-label { font-size: var(--nexus-text-label); font-weight: 600; text-transform: uppercase;
  letter-spacing: .06em; color: var(--pico-muted-color); margin-top: .35rem; }
.tool-picker-group-label:first-child { margin-top: 0; }
/* overflow-wrap: anywhere lets a long qualified MCP/plugin name or title
   break cleanly inside the list instead of triggering horizontal scroll. */
.tool-picker-list .checkbox-field.tool-option { display: flex; align-items: flex-start;
  gap: .45rem; min-width: 0; overflow-wrap: anywhere; }
#app .tool-picker-list .tool-option input[type='checkbox'] { flex: 0 0 auto; margin-top: .18rem; }
.tool-option-body { display: flex; flex-direction: column; gap: .08rem; min-width: 0; }
.tool-option-head { display: inline-flex; align-items: baseline; gap: .35rem; flex-wrap: wrap; }
.tool-option-name { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: var(--nexus-text-sm);
  line-height: 1.3; }
.tool-default-badge { color: var(--pico-muted-color); font-weight: 500; }
.tool-option-title { font-size: var(--nexus-text-meta); line-height: 1.3; }
.tool-picker-list .muted, .tool-picker-controls .muted { font-size: var(--nexus-text-meta); }
/* Form visuals (borders, focus rings, filled backgrounds, dark mode) are
   Pico's, driven by the tokens above. Only the layout leftovers are
   patched: every form here is a flex row/column with explicit gaps, so
   Pico's stacked-form margins (fields and labels) are noise, and form
   elements must keep inheriting the 15px base. */
#app select, #app textarea, #app input, #app label { margin: 0; font: inherit; }
#app input, #app textarea { caret-color: var(--pico-primary); }
#chat { min-width: 0; display: flex; flex-direction: column; }
#log-wrap { flex: 1; min-height: 0; position: relative; display: flex; flex-direction: column; }
#log { flex: 1; min-height: 0; overflow-y: auto; padding: 1rem; display: flex; flex-direction: column; }
/* ui-polish F6: `#log` spans the whole pane, so on a wide screen a 46rem
   `.turn` with `align-self: flex-end`/`flex-start` pinned user and assistant
   to OPPOSITE edges with dead space between. The fix is one inner column:
   a centered 52rem wrapper gives the bubbles a narrow enough lane for their
   existing per-child `align-self` to read as right/left, not edge-pinned.
   (`align-items: center` on `#log` was ruled out — `align-self` on the turns
   overrides it per child, so the bubbles stay edge-pinned.) The wrapper is
   the only child, so the gap moves inside it; `#log` stays the scroll
   container that `autoscroll_js` observes, and `#jump-latest` stays
   pane-relative (it anchors to `#log-wrap`, not to this column). */
.conversation { width: 100%; max-width: 52rem; margin-inline: auto; flex: 1 0 auto;
  display: flex; flex-direction: column; gap: .8rem; }
/* The prefix is load-bearing in BOTH directions: it lifts the bare-element
   resets below above Pico, and every compact app-local button class must
   carry it too — bare `.ctl`/`.tag-chip`/`#filter-clear` ((0,x,x) or a
   lone id) lose to `#app button` (1,0,1) on the id count, which is how
   the chrome rendered at full CTA size (ui-polish F1). New compact button
   rules: prefix them. */
#app #jump-latest { position: absolute; right: 1rem; bottom: .8rem; width: 2.2rem; height: 2.2rem;
  padding: 0; border-radius: 50%; font-size: var(--nexus-text-title); line-height: 1;
  background: var(--pico-card-background-color); }
#app #jump-latest[hidden] { display: none; }
.turn { max-width: min(46rem, 100%); padding: .55rem .8rem; border-radius: 10px; white-space: pre-wrap; overflow-wrap: anywhere; }
.turn.user { align-self: flex-end; background: color-mix(in srgb, var(--pico-primary) 16%, transparent); }
.turn.assistant { align-self: flex-start; background: color-mix(in srgb, currentColor 8%, transparent); }
/* Roster messages (environments plan Phase 1): a user-role row whose
   display-only author sidecar is `system` renders as a muted status
   line, not a chat bubble — same inert text nodes, smaller type, no
   pill. #app-prefix per the cascade traps above. */
#app .turn.status { align-self: center; max-width: 92%; background: none;
  border: none; padding: .1rem 0; font-size: var(--nexus-text-meta); color: var(--pico-muted-color);
  text-align: center; }
#app .turn.status time { font-size: var(--nexus-text-meta); }
/* Context compaction divider (context-compaction Phase 2): Pico-native
   <details>/<summary> rendered inline at its chronological cutoff_index,
   centered as a quiet hairline divider with expandable verbatim summary. */
details.turn.compaction { margin: 0; align-self: center; width: 100%; max-width: 46rem;
  padding: .25rem .7rem; border-radius: 10px; font-size: var(--nexus-text-sm);
  border: 1px dashed color-mix(in srgb, currentColor 24%, transparent);
  background: color-mix(in srgb, currentColor 3%, transparent); }
details.turn.compaction > summary { cursor: pointer; font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: var(--nexus-text-meta); color: var(--pico-muted-color); margin: 0; white-space: normal; }
#app details.turn.compaction > summary time.ts { display: inline; margin-top: 0; margin-left: .45rem; }
details.turn.compaction .compaction-body { padding: .4rem 0 .15rem; }
details.turn.compaction .compaction-focus { margin: 0 0 .35rem; font-size: var(--nexus-text-meta);
  color: var(--pico-muted-color); white-space: pre-wrap; overflow-wrap: anywhere; }
details.turn.compaction .compaction-summary { white-space: pre-wrap; overflow-wrap: anywhere;
  font-size: var(--nexus-text-sm); max-height: 45vh; overflow-y: auto; }
/* Inbound bot message chip (issue #122, nexus/ui bot_turn): a
   bot-delivered user line folds up like a thinking chip instead of
   reading as the user's own bubble — collapsed, the summary names the
   sender beside the message's age; expanded, the body renders the
   sender's text through the same security-safe markdown renderer as
   assistant turns. Same dashed chip look as reasoning, same left lane:
   it is inbound traffic, not the user's own line. Collapsed padding
   matches `.chip-row > details.turn.reasoning` and `.turn.tool`
   (`.1rem .5rem`) so it reads as the same compact pill even outside a
   `.chip-row`; `[open]` restores the roomy block padding (`.35rem .7rem`).
   The summary stays in Pico's native flow (NOT `display: flex`, which
   disables `::after`'s `float: right`, adds flex `gap` on top of Pico's
   `::after` margin, and baseline-shifts the chevron); `time.ts` flips to
   `display: inline` to sit beside the sender name. The margin resets kill
   Pico's accordion spacing — bare `details` carries a 1rem bottom margin
   and `details[open]>summary` another 1rem under the label (class count
   on `details.turn.bot > summary` beats Pico's `details[open]>summary`). */
details.turn.bot { margin: 0; align-self: flex-start; max-width: min(46rem, 100%); padding: .1rem .5rem; border-radius: 10px;
  font-size: var(--nexus-text-sm); border: 1px dashed color-mix(in srgb, currentColor 22%, transparent);
  background: color-mix(in srgb, currentColor 4%, transparent); }
details.turn.bot[open] { padding: .35rem .7rem; }
details.turn.bot > summary { cursor: pointer; font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: var(--nexus-text-meta); color: var(--pico-muted-color); margin: 0; white-space: normal; }
#app details.turn.bot > summary time.ts { display: inline; margin-top: 0; margin-left: .45rem; }
details.turn.bot .bot-body { padding: .3rem 0 .1rem; }
/* Per-message timestamp (nexus/ui time_stamp): a small muted line under
   the bubble text. #app-prefix per the cascade traps above (bare `time`
   could meet framework element rules); `white-space` resets off `.turn`'s
   pre-wrap so the label wraps as a normal short line. The server label is
   the no-JS fallback — `timestamps_js` re-ages it and localizes `title`.
   User bubbles right-align the stamp to hug the pill's anchored edge. */
#app .turn time.ts { display: block; margin-top: .3rem; font-size: var(--nexus-text-meta);
  font-variant-numeric: tabular-nums; color: var(--pico-muted-color); white-space: normal; }
#app .turn.user time.ts { text-align: right; }
#app .turn.md > time.ts:last-child { margin-bottom: 0; }
/* Markdown turns (.md, see nexus/ui/markdown): the renderer emits block
   semantics, so pre-wrap text flow switches off and the blocks get
   chat-sized margins. Headings collapse to body size — a chat bubble is
   not a document page. Covers BOTH markdown scopes: committed assistant
   bubbles (.turn.md) and expanded bot-message chip bodies (issue #122's
   .turn.bot .md). #app-prefixed per the Pico cascade traps: Pico matches
   bare h1..h6/pre/p rules and these must beat them inside the bubble. */
#app .turn.md, #app .turn.bot .md { white-space: normal; }
#app .turn.md > :first-child, #app .turn.bot .md > :first-child { margin-top: 0; }
#app .turn.md > :last-child, #app .turn.bot .md > :last-child { margin-bottom: 0; }
#app .turn.md :is(h1,h2,h3,h4,h5,h6), #app .turn.bot .md :is(h1,h2,h3,h4,h5,h6)
  { font-size: 1em; line-height: 1.35; margin: .6rem 0 .2rem; }
#app .turn.md p, #app .turn.bot .md p { margin: .3rem 0; }
#app .turn.md :is(ul,ol), #app .turn.bot .md :is(ul,ol) { margin: .3rem 0; }
#app .turn.md pre, #app .turn.bot .md pre { margin: .4rem 0; white-space: pre; }
/* Wave 4 (F22): fenced code block wrapper with quiet header (optional
   language label + delegated Copy button) and flat single hairline border. */
#app .turn.md .code-block, #app .turn.bot .md .code-block {
  max-width: 100%; margin: .45rem 0; border-radius: var(--pico-border-radius);
  border: 1px solid color-mix(in srgb, currentColor 15%, transparent);
  background: var(--pico-code-background-color); overflow: hidden; }
#app .turn.md .code-head, #app .turn.bot .md .code-head {
  display: flex; align-items: center; justify-content: space-between; gap: .5rem;
  padding: .22rem .55rem;
  border-bottom: 1px solid color-mix(in srgb, currentColor 12%, transparent);
  background: color-mix(in srgb, currentColor 4%, transparent); }
#app .turn.md .code-lang, #app .turn.bot .md .code-lang {
  font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: var(--nexus-text-label); color: var(--pico-muted-color);
  overflow: hidden; text-overflow: ellipsis; white-space: nowrap; min-width: 0; }
#app .code-copy { padding: .1rem .45rem; font-size: var(--nexus-text-label); line-height: 1.3;
  color: var(--pico-muted-color); flex-shrink: 0;
  border-color: color-mix(in srgb, currentColor 20%, transparent); }
#app .code-copy:hover:not(:disabled) { color: var(--pico-color); }
#app .turn.md .code-block pre, #app .turn.bot .md .code-block pre {
  margin: 0; border-radius: 0; background: transparent; white-space: pre; overflow-x: auto; }
/* Wave 4 (F14): horizontal scroll container keeps multi-column GFM tables
   inside narrow/390px bubbles without blowing out the viewport. */
#app .turn.md .overflow-auto, #app .turn.bot .md .overflow-auto {
  max-width: 100%; overflow-x: auto; margin: .4rem 0; }
#app .turn.md .overflow-auto > table, #app .turn.bot .md .overflow-auto > table {
  margin: 0; font-size: .9em; font-variant-numeric: tabular-nums; }
#app .turn.md table, #app .turn.bot .md table { margin: .4rem 0; font-size: .9em;
  font-variant-numeric: tabular-nums; }
#app .turn.md blockquote, #app .turn.bot .md blockquote { margin: .4rem 0; }
details.turn.reasoning { align-self: flex-start; max-width: min(46rem, 100%); padding: .35rem .7rem; border-radius: 10px;
  font-size: var(--nexus-text-sm); color: var(--pico-muted-color);
  border: 1px dashed color-mix(in srgb, currentColor 22%, transparent);
  background: color-mix(in srgb, currentColor 4%, transparent); }
details.turn.reasoning > summary { cursor: pointer; font-style: italic; color: var(--pico-muted-color);
  font-size: var(--nexus-text-meta); font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
details.turn.reasoning.live > summary { color: var(--nexus-status-warn); }
.reasoning-body { white-space: pre-wrap; overflow-wrap: anywhere; padding: .3rem 0 .1rem;
  max-height: 40vh; overflow-y: auto; }
/* Tool chips are real buttons (nexus/ui tool_card / pending_card): one
   compact clickable control — the tool name — whose click opens the
   full-call dialog. Everything here is #app-prefixed on purpose: the
   #app button reset above is (1,0,1), so the bare .turn.tool rules of
   the old details cards lost to it on the id count (font, padding,
   background AND the state tints below would all have reverted to the
   reset). Chip look matches the old collapsed card: transparent
   background, hairline tinted border, mono face, shrink-wrapped. */
#app .turn.tool { display: inline-flex; align-items: center; gap: .3rem; align-self: flex-start;
  max-width: 100%; font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: var(--nexus-text-meta); line-height: 1rem; padding: .1rem .5rem; margin: 0; border-radius: 10px;
  border: 1px solid color-mix(in srgb, currentColor 15%, transparent); background: transparent;
  color: inherit; text-align: left; }
/* Hover/focus affordance is a box-shadow ring, NOT a border-color
   change: a hover border would out-rank the state tints below (same id
   count, more classes) and the running/completed/failed state would
   vanish whenever the user pointed at the chip. */
#app .turn.tool:hover:not(:disabled), #app .turn.tool:focus-visible {
  box-shadow: 0 0 0 1px color-mix(in srgb, currentColor 30%, transparent); }
.tool-glyph { flex-shrink: 0; line-height: 1; }
.tool-err { font-size: var(--nexus-text-label); flex-shrink: 0; }
.tool-meta { display: flex; align-items: baseline; gap: .5rem; min-width: 0; flex-wrap: wrap; }
.tool-name { overflow-wrap: anywhere; min-width: 0; }
.call-id { color: var(--pico-muted-color); font-size: var(--nexus-text-label); overflow-wrap: anywhere; }
.tool-status { margin-left: auto; font-size: var(--nexus-text-label); text-transform: uppercase; letter-spacing: .05em; }
#app .tool.running { border-color: color-mix(in srgb, var(--nexus-status-warn) 55%, transparent); }
#app .tool.running .tool-status, #app .tool.running .tool-glyph { color: var(--nexus-status-warn); }
#app .tool.done { border-color: color-mix(in srgb, var(--nexus-status-ok) 45%, transparent); }
#app .tool.done .tool-status, #app .tool.done .tool-glyph { color: var(--nexus-status-ok); }
#app .tool.failed { border-color: color-mix(in srgb, var(--nexus-status-err) 55%, transparent); }
#app .tool.failed .tool-status, #app .tool.failed .tool-glyph, #app .tool.failed .tool-err { color: var(--nexus-status-err); }
/* Full-call popup (nexus/ui tool_pop): Pico styles <dialog open> as the
   centered overlay — backdrop blur and dim included, no script — and its
   article child as the card. These rules only carry the app's chip
   language into the card (mono face, state tints, tiny-caps section
   labels), widen it for reading code, and style the chrome: the close X
   floats in the card's top-right corner (the article is its positioning
   context), and the header keeps its text clear of it. The backdrop
   click-catcher (.tool-pop-hit) is styled with the dialog rules below.
   #app-prefix per the cascade traps. */
#app .tool-pop { position: relative; max-width: min(58rem, 92vw); font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  border: 1px solid color-mix(in srgb, currentColor 15%, transparent); }
/* The card is the scroll container (Pico), so the header — and the ✕
   anchored to it — must stick: top: 0 pins both while long content
   scrolls underneath, and the opaque card background stops scrolled text
   showing through. Sticky is a positioned value, so the header becomes
   the ✕'s anchor (replacing the article-relative position on .tool-pop). */
#app .tool-pop > header { display: flex; align-items: baseline; gap: .6rem;
  position: sticky; top: 0; padding-right: 2.4rem; margin: 0;
  background: var(--pico-card-background-color); }
#app .tool-pop > header h2 { font-size: var(--nexus-text-brand); margin: 0;
  overflow-wrap: anywhere; }
#app .tool-pop-sec { margin-top: .8rem; }
#app .tool-pop-sec-head { display: flex; align-items: center;
  justify-content: space-between; gap: .5rem; }
#app .tool-pop h3 { margin: .8rem 0 0; font-size: var(--nexus-text-label); font-weight: 600;
  text-transform: uppercase; letter-spacing: .07em; color: var(--pico-muted-color); }
#app .tool-pop-sec-head h3 { margin: 0; }
/* pre-wrap + anywhere, not Pico's scrolling pre: a codemode script
   decodes to real newlines but can still carry long lines, and raw JSON
   arguments are one giant line — wrap them inside the card instead of
   scrolling horizontally. */
#app .tool-pop pre { margin: .3rem 0 0; font-size: var(--nexus-text-sm); white-space: pre-wrap;
  overflow-wrap: anywhere; }
#app .tool-pop .tool-meta { margin-top: .2rem; }
/* The close X: a text glyph pinned to the card's corner, out of the
   header's flow (absolute + float-cancelled). Sized ~1.5x a header
   button label so it reads as a control, not punctuation. The shell's
   #app button reset out-ranks Pico's .close rule and strips the icon
   background — the glyph replaces it. */
#app .tool-pop .close { position: absolute; top: .35rem; right: .55rem; background-image: none;
  width: auto; height: auto; padding: 0 .3rem; margin: 0; border: none; font-size: var(--nexus-text-title);
  line-height: 1.3; color: var(--pico-muted-color); }
#app .tool-pop .close:hover, #app .tool-pop .close:focus { color: var(--pico-color); }
/* The backdrop click-catcher (nexus/ui tool_pop): an invisible inset-0
   layer inside the dialog, BELOW the card in paint order (later sibling
   wins, both positioned), carrying the close handler — clicks outside
   the card hit it, clicks on the card never reach it. */
#app .tool-pop-hit { position: absolute; inset: 0; }
#app .tool-pop.running { border-color: color-mix(in srgb, var(--nexus-status-warn) 55%, transparent); }
#app .tool-pop.running .tool-status { color: var(--nexus-status-warn); }
#app .tool-pop.done { border-color: color-mix(in srgb, var(--nexus-status-ok) 45%, transparent); }
#app .tool-pop.done .tool-status { color: var(--nexus-status-ok); }
#app .tool-pop.failed { border-color: color-mix(in srgb, var(--nexus-status-err) 55%, transparent); }
#app .tool-pop.failed .tool-status { color: var(--nexus-status-err); }

/* Thread info pane (bot-channels Phase 2, nexus/ui info_pane): the
   tool_pop overlay pattern again — Pico styles <dialog open> as the
   centered overlay, the article is the card, .info-pop-hit is the
   invisible click-outside catcher. The card is narrower than the tool
   popup's (it is a summary, not a transcript) and keeps the proportional
   (non-mono) face: labels and ages, not code. #app-prefix per the
   cascade traps. */
#app .info-pop { position: relative; width: min(30rem, 92vw);
  border: 1px solid color-mix(in srgb, currentColor 15%, transparent); }
#app .info-pop > header { display: flex; align-items: baseline; gap: .6rem;
  position: sticky; top: 0; padding-right: 2.4rem; margin: 0;
  background: var(--pico-card-background-color); }
#app .info-pop > header h2 { font-size: var(--nexus-text-brand); margin: 0; }
#app .info-pop .close { position: absolute; top: .35rem; right: .55rem; background-image: none;
  width: auto; height: auto; padding: 0 .3rem; margin: 0; border: none; font-size: var(--nexus-text-title);
  line-height: 1.3; color: var(--pico-muted-color); }
#app .info-pop .close:hover, #app .info-pop .close:focus { color: var(--pico-color); }
#app .info-pop-hit { position: absolute; inset: 0; }
#app .info-pop .sec { margin: 0; padding: .55rem 1rem .6rem; border-top: 1px solid
  color-mix(in srgb, currentColor 12%, transparent); }
#app .info-pop h3 { margin: 0 0 .4rem; font-size: var(--nexus-text-label); font-weight: 600;
  text-transform: uppercase; letter-spacing: .07em; color: var(--pico-muted-color); }
#app .info-pop .sec-none { margin: 0; font-size: var(--nexus-text-sm); color: var(--pico-muted-color); }
/* Channels rows: full-width buttons reading as one list (the mock's
   `.ch`): dot, `↳ name`, archive badge, age, chevron. */
#app .ch-list { display: flex; flex-direction: column; gap: .15rem; }
#app .ch { display: flex; align-items: center; gap: .5rem; width: 100%;
  padding: .3rem .45rem; border: none; border-radius: 7px; background: none;
  color: inherit; font-size: var(--nexus-text-sm); text-align: left; cursor: pointer; }
#app .ch:hover { background: color-mix(in srgb, currentColor 10%, transparent); }
#app .ch .nm { flex: 1; overflow-wrap: anywhere; text-align: left; }
#app .ch .age { font-size: var(--nexus-text-meta); font-variant-numeric: tabular-nums;
  color: var(--pico-muted-color); }
#app .ch .chev { color: var(--pico-muted-color); }
#app .ch .badge { font-size: var(--nexus-text-label); border: 1px solid
  color-mix(in srgb, currentColor 25%, transparent); border-radius: 999px;
  padding: .05rem .45rem; color: var(--pico-muted-color); }
#app .ch .badge.running { color: var(--pico-primary);
  border-color: color-mix(in srgb, var(--pico-primary) 45%, transparent);
  background: color-mix(in srgb, var(--pico-primary) 10%, transparent); }
/* Archived rows dim but keep their chevron: still navigable (reading is
   allowed), never hidden (the plan). */
#app .ch.archived .nm, #app .ch.archived .age { color: var(--pico-muted-color); }
/* Environments section (tui-pairing Phase C): roster rows, grant rows,
   and the mint area share the channel row's baseline flex. The mini
   buttons need #app prefixes like the .close rule (Pico matches
   button twice — element and [type=…] at 0,1,0 — so an unprefixed
   rule loses the #app button reset's cascade; AGENTS.md cascade trap
   2). */
#app .env-list, #app .grant-list { display: flex; flex-direction: column; gap: .25rem; }
#app .env-unattached { margin-top: .35rem; }
#app .env-unattached p { margin: 0; }
#app .env-row { display: flex; flex-wrap: wrap; align-items: center; gap: .35rem .5rem; width: 100%; }
#app .env-row .nm { flex: 1; min-width: 0; overflow-wrap: anywhere; text-align: left; }
#app .env-row .age { font-size: var(--nexus-text-meta); font-variant-numeric: tabular-nums;
  color: var(--pico-muted-color); }
#app .env-row.unattached .nm { color: var(--pico-muted-color); }
#app .env-row button.mini, #app .pair-url-row button.pair-copy {
  padding: .12rem .5rem; margin: 0; font-size: var(--nexus-text-label); width: auto; }
#app .confirm-revoke { display: inline-flex; flex-wrap: wrap; align-items: center;
  gap: .35rem; font-size: var(--nexus-text-meta); color: var(--nexus-status-err); }
#app .confirm-revoke-note { color: var(--pico-muted-color); font-size: var(--nexus-text-meta); }
#app .env-loading { margin: .2rem 0 0; font-size: var(--nexus-text-meta);
  color: var(--pico-muted-color); }
#app .pair-area { display: flex; flex-direction: column; gap: .3rem; margin-top: .4rem; }
#app .pair-area p { margin: 0; }
#app .pair-note { font-size: var(--nexus-text-meta); color: var(--pico-muted-color); }
#app .pair-url-row { display: flex; align-items: center; gap: .4rem; }
#app .pair-url-row code { flex: 1; overflow-wrap: anywhere; font-size: var(--nexus-text-meta);
  padding: .25rem .45rem; margin: 0; }
#app .env-err { color: var(--nexus-status-err); }
#app .ch-dot { font-size: var(--nexus-text-label); }
#app .ch-dot.idle { color: var(--pico-muted-color); }
#app .ch-dot.run { color: var(--pico-primary); }
/* The header badge (the mock's .infobtn): dot + word + channel count.
   The dot pulses and the chip shifts to Signal Blue only while a channel
   is actually running; idle channels render a quiet muted count chip. */
#app .infobtn { display: inline-flex; align-items: center; gap: .4rem;
  font-size: var(--nexus-text-sm); padding: .28rem .7rem; }
#app .infobtn .info-dot { font-size: var(--nexus-text-sm); color: var(--pico-muted-color); }
#app .infobtn .info-dot.live { color: var(--pico-primary);
  animation: info-pulse 1.6s ease-in-out infinite; }
@keyframes info-pulse { 0%, 100% { opacity: 1; } 50% { opacity: .3; } }
/* Vestibular safety: the badge dot is the shell's only infinite
   animation — honor the OS reduced-motion preference by rendering it
   static (the count chip still reads the running state). */
@media (prefers-reduced-motion: reduce) {
  #app .infobtn .info-dot.live { animation: none; opacity: 1; }
}
#app .infobtn .n { font-size: var(--nexus-text-label); background: var(--pico-primary-background);
  color: var(--pico-primary-inverse); border-radius: 999px; padding: .05rem .45rem; line-height: 1.4; }
#app .infobtn .n.idle { background: color-mix(in srgb, currentColor 8%, transparent);
  color: var(--pico-muted-color); border: 1px solid color-mix(in srgb, currentColor 22%, transparent); }
/* The breadcrumb back to the parent (viewing a channel): reads as a
   link, not a CTA, and truncates cleanly so long parent titles never
   wrap 1 word per line or push header controls off-screen. */
#app .crumb { border: none; background: none; color: var(--pico-primary); padding: .28rem 0;
  font-size: var(--nexus-text-sm); cursor: pointer; text-align: left;
  min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
  flex: 0 1 auto; max-width: 14rem; }
#app .crumb:hover { text-decoration: underline; text-underline-offset: .16em; }
/* The archived chip beside the header title while any archived thread or
   channel is viewed — the same chip language as the pane's badge. */
#app .ch-archived-chip { font-size: var(--nexus-text-label); border: 1px solid
  color-mix(in srgb, currentColor 25%, transparent); border-radius: 999px;
  padding: .1rem .5rem; color: var(--pico-muted-color); flex-shrink: 0; }
/* Inline banner shown above the disabled composer when a thread failed
   lazy_start and is displayed in read-only mode. */
#read-only-bar { display: flex; align-items: center; gap: .75rem;
  padding: .5rem .85rem; font-size: var(--nexus-text-sm);
  border-top: 1px solid color-mix(in srgb, var(--pico-del-color) 40%, transparent);
  background: color-mix(in srgb, var(--pico-del-color) 10%, transparent);
  color: var(--pico-del-color); overflow-wrap: anywhere; }
/* Inline restore bar shown above the disabled composer when viewing an
   archived thread or channel. */
#archived-bar { display: flex; align-items: center; justify-content: space-between;
  gap: .75rem; padding: .5rem .85rem; font-size: var(--nexus-text-sm);
  border-top: 1px solid color-mix(in srgb, currentColor 15%, transparent);
  background: color-mix(in srgb, currentColor 4%, transparent); }
#readonly-role-bar { padding: .5rem .85rem; font-size: var(--nexus-text-sm);
  color: var(--pico-muted-color);
  border-top: 1px solid color-mix(in srgb, currentColor 15%, transparent);
  background: color-mix(in srgb, currentColor 4%, transparent); }
#archived-bar span { color: var(--pico-muted-color); }
#app #restore-thread { padding: .28rem .7rem; font-size: var(--nexus-text-sm); flex-shrink: 0; }
/* Inline Undo banner shown after archiving the currently open thread (Wave 3 F17). */
#archive-undo { display: flex; align-items: center; justify-content: space-between;
  gap: .75rem; padding: .5rem .85rem; font-size: var(--nexus-text-sm);
  border-top: 1px solid color-mix(in srgb, currentColor 15%, transparent);
  background: color-mix(in srgb, var(--pico-primary) 6%, transparent); }
.archive-undo-text { color: var(--pico-color); min-width: 0; overflow-wrap: anywhere; }
.archive-undo-actions { display: inline-flex; align-items: center; gap: .4rem; flex-shrink: 0; }
#app #archive-undo-btn { padding: .28rem .7rem; font-size: var(--nexus-text-sm);
  border-color: var(--pico-primary); color: var(--pico-primary); }
#app #archive-undo-btn:hover:not(:disabled) {
  background: color-mix(in srgb, var(--pico-primary) 12%, transparent);
  border-color: var(--pico-primary); }
#app #archive-undo-dismiss { padding: .18rem .45rem; border: none; background: none;
  font-size: var(--nexus-text-title); line-height: 1; color: var(--pico-muted-color); }
#app #archive-undo-dismiss:hover { color: var(--pico-color); }
/* Details key-value rows (the mock's .kv): tiny-caps label, value text. */
#app .kv-list { display: flex; flex-direction: column; gap: .3rem; }
#app .info-pop .kv { display: flex; align-items: baseline; gap: .6rem; font-size: var(--nexus-text-sm); }
#app .info-pop .kv .k { min-width: 8.5rem; flex-shrink: 0; color: var(--pico-muted-color);
  text-transform: uppercase; font-size: var(--nexus-text-label); letter-spacing: .05em;
  padding-top: .15rem; }
#app .info-pop .kv .kv-val { min-width: 0; flex: 1; overflow-wrap: anywhere; }
#app .info-pop .kv time.ts { display: inline; font-variant-numeric: tabular-nums; }
#app .info-tags, #app .info-tools { display: flex; flex-wrap: wrap; gap: .3rem; }
#app .info-tools .tool-chip { font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: var(--nexus-text-meta); line-height: 1.35; padding: .1rem .45rem;
  border-radius: 7px; border: 1px solid color-mix(in srgb, currentColor 25%, transparent);
  background: color-mix(in srgb, currentColor 5%, transparent); overflow-wrap: anywhere; }
#app .context-detail { display: flex; flex-direction: column; gap: .3rem; min-width: 0; }
#app .telemetry-line { font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: var(--nexus-text-meta); font-variant-numeric: tabular-nums; overflow-wrap: anywhere; }
#app .telemetry-line.warn { color: var(--nexus-status-warn); }
#app .context-tip { margin: 0; font-size: var(--nexus-text-meta); color: var(--nexus-status-warn); }
#app .context-actions { display: flex; flex-wrap: wrap; gap: .4rem; margin-top: .1rem; }
#app .context-actions button.mini { padding: .18rem .55rem; margin: 0;
  font-size: var(--nexus-text-label); width: auto; }
/* Composer hints (the mock's .hint lines): muted, under the composer. */
#composer-hints { display: flex; flex-direction: column; gap: .15rem;
  padding: .2rem 1rem .5rem; }
#app .hint { font-size: var(--nexus-text-meta); color: var(--pico-muted-color); }
#app .hint.warn { color: var(--nexus-status-warn); }
/* Collapsed chips flow like spans, not blocks: consecutive collapsible
   lines (committed reasoning + tool chips) render inside one .chip-row —
   a wrapping flex line, so each chip sizes to its label on a shared row
   instead of stacking a full-width block per chip (which cost a whole
   row + conversation gap apiece). The row itself takes the full 46rem
   lane (width 100%, capped): flex-basis 100% on an OPENED reasoning chip
   must resolve against a definite width — against a shrink-wrapped row
   the percentage is cyclic during intrinsic sizing and browsers size the
   open chip to its content instead. The row is an invisible wrapper, so
   the definite width costs nothing visually. Expansion is pure CSS off
   the native [open] attribute (reasoning only — tool chips click through
   to the popup instead of expanding): flex-basis 100% wraps an open chip
   onto its own full-width line, and the per-type rules restore the
   roomy block padding. Closed chips keep their tint/border identity;
   only the padding shrinks. Margins are zeroed because Pico gives
   details AND their summary a 1rem bottom margin each — inside the flex
   row they don't collapse, so every chip would carry dead space and the
   row's gap would no longer control vertical spacing. */
.chip-row { width: 100%; max-width: 46rem; display: flex; flex-wrap: wrap;
  align-items: flex-start; gap: .3rem .5rem; }
.chip-row > details.turn.reasoning, .chip-row > .turn.tool { padding: .1rem .5rem; margin: 0; }
.chip-row > details[open] { flex: 1 1 100%; }
.chip-row > details.turn.reasoning[open] { padding: .35rem .7rem; }
.chip-row > details > summary { margin: 0; }
/* Collapsible round wrapper (nexus/ui chip_group): wraps 2+ consecutive
   thinking/tool chips in a native <details> that stays open while the
   round is running and collapses into one expandable chip as soon as
   the response starts rendering. Closed, it matches the compact dashed
   pill language of details.turn.reasoning / details.turn.bot; open, it
   takes the full 46rem lane so an expanded reasoning chip inside
   .chip-row still resolves flex-basis: 100% against a definite width. */
details.chip-group { margin: 0; align-self: flex-start; max-width: min(46rem, 100%);
  padding: .1rem .5rem; border-radius: 10px;
  font-size: var(--nexus-text-sm);
  border: 1px dashed color-mix(in srgb, currentColor 22%, transparent);
  background: color-mix(in srgb, currentColor 4%, transparent); }
details.chip-group[open] { width: 100%; padding: .3rem .55rem .45rem; }
details.chip-group.has-running { border-color: color-mix(in srgb, var(--nexus-status-warn) 50%, transparent); }
details.chip-group.has-failed { border-color: color-mix(in srgb, var(--nexus-status-err) 50%, transparent); }
details.chip-group > summary { cursor: pointer; font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: var(--nexus-text-meta); color: var(--pico-muted-color); margin: 0; white-space: normal; }
details.chip-group[open] > .chip-row { margin-top: .35rem; }
#loop-status { padding: .3rem 1rem; font-size: var(--nexus-text-meta);
  font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-variant-numeric: tabular-nums;
  border-top: 1px dashed color-mix(in srgb, currentColor 15%, transparent); color: var(--pico-muted-color); }
#loop-status.sr-only { position: absolute; width: 1px; height: 1px; padding: 0; margin: -1px;
  overflow: hidden; clip-path: inset(50%); white-space: nowrap; border: 0; pointer-events: none; }
#loop-status.guard { color: var(--nexus-status-err); }
#loop-status.compacting { color: var(--pico-primary); }
#loop-status.prefill { color: var(--pico-muted-color); }
#loop-status.stopping { color: var(--nexus-status-warn); }
.note { align-self: center; font-size: var(--nexus-text-meta); color: var(--pico-muted-color); max-width: 46rem; }
.note.empty-state { margin-block: auto; text-align: center; padding: 1.5rem .5rem; font-size: var(--nexus-text-sm); }
/* Wave 6 (F12): upgrade .note.err from bare red text to a clear bordered
   flat alert carrying rollback detail and recovery buttons (Open Settings,
   Retry). Full 1px border + 9% tint + leading glyph; no drop shadow. */
.note.err { width: 100%; max-width: 46rem; display: flex; flex-direction: column;
  gap: .4rem; padding: .6rem .85rem; border-radius: 10px;
  font-size: var(--nexus-text-sm); color: var(--pico-color);
  border: 1px solid color-mix(in srgb, var(--nexus-status-err) 55%, transparent);
  background: color-mix(in srgb, var(--nexus-status-err) 9%, transparent);
  overflow-wrap: anywhere; }
.note-err-head { display: flex; align-items: baseline; gap: .45rem; }
.note-err-glyph { color: var(--nexus-status-err); font-weight: 700; flex-shrink: 0; }
.note-err-msg { min-width: 0; overflow-wrap: anywhere; }
.note-err-detail { font-size: var(--nexus-text-meta); color: var(--pico-muted-color); }
.note-actions { display: flex; flex-wrap: wrap; gap: .4rem; margin-top: .1rem; }
#app .note-actions button { font-size: var(--nexus-text-meta); padding: .22rem .6rem; }
/* Wave 6 (F11): high-contrast WebSocket disconnect/reconnect banner above
   #composer (and an inert fixed copy across the Settings view, OCR),
   revealed when indicator_js sets data-offline=\"true\" on #app. */
.offline-banner { display: none; align-items: center; justify-content: space-between;
  gap: .75rem; padding: .55rem .85rem; font-size: var(--nexus-text-sm);
  border-top: 1px solid color-mix(in srgb, var(--nexus-status-err) 55%, transparent);
  border-bottom: 1px solid color-mix(in srgb, var(--nexus-status-err) 35%, transparent);
  background: color-mix(in srgb, var(--nexus-status-err) 10%, transparent);
  color: var(--pico-color); }
#app[data-offline=\"true\"] #offline-banner { display: flex; }
/* Settings Wave 2 (F7): #offline-banner-settings renders in-flow at the top
   of .settings-body (never position: fixed overlapping the header/Back to chat)
   and dims Settings interactive controls while offline. */
#app[data-offline=\"true\"] #offline-banner-settings { display: flex;
  width: 100%; max-width: 46rem; margin-inline: auto; border-radius: 10px;
  border: 1px solid color-mix(in srgb, var(--nexus-status-err) 55%, transparent); }
#app[data-offline=\"true\"] #settings-page button,
#app[data-offline=\"true\"] #settings-page input,
#app[data-offline=\"true\"] #settings-page select,
#app[data-offline=\"true\"] #settings-page textarea {
  opacity: .55; cursor: not-allowed;
}
.offline-banner-text { display: inline-flex; align-items: center; gap: .45rem;
  min-width: 0; overflow-wrap: anywhere; }
.offline-banner-glyph { color: var(--nexus-status-err); font-weight: 700; flex-shrink: 0; }
#app .offline-reload { display: inline-flex; align-items: center; font-size: var(--nexus-text-sm);
  font-weight: 600; color: var(--nexus-status-err); text-decoration: underline;
  text-underline-offset: .16em; flex-shrink: 0; white-space: nowrap; }
#app[data-offline=\"true\"] #composer { opacity: .65; }
#app[data-offline=\"true\"] #composer #input,
#app[data-offline=\"true\"] #composer button#send { opacity: .6; cursor: not-allowed; }
#app[data-offline=\"true\"] #composer button#send { pointer-events: none; }
/* Wave 6 (F19): compact keyboard-shortcut legend at the bottom of #sidebar. */
#app .shortcuts-legend { margin: .85rem 0 0; padding-top: .65rem;
  border-top: 1px solid color-mix(in srgb, currentColor 12%, transparent); }
#app .shortcuts-legend > summary { margin: 0; font-size: var(--nexus-text-meta);
  color: var(--pico-muted-color); cursor: pointer; display: flex; align-items: center;
  gap: .4rem; list-style: none; }
#app .shortcuts-legend > summary::-webkit-details-marker { display: none; }
#app .shortcuts-legend > summary:hover { color: var(--pico-color); }
#app .shortcuts-legend[open] > summary { margin-bottom: .45rem; }
#app .shortcuts-legend kbd { font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: var(--nexus-text-label); padding: .08rem .32rem; border-radius: 7px;
  border: 1px solid color-mix(in srgb, currentColor 22%, transparent);
  background: color-mix(in srgb, currentColor 6%, transparent); color: var(--pico-color); }
.shortcuts-list { margin: 0; display: flex; flex-direction: column; gap: .3rem; }
.shortcut-row { display: flex; align-items: baseline; justify-content: space-between;
  gap: .5rem; font-size: var(--nexus-text-meta); }
.shortcut-row dt { margin: 0; white-space: nowrap; flex-shrink: 0; color: var(--pico-muted-color); }
.shortcut-row dd { margin: 0; color: var(--pico-muted-color); text-align: right; min-width: 0; }
#composer { display: flex; align-items: flex-end; gap: .5rem; padding: .75rem; border-top: 1px solid
  color-mix(in srgb, currentColor 15%, transparent); }
/* Wave 5 (F15): scoped to the composer — the bare `textarea` rule used
   to force `resize: none` on every textarea in the app and the settings
   dialogs had to claw `resize: vertical` back. The settings textareas
   keep their own rule; nothing else renders a textarea. */
#composer textarea { flex: 1; min-width: 0; resize: none; }
.buttons { display: flex; flex-direction: column; justify-content: flex-end; align-self: flex-end;
  gap: .35rem; flex-shrink: 0; }
#app #composer .buttons button { width: 100%; }
/* Bare-element overrides are #app-prefixed on purpose: Pico matches
   buttons/inputs twice (e.g. `button` AND `[type=button]`/`[type=text]`,
   the attribute selectors at 0,1,0), so a bare `button` reset loses the
   cascade. #app gives (1,0,x): it wins outright, matches inside the
   shadow root (everything renders under #app), and stays inert in the
   light DOM. See the #jump-latest comment above for the other half of
   the rule: app-local compact classes carry the prefix too. */
#app button { font: inherit; padding: .42rem .8rem; border-radius: var(--pico-border-radius); cursor: pointer;
  border: 1px solid color-mix(in srgb, currentColor 25%, transparent); background: transparent;
  /* Pico shadows `--pico-color` to `--pico-primary-inverse` (#fff) on every
     `button` / `[type=button]` (including :hover/:active/:focus). Resetting
     it to `inherit` at (1,0,1) restores the theme text token so button
     hover/focus rules using `color: var(--pico-color)` (#context-usage,
     #filter-clear, .ctl, .close, .code-copy, dismiss buttons) stay legible
     in light mode instead of turning white-on-white. */
  --pico-color: inherit; color: inherit;
  /* Pico's button defaults are for full-width form CTAs; the shell's
     chrome buttons are inline-sized, self-spaced, and flat. */
  width: auto; margin: 0; }
/* :where() keeps hover at (1,0,1) — same as #app button — so it beats
   Pico's [type=button]:hover (0,2,0) without overriding specialized
   #app .<class> borders/backgrounds (.turn.tool status tints, .crumb,
   .ch, .close, .toggle.on, .settings-tab.on, .ctl.danger). */
#app button:where(:hover:not(:disabled)) {
  background: color-mix(in srgb, currentColor 8%, transparent);
  border-color: color-mix(in srgb, currentColor 40%, transparent); }
#app button#send { background: var(--pico-primary-background);
  border-color: var(--pico-primary-border); color: var(--pico-primary-inverse); }
#app button#send:hover:not(:disabled) { background: var(--pico-primary-hover-background);
  border-color: var(--pico-primary-hover-border); }
#app button:disabled { opacity: .45; cursor: default; }
/* Wave 4 (F25): Pico's focus indicator is a translucent
   --pico-primary-focus box-shadow ring (35%/40% alpha) measuring 1.67:1
   light / 2.17:1 dark against the background — under WCAG 1.4.11's 3:1
   non-text floor and invisible in bright sunlight. A SOLID 2px
   --pico-primary outline at a 2px offset holds ≥3:1 in both themes
   (#2563eb ≈ 5.2:1 and #60a5fa ≈ 8.1:1 against the card backgrounds it
   draws over — the offset places the ring on the surface, not the
   button fill) and REPLACES the shadow: box-shadow:none clears the
   translucent under-ring so the outline is the one indicator, never a
   weaker cue behind a stronger one. Safe to zero on focus — the app's
   other box-shadows (combo-list overlay, settings-pop card, banners)
   sit on non-focused ancestors; .turn.tool re-declares its own
   focus-visible ring at a higher specificity and keeps it. The same
   recipe covers the switch/checkbox (no border-color change on focus
   to rely on); the combo-list options have their own inset rule above
   (F13) — do NOT re-declare their selector here. :focus-visible only —
   mouse clicks never show the ring. */
#app button:focus-visible,
#app input[type='checkbox']:focus-visible,
#app [role='switch']:focus-visible {
  outline: 2px solid var(--pico-primary);
  outline-offset: 2px;
  box-shadow: none;
}
#app input[type='checkbox'][role='switch']:focus-visible {
  outline-offset: 1px;
}
/* Settings re-critique F1: `<a class='ctl' role='button'>` (MCP OAuth
   Connect/Reconnect) inherits Pico's `[role=button]` solid Signal Blue fill
   and white `--pico-color` while `#app .ctl` sets muted gray text (~1.4:1).
   `:where(.ctl)` matches `#app button` at (1,0,1) — beating Pico's
   `a[role=button]` (0,1,1) without outranking `#app .ctl` (1,1,0) for
   compact padding/font-size/color — and adds the same solid focus ring. */
#app a:where(.ctl) { font: inherit; border-radius: var(--pico-border-radius); cursor: pointer;
  border: 1px solid color-mix(in srgb, currentColor 25%, transparent); background: transparent;
  --pico-color: inherit; color: inherit; width: auto; margin: 0; text-decoration: none;
  display: inline-flex; align-items: center; }
#app a:where(.ctl:hover) {
  background: color-mix(in srgb, currentColor 8%, transparent);
  border-color: color-mix(in srgb, currentColor 40%, transparent);
  text-decoration: none; }
#app a:where(.ctl):focus-visible {
  outline: 2px solid var(--pico-primary);
  outline-offset: 2px;
  box-shadow: none;
}
#app .settings-page summary:focus-visible,
#app .settings-page a:focus-visible {
  outline: 2px solid var(--pico-primary);
  outline-offset: 2px;
  box-shadow: none;
}
@media (pointer: coarse) {
  #app button, #app .turn.tool, #app .tag-chip, #app .ctl, #app .toggle,
  #app #show-archived, #app .thread-main, #app .row-menu button,
  #app #archive-undo-btn, #app #archive-undo-dismiss,
  #app .settings-tab, #app .ch, #app .combo-list button,
  #app .env-row button.mini, #app .pair-url-row button.pair-copy, #app .code-copy,
  #app #context-usage.usage-pill, #app .context-actions button.mini,
  #app .tool-pop .close, #app .info-pop .close,
  #app .filter-box #filter-clear, #app #jump-latest {
    min-height: max(44px, 2.75rem);
  }
  /* Wave 6 (F11/F12/F19): this wave's own touch targets ride a separate
     rule so the shared selector list above stays the stable pin target
     (m3_wave3_sidebar_cards_focus_and_live_ages_test). */
  #app .note-actions button, #app .offline-reload, #app #settings-alert-dismiss,
  #app #settings-status-dismiss, #app .shortcuts-legend > summary,
  #app .settings-editor-back, #app .editor-tab, #app #go-to-providers {
    min-height: max(44px, 2.75rem);
  }
  /* Re-critique R1: the Settings load-retry buttons ride their own rule
     so the Wave 3/6 selector lists above stay the stable pin targets —
     same 44px floor, same compact `.open-settings-btn` chrome. */
  #app #settings-alert-retry, #app #retry-providers-load,
  #app #retry-providers-load-bots, #app #retry-bots-load,
  #app .retry-load-btn {
    min-height: max(44px, 2.75rem);
  }
  /* Wave 7 re-critique R4: tool-picker filter clear target matches #filter-clear. */
  #app .filter-box .filter-clear {
    min-height: max(44px, 2.75rem);
    min-width: max(44px, 2.75rem);
    display: inline-flex;
    align-items: center;
    justify-content: center;
  }
  #app .tool-pop .close, #app .info-pop .close,
  #app .filter-box #filter-clear, #app #jump-latest,
  #app #archive-undo-dismiss, #app #settings-alert-dismiss,
  #app #settings-status-dismiss, #app #drawer-close {
    min-width: max(44px, 2.75rem);
    display: inline-flex;
    align-items: center;
    justify-content: center;
  }
  #app .filter-box input { min-height: max(44px, 2.75rem); padding-right: 2.95rem; }
  #app .turn.tool, #app .tag-chip, #app .ctl {
    display: inline-flex;
    align-items: center;
  }
  #app .tag-chip, #app .ctl {
    min-width: max(44px, 2.75rem);
    justify-content: center;
  }
  #app details.turn.reasoning > summary,
  #app details.turn.bot > summary,
  #app details.turn.compaction > summary {
    min-height: max(44px, 2.75rem);
    padding-block: 0;
    display: flex;
    align-items: center;
    gap: .4rem;
  }
  #app details.turn.reasoning > summary::after,
  #app details.turn.bot > summary::after,
  #app details.turn.compaction > summary::after {
    margin-left: auto;
    float: none;
  }
  #app .chip-row > details.turn.reasoning,
  #app details.turn.bot { padding-block: 0; }
  #app .chip-row > details.turn.reasoning[open],
  #app details.turn.bot[open] { padding: .35rem .7rem; }
  #app .turn.md .code-head, #app .turn.bot .md .code-head {
    padding: .1rem .35rem .1rem .55rem;
  }
  #app .tool-pop > header, #app .info-pop > header { padding-right: 3.25rem; }
  #app .tool-pop .close, #app .info-pop .close {
    top: 50%; right: .35rem; transform: translateY(-50%);
  }
  #app #context-usage.usage-pill {
    border-radius: var(--pico-border-radius);
    padding: .2rem .45rem;
  }
  #app .settings-page summary {
    min-height: max(44px, 2.75rem);
    padding-block: .45rem;
  }
  #app .chip-row { gap: .45rem .5rem; }
  #app details.chip-group > summary {
    min-height: max(44px, 2.75rem);
    padding-block: 0;
    display: flex;
    align-items: center;
    gap: .4rem;
  }
  #app details.chip-group > summary::after {
    margin-left: auto;
    float: none;
  }
  #app details.chip-group { padding-block: 0; }
  #app details.chip-group[open] { padding: 0 .55rem .5rem; }
  #app .row-controls, #app .row-menu, #app .tag-chips, #app .inline-editor { gap: .4rem; }
  /* Wave 4 (F18): AAA 2.5.5 (≥44px) touch targets for the form fields —
     inputs, selects, textareas, and the ROW the checkbox/switch lives in
     (the wrapping label is the interactive target; stretching the tiny
     glyph itself would distort Pico's switch). A separate rule below the
     Wave 3 list: that selector list is a pinned test fragment
     (m3_wave3_sidebar_cards_focus_and_live_ages_test). */
  #app input:not([type='checkbox']), #app select, #app textarea {
    min-height: max(44px, 2.75rem);
  }
  #app .checkbox-field { min-height: max(44px, 2.75rem); }
  #app input[type='checkbox'] { min-width: max(24px, 1.5rem); }
}
/* Wave 4 (F27): WCAG 2.2 AA target-size floor (2.5.8, ≥24px) on the
   compact fine-pointer controls — the pointer that lands here is a
   cursor, so 24px suffices and the chrome stays compact. The full-size
   buttons already clear it; these are the small ones: row .ctl buttons,
   combo options, mini buttons, glyph closes, and the dismiss X's.
   min-width covers the icon-only ones so the hit area is square. */
@media (pointer: fine) {
  #app .ctl, #app .tag-chip, #app .combo-list button,
  #app .tool-picker-controls button, #app .context-window-use,
  #app .close, #app #settings-alert-dismiss, #app #settings-status-dismiss,
  #app .env-row button.mini, #app .context-actions button.mini,
  #app .filter-box #filter-clear {
    min-height: 24px;
  }
  #app .close, #app #settings-alert-dismiss, #app #settings-status-dismiss,
  #app .filter-box #filter-clear {
    min-width: 24px;
  }
  #app .filter-box .filter-clear {
    min-height: 24px;
    min-width: 24px;
  }
  #app .skill-file-toggle {
    min-height: 24px;
  }
  #app .schedule-history-toggle {
    min-height: 24px;
  }
}
@media (max-width: 900px) {
  header { flex-wrap: wrap; gap: .35rem .4rem;
    padding: max(.45rem, env(safe-area-inset-top)) max(.75rem, env(safe-area-inset-right)) .45rem max(.75rem, env(safe-area-inset-left)); }
  #app #drawer-toggle { display: inline-flex; align-items: center; order: 1; }
  #app header button { padding: .25rem .55rem; }
  header h1 { order: 1; }
  header .conn { order: 1; margin-left: auto; }
  #app #settings { order: 1; }
  .header-context { order: 2; flex: 1 0 100%; min-width: 0;
    flex-wrap: wrap; row-gap: .3rem; column-gap: .4rem;
    padding-top: .35rem; min-height: 1.75rem;
    border-top: 1px solid color-mix(in srgb, currentColor 10%, transparent); }
  #model { flex: 1 1 6rem; color: var(--pico-color); font-weight: 500; }
  #app .crumb { max-width: 55%; }
  #app #info-btn { margin-left: auto; }
  #layout { grid-template-columns: minmax(0,1fr); grid-template-rows: minmax(0,1fr); }
  /* Wave 2 (F7): hide the sidebar behind a slide-over drawer below 900px
     so `#chat` gets full viewport height while reading and composing. */
  aside { display: none; position: absolute; top: 0; bottom: 0; left: 0;
    width: min(19rem, 86vw); max-width: 100%; z-index: 30;
    background: var(--pico-background-color); border: 0;
    border-right: 1px solid color-mix(in srgb, currentColor 18%, transparent);
    box-shadow: 0 .35rem 1rem rgba(0, 0, 0, .25); }
  #layout.drawer-open > aside { display: block; }
  #layout.drawer-open > .drawer-backdrop { display: block; position: absolute;
    inset: 0; z-index: 25; background: var(--pico-modal-overlay-background-color); }
  #app #drawer-close { display: inline-flex; align-items: center; justify-content: center;
    border: none; background: none; padding: .2rem .4rem;
    font-size: var(--nexus-text-title); line-height: 1; color: var(--pico-muted-color); }
  #app #drawer-close:hover, #app #drawer-close:focus { color: var(--pico-color); }
  /* Tab rail stacks above the section on mobile: the 6 tabs wrap cleanly
     into compact rows inside a quiet segmented track (Wave 5 F22; Settings
     re-critique F7) so Users and Account are always visible without hidden
     horizontal scrolling on 390px viewports. Sticky rail is a desktop-column
     affordance; off it goes here. */
  .settings-page { padding: .8rem .8rem 2rem; flex-direction: column; gap: .8rem; }
  .settings-nav { flex-direction: row; width: auto; align-self: stretch; position: static;
    padding: .25rem; gap: .3rem; border-radius: 10px;
    border: 1px solid color-mix(in srgb, currentColor 14%, transparent);
    background: color-mix(in srgb, currentColor 4%, transparent);
    flex-wrap: wrap; }
  .settings-page:has([data-settings-editor=\"true\"]) > .settings-nav { display: none; }
  .settings-nav-group { display: none; }
  #app .settings-tab { flex: 1 0 auto; white-space: nowrap; justify-content: center;
    text-align: center; border-radius: 7px; }
  /* Wave 5 (F8): below 900px the header context wraps onto its own row;
     in the Settings view it carries only the redundant Settings label
     (info/usage/crumb render nothing there), so the row stands down. */
  #app header.settings-mode .header-context { display: none; }
  /* Mobile thread view consistency: unify horizontal rail (.75rem + landscape
     safe-area insets) across transcript, status bars, composer, and drawer;
     differentiate mobile bubbles; compact the composer with auto-sizing
     height and horizontal actions; and prevent iOS Safari focus zoom (16px). */
  aside {
    padding: .75rem;
    padding-left: max(.75rem, env(safe-area-inset-left));
    padding-bottom: max(.8rem, env(safe-area-inset-bottom));
  }
  #log { padding: .75rem max(.75rem, env(safe-area-inset-right)) .75rem max(.75rem, env(safe-area-inset-left)); }
  .conversation { gap: .65rem; }
  .turn { padding: .5rem .75rem; }
  .turn.user { max-width: min(46rem, 88%); }
  .turn.assistant { max-width: 100%; }
  #app #jump-latest { right: max(.75rem, env(safe-area-inset-right)); bottom: .65rem; }
  #loop-status { padding: .3rem .75rem; }
  #read-only-bar, #archived-bar, #archive-undo, #readonly-role-bar, .offline-banner {
    padding: .5rem .75rem;
  }
  #composer-bot { padding: .5rem .75rem; }
  #composer-bot select { flex: 1 1 10rem; max-width: none; font-size: 16px; }
  #composer { padding: .55rem .75rem; gap: .45rem; }
  #app #composer textarea, #app .filter-box input { font-size: 16px; }
  #composer textarea {
    field-sizing: content;
    min-height: max(44px, 2.75rem);
    max-height: 7.5rem;
    padding: .5rem .65rem;
    line-height: 1.35;
  }
  #composer .buttons { flex-direction: row; align-items: center; gap: .35rem; }
  #app #composer .buttons button { width: auto; padding: .42rem .75rem; }
  #composer-hints { padding: .25rem .75rem .5rem; }
  #loop-status, #read-only-bar, #archived-bar, #archive-undo, #readonly-role-bar,
  .offline-banner, #composer-bot, #composer, #composer-hints {
    padding-left: max(.75rem, env(safe-area-inset-left));
    padding-right: max(.75rem, env(safe-area-inset-right));
  }
  #chat > :last-child { padding-bottom: max(.55rem, env(safe-area-inset-bottom)); }
}
@media (hover: none) and (pointer: coarse) {
  #app .shortcuts-legend { display: none; }
}
@media (max-width: 560px) {
  #app .settings-editor-summary { display: none; }
  #app .settings-editor-summary-compact { display: inline; }
  #app .info-pop, #app .tool-pop { width: min(30rem, 94vw); max-width: 94vw; }
  #app .info-pop .sec { padding: .55rem .85rem .6rem; }
  #app .info-pop .kv-list { gap: .55rem; }
  #app .info-pop .kv { flex-direction: column; align-items: stretch; gap: .12rem; }
  #app .info-pop .kv .k { min-width: 0; padding-top: 0; }
}
"
}
