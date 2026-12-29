//// HTTP CLI helper for importing and exporting `agentskills.io` skill
//// directories against a running Nexus server (`docs/plans/skills.md`, Phase 2):
////
////     NEXUS_URL=http://127.0.0.1:8080 NEXUS_API_KEY=... \
////       gleam run -m nexus/skill_cli import ./my-skill
////
////     NEXUS_URL=http://127.0.0.1:8080 NEXUS_API_KEY=... \
////       gleam run -m nexus/skill_cli export my-skill ./out-dir
////
//// Uses `NEXUS_URL` (default `http://127.0.0.1:8080`) and `NEXUS_API_KEY`
//// (falling back to `NEXUS_UI_TOKEN`) over the standard `/skills/import`,
//// `/skills?name=...`, and `/skills/:id/export` HTTP endpoints — no direct
//// database access required.
////
//// `load_skill_dir`, `write_skill_dir`, `encode_import_body`, and
//// `decode_export_body` are pure helpers unit-tested offline in
//// `test/skill_test.gleam`.

import envoy
import filepath
import gleam/dynamic/decode
import gleam/erlang/charlist.{type Charlist}
import gleam/http.{Get, Post}
import gleam/http/request.{type Request}
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import nexus/llm/hackney
import nexus/skill.{
  type SkillFileInput, type SkillFileView, SkillFileInput, SkillFileView,
}
import simplifile

const default_nexus_url = "http://127.0.0.1:8080"

/// Matches `web.gleam`'s `read_skill_import` 2 MiB request body ceiling.
const max_import_payload_bytes = 2_097_152

@external(erlang, "init", "get_plain_arguments")
fn ffi_plain_arguments() -> List(Charlist)

@external(erlang, "nexus_boot_ffi", "ensure_hackney_started")
fn ensure_hackney_started() -> Result(Nil, String)

