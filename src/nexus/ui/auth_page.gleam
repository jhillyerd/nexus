//// Server-rendered Pico-styled HTML pages for `/setup` and `/login`
//// (docs/plans/completed/auth.md §1.3).
////
//// Fully self-hosted and offline: uses only the vendored `/css/pico.min.css`
//// stylesheet and zero external URLs. Every dynamic string is HTML-escaped.

import gleam/option.{type Option, None, Some}
import gleam/string

/// Render the first-run `/setup` page for creating the initial admin account.
pub fn setup_html(username: String, error: Option(String)) -> String {
  let error_banner = case error {
    None -> ""
    Some(msg) ->
      "<p role=\"alert\" class=\"auth-error\">" <> escape_html(msg) <> "</p>\n"
  }
  shell(
    "nexus — setup",
    "<article class=\"auth-card\">\n"
      <> "  <header>\n"
      <> "    <h1>Welcome to nexus</h1>\n"
      <> "    <p>Create the initial administrator account to get started.</p>\n"
      <> "  </header>\n"
      <> error_banner
      <> "  <form method=\"post\" action=\"/setup\">\n"
      <> "    <label for=\"username\">Username\n"
      <> "      <input id=\"username\" name=\"username\" type=\"text\" required"
      <> " autocomplete=\"username\" autofocus maxlength=\"64\" value=\""
      <> escape_html(username)
      <> "\">\n"
      <> "    </label>\n"
      <> "    <label for=\"password\">Password\n"
      <> "      <input id=\"password\" name=\"password\" type=\"password\" required"
      <> " autocomplete=\"new-password\" minlength=\"10\">\n"
      <> "      <small>At least 10 characters.</small>\n"
      <> "    </label>\n"
      <> "    <label for=\"confirm_password\">Confirm password\n"
      <> "      <input id=\"confirm_password\" name=\"confirm_password\" type=\"password\" required"
      <> " autocomplete=\"new-password\" minlength=\"10\">\n"
      <> "    </label>\n"
      <> "    <button type=\"submit\">Create admin account</button>\n"
      <> "  </form>\n"
      <> "</article>\n",
  )
}

/// Render the `/login` page with a sanitized `next` redirect target.
pub fn login_html(
  username: String,
  next: String,
  error: Option(String),
) -> String {
  let error_banner = case error {
    None -> ""
    Some(msg) ->
      "<p role=\"alert\" class=\"auth-error\">" <> escape_html(msg) <> "</p>\n"
  }
  shell(
    "nexus — sign in",
    "<article class=\"auth-card\">\n"
      <> "  <header>\n"
      <> "    <h1>Sign in to nexus</h1>\n"
      <> "  </header>\n"
      <> error_banner
      <> "  <form method=\"post\" action=\"/login\">\n"
      <> "    <input type=\"hidden\" name=\"next\" value=\""
      <> escape_html(next)
      <> "\">\n"
      <> "    <label for=\"username\">Username\n"
      <> "      <input id=\"username\" name=\"username\" type=\"text\" required"
      <> " autocomplete=\"username\" autofocus value=\""
      <> escape_html(username)
      <> "\">\n"
      <> "    </label>\n"
      <> "    <label for=\"password\">Password\n"
      <> "      <input id=\"password\" name=\"password\" type=\"password\" required"
      <> " autocomplete=\"current-password\">\n"
      <> "    </label>\n"
      <> "    <button type=\"submit\">Sign in</button>\n"
      <> "  </form>\n"
      <> "</article>\n",
  )
}

/// Render an admin-visible MCP OAuth error page with a safe link back to nexus.
pub fn oauth_error_html(title: String, message: String) -> String {
  shell(
    "nexus — " <> title,
    "<article class=\"auth-card\">\n"
      <> "  <header>\n"
      <> "    <h1>"
      <> escape_html(title)
      <> "</h1>\n"
      <> "  </header>\n"
      <> "  <p role=\"alert\" class=\"auth-error\">"
      <> escape_html(message)
      <> "</p>\n"
      <> "  <a href=\"/\" role=\"button\" class=\"secondary\">Back to nexus</a>\n"
      <> "</article>\n",
  )
}

