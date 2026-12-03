//// Renderer tests for `nexus/ui/markdown` — the hostile-text contract
//// for the markdown path (see that module's doc). Every test renders
//// the element tree to the HTML a browser would actually parse via
//// `lustre/element.to_string` and asserts on it: model-fed payloads
//// (`<script>`, `javascript:` hrefs, inline HTML) must come out inert,
//// while normal chat markdown comes out semantic.

import gleam/string
import gleeunit/should
import lustre/element
import nexus/ui/markdown

fn rendered(md: String) -> String {
  markdown.render(md)
  |> element.fragment
  |> element.to_string
}

// ---- happy path: chat markdown comes out semantic -----------------------

pub fn blocks_render_semantically_test() {
  let out = rendered("## Plan\n\nRun **it** with `gleam run` now\n")
  should.be_true(string.contains(out, "<h2>Plan</h2>"))
  should.be_true(string.contains(out, "<strong>it</strong>"))
  should.be_true(string.contains(out, "<code>gleam run</code>"))
  should.be_true(string.contains(out, "<p>"))
}

pub fn fenced_code_renders_pre_code_test() {
  let out = rendered("```sh\ngleam test\n```\n")
  should.be_true(string.contains(out, "<div class=\"code-block\">"))
  should.be_true(string.contains(out, "<span class=\"code-lang\">sh</span>"))
  should.be_true(string.contains(
    out,
    "aria-label=\"Copy sh code\" class=\"code-copy\" data-code-copy=\"true\" type=\"button\">Copy</button>",
  ))
  should.be_true(string.contains(out, "<pre><code>"))
  should.be_true(string.contains(out, "gleam test"))
}

pub fn fenced_code_without_lang_and_with_extra_info_test() {
  let plain = rendered("```\nhello\n```\n")
  should.be_true(string.contains(plain, "<span class=\"code-lang\"></span>"))
  should.be_true(string.contains(plain, "aria-label=\"Copy code\""))
  should.be_true(string.contains(plain, "data-code-copy=\"true\""))

  let info = rendered("```gleam title=main.gleam\npub fn main() {}\n```\n")
  should.be_true(string.contains(info, "<span class=\"code-lang\">gleam</span>"))
  should.be_true(string.contains(info, "aria-label=\"Copy gleam code\""))
}

pub fn fenced_code_hostile_lang_is_escaped_test() {
  let out = rendered("```<script>alert(1)</script>\nputs 1\n```\n")
  should.be_false(string.contains(out, "<script>"))
  should.be_true(string.contains(
    out,
    "<span class=\"code-lang\">&lt;script&gt;alert(1)&lt;/script&gt;</span>",
  ))
  should.be_true(string.contains(
    out,
    "aria-label=\"Copy &lt;script&gt;alert(1)&lt;/script&gt; code\"",
  ))

  let quoted = rendered("```a\"onclick=x\nputs 1\n```\n")
  should.be_false(string.contains(quoted, "\"onclick=x"))
  should.be_true(string.contains(
    quoted,
    "<span class=\"code-lang\">a&quot;onclick=x</span>",
  ))
  should.be_true(string.contains(
    quoted,
    "aria-label=\"Copy a&quot;onclick=x code\"",
  ))
}

pub fn tight_list_renders_bare_items_test() {
  let out = rendered("- one\n- two\n")
  should.be_true(string.contains(out, "<li>one</li>"))
  should.be_true(string.contains(out, "<li>two</li>"))
  // Tight: no paragraph wrappers inside items.
  should.be_false(string.contains(out, "<li><p>"))
}

pub fn gfm_table_renders_test() {
  let out = rendered("| a | b |\n|---|---|\n| 1 | 2 |\n")
  should.be_true(string.contains(out, "<div class=\"overflow-auto\"><table>"))
  should.be_true(string.contains(out, "</table></div>"))
  should.be_true(string.contains(out, "<th"))
  // Cell text keeps mork's raw padding; the cell tags carry alignment.
  should.be_true(string.contains(out, "<td"))
  should.be_true(string.contains(out, "> 1 </td>"))
}

pub fn blockquote_and_hr_render_test() {
  let out = rendered("> quoted\n\n---\n")
  should.be_true(string.contains(out, "<blockquote>"))
  should.be_true(string.contains(out, "<hr"))
}

pub fn links_render_with_href_test() {
  let out = rendered("[docs](https://example.com/a)\n")
  should.be_true(string.contains(
    out,
    "<a href=\"https://example.com/a\" rel=\"noopener noreferrer\" target=\"_blank\">docs</a>",
  ))
  let http_out = rendered("[plain](http://example.com/b)\n")
  should.be_true(string.contains(
    http_out,
    "<a href=\"http://example.com/b\" rel=\"noopener noreferrer\" target=\"_blank\">plain</a>",
  ))
  let upper_out = rendered("[upper](HTTPS://example.com/c)\n")
  should.be_true(string.contains(
    upper_out,
    "<a href=\"HTTPS://example.com/c\" rel=\"noopener noreferrer\" target=\"_blank\">upper</a>",
  ))
  let proto_rel_out = rendered("[cdn](//example.com/d)\n")
  should.be_true(string.contains(
    proto_rel_out,
    "<a href=\"//example.com/d\" rel=\"noopener noreferrer\" target=\"_blank\">cdn</a>",
  ))
  // Backslash network-path pairs (browsers normalize `\` to `/` in HTTP(S)
  // URLs, resolving these cross-origin). CommonMark unescapes `\\` in link
  // destinations, so four backslashes yield literal `\\` in the href.
  let bs_pair = rendered("[bs1](\\\\\\\\example.com/e)\n")
  should.be_true(string.contains(
    bs_pair,
    "<a href=\"\\\\example.com/e\" rel=\"noopener noreferrer\" target=\"_blank\">bs1</a>",
  ))
  let slash_bs = rendered("[bs2](/\\\\example.com/f)\n")
  should.be_true(string.contains(
    slash_bs,
    "<a href=\"/\\example.com/f\" rel=\"noopener noreferrer\" target=\"_blank\">bs2</a>",
  ))
  let bs_slash = rendered("[bs3](\\\\/example.com/g)\n")
  should.be_true(string.contains(
    bs_slash,
    "<a href=\"\\/example.com/g\" rel=\"noopener noreferrer\" target=\"_blank\">bs3</a>",
  ))
}