/// Load an `agentskills.io` directory (`SKILL.md` + bundled UTF-8 text files)
/// from disk. Ignores hidden dotfiles/directories (e.g. `.git`, `.DS_Store`)
/// and symlinks.
pub fn load_skill_dir(
  dir: String,
  max_bytes: Int,
) -> Result(#(String, List(SkillFileInput)), String) {
  let skill_md_path = filepath.join(dir, "SKILL.md")
  use Nil <- result.try(case simplifile.link_info(skill_md_path) {
    Error(err) ->
      Error(
        "could not stat "
        <> skill_md_path
        <> ": "
        <> simplifile.describe_error(err),
      )
    Ok(info) ->
      case simplifile.file_info_type(info) {
        simplifile.File -> Ok(Nil)
        _ -> Error("SKILL.md must be a regular file (symlinks are not allowed)")
      }
  })
  use skill_md <- result.try(
    simplifile.read(skill_md_path)
    |> result.map_error(fn(err) {
      "could not read "
      <> skill_md_path
      <> ": "
      <> simplifile.describe_error(err)
    }),
  )
  use rel_paths <- result.try(collect_rel_files(dir, "", 8))
  let sorted_paths = list.sort(rel_paths, string.compare)
  use Nil <- result.try(
    case list.length(sorted_paths) > skill.max_files_per_skill {
      True ->
        Error(skill.describe(skill.TooManyFiles(skill.max_files_per_skill)))
      False -> Ok(Nil)
    },
  )
  use files <- result.try(
    list.try_map(sorted_paths, fn(rel) {
      use valid_path <- result.try(
        skill.validate_skill_file_path(rel) |> result.map_error(skill.describe),
      )
      let full_path = filepath.join(dir, valid_path)
      use content <- result.try(
        simplifile.read(full_path)
        |> result.map_error(fn(err) {
          "could not read UTF-8 text file "
          <> valid_path
          <> ": "
          <> simplifile.describe_error(err)
        }),
      )
      use valid_content <- result.try(
        skill.validate_file_content(content, max_bytes)
        |> result.map_error(skill.describe),
      )
      let executable = is_executable(full_path)
      Ok(SkillFileInput(
        path: valid_path,
        content: valid_content,
        executable: executable,
      ))
    }),
  )
  Ok(#(skill_md, files))
}

/// Write an exported skill (`SKILL.md` + bundled files) into `dir`, creating
/// parent directories and setting `0o755` on executable files.
pub fn write_skill_dir(
  dir: String,
  skill_md: String,
  files: List(SkillFileView),
) -> Result(Nil, String) {
  use Nil <- result.try(
    list.try_each(files, fn(f) {
      skill.validate_skill_file_path(f.path)
      |> result.map(fn(_) { Nil })
      |> result.map_error(skill.describe)
    }),
  )
  use Nil <- result.try(
    simplifile.create_directory_all(dir)
    |> result.map_error(fn(err) {
      "could not create " <> dir <> ": " <> simplifile.describe_error(err)
    }),
  )
  let skill_md_path = filepath.join(dir, "SKILL.md")
  use Nil <- result.try(
    simplifile.write(skill_md_path, skill_md)
    |> result.map_error(fn(err) {
      "could not write "
      <> skill_md_path
      <> ": "
      <> simplifile.describe_error(err)
    }),
  )
  list.try_each(files, fn(f) {
    let full_path = filepath.join(dir, f.path)
    let parent = filepath.directory_name(full_path)
    use Nil <- result.try(
      simplifile.create_directory_all(parent)
      |> result.map_error(fn(err) {
        "could not create " <> parent <> ": " <> simplifile.describe_error(err)
      }),
    )
    use Nil <- result.try(
      simplifile.write(full_path, f.content)
      |> result.map_error(fn(err) {
        "could not write " <> f.path <> ": " <> simplifile.describe_error(err)
      }),
    )
    case f.executable {
      True ->
        simplifile.set_permissions_octal(full_path, 0o755)
        |> result.map_error(fn(err) {
          "could not chmod +x "
          <> f.path
          <> ": "
          <> simplifile.describe_error(err)
        })
      False ->
        simplifile.set_permissions_octal(full_path, 0o644)
        |> result.map_error(fn(err) {
          "could not chmod 0644 "
          <> f.path
          <> ": "
          <> simplifile.describe_error(err)
        })
    }
  })
}

/// Encode the JSON request body for `POST /skills/import`.
pub fn encode_import_body(
  skill_md: String,
  files: List(SkillFileInput),
) -> String {
  json.object([
    #("skill_md", json.string(skill_md)),
    #(
      "files",
      json.array(files, fn(f) {
        json.object([
          #("path", json.string(f.path)),
          #("content", json.string(f.content)),
          #("executable", json.bool(f.executable)),
        ])
      }),
    ),
  ])
  |> json.to_string
}

