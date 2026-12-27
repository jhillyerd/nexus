import filepath
import gleam/bit_array
import gleam/erlang/application
import gleam/list
import gleam/set
import gleam/string
import gleeunit/should
import simplifile

/// Extract relative markdown link targets from `[label](target)` spans.
/// Skips `http://`, `https://`, `mailto:`, and pure `#anchor` links, strips
/// optional link titles (`(path "title")`), optional `<...>` angle brackets,
/// and any trailing `#fragment` from local file targets.
fn extract_relative_links(markdown: String) -> List(String) {
  markdown
  |> string.split("](")
  |> list.drop(1)
  |> list.filter_map(fn(rest) {
    case string.split_once(rest, ")") {
      Error(Nil) -> Error(Nil)
      Ok(#(raw, _)) -> {
        let dest = case string.split_once(string.trim(raw), " ") {
          Ok(#(first, _)) -> first
          Error(Nil) -> string.trim(raw)
        }
        let unbracketed = case
          string.starts_with(dest, "<") && string.ends_with(dest, ">")
        {
          True ->
            dest
            |> string.drop_start(1)
            |> string.drop_end(1)
          False -> dest
        }
        let target = case string.split_once(unbracketed, "#") {
          Ok(#(before, _)) -> before
          Error(Nil) -> unbracketed
        }
        case
          target == ""
          || string.starts_with(target, "http://")
          || string.starts_with(target, "https://")
          || string.starts_with(target, "mailto:")
        {
          True -> Error(Nil)
          False -> Ok(target)
        }
      }
    }
  })
}

pub fn priv_docs_index_links_resolve_and_cover_all_topics_test() {
  let assert Ok(priv_dir) = application.priv_directory("nexus")
  let docs_dir = filepath.join(priv_dir, "docs")
  let index_path = filepath.join(docs_dir, "INDEX.md")

  let assert Ok(index_body) = simplifile.read(index_path)
  should.be_true(string.trim(index_body) != "")
  // Keep the root topic index compact for small local LLM context budgets.
  should.be_true(bit_array.byte_size(<<index_body:utf8>>) <= 4096)

  let linked = extract_relative_links(index_body)
  should.be_true(linked != [])

  // No duplicate links in INDEX.md.
  let linked_set = set.from_list(linked)
  should.equal(set.size(linked_set), list.length(linked))

  // Every linked file exists under priv/docs/, is safe/relative, non-empty,
  // and concise (<= 8 KiB, well under NEXUS_SKILL_MAX_BYTES = 64 KiB).
  list.each(linked, fn(rel) {
    should.be_false(string.starts_with(rel, "/"))
    should.be_false(string.contains(rel, ".."))
    let full = filepath.join(docs_dir, rel)
    let assert Ok(body) = simplifile.read(full)
    should.be_true(string.trim(body) != "")
    should.be_true(bit_array.byte_size(<<body:utf8>>) <= 8192)
  })

  // Every .md file in priv/docs/ (other than INDEX.md) is indexed.
  let assert Ok(entries) = simplifile.read_directory(docs_dir)
  let disk_topics =
    entries
    |> list.filter(fn(name) {
      string.ends_with(name, ".md") && name != "INDEX.md"
    })
    |> set.from_list

  should.equal(linked_set, disk_topics)
}

pub fn llms_txt_links_and_readme_reference_test() {
  // Nix package checkPhase builds from a trimmed fileset (src/, priv/, test/,
  // sql/migrations/) that excludes repo-root docs. Run this check whenever
  // README.md is present (local dev and GitHub Actions CI).
  case simplifile.is_file("README.md") {
    Ok(True) -> {
      let assert Ok(readme) = simplifile.read("README.md")
      should.be_true(string.contains(readme, "(llms.txt)"))
      should.be_true(string.contains(readme, "(priv/docs/INDEX.md)"))

      let assert Ok(llms) = simplifile.read("llms.txt")
      should.be_true(string.trim(llms) != "")

      let links = extract_relative_links(llms)
      should.be_true(links != [])

      list.each(links, fn(rel) {
        should.be_false(string.starts_with(rel, "/"))
        should.be_false(string.contains(rel, ".."))
        should.equal(simplifile.is_file(rel), Ok(True))
      })
    }
    _ -> Nil
  }
}
