//// The skill registry (`docs/plans/skills.md`, Phase 1): supervised OTP actor
//// owning Postgres-backed skill CRUD (`sk<N>` ID minting, validation,
//// reserved built-in name guard) and unified listing/lookup merged with
//// boot-loaded read-only `SkillSource`s (e.g. `builtin:nexus` from `priv/docs/`).
////
//// Reads (`List`, `Get`) and mutations (`Create`, `Update`, `Delete`) go
//// through `store` rather than a boot-only in-memory cache so multiple Nexus
//// instances sharing one Postgres database stay synchronized without cache
//// invalidation.
////
//// **No cross-registry edges:** `skill_registry` depends only on `store` and
//// the static `SkillSource`s passed at boot.

import gleam/bit_array
import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/otp/actor
import gleam/result
import gleam/string
import nexus/skill.{
  type SkillFileInput, type SkillFileView, type SkillParams, type SkillSource,
  type SkillUpdate, type SkillView, Builtin, Disk, SkillBody, SkillFileContent,
  SkillFileView, SkillView,
}
import nexus/store.{type Store}
import nexus/support/timing

const call_timeout_ms = 5000

/// Closed error vocabulary for callers (HTTP maps onto 400/404/405/409/502).
pub type RegistryError {
  Unknown
  InvalidName
  InvalidDescription
  DescriptionTooLong
  InvalidBody
  BodyTooLarge(max_bytes: Int)
  /// Create/rename onto an existing DB skill's name (unique).
  DuplicateName
  /// Create/rename onto a reserved built-in skill name (`409`).
  ReservedName
  /// Attempted PATCH or DELETE on a read-only static skill (`405`).
  ReadOnly
  /// Invalid bundled resource file path (`400`).
  InvalidPath
  /// Bundled resource file exceeds per-file byte limit (`400`).
  FileTooLarge(max_bytes: Int)
  /// Skill exceeds max bundled file count (`400`).
  TooManyFiles(max_files: Int)
  /// Skill exceeds combined bundled files byte limit (`400`).
  FilesTotalTooLarge(max_bytes: Int)
  /// Bundled resource file not found (`404`).
  FileNotFound
  /// Malformed `SKILL.md` frontmatter on import (`400`).
  InvalidImport(String)
  /// Store failure; carries the seam's sanitized text (`502`).
  StoreFailed(String)
}

pub fn describe(error: RegistryError) -> String {
  case error {
    Unknown -> "unknown skill"
    InvalidName -> skill.describe(skill.InvalidName)
    InvalidDescription -> skill.describe(skill.InvalidDescription)
    DescriptionTooLong -> skill.describe(skill.DescriptionTooLong)
    InvalidBody -> skill.describe(skill.InvalidBody)
    BodyTooLarge(max_bytes) -> skill.describe(skill.BodyTooLarge(max_bytes))
    DuplicateName -> "skill name already exists"
    ReservedName -> "name is reserved by a built-in skill"
    ReadOnly -> "built-in and read-only skills cannot be modified"
    InvalidPath -> skill.describe(skill.InvalidPath)
    FileTooLarge(max_bytes) -> skill.describe(skill.FileTooLarge(max_bytes))
    TooManyFiles(max_files) -> skill.describe(skill.TooManyFiles(max_files))
    FilesTotalTooLarge(max_bytes) ->
      skill.describe(skill.FilesTotalTooLarge(max_bytes))
    FileNotFound -> "unknown skill file"
    InvalidImport(reason) -> reason
    StoreFailed(reason) -> reason
  }
}