fn shell(title: String, body: String) -> String {
  "<!doctype html>\n"
  <> "<html lang=\"en\">\n"
  <> "<head>\n"
  <> "<meta charset=\"utf-8\">\n"
  <> "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n"
  <> "<title>"
  <> escape_html(title)
  <> "</title>\n"
  <> "<link rel=\"stylesheet\" href=\"/css/pico.min.css\">\n"
  <> "<style>\n"
  <> ":root:not([data-theme=dark]) {\n"
  <> "  --pico-font-size: 15px;\n"
  <> "  --pico-line-height: 1.45;\n"
  <> "  --pico-border-radius: 8px;\n"
  <> "  --pico-form-element-spacing-vertical: .45rem;\n"
  <> "  --pico-form-element-spacing-horizontal: .7rem;\n"
  <> "  --pico-primary: #2563eb;\n"
  <> "  --pico-primary-background: #2563eb;\n"
  <> "  --pico-primary-border: #2563eb;\n"
  <> "  --pico-primary-hover: #1d4ed8;\n"
  <> "  --pico-primary-hover-background: #1d4ed8;\n"
  <> "  --pico-primary-hover-border: #1d4ed8;\n"
  <> "  --pico-primary-focus: color-mix(in srgb, #2563eb 35%, transparent);\n"
  <> "  --pico-muted-color: #555c6a;\n"
  <> "}\n"
  <> "@media (prefers-color-scheme: dark) {\n"
  <> "  :root:not([data-theme=light]) {\n"
  <> "    --pico-font-size: 15px;\n"
  <> "    --pico-line-height: 1.45;\n"
  <> "    --pico-border-radius: 8px;\n"
  <> "    --pico-form-element-spacing-vertical: .45rem;\n"
  <> "    --pico-form-element-spacing-horizontal: .7rem;\n"
  <> "    --pico-primary: #3b82f6;\n"
  <> "    --pico-primary-background: #2563eb;\n"
  <> "    --pico-primary-border: #2563eb;\n"
  <> "    --pico-primary-hover: #60a5fa;\n"
  <> "    --pico-primary-hover-background: #1d4ed8;\n"
  <> "    --pico-primary-hover-border: #1d4ed8;\n"
  <> "    --pico-primary-focus: color-mix(in srgb, #3b82f6 40%, transparent);\n"
  <> "  }\n"
  <> "}\n"
  <> "main.auth-main { min-height: 100vh; display: flex; align-items: center; justify-content: center; padding: 1.5rem; }\n"
  <> "article.auth-card { width: 100%; max-width: 24rem; margin: 0; padding: 1.35rem 1.5rem; }\n"
  <> "article.auth-card header { margin-bottom: 1rem; padding-bottom: .75rem; }\n"
  <> "article.auth-card h1 { font-size: 1.25rem; margin: 0 0 .25rem; }\n"
  <> "article.auth-card header p { margin: 0; color: var(--pico-muted-color); font-size: .85rem; }\n"
  <> "article.auth-card form { display: flex; flex-direction: column; gap: .8rem; margin: 0; }\n"
  <> "article.auth-card label { display: flex; flex-direction: column; gap: .3rem; margin: 0; font-size: .85rem; }\n"
  <> "article.auth-card input { margin: 0; font-size: .95rem; }\n"
  <> "article.auth-card small { margin: 0; font-size: .78rem; color: var(--pico-muted-color); }\n"
  <> "article.auth-card button[type=submit] { margin: .25rem 0 0; font-size: .9rem; }\n"
  <> ".auth-error { margin: 0 0 .85rem; padding: .6rem .8rem; border-radius: var(--pico-border-radius); background: color-mix(in srgb, #dc2626 12%, transparent); border: 1px solid color-mix(in srgb, #dc2626 40%, transparent); color: #dc2626; font-size: .85rem; }\n"
  <> "</style>\n"
  <> "</head>\n"
  <> "<body>\n"
  <> "<main class=\"auth-main\">\n"
  <> body
  <> "</main>\n"
  <> "</body>\n"
  <> "</html>\n"
}

/// Escape HTML special characters so untrusted strings are inert text.
pub fn escape_html(text: String) -> String {
  text
  |> string.replace("&", "&amp;")
  |> string.replace("<", "&lt;")
  |> string.replace(">", "&gt;")
  |> string.replace("\"", "&quot;")
  |> string.replace("'", "&#39;")
}
