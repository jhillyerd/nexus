//// Server-rendered Pico-styled HTML pages for `/setup` and `/login`
//// (docs/plans/auth.md §1.3).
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
  <> "main.auth-main { min-height: 100vh; display: flex; align-items: center; justify-content: center; padding: 1.5rem; }\n"
  <> "article.auth-card { width: 100%; max-width: 26rem; margin: 0; }\n"
  <> "article.auth-card h1 { font-size: 1.4rem; margin-bottom: 0.25rem; }\n"
  <> "article.auth-card header p { margin-bottom: 0; color: var(--pico-muted-color); font-size: 0.9rem; }\n"
  <> ".auth-error { padding: 0.75rem 1rem; border-radius: var(--pico-border-radius); background: color-mix(in srgb, #dc2626 12%, transparent); border: 1px solid color-mix(in srgb, #dc2626 40%, transparent); color: #dc2626; font-size: 0.9rem; }\n"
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