pub type Msg {
  /// All skills (DB + static read-only), sorted by name then id.
  List(reply: Subject(Result(List(SkillView), RegistryError)))
  /// One skill by canonical id (`sk<N>`, `builtin:<name>`, `disk:<name>`).
  Get(id: String, reply: Subject(Result(SkillView, RegistryError)))
  /// Create a new Postgres-backed skill (`sk<N>`).
  Create(params: SkillParams, reply: Subject(Result(SkillView, RegistryError)))
  /// Partial update of a Postgres-backed skill.
  Update(
    id: String,
    patch: SkillUpdate,
    reply: Subject(Result(SkillView, RegistryError)),
  )
  /// Hard-delete a Postgres-backed skill.
  Delete(id: String, reply: Subject(Result(Nil, RegistryError)))
  /// List bundled resource files for a skill (DB or static read-only).
  ListFiles(
    skill_id: String,
    reply: Subject(Result(List(SkillFileView), RegistryError)),
  )
  /// Get one bundled resource file for a skill (DB or static read-only).
  GetFile(
    skill_id: String,
    path: String,
    reply: Subject(Result(SkillFileView, RegistryError)),
  )
  /// Create or replace one bundled resource file on a Postgres-backed skill.
  UpsertFile(
    skill_id: String,
    file: SkillFileInput,
    reply: Subject(Result(SkillFileView, RegistryError)),
  )
  /// Delete one bundled resource file from a Postgres-backed skill.
  DeleteFile(
    skill_id: String,
    path: String,
    reply: Subject(Result(Nil, RegistryError)),
  )
  /// Import a skill from an `agentskills.io` `SKILL.md` + optional bundled files.
  ImportSkill(
    skill_md: String,
    files: List(SkillFileInput),
    reply: Subject(Result(SkillView, RegistryError)),
  )
  /// Export a skill (DB or static) as `#(skill_md, files)`.
  ExportSkill(
    id: String,
    reply: Subject(Result(#(String, List(SkillFileView)), RegistryError)),
  )
}

type State {
  State(
    store: Store,
    static_sources: List(SkillSource),
    max_bytes: Int,
    counter: Int,
  )
}

/// Start the skill registry actor. Probes `store.list_skills()` at boot so
/// an unreachable database fails boot loudly.
pub fn start(
  persistence: Store,
  name: process.Name(Msg),
  static_sources: List(SkillSource),
  max_bytes: Int,
) -> actor.StartResult(Subject(Msg)) {
  let builder =
    actor.new_with_initialiser(5000, fn(self) {
      case persistence.list_skills() {
        Error(error) -> Error("skill store unreachable: " <> error)
        Ok(rows) ->
          actor.initialised(State(
            store: persistence,
            static_sources: static_sources,
            max_bytes: max_bytes,
            counter: max_skill_counter(rows),
          ))
          |> actor.returning(self)
          |> Ok
      }
    })
    |> actor.on_message(handle)
    |> actor.named(name)
  actor.start(builder)
}

pub fn list_skills(
  registry: Subject(Msg),
) -> Result(List(SkillView), RegistryError) {
  actor.call(registry, call_timeout_ms, List)
}

pub fn get_skill(
  registry: Subject(Msg),
  id: String,
) -> Result(SkillView, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) { Get(id, reply) })
}

pub fn create(
  registry: Subject(Msg),
  params: SkillParams,
) -> Result(SkillView, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) { Create(params, reply) })
}

pub fn update(
  registry: Subject(Msg),
  id: String,
  patch: SkillUpdate,
) -> Result(SkillView, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) { Update(id, patch, reply) })
}

pub fn delete(
  registry: Subject(Msg),
  id: String,
) -> Result(Nil, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) { Delete(id, reply) })
}

pub fn list_files(
  registry: Subject(Msg),
  skill_id: String,
) -> Result(List(SkillFileView), RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) { ListFiles(skill_id, reply) })
}

pub fn get_file(
  registry: Subject(Msg),
  skill_id: String,
  path: String,
) -> Result(SkillFileView, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) {
    GetFile(skill_id, path, reply)
  })
}

pub fn upsert_file(
  registry: Subject(Msg),
  skill_id: String,
  file: SkillFileInput,
) -> Result(SkillFileView, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) {
    UpsertFile(skill_id, file, reply)
  })
}

pub fn delete_file(
  registry: Subject(Msg),
  skill_id: String,
  path: String,
) -> Result(Nil, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) {
    DeleteFile(skill_id, path, reply)
  })
}

pub fn import_skill(
  registry: Subject(Msg),
  skill_md: String,
  files: List(SkillFileInput),
) -> Result(SkillView, RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) {
    ImportSkill(skill_md, files, reply)
  })
}

pub fn export_skill(
  registry: Subject(Msg),
  id: String,
) -> Result(#(String, List(SkillFileView)), RegistryError) {
  actor.call(registry, call_timeout_ms, fn(reply) { ExportSkill(id, reply) })
}

fn max_skill_counter(rows: List(store.StoredSkill)) -> Int {
  list.fold(rows, 0, fn(max, row) {
    case string.split(row.id, on: "sk") {
      ["", suffix] ->
        case int.parse(suffix) {
          Ok(n) -> int.max(max, n)
          Error(_) -> max
        }
      _ -> max
    }
  })
}