pub fn anchor_relative_and_mailto_hrefs_stay_in_page_test() {
  let out =
    rendered(
      "[jump](#section-2) [file](docs/notes.md) [mail](mailto:ops@example.com)\n",
    )
  should.be_true(string.contains(out, "<a href=\"#section-2\">jump</a>"))
  should.be_true(string.contains(out, "<a href=\"docs/notes.md\">file</a>"))
  should.be_true(string.contains(
    out,
    "<a href=\"mailto:ops@example.com\">mail</a>",
  ))
  should.be_false(string.contains(out, "target=\"_blank\""))
  should.be_false(string.contains(out, "noopener"))
}

// ---- hostile path: model-fed markup comes out inert ---------------------

pub fn raw_html_block_is_inert_text_test() {
  let out = rendered("<script>alert(\"pwned\")</script>\n")
  // The payload surfaces as escaped text the user can read, never as a
  // tag the browser would parse.
  should.be_false(string.contains(out, "<script"))
  should.be_true(string.contains(out, "&lt;script&gt;"))
  should.be_true(string.contains(out, "alert"))
}

pub fn inline_html_is_inert_text_test() {
  let out = rendered("hello <b onclick=\"pwn()\">world</b> bye\n")
  should.be_false(string.contains(out, "<b>"))
  should.be_false(string.contains(out, "<b "))
  should.be_true(string.contains(out, "world"))
}

pub fn paired_inline_html_shows_complete_source_test() {
  // Paired tags surface as separate RawHtml nodes (probed on mork 1.12.3),
  // so the full source — open and close — must appear as escaped text.
  let out = rendered("a <b>x</b> c\n")
  should.be_true(string.contains(out, "&lt;b&gt;"))
  should.be_true(string.contains(out, "&lt;/b&gt;"))
}

pub fn fenced_code_escapes_html_test() {
  let out = rendered("```\n<img src=x onerror=pwn()>\n```\n")
  should.be_false(string.contains(out, "<img"))
  should.be_true(string.contains(out, "&lt;img"))
}

pub fn javascript_href_is_refused_test() {
  let out = rendered("[click me](javascript:alert(1))\n")
  should.be_true(string.contains(out, "click me"))
  should.be_false(string.contains(out, "href=\"javascript"))
  should.be_false(string.contains(out, "<a"))
}

pub fn data_href_is_refused_test() {
  let out = rendered("[x](data:text/html;base64,PHNjcmlwdD4)\n")
  should.be_false(string.contains(out, "href=\"data:"))
}

pub fn scheme_check_is_case_insensitive_test() {
  let out = rendered("[x](JaVaScRiPt:alert(1))\n")
  should.be_false(string.contains(out, "href=\""))
}

pub fn control_char_destination_is_refused_test() {
  // URL parsers strip tab/LF/CR before scheme detection, so a control-
  // character-obfuscated scheme could otherwise be smuggled past the
  // prefix allowlist. Angle-bracket destinations keep such characters
  // verbatim (probed on mork 1.12.3) — the renderer must refuse the
  // whole destination, not try to outsmart the obfuscation.
  let out = rendered("[x](<jav\tascript:alert(1)>)\n")
  should.be_false(string.contains(out, "href="))
  should.be_true(string.contains(out, "x"))
}

pub fn del_char_destination_is_refused_test() {
  let out = rendered("[x](<http://a.com/\u{7f}b>)\n")
  should.be_false(string.contains(out, "href="))
}

pub fn bare_tab_destination_stays_literal_text_test() {
  // Without angle brackets the tabbed destination fails CommonMark's
  // grammar — mork leaves the whole construct as literal text, so no
  // link exists at all to sanitise (probed on mork 1.12.3).
  let out = rendered("[x](jav\tascript:alert(1))\n")
  should.be_false(string.contains(out, "href="))
  should.be_true(string.contains(out, "[x]"))
}

pub fn images_render_as_links_not_img_test() {
  let out = rendered("![alt text](https://example.com/x.png)\n")
  should.be_false(string.contains(out, "<img"))
  should.be_true(string.contains(
    out,
    "<a href=\"https://example.com/x.png\" rel=\"noopener noreferrer\" target=\"_blank\">alt text</a>",
  ))
}

// ---- footnotes: references keep markers, definitions drop ---------------

pub fn footnote_reference_renders_marker_test() {
  let out = rendered("claim[^1]\n\n[^1]: the note\n")
  should.be_true(string.contains(out, "<sup>1</sup>"))
  // The definition body must not render alongside the marker.
  should.be_false(string.contains(out, "the note"))
}