/// Decode the JSON response body from `GET /skills/:id/export`.
pub fn decode_export_body(
  body: String,
) -> Result(#(String, List(SkillFileView)), String) {
  let file_decoder = {
    use path <- decode.field("path", decode.string)
    use content <- decode.field("content", decode.string)
    use executable <- decode.optional_field("executable", False, decode.bool)
    use read_only <- decode.optional_field("read_only", False, decode.bool)
    use updated_at <- decode.optional_field(
      "updated_at",
      None,
      decode.optional(decode.int),
    )
    decode.success(SkillFileView(
      path: path,
      content: content,
      executable: executable,
      updated_at: updated_at,
      read_only: read_only,
    ))
  }
  let decoder = {
    use skill_md <- decode.field("skill_md", decode.string)
    use files <- decode.field("files", decode.list(file_decoder))
    decode.success(#(skill_md, files))
  }
  json.parse(body, using: decoder)
  |> result.replace_error("unexpected JSON response from /skills/:id/export")
}

/// Decode the first matching skill ID from `GET /skills?name=<slug>`.
pub fn decode_skill_id_from_list(
  body: String,
  target_name: String,
) -> Result(String, String) {
  let item_decoder = {
    use id <- decode.field("id", decode.string)
    use name <- decode.field("name", decode.string)
    decode.success(#(id, name))
  }
  let decoder = {
    use items <- decode.field("skills", decode.list(item_decoder))
    decode.success(items)
  }
  use items <- result.try(
    json.parse(body, using: decoder)
    |> result.replace_error("unexpected JSON response from /skills"),
  )
  case list.find(items, fn(item) { item.1 == target_name }) {
    Ok(#(id, _)) -> Ok(id)
    Error(Nil) -> Error("unknown skill: " <> target_name)
  }
}

fn decode_created_skill(body: String) -> Result(#(String, String), String) {
  let decoder = {
    use id <- decode.field("id", decode.string)
    use name <- decode.field("name", decode.string)
    decode.success(#(id, name))
  }
  json.parse(body, using: decoder)
  |> result.replace_error("unexpected JSON response from POST /skills/import")
}

fn decode_error_message(body: String) -> String {
  let decoder = {
    use err <- decode.field("error", decode.string)
    decode.success(err)
  }
  case json.parse(body, using: decoder) {
    Ok(msg) -> msg
    Error(_) -> string.trim(body)
  }
}

fn collect_rel_files(
  root: String,
  rel: String,
  depth: Int,
) -> Result(List(String), String) {
  case depth <= 0 {
    True -> Error("skill directory exceeds maximum nesting depth")
    False -> {
      let current = case rel {
        "" -> root
        _ -> filepath.join(root, rel)
      }
      use entries <- result.try(
        simplifile.read_directory(current)
        |> result.map_error(fn(err) {
          "could not list " <> current <> ": " <> simplifile.describe_error(err)
        }),
      )
      list.try_fold(list.sort(entries, string.compare), [], fn(acc, name) {
        // Skip hidden dotfiles/dirs (e.g. .git) and top-level SKILL.md.
        case
          string.starts_with(name, ".")
          || { rel == "" && string.lowercase(name) == "skill.md" }
        {
          True -> Ok(acc)
          False -> {
            let child_rel = case rel {
              "" -> name
              _ -> rel <> "/" <> name
            }
            let full = filepath.join(root, child_rel)
            case simplifile.link_info(full) {
              Error(err) ->
                Error(
                  "could not stat "
                  <> child_rel
                  <> ": "
                  <> simplifile.describe_error(err),
                )
              Ok(info) ->
                case simplifile.file_info_type(info) {
                  simplifile.Symlink -> Ok(acc)
                  simplifile.Directory -> {
                    use nested <- result.try(collect_rel_files(
                      root,
                      child_rel,
                      depth - 1,
                    ))
                    Ok(list.append(acc, nested))
                  }
                  simplifile.File -> Ok(list.append(acc, [child_rel]))
                  simplifile.Other -> Ok(acc)
                }
            }
          }
        }
      })
    }
  }
}

fn is_executable(path: String) -> Bool {
  case simplifile.file_info(path) {
    Ok(info) -> int.bitwise_and(info.mode, 0o111) != 0
    Error(_) -> False
  }
}

pub fn main() -> Nil {
  let args = list.map(ffi_plain_arguments(), charlist.to_string)
  let base_url = resolve_base_url(envoy.get)
  let token = resolve_token(envoy.get)
  case args {
    ["import", dir] -> run_import(base_url, token, dir)
    ["export", target, dir] -> run_export(base_url, token, target, dir)
    _ -> {
      io.println_error(
        "usage:\n"
        <> "  NEXUS_URL=http://127.0.0.1:8080 NEXUS_API_KEY=... \\\n"
        <> "    gleam run -m nexus/skill_cli import <dir>\n"
        <> "  NEXUS_URL=http://127.0.0.1:8080 NEXUS_API_KEY=... \\\n"
        <> "    gleam run -m nexus/skill_cli export <name-or-id> <dir>",
      )
      panic as "invalid arguments"
    }
  }
}

fn resolve_base_url(get: fn(String) -> Result(String, Nil)) -> String {
  case env_non_empty(get, "NEXUS_URL") {
    Some(url) -> trim_trailing_slash(url)
    None -> default_nexus_url
  }
}

fn resolve_token(get: fn(String) -> Result(String, Nil)) -> Option(String) {
  case env_non_empty(get, "NEXUS_API_KEY") {
    Some(tok) -> Some(tok)
    None -> env_non_empty(get, "NEXUS_UI_TOKEN")
  }
}

fn env_non_empty(
  get: fn(String) -> Result(String, Nil),
  name: String,
) -> Option(String) {
  case get(name) {
    Ok(raw) ->
      case string.trim(raw) {
        "" -> None
        v -> Some(v)
      }
    Error(_) -> None
  }
}

fn trim_trailing_slash(url: String) -> String {
  case string.ends_with(url, "/") {
    True -> trim_trailing_slash(string.drop_end(url, 1))
    False -> url
  }
}

fn build_request(
  method: http.Method,
  url: String,
  token: Option(String),
  body: String,
) -> Result(Request(String), String) {
  use req <- result.try(
    request.to(url) |> result.replace_error("invalid URL: " <> url),
  )
  let req =
    req
    |> request.set_method(method)
    |> request.set_body(body)
    |> request.set_header("accept", "application/json")
  let req = case method {
    Post -> request.set_header(req, "content-type", "application/json")
    _ -> req
  }
  let req = case token {
    Some(tok) -> request.set_header(req, "authorization", "Bearer " <> tok)
    None -> req
  }
  Ok(req)
}

fn send_http(req: Request(String)) -> Result(#(Int, String), String) {
  use Nil <- result.try(ensure_hackney_started())
  use resp <- result.try(
    hackney.send(req)
    |> result.map_error(fn(err) {
      "HTTP request failed: " <> string.inspect(err)
    }),
  )
  Ok(#(resp.status, resp.body))
}

fn run_import(base_url: String, token: Option(String), dir: String) -> Nil {
  let result = {
    use #(skill_md, files) <- result.try(load_skill_dir(
      dir,
      skill.default_max_bytes,
    ))
    let payload = encode_import_body(skill_md, files)
    use Nil <- result.try(
      case string.byte_size(payload) >= max_import_payload_bytes {
        True ->
          Error(
            "import payload exceeds the server's 2 MiB request body limit;"
            <> " reduce the skill's bundled files before retrying",
          )
        False -> Ok(Nil)
      },
    )
    use req <- result.try(build_request(
      Post,
      base_url <> "/skills/import",
      token,
      payload,
    ))
    use #(status, resp_body) <- result.try(send_http(req))
    case status {
      201 -> {
        use #(id, name) <- result.try(decode_created_skill(resp_body))
        Ok(#(id, name, list.length(files)))
      }
      _ ->
        Error(
          "HTTP "
          <> int.to_string(status)
          <> ": "
          <> decode_error_message(resp_body),
        )
    }
  }
  case result {
    Error(err) -> {
      io.println_error("skill_cli import failed: " <> err)
      panic as "import failed"
    }
    Ok(#(id, name, count)) ->
      io.println(
        "imported skill "
        <> id
        <> " ("
        <> name
        <> ") with "
        <> int.to_string(count)
        <> " bundled file(s)",
      )
  }
}

fn run_export(
  base_url: String,
  token: Option(String),
  target: String,
  dir: String,
) -> Nil {
  let result = {
    use id <- result.try(resolve_target_id(base_url, token, target))
    use req <- result.try(build_request(
      Get,
      base_url <> "/skills/" <> uri.percent_encode(id) <> "/export",
      token,
      "",
    ))
    use #(status, resp_body) <- result.try(send_http(req))
    case status {
      200 -> {
        use #(skill_md, files) <- result.try(decode_export_body(resp_body))
        use Nil <- result.try(write_skill_dir(dir, skill_md, files))
        Ok(#(id, list.length(files)))
      }
      _ ->
        Error(
          "HTTP "
          <> int.to_string(status)
          <> ": "
          <> decode_error_message(resp_body),
        )
    }
  }
  case result {
    Error(err) -> {
      io.println_error("skill_cli export failed: " <> err)
      panic as "export failed"
    }
    Ok(#(id, count)) ->
      io.println(
        "exported skill "
        <> id
        <> " to "
        <> dir
        <> " ("
        <> int.to_string(count)
        <> " bundled file(s))",
      )
  }
}

fn resolve_target_id(
  base_url: String,
  token: Option(String),
  target: String,
) -> Result(String, String) {
  let target = string.trim(target)
  case skill.parse_ref(target) {
    Ok(_) -> Ok(target)
    Error(_) -> {
      use req <- result.try(build_request(
        Get,
        base_url <> "/skills?name=" <> uri.percent_encode(target),
        token,
        "",
      ))
      use #(status, resp_body) <- result.try(send_http(req))
      case status {
        200 -> decode_skill_id_from_list(resp_body, target)
        _ ->
          Error(
            "HTTP "
            <> int.to_string(status)
            <> ": "
            <> decode_error_message(resp_body),
          )
      }
    }
  }
}