fn reserved_builtin_names(sources: List(SkillSource)) -> List(String) {
  sources
  |> list.filter(fn(s) { s.kind == Builtin })
  |> list.flat_map(fn(s) { list.map(s.list(), fn(sum) { sum.name }) })
}

fn handle(state: State, msg: Msg) -> actor.Next(State, Msg) {
  case msg {
    List(reply) -> {
      let res = {
        use db_rows <- result.try(
          state.store.list_skills() |> result.map_error(StoreFailed),
        )
        use static_counts <- result.try(
          state.store.list_static_skill_bot_counts()
          |> result.map_error(StoreFailed),
        )
        let count_map =
          list.fold(static_counts, dict.new(), fn(acc, entry) {
            dict.insert(acc, #(entry.source, entry.name), entry.bot_count)
          })
        let db_views = list.map(db_rows, skill.stored_to_view)
        use static_views <- result.try(
          state.static_sources
          |> list.try_map(fn(src) {
            list.try_map(src.list(), fn(sum) {
              use body <- result.try(
                case src.read(sum.name, None, state.max_bytes) {
                  Ok(SkillBody(b, files)) ->
                    Ok(skill.format_body_with_files(b, files, state.max_bytes))
                  Ok(SkillFileContent(c)) -> Ok(c)
                  Error(err) -> Error(StoreFailed(err))
                },
              )
              let id = skill.format_ref(skill.StaticRef(sum.source, sum.name))
              let bot_count =
                result.unwrap(dict.get(count_map, #(sum.source, sum.name)), 0)
              Ok(SkillView(
                id: id,
                source: sum.source,
                read_only: True,
                name: sum.name,
                description: sum.description,
                body: body,
                bot_count: bot_count,
                created_at: None,
                updated_at: None,
              ))
            })
          })
          |> result.map(list.flatten),
        )
        let all =
          list.append(db_views, static_views)
          |> list.sort(fn(a, b) {
            case string.compare(a.name, b.name) {
              order.Eq -> string.compare(a.id, b.id)
              other -> other
            }
          })
        Ok(all)
      }
      process.send(reply, res)
      actor.continue(state)
    }

    Get(id, reply) -> {
      let res = case skill.parse_ref(id) {
        Ok(skill.StaticRef(src_kind, static_name)) ->
          get_static_skill(state, src_kind, static_name)
        Ok(skill.DbRef(db_id)) ->
          case state.store.get_skill(db_id) {
            Ok(row) -> Ok(skill.stored_to_view(row))
            Error(err) ->
              case string.starts_with(err, "no stored skill ") {
                True -> Error(Unknown)
                False -> Error(StoreFailed(err))
              }
          }
        Error(_) -> Error(Unknown)
      }
      process.send(reply, res)
      actor.continue(state)
    }

    Create(params, reply) -> {
      case state.store.list_skills() {
        Error(err) -> {
          process.send(reply, Error(StoreFailed(err)))
          actor.continue(state)
        }
        Ok(existing_rows) -> {
          let counter =
            int.max(state.counter, max_skill_counter(existing_rows)) + 1
          let id = "sk" <> int.to_string(counter)
          let now = timing.wall_now_s()
          case skill.to_row(id, params, state.max_bytes, now) {
            Error(err) -> {
              process.send(reply, Error(map_domain_error(err)))
              actor.continue(state)
            }
            Ok(row) ->
              case
                list.contains(
                  reserved_builtin_names(state.static_sources),
                  row.name,
                ),
                list.any(existing_rows, fn(e) { e.name == row.name })
              {
                True, _ -> {
                  process.send(reply, Error(ReservedName))
                  actor.continue(state)
                }
                False, True -> {
                  process.send(reply, Error(DuplicateName))
                  actor.continue(state)
                }
                False, False ->
                  case state.store.insert_skill(row) {
                    Error(err) -> {
                      process.send(reply, Error(StoreFailed(err)))
                      actor.continue(state)
                    }
                    Ok(Nil) -> {
                      process.send(reply, Ok(skill.stored_to_view(row)))
                      actor.continue(State(..state, counter: counter))
                    }
                  }
              }
          }
        }
      }
    }

    Update(id, patch, reply) -> {
      case skill.is_static_id(id) {
        True -> {
          process.send(reply, Error(ReadOnly))
          actor.continue(state)
        }
        False -> {
          let res = {
            use existing_rows <- result.try(
              state.store.list_skills() |> result.map_error(StoreFailed),
            )
            use existing <- result.try(
              list.find(existing_rows, fn(r) { r.id == id })
              |> result.replace_error(Unknown),
            )
            let now = timing.wall_now_s()
            use updated <- result.try(
              skill.apply_update(existing, patch, state.max_bytes, now)
              |> result.map_error(map_domain_error),
            )
            use Nil <- result.try(
              case
                list.contains(
                  reserved_builtin_names(state.static_sources),
                  updated.name,
                )
              {
                True -> Error(ReservedName)
                False -> Ok(Nil)
              },
            )
            use Nil <- result.try(
              case
                list.any(existing_rows, fn(other) {
                  other.id != id && other.name == updated.name
                })
              {
                True -> Error(DuplicateName)
                False -> Ok(Nil)
              },
            )
            use applied <- result.try(
              state.store.update_skill(updated) |> result.map_error(StoreFailed),
            )
            case applied {
              False -> Error(Unknown)
              True ->
                case state.store.get_skill(id) {
                  Ok(fresh) -> Ok(skill.stored_to_view(fresh))
                  Error(_) -> Ok(skill.stored_to_view(updated))
                }
            }
          }
          process.send(reply, res)
          actor.continue(state)
        }
      }
    }

    Delete(id, reply) -> {
      case skill.is_static_id(id) {
        True -> {
          process.send(reply, Error(ReadOnly))
          actor.continue(state)
        }
        False -> {
          let res = case state.store.delete_skill(id) {
            Error(err) -> Error(StoreFailed(err))
            Ok(False) -> Error(Unknown)
            Ok(True) -> Ok(Nil)
          }
          process.send(reply, res)
          actor.continue(state)
        }
      }
    }

    ListFiles(skill_id, reply) -> {
      let res = list_files_for_id(state, skill_id)
      process.send(reply, res)
      actor.continue(state)
    }

    GetFile(skill_id, path, reply) -> {
      let res = get_file_for_id(state, skill_id, path)
      process.send(reply, res)
      actor.continue(state)
    }

    UpsertFile(skill_id, input, reply) -> {
      let res = upsert_file_for_id(state, skill_id, input)
      process.send(reply, res)
      actor.continue(state)
    }

    DeleteFile(skill_id, path, reply) -> {
      let res = delete_file_for_id(state, skill_id, path)
      process.send(reply, res)
      actor.continue(state)
    }

    ImportSkill(skill_md, files, reply) -> {
      let #(res, next_state) = import_skill_bundle(state, skill_md, files)
      process.send(reply, res)
      actor.continue(next_state)
    }

    ExportSkill(id, reply) -> {
      let res = export_skill_bundle(state, id)
      process.send(reply, res)
      actor.continue(state)
    }
  }
}

fn list_files_for_id(
  state: State,
  skill_id: String,
) -> Result(List(SkillFileView), RegistryError) {
  case skill.parse_ref(skill_id) {
    Ok(skill.StaticRef(src_kind, static_name)) -> {
      use #(src, _sum) <- result.try(find_static_source(
        state,
        src_kind,
        static_name,
      ))
      case src.read(static_name, None, state.max_bytes) {
        Ok(SkillBody(_body, bundled_files)) ->
          read_static_bundled_files(
            src,
            static_name,
            bundled_files,
            state.max_bytes,
          )
        Ok(SkillFileContent(_)) -> Ok([])
        Error(err) -> Error(StoreFailed(err))
      }
    }
    Ok(skill.DbRef(db_id)) -> {
      use _ <- result.try(ensure_db_skill_exists(state, db_id))
      state.store.list_skill_files(db_id)
      |> result.map(fn(rows) { list.map(rows, skill.stored_file_to_view) })
      |> result.map_error(StoreFailed)
    }
    Error(_) -> Error(Unknown)
  }
}

fn get_file_for_id(
  state: State,
  skill_id: String,
  raw_path: String,
) -> Result(SkillFileView, RegistryError) {
  use valid_path <- result.try(
    skill.validate_rel_path(raw_path) |> result.map_error(map_domain_error),
  )
  case skill.parse_ref(skill_id) {
    Ok(skill.StaticRef(src_kind, static_name)) -> {
      use #(src, _sum) <- result.try(find_static_source(
        state,
        src_kind,
        static_name,
      ))
      case src.read(static_name, Some(valid_path), state.max_bytes) {
        Ok(SkillFileContent(content)) ->
          Ok(SkillFileView(
            path: valid_path,
            content: content,
            executable: False,
            updated_at: None,
            read_only: True,
          ))
        Ok(SkillBody(_, _)) ->
          Error(StoreFailed("unexpected skill body response for file read"))
        Error(err) ->
          case string.contains(err, "has no file at") {
            True -> Error(FileNotFound)
            False -> Error(StoreFailed(err))
          }
      }
    }
    Ok(skill.DbRef(db_id)) -> {
      use _ <- result.try(ensure_db_skill_exists(state, db_id))
      case state.store.get_skill_file(db_id, valid_path) {
        Ok(row) -> Ok(skill.stored_file_to_view(row))
        Error(err) ->
          case string.starts_with(err, "no stored skill file ") {
            True -> Error(FileNotFound)
            False -> Error(StoreFailed(err))
          }
      }
    }
    Error(_) -> Error(Unknown)
  }
}

