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

import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/order
import gleam/otp/actor
import gleam/result
import gleam/string
import nexus/skill.{
  type SkillParams, type SkillSource, type SkillUpdate, type SkillView, Builtin,
  Disk, SkillBody, SkillFileContent, SkillView,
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
  }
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
    skill.InvalidPath -> InvalidBody
  }
}
