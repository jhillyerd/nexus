//// Pure domain tests for `nexus/project` (`docs/plans/projects.md`, Phase 1).

import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import nexus/project.{
  InvalidName, InvalidSlug, Project, ProjectParams, ProjectUpdate, ReservedSlug,
}

pub fn validate_slug_normalizes_and_accepts_valid_slugs_test() {
  project.validate_slug("alpha") |> should.equal(Ok("alpha"))
  project.validate_slug("  Alpha-Beta_01  ")
  |> should.equal(Ok("alpha-beta_01"))
  project.validate_slug("0-project") |> should.equal(Ok("0-project"))
  project.validate_slug(string.repeat("a", 64))
  |> should.equal(Ok(string.repeat("a", 64)))
}

pub fn validate_slug_rejects_malformed_and_path_unsafe_slugs_test() {
  project.validate_slug("") |> should.equal(Error(InvalidSlug))
  project.validate_slug("   ") |> should.equal(Error(InvalidSlug))
  project.validate_slug("-leading-dash") |> should.equal(Error(InvalidSlug))
  project.validate_slug("_leading_under") |> should.equal(Error(InvalidSlug))
  project.validate_slug("has space") |> should.equal(Error(InvalidSlug))
  project.validate_slug("has/slash") |> should.equal(Error(InvalidSlug))
  project.validate_slug("..") |> should.equal(Error(InvalidSlug))
  project.validate_slug("a.b") |> should.equal(Error(InvalidSlug))
  project.validate_slug(string.repeat("a", 65))
  |> should.equal(Error(InvalidSlug))
}

pub fn validate_slug_rejects_reserved_slugs_test() {
  project.validate_slug("all") |> should.equal(Error(ReservedSlug))
  project.validate_slug("NONE") |> should.equal(Error(ReservedSlug))
  project.validate_slug("system") |> should.equal(Error(ReservedSlug))
  project.validate_slug("projects") |> should.equal(Error(ReservedSlug))
  project.validate_slug("threads") |> should.equal(Error(ReservedSlug))
  project.validate_slug("bots") |> should.equal(Error(ReservedSlug))
  project.validate_slug("tmp") |> should.equal(Error(ReservedSlug))
}

pub fn suggest_slug_derives_safe_slugs_from_names_test() {
  project.suggest_slug("Q4 Launch Plan!") |> should.equal("q4-launch-plan")
  project.suggest_slug("  --Foo___Bar--  ") |> should.equal("foo_bar")
  project.suggest_slug("!!!") |> should.equal("")
  // Reserved words get a valid non-reserved suffix so suggestions pass validate_slug.
  project.suggest_slug("New") |> should.equal("new-project")
  project.validate_slug(project.suggest_slug("New"))
  |> should.equal(Ok("new-project"))
  project.suggest_slug("System") |> should.equal("system-project")
  project.suggest_slug(string.repeat("ab ", 40))
  |> string.length
  |> fn(n) { n <= project.max_slug_length }
  |> should.be_true
}

pub fn validate_name_and_apply_update_semantics_test() {
  project.validate_name("  My Project  ") |> should.equal(Ok("My Project"))
  project.validate_name("   ") |> should.equal(Error(InvalidName))

  let row =
    project.to_row(
      ProjectParams(slug: "alpha", name: "Alpha", brief: "  initial  "),
      "alpha",
      "Alpha",
      100,
    )
  should.equal(
    row,
    Project(
      slug: "alpha",
      name: "Alpha",
      brief: "initial",
      archived_at: None,
      created_at: 100,
      updated_at: 100,
    ),
  )

  // Blank name keeps stored name; blank brief clears.
  let updated =
    project.apply_update(
      row,
      ProjectUpdate(name: Some("   "), brief: Some("   ")),
      200,
    )
  should.equal(updated.name, "Alpha")
  should.equal(updated.brief, "")
  should.equal(updated.updated_at, 200)

  // Present non-blank name and brief replace.
  let renamed =
    project.apply_update(
      updated,
      ProjectUpdate(name: Some("  Alpha v2 "), brief: Some(" new brief ")),
      300,
    )
  should.equal(renamed.name, "Alpha v2")
  should.equal(renamed.brief, "new brief")
  should.equal(renamed.updated_at, 300)

  project.empty_update(ProjectUpdate(name: None, brief: None))
  |> should.be_true
  project.empty_update(ProjectUpdate(name: Some("x"), brief: None))
  |> should.be_false
}

pub fn format_and_append_brief_semantics_test() {
  let empty_brief =
    Project(
      slug: "alpha",
      name: "Alpha",
      brief: "   ",
      archived_at: None,
      created_at: 1,
      updated_at: 1,
    )
  project.format_brief(empty_brief) |> should.equal(None)
  project.append_brief("Base system prompt.", None)
  |> should.equal("Base system prompt.")

  let with_brief =
    Project(
      slug: "alpha",
      name: "Alpha Team",
      brief: "  Coordinate Q4 launch.  ",
      archived_at: None,
      created_at: 1,
      updated_at: 1,
    )
  let section = project.format_brief(with_brief)
  should.equal(
    section,
    Some("## Project: Alpha Team (alpha)\n\nCoordinate Q4 launch."),
  )
  project.append_brief("Base prompt.", section)
  |> should.equal(
    "Base prompt.\n\n## Project: Alpha Team (alpha)\n\nCoordinate Q4 launch.",
  )
  project.append_brief("   ", section)
  |> should.equal("## Project: Alpha Team (alpha)\n\nCoordinate Q4 launch.")
}