fn upsert_file_for_id(
  state: State,
  skill_id: String,
  input: SkillFileInput,
) -> Result(SkillFileView, RegistryError) {
  case skill.is_static_id(skill_id) {
    True -> Error(ReadOnly)
    False -> {
      use db_id <- result.try(case skill.parse_ref(skill_id) {
        Ok(skill.DbRef(id)) -> Ok(id)
        _ -> Error(Unknown)
      })
      use valid_path <- result.try(
        skill.validate_skill_file_path(input.path)
        |> result.map_error(map_domain_error),
      )
      use valid_content <- result.try(
        skill.validate_file_content(input.content, state.max_bytes)
        |> result.map_error(map_domain_error),
      )
      use _ <- result.try(ensure_db_skill_exists(state, db_id))
      use existing_files <- result.try(
        state.store.list_skill_files(db_id) |> result.map_error(StoreFailed),
      )
      let others = list.filter(existing_files, fn(f) { f.path != valid_path })
      case list.length(others) + 1 > skill.max_files_per_skill {
        True -> Error(TooManyFiles(skill.max_files_per_skill))
        False -> {
          let existing_other_bytes =
            list.fold(others, 0, fn(acc, f) {
              acc + bit_array.byte_size(<<f.content:utf8>>)
            })
          let new_bytes = bit_array.byte_size(<<valid_content:utf8>>)
          case
            existing_other_bytes + new_bytes > skill.max_skill_files_total_bytes
          {
            True -> Error(FilesTotalTooLarge(skill.max_skill_files_total_bytes))
            False -> {
              let now = timing.wall_now_s()
              let row =
                skill.StoredSkillFile(
                  skill_id: db_id,
                  path: valid_path,
                  content: valid_content,
                  executable: input.executable,
                  updated_at: now,
                )
              use Nil <- result.try(
                state.store.upsert_skill_file(row)
                |> result.map_error(StoreFailed),
              )
              Ok(skill.stored_file_to_view(row))
            }
          }
        }
      }
    }
  }
}

fn delete_file_for_id(
  state: State,
  skill_id: String,
  raw_path: String,
) -> Result(Nil, RegistryError) {
  case skill.is_static_id(skill_id) {
    True -> Error(ReadOnly)
    False -> {
      use db_id <- result.try(case skill.parse_ref(skill_id) {
        Ok(skill.DbRef(id)) -> Ok(id)
        _ -> Error(Unknown)
      })
      use valid_path <- result.try(
        skill.validate_rel_path(raw_path) |> result.map_error(map_domain_error),
      )
      use _ <- result.try(ensure_db_skill_exists(state, db_id))
      case state.store.delete_skill_file(db_id, valid_path) {
        Error(err) -> Error(StoreFailed(err))
        Ok(False) -> Error(FileNotFound)
        Ok(True) -> Ok(Nil)
      }
    }
  }
}

fn import_skill_bundle(
  state: State,
  skill_md: String,
  files: List(SkillFileInput),
) -> #(Result(SkillView, RegistryError), State) {
  let validated_inputs = {
    use params <- result.try(
      skill.parse_skill_md(skill_md) |> result.map_error(InvalidImport),
    )
    use validated_files <- result.try(validate_file_batch(
      files,
      state.max_bytes,
    ))
    Ok(#(params, validated_files))
  }
  case validated_inputs {
    Error(err) -> #(Error(err), state)
    Ok(#(params, validated_files)) ->
      case state.store.list_skills() {
        Error(err) -> #(Error(StoreFailed(err)), state)
        Ok(existing_rows) -> {
          let counter =
            int.max(state.counter, max_skill_counter(existing_rows)) + 1
          let id = "sk" <> int.to_string(counter)
          let now = timing.wall_now_s()
          case skill.to_row(id, params, state.max_bytes, now) {
            Error(err) -> #(Error(map_domain_error(err)), state)
            Ok(row) ->
              case
                list.contains(
                  reserved_builtin_names(state.static_sources),
                  row.name,
                ),
                list.any(existing_rows, fn(e) { e.name == row.name })
              {
                True, _ -> #(Error(ReservedName), state)
                False, True -> #(Error(DuplicateName), state)
                False, False ->
                  case state.store.insert_skill(row) {
                    Error(err) -> #(Error(StoreFailed(err)), state)
                    Ok(Nil) -> {
                      let file_res =
                        list.try_each(validated_files, fn(f) {
                          state.store.upsert_skill_file(skill.StoredSkillFile(
                            skill_id: id,
                            path: f.path,
                            content: f.content,
                            executable: f.executable,
                            updated_at: now,
                          ))
                        })
                      case file_res {
                        Ok(Nil) -> #(
                          Ok(skill.stored_to_view(row)),
                          State(..state, counter: counter),
                        )
                        Error(err) -> {
                          // Roll back the newly inserted skill row so partial
                          // imports never leave half-populated skills behind.
                          case state.store.delete_skill(id) {
                            Ok(_) -> #(Error(StoreFailed(err)), state)
                            Error(rb_err) -> #(
                              Error(StoreFailed(
                                err <> "; rollback failed: " <> rb_err,
                              )),
                              state,
                            )
                          }
                        }
                      }
                    }
                  }
              }
          }
        }
      }
  }
}

fn validate_file_batch(
  files: List(SkillFileInput),
  max_bytes: Int,
) -> Result(List(SkillFileInput), RegistryError) {
  case list.length(files) > skill.max_files_per_skill {
    True -> Error(TooManyFiles(skill.max_files_per_skill))
    False -> {
      use #(validated, _seen, total_bytes) <- result.try(
        list.try_fold(files, #([], dict.new(), 0), fn(acc, f) {
          let #(out, seen, total) = acc
          use valid_path <- result.try(
            skill.validate_skill_file_path(f.path)
            |> result.map_error(map_domain_error),
          )
          case dict.has_key(seen, valid_path) {
            True ->
              Error(InvalidImport("duplicate bundled file path: " <> valid_path))
            False -> {
              use valid_content <- result.try(
                skill.validate_file_content(f.content, max_bytes)
                |> result.map_error(map_domain_error),
              )
              let sz = bit_array.byte_size(<<valid_content:utf8>>)
              let next_total = total + sz
              case next_total > skill.max_skill_files_total_bytes {
                True ->
                  Error(FilesTotalTooLarge(skill.max_skill_files_total_bytes))
                False ->
                  Ok(#(
                    [
                      skill.SkillFileInput(
                        path: valid_path,
                        content: valid_content,
                        executable: f.executable,
                      ),
                      ..out
                    ],
                    dict.insert(seen, valid_path, True),
                    next_total,
                  ))
              }
            }
          }
        }),
      )
      let _ = total_bytes
      Ok(list.reverse(validated))
    }
  }
}

fn export_skill_bundle(
  state: State,
  id: String,
) -> Result(#(String, List(SkillFileView)), RegistryError) {
  case skill.parse_ref(id) {
    Ok(skill.StaticRef(src_kind, static_name)) -> {
      use #(src, sum) <- result.try(find_static_source(
        state,
        src_kind,
        static_name,
      ))
      use #(raw_body, bundled_paths) <- result.try(
        case src.read(static_name, None, state.max_bytes) {
          Ok(SkillBody(b, paths)) -> Ok(#(b, paths))
          Ok(SkillFileContent(c)) -> Ok(#(c, []))
          Error(err) -> Error(StoreFailed(err))
        },
      )
      use files <- result.try(read_static_bundled_files(
        src,
        static_name,
        bundled_paths,
        state.max_bytes,
      ))
      Ok(#(skill.format_skill_md(sum.name, sum.description, raw_body), files))
    }
    Ok(skill.DbRef(db_id)) -> {
      use row <- result.try(ensure_db_skill_exists(state, db_id))
      use files <- result.try(
        state.store.list_skill_files(db_id)
        |> result.map(fn(rows) { list.map(rows, skill.stored_file_to_view) })
        |> result.map_error(StoreFailed),
      )
      Ok(#(skill.format_skill_md(row.name, row.description, row.body), files))
    }
    Error(_) -> Error(Unknown)
  }
}

fn read_static_bundled_files(
  src: SkillSource,
  static_name: String,
  bundled_files: List(String),
  max_bytes: Int,
) -> Result(List(SkillFileView), RegistryError) {
  bundled_files
  |> list.sort(string.compare)
  |> list.try_map(fn(path) {
    case src.read(static_name, Some(path), max_bytes) {
      Ok(SkillFileContent(content)) ->
        Ok(SkillFileView(
          path: path,
          content: content,
          executable: False,
          updated_at: None,
          read_only: True,
        ))
      Ok(SkillBody(_, _)) ->
        Error(StoreFailed("unexpected skill body response for file read"))
      Error(err) -> Error(StoreFailed(err))
    }
  })
}

fn ensure_db_skill_exists(
  state: State,
  db_id: String,
) -> Result(store.StoredSkill, RegistryError) {
  case state.store.get_skill(db_id) {
    Ok(row) -> Ok(row)
    Error(err) ->
      case string.starts_with(err, "no stored skill ") {
        True -> Error(Unknown)
        False -> Error(StoreFailed(err))
      }
  }
}

fn find_static_source(
  state: State,
  src_kind: skill.SkillSourceKind,
  static_name: String,
) -> Result(#(SkillSource, skill.SkillSummary), RegistryError) {
  state.static_sources
  |> list.filter(fn(s) { s.kind == src_kind })
  |> list.find_map(fn(src) {
    case list.find(src.list(), fn(sum) { sum.name == static_name }) {
      Ok(sum) -> Ok(#(src, sum))
      Error(Nil) -> Error(Nil)
    }
  })
  |> result.replace_error(Unknown)
}

fn get_static_skill(
  state: State,
  src_kind: skill.SkillSourceKind,
  static_name: String,
) -> Result(SkillView, RegistryError) {
  let matching =
    state.static_sources
    |> list.filter(fn(s) { s.kind == src_kind })
    |> list.find_map(fn(src) {
      case list.find(src.list(), fn(sum) { sum.name == static_name }) {
        Ok(sum) -> Ok(#(src, sum))
        Error(Nil) -> Error(Nil)
      }
    })
  case matching {
    Error(Nil) -> Error(Unknown)
    Ok(#(src, sum)) -> {
      use body <- result.try(case src.read(sum.name, None, state.max_bytes) {
        Ok(SkillBody(b, files)) ->
          Ok(skill.format_body_with_files(b, files, state.max_bytes))
        Ok(SkillFileContent(c)) -> Ok(c)
        Error(err) -> Error(StoreFailed(err))
      })
      use counts <- result.try(
        state.store.list_static_skill_bot_counts()
        |> result.map_error(StoreFailed),
      )
      let bot_count = case
        list.find(counts, fn(c) {
          c.source == src_kind && c.name == static_name
        })
      {
        Ok(c) -> c.bot_count
        Error(Nil) -> 0
      }
      let id = case src_kind {
        Builtin -> "builtin:" <> sum.name
        Disk -> "disk:" <> sum.name
        skill.Db -> sum.name
      }
      Ok(SkillView(
        id: id,
        source: sum.source,
        read_only: True,
        name: sum.name,
        description: sum.description,
        body: body,
        bot_count: bot_count,
        created_at: None,
        updated_at: None,
      ))
    }
  }
}

fn map_domain_error(err: skill.SkillError) -> RegistryError {
  case err {
    skill.InvalidName -> InvalidName
    skill.InvalidDescription -> InvalidDescription
    skill.DescriptionTooLong -> DescriptionTooLong
    skill.InvalidBody -> InvalidBody
    skill.BodyTooLarge(n) -> BodyTooLarge(n)
    skill.InvalidPath -> InvalidPath
    skill.FileTooLarge(n) -> FileTooLarge(n)
    skill.TooManyFiles(n) -> TooManyFiles(n)
    skill.FilesTotalTooLarge(n) -> FilesTotalTooLarge(n)
  }
}
