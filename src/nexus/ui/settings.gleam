//// The Settings sub-component: provider and bot management (and, over
//// time, further settings categories) rendered as a full-page view
//// inside the chat component's shell, laid out as a left-hand tab rail
//// beside the active category's section. `nexus/ui` swaps its main
//// area for this view when the header's Settings button opens it, and
//// lifts the sub-component into the parent app with
//// `element.map`/`effect.map`.
////
//// The split is deliberately one-way:
////
//// - the parent owns the masked provider list (it feeds the create
////   panel's picker and the thread-row subtitles) and passes it into
////   `view`;
//// - this module owns the editor states (add form, inline edit,
////   two-step delete confirmation, per-row connection test) and the
////   CRUD effects against the provider registry;
//// - results the parent must act on travel back as `Signal`s: every
////   mutation asks for a list reload, bot deletion scrubs the thread
////   registry mirror, and `OpFailed` surfaces inside a visible alert banner
////   in `SettingsView` (never hidden inside the chat `#log`).
////
//// Like the rest of the UI, everything rendered here is a Lustre text
//// node — provider names, base URLs, model aliases, and failure reasons
//// are all hostile text; there is no `innerHTML` anywhere.

import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import lustre/attribute as attr
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html
import lustre/element/keyed
import lustre/event
import lustre/server_component
import nexus/auth
import nexus/bot.{type Bot}
import nexus/bot_registry
import nexus/llm/openai
import nexus/llm/provider.{type Provider}
import nexus/llm/provider_registry
import nexus/project.{
  type Project, type ProjectParams, type ProjectUpdate, ProjectParams,
  ProjectUpdate,
}
import nexus/project_registry
import nexus/skill.{
  type SkillFileInput, type SkillFileView, type SkillParams, type SkillUpdate,
  type SkillView, SkillFileInput, SkillParams, SkillUpdate,
}
import nexus/skill_registry
import nexus/store
import nexus/support/rescue
import nexus/support/timing
import nexus/thread/utility
import nexus/tools/mcp_registry.{
  type AddParams, type HttpAuthMode, type McpServerInfo, type TransportKind,
  type UpdateParams, AddHttp, AddParams, AddStdio, HttpInfo, HttpTransport,
  OAuth, OAuthConfigAdd, OAuthConfigUpdate, OAuthInfo, StaticHeaders, StdioInfo,
  StdioTransport, UpdateHttp, UpdateParams, UpdateStdio,
}
import nexus/tools/plugin_registry.{
  type ConfigureParams, type PluginInfo, ConfigureParams,
}
import nexus/tools/tool_provider.{
  type ConfigField, BoolField, IntField, SecretField, StringField, UrlField,
}
import nexus/ui/settings_schedules

/// Which settings category the page's tab rail shows. Bots comes first
/// and is the default: once providers are configured, users spend most
/// of their settings time creating and editing bots. The parent's
/// first-run auto-open (empty provider list on a fresh database) routes
/// explicitly to `ProvidersTab` via `select_tab`.
pub type SettingsTab {
  BotsTab
  ProjectsTab
  SkillsTab
  SchedulesTab
  ProvidersTab
  PluginsTab
  McpTab
  UsersTab
  AccountTab
}

/// Parse a `?settings=<tab>` query parameter value into a `SettingsTab`.
pub fn parse_tab(raw: String) -> Option(SettingsTab) {
  case string.lowercase(string.trim(raw)) {
    "bots" -> Some(BotsTab)
    "projects" -> Some(ProjectsTab)
    "skills" -> Some(SkillsTab)
    "schedules" -> Some(SchedulesTab)
    "providers" -> Some(ProvidersTab)
    "plugins" -> Some(PluginsTab)
    "mcp" -> Some(McpTab)
    "users" -> Some(UsersTab)
    "account" -> Some(AccountTab)
    _ -> None
  }
}

/// The load lifecycle of one of the parent-owned lists (providers /
/// bots) on this connection (`F11`, re-critique R1): `Loading` — no load
/// has concluded yet, an empty list is not known to be empty; `Loaded`
/// — the last load concluded with a list, so an empty one is TRULY
/// empty; `LoadFailed` — the last load concluded with a failure, so an
/// empty list is an UNVERIFIED empty and the section renders its
/// failed-settled state (with Retry) instead of the false-empty copy;
/// `Retrying` — a load concluded before and a user-asked retry is in
/// flight. The sections read `Loading` and `Retrying` identically
/// ("loading…"), but the shell's FIRST-load rules (the auto-open rule
/// and the enabled-to-none note) match `Loading` ALONE: a retry must
/// never re-fire them (the never-per-refresh note contract and the
/// guided first-run open — an OCR review finding on R1).
pub type LoadSeen {
  Loading
  Retrying
  Loaded
  LoadFailed
}

/// The list-load failure prefixes (R1 review): the ONE definition of
/// what a load failure is. The banner's Retry match (`load_retry_for`),
/// the shell's construction of the failure text, its surface cleanup
/// (`clear_surface_error`), and the chat alert dedup (`replace_alert`)
/// all reuse these — a drifted literal in any one of them would silently
/// drop the Retry, strand the banner after a retry, or mislabel the
/// chat-side dedup, with no compiler error to catch it.
pub const load_providers_error_prefix = "could not load providers:"

pub const load_bots_error_prefix = "could not load bots:"

pub const load_projects_error_prefix = "could not load projects:"

pub const load_skills_error_prefix = "could not load skills:"

pub const load_plugins_error_prefix = "could not load plugins:"

pub const load_mcp_error_prefix = "could not load MCP servers:"

pub const load_accounts_error_prefix = "could not load users:"

pub const load_api_keys_error_prefix = "could not load API keys:"

/// Which section tab is active inside the Add/Edit Bot `<dialog open>`.
/// Inactive panels stay mounted inside the `<form>` under `attr.hidden`
/// so Lustre's form-submit decoder receives every tab's values in one
/// submission, and future tabs (`Skills`, `MCP`, `Plugins`, ...) drop in
/// cleanly without changing submission semantics.
pub type BotDialogTab {
  BotGeneralTab
  BotToolsTab
  BotSkillsTab
  BotWorkspaceTab
}

/// On-demand connection-test state for the row Test control: idle,
/// fetching, or the settled result (model aliases / fixed failure text)
/// for one provider id. Kept per-settings-view, not per row — only the
/// most recent test renders, under its own row.
pub type ModelsState {
  ModelsIdle
  ModelsLoading(id: String)
  ModelsOk(id: String, aliases: List(String))
  ModelsFailed(id: String, reason: String)
}

/// Live model aliases for one provider, fetched on demand for the bot
/// forms' model combobox: loading, the settled list, or failed (the
/// form's hint names the fixed failure reason and offers a Retry — Wave 6
/// `F3`; the reason is diagnostics that must be visible where the fetch
/// was needed). Cached per provider id for the connection, so
/// re-selecting a provider never re-fetches a settled list.
pub type AliasState {
  AliasLoading
  AliasOk(models: List(openai.ModelInfo))
  AliasFailed(reason: String)
}

/// The bot forms' tool-picker catalog (issue #121): not yet fetched,
/// fetching, the settled catalog (the pinnable names plus the servers
/// whose live listing failed — their tools are display-omitted), or
/// failed (the form degrades to the free-text field). Cached per
/// connection — the alias-cache rule: the compiled ∪ plugin half is
/// process-static, and a server's liveness is re-read on the next
/// connection's fetch.
pub type ToolCatalogState {
  ToolCatalogIdle
  ToolCatalogLoading
  ToolCatalogOk(catalog: bot_registry.ToolCatalog)
  ToolCatalogFailed
}

/// Which field of an open provider form failed validation.
pub type ProviderField {
  ProviderNameField
  ProviderBaseUrlField
  ProviderApiKeyField
}

/// Which field of an open bot form failed validation.
pub type BotField {
  BotNameField
  BotModelField
  BotContextWindowField
  BotToolsField
  BotSkillsField
  BotWorkspaceModeField
  BotWorkspaceNetField
  BotWorkspaceDomainsField
}

/// Which field of an open skill form failed validation.
pub type SkillField {
  SkillNameField
  SkillDescriptionField
  SkillBodyField
}

/// Which field of an open project form failed validation.
pub type ProjectField {
  ProjectNameField
  ProjectSlugField
}

/// Which field of an open MCP server form failed validation (`F5`).
pub type McpField {
  McpNameField
  McpCommandField
  McpEnvField
  McpUrlField
  McpHeadersField
  McpTimeoutField
  McpOAuthClientIdField
}

/// Which field of the open Add User form failed validation (`F5`, `F11`).
pub type UserAddField {
  UserAddUsernameField
  UserAddRoleField
  UserAddPasswordField
}

/// Which field of the Account password change form failed validation (`F2`).
pub type AccountPwField {
  AccountCurrentPwField
  AccountNewPwField
  AccountConfirmPwField
}

/// Which field of the Account API key creation form failed validation (`F2`).
pub type ApiKeyField {
  ApiKeyNameField
  ApiKeyRoleField
  ApiKeyExpiryField
}

/// An in-flight Settings CRUD mutation (`F5`): guards against double-submits,
/// disables active triggers with `aria-busy="true"`, and renders `"Saving…"` /
/// `"Deleting…"` until the registry reply settles.
pub type PendingOp {
  AddingProvider
  EditingProvider(id: String)
  TogglingProvider(id: String)
  DeletingProvider(id: String)
  AddingBot
  EditingBot(id: String)
  TogglingBotInbound(id: String)
  DuplicatingBot(id: String)
  DeletingBot(id: String)
  AddingProject
  EditingProject(slug: String)
  ArchivingProject(slug: String)
  RestoringProject(slug: String)
  DeletingProject(slug: String)
  AddingSkill
  EditingSkill(id: String)
  DeletingSkill(id: String)
  SavingSkillFile(skill_id: String, path: String)
  DeletingSkillFile(skill_id: String, path: String)
  ConfiguringPlugin(name: String)
  TogglingPlugin(name: String)
  AddingMcp
  EditingMcp(name: String)
  TogglingMcp(name: String)
  DeletingMcp(name: String)
  DisconnectingMcpOAuth(name: String)
  ChangingAccountPassword
  SigningOutOtherSessions
  AddingUser
  ResettingUserPassword(id: String)
  DisablingUser(id: String)
  DeletingUser(id: String)
  RevokingApiKey(id: String, origin: SettingsTab)
  UpdatingUserRole(id: String)
}

/// What a confirmed discard (`F1`) does: re-close the dialog that armed
/// the inline confirm, or complete the rail tab switch that armed it.
/// The stored Msg is a close toggle — its payloads are ignored on the
/// close path, so a stale re-dispatch cannot misfire an open.
pub type DiscardIntent {
  DiscardClose(msg: Msg)
  DiscardSwitchTab(tab: SettingsTab)
  DiscardExitSettings
}

/// Reference counts for one provider's delete confirm (`F5`): checking,
/// the settled (threads, bots) COUNTs, or the ask failed — the confirm
/// falls back to the guarded delete whose 409 refusal is the backstop.
pub type ProviderRefs {
  RefsLoading
  RefsLoaded(threads: Int, bots: Int)
  RefsFailed
}

pub type State {
  State(
    /// The add-provider form is open (at most one form section-wide).
    open: Bool,
    /// The provider row whose inline editor is open.
    edit: Option(String),
    /// The provider row whose two-step delete confirmation is armed.
    confirm: Option(String),
    /// Reference counts for the armed provider delete confirm (`F5`):
    /// fetched when the confirm arms, keyed by `confirm_refs_for` so a
    /// stale reply never paints a newer confirm. While a provider is
    /// referenced the confirm withholds the delete — "Disable instead"
    /// becomes the primary — because both pinning FKs are RESTRICT and
    /// the 409 would be deterministic.
    confirm_refs: ProviderRefs,
    confirm_refs_for: Option(String),
    /// Generation of the current reference ask (`F5`): bumped on every
    /// arm so a late reply from an earlier confirmation of the SAME
    /// provider (arm → Keep → re-arm) can never settle the newer
    /// confirm with stale counts (cubic PR review).
    confirm_refs_gen: Int,
    /// Anything typed or changed inside the currently open dialog (`F1`):
    /// every input/change bumps it; closing, saving, or standing the
    /// forms down clears it. A close attempt while dirty arms the
    /// inline discard confirm instead of discarding silently.
    dialog_dirty: Bool,
    /// The armed one-step discard confirm (`F1`): the close attempt's
    /// intent, replayed on "Discard" (or a second Esc/✕/backdrop). None
    /// means no confirm is showing.
    discard_pending: Option(DiscardIntent),
    /// The latest on-demand connection test, keyed by provider id (`F14`):
    /// independent rows test in parallel, each keeping its own status
    /// under its row, so a second Test no longer clobbers the first's
    /// display (the old single slot rendered only the most recent).
    models: Dict(String, ModelsState),
    /// Draft base URL shown in the open provider dialog's footer summary
    /// (`F7`), seeded on open (stored value on Edit, blank on Add) and
    /// live-tracked while typing. Display-only — the submit still reads
    /// the uncontrolled input, exactly like the bot dialogs' drafts.
    provider_url_draft: String,
    /// Whether the open provider dialog's key field currently holds
    /// text (`F7`): only the PRESENCE rides up — the key text is
    /// dropped here, never stored (the submit path is the only place
    /// plaintext exists). The field starts blank by construction, so
    /// this seeds False on every open.
    provider_key_field_has_text: Bool,
    /// The OPEN dialog row's stored-key fact (`F7`): seeded from
    /// `has_key` on Edit (False on Add — a new provider has no stored
    /// key). A blank replacement field KEEPS the stored key, so the
    /// footer summary says "key set" while either the field holds text
    /// OR a stored key remains — never a false "keyless".
    provider_key_stored: Bool,
    /// The latest provider-mutation failure, rendered in the settings
    /// page — the user is standing here when a mutation fails, so the
    /// reason must be visible without switching views.
    last_error: Option(String),
    /// Which field on the open provider form caused `last_error`, if
    /// any — rendered as `aria-invalid="true"` + inline error text under
    /// that field so the user sees what to fix without losing inputs.
    provider_invalid_field: Option(ProviderField),
    /// Key generation for `#add-provider-form`'s uncontrolled inputs:
    /// bumped on `Created`, dialog cancel/close, or tab switch so the next
    /// open starts blank while failed submits preserve what the user typed.
    add_provider_form_gen: Int,
    /// Key generation for provider edit dialog uncontrolled inputs (name,
    /// base URL, replacement API key): bumped on cancel/close/save/tab-switch
    /// so Cancel guarantees a clean DOM reset (`F2`).
    edit_provider_gen: Int,
    // ---- Bots (bots plan P1) ----
    /// The add-bot form is open (at most one form section-wide).
    bots_open: Bool,
    /// The bot row whose inline editor is open.
    bot_edit: Option(String),
    /// The bot row whose two-step delete confirmation is armed.
    bot_confirm: Option(String),
    /// The latest bot-mutation failure, rendered beside the Bots section
    /// (same rule as `last_error`).
    bot_last_error: Option(String),
    /// Which field on the open bot form caused `bot_last_error`, if any.
    bot_invalid_field: Option(BotField),
    /// Key generation for `#add-bot-form`'s uncontrolled inputs: bumped
    /// on `BotCreated`, dialog cancel/close, or tab switch while failed
    /// submits preserve typed inputs.
    add_bot_form_gen: Int,
    /// Key generation for bot edit dialog uncontrolled inputs across all
    /// tabs: bumped on cancel/close/save/tab-switch so Cancel guarantees
    /// a clean DOM reset (`F2`).
    edit_bot_gen: Int,
    /// Currently in-flight Settings CRUD mutation (`F5`), if any.
    pending_op: Option(PendingOp),
    /// Generation of the current `pending_op` arm: bumped on every arm so a
    /// late `PendingOpTimedOut` watchdog from an earlier op never clears a
    /// later mutation.
    pending_op_gen: Int,
    /// Polite confirmation notice for the latest successful CRUD mutation
    /// (`F5`), rendered in `#settings-status` (`role="status"`).
    status_notice: Option(String),
    /// The provider whose live model list the OPEN bot form's model
    /// combobox is scoped to (the add form and the single inline editor
    /// are mutually exclusive, so one slot serves whichever is open).
    bot_alias_provider: Option(String),
    /// Per-provider cache of live model lists fetched for the bot
    /// forms' combobox (see `AliasState`).
    bot_aliases: Dict(String, AliasState),
    /// Current model alias text in the mounted add-bot form. Kept across
    /// hide/tab switches because the form stays mounted under `hidden` and
    /// preserves its typed input value.
    bot_add_model_draft: String,
    /// Per-bot model alias text for mounted inline edit forms once edited
    /// (keyed by bot id; absent falls back to `bot.model`). Kept across
    /// hide/tab switches so the context-window hint stays in sync with the
    /// mounted input.
    bot_edit_model_drafts: Dict(String, String),
    /// The tool picker (issue #121): the pinnable catalog, fetched on
    /// the first bot-form open (add or edit — they are mutually
    /// exclusive, so one slot serves whichever is open), the currently
    /// ticked names, and the Custom switch. OFF the picker is folded:
    /// the bot saves as the DEFAULT set (every built-in tool that
    /// works in this deployment, including ones added later). ON the
    /// checkboxes
    /// unfold; an EMPTY selection saves as chat-only — the switch is
    /// what disambiguates empty from default, retiring the old
    /// chat-only checkbox. Seeded from the edited bot's stored toolset
    /// (`Some` = ON, ticks = names; `None` = OFF).
    bot_tools: ToolCatalogState,
    bot_tools_picked: List(String),
    bot_tools_custom: Bool,
    /// Enabled MCP server names in the currently open Bot Add/Edit dialog.
    bot_mcp_picked: List(String),
    /// Skill selection mode in the currently open Bot Add/Edit dialog.
    bot_skill_mode: bot.SkillMode,
    /// Selected canonical skill IDs in the currently open Bot Add/Edit dialog.
    bot_skills_picked: List(String),
    /// Client-side filter query for the open bot dialog's tool picker
    /// (wave7-recritique R4): hides non-matching checkboxes without
    /// altering `bot_tools_picked` or bumping `dialog_dirty`. `gen`
    /// rotates on programmatic clear / dialog close so the uncontrolled
    /// input resets cleanly (the chat `.filter-box` pattern).
    bot_tools_filter: String,
    bot_tools_filter_gen: Int,
    /// Armed when the user flips Custom tools OFF → ON with no ticks while
    /// the tool catalog is still loading (`F3`): once `BotToolsLoaded` lands,
    /// seeds `bot_tools_picked` with the deployment defaults unless the user
    /// already picked tools or closed the dialog.
    bot_tools_seed_defaults: Bool,
    /// One-click context-window override applied via the `"Use X"` hint
    /// button (`F20`) in the currently open Bot dialog, plus its dedicated
    /// input key generation so repeated clicks re-fill the uncontrolled
    /// `<input type="number">` without disturbing sibling fields.
    bot_cw_draft: Option(String),
    bot_cw_gen: Int,
    /// Armed while a newly opened bot inline editor is waiting for its
    /// post-open `BotsLoaded` refresh to reconcile `bot_tools_picked`,
    /// `bot_tools_custom`, and `bot_alias_provider` against the latest
    /// stored bot row. Cleared by `sync_edited_bot`, by any user edit to
    /// those controls, or when the editor closes.
    bot_edit_sync_pending: Bool,
    /// Which section tab is active inside the open Bot Add/Edit dialog.
    bot_dialog_tab: BotDialogTab,
    /// Draft workspace mode selected in the currently open Bot dialog
    /// (drives the dialog footer summary; `None` falls back to the stored
    /// bot's mode or `WorkspaceThread` on Add).
    bot_workspace_mode_draft: Option(bot.WorkspaceMode),
    /// Draft workspace network tier selected in the currently open Bot
    /// dialog (controls conditional visibility of `Allowed domains` and
    /// the `Host` warning notice, plus the footer summary; `None` falls
    /// back to the stored bot's tier or `NetNone` on Add).
    bot_workspace_net_draft: Option(bot.WorkspaceNet),
    /// Which tab the page's left rail shows. Both sections stay in the
    /// DOM (the inactive one `hidden`, like the forms) so uncontrolled
    /// form state survives tab switches; this only picks the visible one.
    tab: SettingsTab,
    // ---- Plugins (docs/plans/completed/plugin-config.md, Phase 3) ----
    /// Which compiled-in plugin's `<dialog open>` config editor is open.
    plugin_edit: Option(String),
    /// Draft enabled state for the open plugin config editor's switch (`F13`),
    /// keeping the sticky footer summary in sync when flipped before saving
    /// (`None` falls back to `p.enabled`).
    plugin_edit_enabled_draft: Option(Bool),
    /// Latest plugin mutation error (shown inline inside an open plugin
    /// dialog, or in `#settings-alert` when no plugin dialog is open).
    plugin_last_error: Option(String),
    /// Key generation for the plugin config dialog's uncontrolled inputs:
    /// bumped on close/save/tab-switch so Cancel guarantees a clean reset.
    edit_plugin_gen: Int,
    // ---- MCP servers (docs/plans/completed/plugin-config.md, Phase 4) ----
    /// Whether the Add MCP server `<dialog open>` form is open.
    mcp_open: Bool,
    /// Which MCP server's Edit `<dialog open>` editor is open.
    mcp_edit: Option(String),
    /// Which MCP server's two-step delete confirmation is armed.
    mcp_confirm: Option(String),
    /// Latest MCP server mutation error.
    mcp_last_error: Option(String),
    /// Which field on the open MCP server form caused `mcp_last_error`, if any (`F5`).
    mcp_invalid_field: Option(McpField),
    /// Key generations for Add / Edit MCP server dialogs' uncontrolled inputs.
    add_mcp_form_gen: Int,
    edit_mcp_gen: Int,
    /// Selected transport in the Add MCP server dialog.
    mcp_add_transport: TransportKind,
    /// Selected HTTP auth mode in the Add MCP server dialog.
    mcp_add_auth_mode: HttpAuthMode,
    /// Selected transport override in the Edit MCP server dialog (`None` uses
    /// the stored server's transport).
    mcp_edit_transport: Option(TransportKind),
    /// Selected HTTP auth mode override in the Edit MCP server dialog (`None`
    /// uses the stored server's auth mode).
    mcp_edit_auth_mode: Option(HttpAuthMode),
    /// Stored transport captured when the Edit MCP server dialog opened, kept
    /// fixed for `expected_transport` even if `McpLoaded` refreshes the row
    /// while the editor is open.
    mcp_edit_stored_transport: Option(TransportKind),
    /// Which MCP server's two-step OAuth disconnect confirmation is armed.
    mcp_oauth_confirm_disconnect: Option(String),
    // ---- Account & Users (docs/plans/completed/auth.md, Phase 1c) ----
    /// Latest self-service password change error on the Account tab.
    account_pw_error: Option(String),
    /// Key generation for the Account password change form's uncontrolled inputs.
    account_pw_form_gen: Int,
    /// Whether the two-step "Sign out other sessions" confirmation is armed.
    account_confirm_sign_out_others: Bool,
    /// Whether the admin Add User form is open on the Users tab.
    user_add_open: Bool,
    /// Key generation for the Add User form's uncontrolled inputs.
    user_add_form_gen: Int,
    /// Which user's inline password-reset form is open on the Users tab.
    user_reset_pw_for: Option(String),
    /// Key generation for the inline password-reset form's uncontrolled input.
    user_reset_pw_gen: Int,
    /// Which user's two-step disable confirmation is armed.
    user_confirm_disable: Option(String),
    /// Which user's two-step delete confirmation is armed.
    user_confirm_delete: Option(String),
    /// Which user's two-step role-change confirmation is armed (`F5`).
    user_confirm_role: Option(#(String, auth.Role)),
    /// Key generation for Users role `<select>` elements so cancelling a role
    /// change snaps the uncontrolled `<select>` back to the stored role (`F5`).
    user_role_select_gen: Int,
    /// Latest Users management error (e.g. duplicate username or last-active-admin).
    user_last_error: Option(String),
    /// Which field on the open Add User form caused `user_last_error`, if any (`F5`).
    user_add_invalid_field: Option(UserAddField),
    // ---- Scoped API keys (docs/plans/completed/auth.md, Phase 2) ----
    /// Key generation for the Account create-API-key form's uncontrolled inputs.
    api_key_form_gen: Int,
    /// True while an API key creation request is in flight (prevents double-submit).
    api_key_creating: Bool,
    /// Latest Account API key creation/revocation error.
    api_key_error: Option(String),
    /// True when `api_key_error` belongs to `#api-key-create-form` and renders
    /// inline (suppressing duplicate `#settings-alert`); False for revoke errors
    /// or static-token sessions where `#settings-alert` owns the message (`F2`).
    api_key_error_in_form: Bool,
    /// Copy-once newly minted API key `#(name, plaintext_token)` banner.
    /// Cleared on dismiss or when leaving Settings.
    api_key_minted: Option(#(String, String)),
    /// Which API key's two-step revoke confirmation is armed (Account or Users tab).
    api_key_confirm_revoke: Option(String),
    // ---- Projects (docs/plans/completed/projects.md, Phase 4) ----
    /// Whether the Add Project inline editor is open.
    projects_open: Bool,
    /// Which project's inline edit editor is open (by immutable `slug`).
    project_edit: Option(String),
    /// Which project's two-step delete confirmation is armed (by `slug`).
    project_confirm: Option(String),
    /// Latest Projects CRUD error.
    project_last_error: Option(String),
    /// Which field of an open project form caused `project_last_error`.
    project_invalid_field: Option(ProjectField),
    /// Key generation for Add Project's uncontrolled inputs.
    add_project_form_gen: Int,
    /// Key generation for Edit Project's uncontrolled inputs.
    edit_project_gen: Int,
    /// Auto-suggested or user-typed slug draft in the Add Project form.
    project_add_slug_draft: String,
    /// True once the user edits the slug field manually (stops name-driven auto-suggest).
    project_add_slug_touched: Bool,
    // ---- Skills (`docs/plans/skills.md`, Phase 1 & 2) ----
    skills_open: Bool,
    skill_edit: Option(String),
    skill_confirm: Option(String),
    skill_last_error: Option(String),
    skill_invalid_field: Option(SkillField),
    add_skill_form_gen: Int,
    edit_skill_gen: Int,
    skill_files: List(SkillFileView),
    skill_files_loading: Bool,
    skill_file_editor_open: Bool,
    skill_file_edit_existing: Bool,
    skill_file_path_draft: String,
    skill_file_content_draft: String,
    skill_file_executable_draft: Bool,
    skill_file_error: Option(String),
    skill_file_confirm: Option(String),
    // ---- Schedules (`docs/plans/scheduled-tasks.md`, Phase 3) ----
    schedules: settings_schedules.State,
  )
}

pub type Msg {
  /// A decoded event that carries nothing actionable (the submit
  /// decoders' fallback arm).
  Ignored
  /// A tab in the page's left rail was clicked: the section switches,
  /// and every open form/editor/confirm stands down (see `update`) —
  /// unless the open dialog holds uncommitted input, in which case the
  /// switch arms the inline discard confirm first (`F1`).
  TabSelected(SettingsTab)
  /// Retry one of the parent-owned list loads from the Settings surface
  /// (re-critique R1): the `#settings-alert` banner's Retry (rendered
  /// for load failures only) and the sections' failed-settled states
  /// dispatch these. The SHELL owns the reload effects and the seen
  /// flags, so `update` never sees them — the lifted `Settings(msg)` arm
  /// in `nexus/ui` intercepts them before delegation.
  LoadRetryProviders
  LoadRetryBots
  LoadRetryPlugins
  LoadRetryMcp
  LoadRetryAccounts
  LoadRetryApiKeys
  /// The add-provider form toggled.
  AddToggled
  /// The footer Cancel of an open dialog: closes unconditionally
  /// (`F1`) — a deliberate click, unlike the ✕/backdrop/Esc close
  /// attempts the discard confirm guards.
  AddCancelled
  EditCancelled(id: String)
  /// Any text-like input in an open dialog reported an edit (`F1`):
  /// bumps `dialog_dirty`. The value stays uncontrolled and is read
  /// once at submit; only the fact of an edit rides the wire.
  DialogTouched
  /// The discard confirm's buttons (`F1`): "Discard" replays the armed
  /// intent (closing the dialog or completing the tab switch), "Keep
  /// editing" disarms and keeps the dialog open.
  DiscardConfirmed
  DiscardCancelled
  /// The add-provider form submitted (blank key = keyless).
  Submitted(name: String, base_url: String, api_key: String)
  EditToggled(
    id: String,
    /// The row's stored base URL and key presence, carried like
    /// `BotEditToggled`'s payloads so the opened dialog's footer summary
    /// (`F7`) can seed its display drafts — `update` holds registry
    /// subjects, not provider values.
    base_url: String,
    has_key: Bool,
  )
  /// The edit form submitted: blank REQUIRED fields (name, base URL)
  /// are refused locally (re-critique Q1) — the editor stays open with
  /// the field's fixed error. The PASSWORD field is the exception: a
  /// blank key keeps the stored envelope (write-only field, §12).
  EditSubmitted(id: String, name: String, base_url: String, api_key: String)
  /// Enable/disable flipped from a row control.
  EnabledToggled(id: String, enabled: Bool)
  DeleteRequested(id: String)
  DeleteCancelled
  DeleteConfirmed(id: String, name: String)
  /// Row control: call the registry's live model list for this provider
  /// and render ok (+ aliases) or the fixed failure reason. Rows test
  /// independently and in parallel (`F14`) — the reply is keyed by id.
  TestRequested(id: String)
  /// The open provider dialog's base URL input changed (`F7`): stores
  /// the display draft and bumps the dirty guard; the submit still
  /// reads the uncontrolled field.
  ProviderUrlTouched(value: String)
  /// The open provider dialog's key input changed (`F7`): only the
  /// text's presence is stored for the footer summary — the value is
  /// dropped, never kept in state.
  ProviderKeyTouched(value: String)
  // ---- Registry replies (dispatched by this module's effects) ----
  /// A provider was created (the parent reloads the provider list).
  Created(provider: Provider)
  /// An inline provider edit landed for `id` (closes `edit` only if it
  /// still targets `id`, and asks the parent to reload the list).
  ProviderEdited(id: String, name: String)
  /// An enable/disable/delete landed (the parent reloads the list; does
  /// not disturb an unrelated open inline editor).
  Mutated(name: String)
  /// Any provider mutation failed; `reason` is the registry's fixed
  /// text (e.g. the delete 409 guard) and `field` identifies the
  /// offending form input when the failure is a field validation error.
  MutateFailed(reason: String, field: Option(ProviderField))
  ModelsLoaded(id: String, aliases: List(String))
  TestFailed(id: String, reason: String)
  // ---- Bots (bots plan P1) ----
  /// The add-bot form toggled. Opening carries the provider select's
  /// default (the first provider) so the model combobox can scope to
  /// it; closing ignores it.
  BotAddToggled(provider: Option(String))
  /// The add-bot dialog's footer Cancel: unconditional close (`F1`).
  BotAddCancelled
  /// The bot edit dialog's footer Cancel: unconditional close (`F1`).
  BotEditCancelled(id: String)
  /// The add-bot form's provider select changed: the model combobox
  /// re-scopes to the new provider's live model list.
  BotAddProviderPicked(provider_id: String)
  /// The edit form's provider select changed (same rule; the bot id
  /// rides so the pick is unambiguous per row).
  BotEditProviderPicked(bot_id: String, provider_id: String)
  /// The open bot form's model input changed (typing or combobox pick):
  /// updates the form's model draft so the provider context-length helper
  /// text tracks the chosen model.
  BotModelChanged(model: String)
  /// One-click `"Use X"` button beside the provider-reported context-window
  /// hint (`F20`): populates the open bot dialog's context window input.
  BotContextWindowApplied(tokens: Int)
  /// Switched the active tab inside the Add/Edit Bot dialog.
  BotDialogTabSelected(BotDialogTab)
  /// Changed the Workspace mode select in the open Bot dialog.
  BotWorkspaceModePicked(bot.WorkspaceMode)
  /// Changed the Workspace network select in the open Bot dialog.
  BotWorkspaceNetPicked(bot.WorkspaceNet)
  /// The add-bot form submitted. `system_prompt` blank = the global
  /// default (resolved when a thread is created from the bot).
  /// `tools` is the raw free-text field (only rendered in the degraded
  /// picker mode); the toolset itself follows the Custom switch
  /// (parsing happens in the effect). `context_window` is the raw
  /// numeric input string (blank = unconfigured / server default).
  BotSubmitted(
    name: String,
    description: String,
    provider_id: String,
    model: String,
    system_prompt: String,
    tools: String,
    context_window: String,
    workspace_mode: String,
    workspace_net: String,
    workspace_domains: String,
  )
  /// Toggling open carries the bot's provider (the select's
  /// preselected value) for the same combobox scoping, its current
  /// model alias (for the provider context-length helper), and its
  /// stored toolset to seed the tool picker's ticks (issue #121);
  /// closing ignores them.
  BotEditToggled(
    id: String,
    provider_id: String,
    model: String,
    tools: Option(List(String)),
    mcp_servers: List(String),
    skill_mode: bot.SkillMode,
    skill_ids: List(String),
  )
  /// The edit form submitted: blank REQUIRED fields (name, model) are
  /// REFUSED locally — the editor stays open with the field's fixed
  /// error, never a silent keep-stored PATCH (re-critique Q1). A blank
  /// system prompt CLEARS back to the default (a real change — the two
  /// field classes in `bot.BotUpdate`). The tools field rides only for
  /// the degraded picker mode; the toolset always replaces, following
  /// the Custom switch — untouched resubmits the stored state verbatim
  /// (bots plan P2). A blank `context_window` clears back to the
  /// server default.
  BotEditSubmitted(
    id: String,
    name: String,
    description: String,
    provider_id: String,
    model: String,
    system_prompt: String,
    tools: String,
    context_window: String,
    workspace_mode: String,
    workspace_net: String,
    workspace_domains: String,
  )
  /// The row's inbound gate toggled (bots plan P3a): `allow` is the NEW
  /// value. A one-field PATCH — nothing else on the row moves.
  BotInboundToggled(id: String, allow: Bool)
  /// Duplicate this bot's config into a new row (the registry mints
  /// the `"<name> copy"` name; no dialog — one click, like the inbound
  /// toggle).
  BotDuplicateRequested(id: String)
  BotDeleteRequested(id: String)
  BotDeleteCancelled
  BotDeleteConfirmed(id: String, name: String)
  // ---- Bot registry replies ----
  /// A bot was created (the parent reloads the bot list).
  BotCreated(bot: Bot)
  /// A bot was DUPLICATED (the clone row rides for the status notice;
  /// the parent reloads the list like any create).
  BotDuplicated(bot: Bot)
  /// An inline bot edit landed for `id` (closes `bot_edit` only if it
  /// still targets `id`, and asks the parent to reload the list).
  BotEdited(id: String, name: String)
  /// A row-level bot mutation (e.g. inbound toggle) landed (the parent
  /// reloads the list; does not disturb an unrelated open inline editor).
  BotMutated(name: String)
  /// A bot DELETED (the parent reloads the bot list AND scrubs the
  /// thread registry's provenance mirror — deletion is the one mutation
  /// whose id the parent needs).
  BotDeletedOk(id: String, name: String)
  /// Any bot mutation failed; `reason` is the registry's fixed text and
  /// `field` identifies the offending form input when applicable —
  /// surfaced here AND as a chat-log note via `OpFailed`.
  BotMutateFailed(reason: String, field: Option(BotField))
  /// A bot form's live model list landed (dispatched by the combobox
  /// fetch effect).
  BotAliasesLoaded(provider_id: String, models: List(openai.ModelInfo))
  /// The fetch failed; `reason` is the registry's fixed public text —
  /// surfaced in the combobox hint with a Retry action (`F3`).
  BotAliasesFailed(provider_id: String, reason: String)
  /// The combobox hint's Retry action (`F3`): re-fetch the scoped
  /// provider's live model list, bypassing the (failed) cache entry.
  BotAliasesRetry
  /// The provider delete confirm's reference ask (`F5`) settled. The id
  /// and the arm's generation ride so a late reply for a superseded or
  /// re-opened confirm is dropped.
  ProviderRefsLoaded(id: String, gen: Int, threads: Int, bots: Int)
  ProviderRefsFailed(id: String, gen: Int)
  // ---- Tool picker (issue #121) ----
  /// The Custom switch flipped: OFF folds the picker (default set), ON
  /// unfolds the checkboxes (empty selection = chat-only).
  BotToolsCustomToggled
  /// One picker checkbox flipped.
  BotToolToggled(name: String)
  /// One MCP server checkbox flipped on the open Bot Add/Edit dialog.
  BotMcpToggled(name: String)
  BotSkillModePicked(mode: bot.SkillMode)
  BotSkillToggled(id: String)
  /// The picker's Defaults/All/None toggles: Defaults ticks this deployment's
  /// default tools (`F3`), All ticks every catalog name, None clears the
  /// picks — which, saved with the switch ON, is chat-only (no tools at all).
  BotToolsDefaults
  BotToolsAll
  BotToolsNone
  /// The tool picker's filter input changed or was cleared (R4).
  BotToolsFilterChanged(query: String)
  BotToolsFilterCleared
  /// Dismissed the visible Settings alert banner (`#settings-alert`, Wave 6 F13).
  ErrorDismissed
  /// Dismissed the polite Settings confirmation notice (`#settings-status`, Wave 2 F5).
  StatusDismissed
  /// Watchdog settlement for an in-flight `pending_op` whose registry call
  /// never replied (`gen` must match `pending_op_gen` so a stale timer is a
  /// no-op).
  PendingOpTimedOut(gen: Int)
  /// Generation-tagged CRUD effect reply: ignores stale replies from an
  /// earlier timed-out op so they can never clear a newer op's `pending_op`
  /// (while still emitting list-reload signals if a late mutation landed).
  Settled(gen: Int, reply: Msg)
  /// The pinnable tool catalog landed (dispatched by the picker fetch
  /// effect).
  BotToolsLoaded(catalog: bot_registry.ToolCatalog)
  /// The fetch failed: the picker degrades to the free-text field.
  BotToolsFetchFailed
  // ---- Plugins (docs/plans/completed/plugin-config.md, Phase 3) ----
  /// Open or close a plugin's `<dialog open>` configuration editor.
  PluginEditToggled(name: String)
  /// Footer Cancel: unconditional discard of the plugin config dialog (`F1`).
  PluginEditCancelled(name: String)
  /// The open plugin config editor's Enable switch flipped (`F13`): tracks the
  /// draft enabled state for the sticky footer summary and marks dirty.
  PluginEditEnabledToggled(enabled: Bool)
  /// Quick enable/disable toggle on a plugin row.
  PluginEnabledToggled(name: String, enabled: Bool)
  /// Schema-driven configuration form submitted.
  PluginConfigureSubmitted(name: String, params: ConfigureParams)
  /// Settled reply from `plugin_registry.configure`.
  PluginConfigured(name: String, result: Result(PluginInfo, String))
  /// Settled reply from `plugin_registry.set_enabled`.
  PluginToggled(name: String, enabled: Bool, result: Result(PluginInfo, String))
  // ---- MCP servers (docs/plans/completed/plugin-config.md, Phase 4) ----
  /// Open or close the Add MCP server `<dialog open>` form.
  McpAddToggled
  /// Footer Cancel: unconditional discard of the Add MCP server dialog.
  McpAddCancelled
  /// Transport selector changed inside the Add MCP server dialog.
  McpAddTransportChanged(transport: TransportKind)
  /// HTTP auth mode selector changed inside the Add MCP server dialog.
  McpAddAuthModeChanged(auth_mode: HttpAuthMode)
  /// Open or close an MCP server's Edit `<dialog open>` form, capturing its
  /// current stored transport for `expected_transport` concurrency checking.
  McpEditToggled(name: String, stored_transport: TransportKind)
  /// Footer Cancel: unconditional discard of the Edit MCP server dialog.
  McpEditCancelled(name: String)
  /// Transport selector changed inside the Edit MCP server dialog.
  McpEditTransportChanged(transport: TransportKind)
  /// HTTP auth mode selector changed inside the Edit MCP server dialog.
  McpEditAuthModeChanged(auth_mode: HttpAuthMode)
  /// Arm or disarm two-step OAuth disconnect confirmation for an MCP server.
  McpOAuthDisconnectArmed(name: String)
  McpOAuthDisconnectCancelled
  /// Disconnect stored OAuth tokens for an HTTP OAuth MCP server.
  McpOAuthDisconnectRequested(name: String)
  /// Settled reply from `mcp_registry.disconnect_oauth`.
  McpOAuthDisconnected(name: String, result: Result(McpServerInfo, String))
  /// Arm or disarm two-step delete confirmation for an MCP server.
  McpDeleteArmed(name: String)
  McpDeleteCancelled
  /// Confirm deletion of an MCP server.
  McpDeleteConfirmed(name: String)
  /// Quick enable/disable toggle on an MCP server row.
  McpEnabledToggled(name: String, enabled: Bool)
  /// Add MCP server form submitted (already parsed or carrying a parse error).
  McpAddSubmitted(result: Result(AddParams, String))
  /// Edit MCP server form submitted (already parsed or carrying a parse error).
  McpEditSubmitted(name: String, result: Result(UpdateParams, String))
  /// Settled reply from `mcp_registry.add_server`.
  McpAdded(result: Result(McpServerInfo, String))
  /// Settled reply from `mcp_registry.update_server`.
  McpUpdated(name: String, result: Result(McpServerInfo, String))
  /// Settled reply from `mcp_registry.set_enabled`.
  McpToggled(name: String, enabled: Bool, result: Result(McpServerInfo, String))
  /// Settled reply from `mcp_registry.delete_server`.
  McpDeleted(name: String, result: Result(Nil, String))
  // ---- Account & Users (docs/plans/completed/auth.md, Phase 1c) ----
  AccountPasswordSubmitted(current: String, next: String, confirm: String)
  AccountPasswordChanged(result: Result(Nil, String))
  AccountSignOutOthersArmed
  AccountSignOutOthersCancelled
  AccountSignOutOthersClicked
  AccountOtherSessionsCleared(result: Result(Nil, String))
  UserAddToggled
  UserAddCancelled
  UserAddSubmitted(username: String, role_raw: String, password: String)
  UserCreated(username: String, result: Result(Nil, String))
  UserRoleChanged(id: String, role_raw: String)
  UserRoleConfirmed(id: String, role: auth.Role)
  UserRoleCancelled
  UserRoleUpdated(id: String, result: Result(Bool, String))
  UserDisableArmed(id: String)
  UserDisableCancelled
  UserDisableToggled(id: String, disable: Bool)
  UserDisableUpdated(id: String, disabled: Bool, result: Result(Bool, String))
  UserResetPwToggled(id: String)
  UserResetPwCancelled
  UserResetPwSubmitted(id: String, password: String)
  UserPasswordReset(id: String, result: Result(Bool, String))
  UserDeleteArmed(id: String)
  UserDeleteCancelled
  UserDeleteConfirmed(id: String)
  UserDeleted(id: String, result: Result(Bool, String))
  // ---- Scoped API keys (docs/plans/completed/auth.md, Phase 2) ----
  AccountApiKeySubmitted(
    name: String,
    role_raw: String,
    expiry_days_raw: String,
  )
  AccountApiKeyCreated(result: Result(#(String, String), String))
  AccountApiKeyMintedDismissed
  AccountApiKeyRevokeArmed(id: String)
  AccountApiKeyRevokeCancelled
  AccountApiKeyRevokeConfirmed(id: String)
  AccountApiKeyRevoked(id: String, result: Result(Bool, String))
  UserApiKeyRevokeArmed(id: String)
  UserApiKeyRevokeCancelled
  UserApiKeyRevokeConfirmed(id: String)
  UserApiKeyRevoked(id: String, result: Result(Bool, String))
  // ---- Projects (docs/plans/completed/projects.md, Phase 4) ----
  /// Retry loading the project list from the Settings surface.
  LoadRetryProjects
  ProjectAddToggled
  ProjectAddCancelled
  ProjectAddNameTyped(name: String)
  ProjectAddSlugTyped(slug: String)
  ProjectAddSubmitted(name: String, slug: String, brief: String)
  ProjectCreated(result: Result(Project, project_registry.RegistryError))
  ProjectEditToggled(slug: String)
  ProjectEditCancelled
  ProjectEditSubmitted(slug: String, name: String, brief: String)
  ProjectEdited(
    slug: String,
    result: Result(Project, project_registry.RegistryError),
  )
  ProjectArchiveToggled(slug: String, archive: Bool)
  ProjectArchiveUpdated(
    slug: String,
    archive: Bool,
    result: Result(Project, project_registry.RegistryError),
  )
  ProjectDeleteRequested(slug: String)
  ProjectDeleteCancelled
  ProjectDeleteConfirmed(slug: String, name: String)
  ProjectDeletedOk(slug: String, name: String)
  ProjectDeleteFailed(slug: String, error: project_registry.RegistryError)
  // ---- Skills (`docs/plans/skills.md`, Phase 1) ----
  LoadRetrySkills
  SkillAddToggled
  SkillAddCancelled
  SkillAddSubmitted(name: String, description: String, body: String)
  SkillCreated(result: Result(SkillView, skill_registry.RegistryError))
  SkillEditToggled(id: String)
  SkillEditCancelled
  SkillEditSubmitted(
    id: String,
    name: String,
    description: String,
    body: String,
  )
  SkillEdited(
    id: String,
    result: Result(SkillView, skill_registry.RegistryError),
  )
  SkillDeleteRequested(id: String)
  SkillDeleteCancelled
  SkillDeleteConfirmed(id: String, name: String)
  SkillDeletedOk(id: String, name: String)
  SkillDeleteFailed(id: String, error: skill_registry.RegistryError)
  // ---- Skill bundled files (`docs/plans/skills.md`, Phase 2) ----
  SkillFilesLoaded(
    skill_id: String,
    gen: Int,
    result: Result(List(SkillFileView), skill_registry.RegistryError),
  )
  SkillFileNewClicked
  SkillFileEditClicked(path: String)
  SkillFileEditorCancelled
  SkillFilePathChanged(String)
  SkillFileContentChanged(String)
  SkillFileExecutableChanged(Bool)
  SkillFileSaveClicked(skill_id: String)
  SkillFileSaved(
    skill_id: String,
    result: Result(SkillFileView, skill_registry.RegistryError),
  )
  SkillFileDeleteRequested(path: String)
  SkillFileDeleteCancelled
  SkillFileDeleteConfirmed(skill_id: String, path: String)
  SkillFileDeleted(
    skill_id: String,
    path: String,
    result: Result(Nil, skill_registry.RegistryError),
  )
  // ---- Schedules (`docs/plans/scheduled-tasks.md`, Phase 3) ----
  SchedulesMsg(settings_schedules.Msg)
  ScheduleFormCloseRequested
}

/// What the sub-component asks the parent (chat) model to do. Signals
/// are returned synchronously from `update`; the parent folds them into
/// its own model/effects.
pub type Signal {
  /// The masked list must be reloaded (a provider mutation landed).
  ProvidersChanged
  /// The bot list must be reloaded (a bot mutation landed).
  BotsChanged
  /// The project list must be reloaded (a project mutation landed).
  ProjectsChanged
  /// A project was permanently soft-deleted: reload projects AND threads
  /// (affected threads are now archived read-only).
  ProjectDeleted(slug: String)
  /// The skill list must be reloaded (a skill mutation landed).
  SkillsChanged
  /// The plugin list must be reloaded (a plugin mutation landed).
  PluginsChanged
  /// The MCP server list must be reloaded (an MCP server mutation landed).
  McpChanged
  /// The user account list must be reloaded (an admin user mutation landed).
  AccountsChanged
  /// The API key list must be reloaded (a key was minted or revoked).
  ApiKeysChanged
  /// A bot was deleted: besides the list reload (`BotsChanged` also
  /// rides), the parent scrubs the deleted id from the thread registry's
  /// in-memory provenance mirror — the store's rows were already fixed
  /// by the FK's ON DELETE SET NULL inside the delete itself.
  BotRemoved(id: String)
  /// A mutation failed; `reason` is the ready-to-show alert text (the
  /// per-surface prefix included) — the parent stores it for the
  /// SettingsView alert banner (`#settings-alert`, Wave 6 F13) instead of
  /// writing into the hidden chat `#log`.
  OpFailed(String)
  /// The user dismissed the Settings alert banner; clear parent-held
  /// `settings_error`.
  ErrorCleared
  /// The user confirmed discarding unsaved editor changes after clicking
  /// the header's Back-to-chat toggle (`SettingsToggled`).
  ExitSettings
}

pub fn init() -> State {
  init_for(auth.Admin)
}

pub fn init_for(role: auth.Role) -> State {
  State(
    open: False,
    edit: None,
    confirm: None,
    confirm_refs: RefsLoading,
    confirm_refs_for: None,
    confirm_refs_gen: 0,
    dialog_dirty: False,
    discard_pending: None,
    models: dict.new(),
    provider_url_draft: "",
    provider_key_field_has_text: False,
    provider_key_stored: False,
    last_error: None,
    provider_invalid_field: None,
    add_provider_form_gen: 0,
    edit_provider_gen: 0,
    bots_open: False,
    bot_edit: None,
    bot_confirm: None,
    bot_last_error: None,
    bot_invalid_field: None,
    add_bot_form_gen: 0,
    edit_bot_gen: 0,
    pending_op: None,
    pending_op_gen: 0,
    status_notice: None,
    bot_alias_provider: None,
    bot_aliases: dict.new(),
    bot_add_model_draft: "",
    bot_edit_model_drafts: dict.new(),
    bot_tools: ToolCatalogIdle,
    bot_tools_picked: [],
    bot_tools_custom: False,
    bot_mcp_picked: [],
    bot_skill_mode: bot.SkillsSelected,
    bot_skills_picked: [],
    bot_tools_filter: "",
    bot_tools_filter_gen: 0,
    bot_tools_seed_defaults: False,
    bot_cw_draft: None,
    bot_cw_gen: 0,
    bot_edit_sync_pending: False,
    bot_dialog_tab: BotGeneralTab,
    bot_workspace_mode_draft: None,
    bot_workspace_net_draft: None,
    tab: case auth.can_admin(role) {
      True -> BotsTab
      False -> AccountTab
    },
    plugin_edit: None,
    plugin_edit_enabled_draft: None,
    plugin_last_error: None,
    edit_plugin_gen: 0,
    mcp_open: False,
    mcp_edit: None,
    mcp_confirm: None,
    mcp_last_error: None,
    mcp_invalid_field: None,
    add_mcp_form_gen: 0,
    edit_mcp_gen: 0,
    mcp_add_transport: StdioTransport,
    mcp_add_auth_mode: StaticHeaders,
    mcp_edit_transport: None,
    mcp_edit_auth_mode: None,
    mcp_edit_stored_transport: None,
    mcp_oauth_confirm_disconnect: None,
    account_pw_error: None,
    account_pw_form_gen: 0,
    account_confirm_sign_out_others: False,
    user_add_open: False,
    user_add_form_gen: 0,
    user_reset_pw_for: None,
    user_reset_pw_gen: 0,
    user_confirm_disable: None,
    user_confirm_delete: None,
    user_confirm_role: None,
    user_role_select_gen: 0,
    user_last_error: None,
    user_add_invalid_field: None,
    api_key_form_gen: 0,
    api_key_creating: False,
    api_key_error: None,
    api_key_error_in_form: False,
    api_key_minted: None,
    api_key_confirm_revoke: None,
    projects_open: False,
    project_edit: None,
    project_confirm: None,
    project_last_error: None,
    project_invalid_field: None,
    add_project_form_gen: 0,
    edit_project_gen: 0,
    project_add_slug_draft: "",
    project_add_slug_touched: False,
    skills_open: False,
    skill_edit: None,
    skill_confirm: None,
    skill_last_error: None,
    skill_invalid_field: None,
    add_skill_form_gen: 0,
    edit_skill_gen: 0,
    skill_files: [],
    skill_files_loading: False,
    skill_file_editor_open: False,
    skill_file_edit_existing: False,
    skill_file_path_draft: "",
    skill_file_content_draft: "",
    skill_file_executable_draft: False,
    skill_file_error: None,
    skill_file_confirm: None,
    schedules: settings_schedules.initial(),
  )
}

/// Clear any transient polite status notice and copy-once API key banner
/// (e.g. when leaving SettingsView).
pub fn clear_status(state: State) -> State {
  State(
    ..state,
    status_notice: None,
    api_key_minted: None,
    api_key_confirm_revoke: None,
    projects_open: False,
    project_edit: None,
    project_confirm: None,
    project_last_error: None,
    project_invalid_field: None,
    add_project_form_gen: 0,
    edit_project_gen: 0,
    project_add_slug_draft: "",
    project_add_slug_touched: False,
    skills_open: False,
    skill_edit: None,
    skill_confirm: None,
    skill_last_error: None,
    skill_invalid_field: None,
    add_skill_form_gen: 0,
    edit_skill_gen: 0,
    skill_files: [],
    skill_files_loading: False,
    skill_file_editor_open: False,
    skill_file_edit_existing: False,
    skill_file_path_draft: "",
    skill_file_content_draft: "",
    skill_file_executable_draft: False,
    skill_file_error: None,
    skill_file_confirm: None,
    schedules: settings_schedules.State(
      ..state.schedules,
      status: None,
      error: None,
      form: None,
      confirm_delete: None,
    ),
  )
}

fn bump_if(gen: Int, cond: Bool) -> Int {
  case cond {
    True -> gen + 1
    False -> gen
  }
}

fn drop_edit_draft(
  drafts: Dict(String, String),
  closing_id: Option(String),
) -> Dict(String, String) {
  case closing_id {
    Some(id) -> dict.delete(drafts, id)
    None -> drafts
  }
}

/// Is a reference reply (`F5`) for the confirm that is still armed?
/// Both the provider id AND the arm's generation must match: a reply
/// from an earlier confirmation of the same provider (arm → Keep →
/// re-arm) is stale by definition.
fn refs_reply_live(state: State, id: String, gen: Int) -> Bool {
  state.confirm == Some(id)
  && state.confirm_refs_for == Some(id)
  && state.confirm_refs_gen == gen
}

/// Close an armed provider delete confirm and retire its reference ask
/// (`F5`). `closing_id` must be the id the confirm was armed with (the
/// caller reads it from state), so a None pass-through clears nothing —
/// guards that didn't arm a confirm keep untouched state.
fn reset_confirm_refs(state: State, closing_id: Option(String)) -> State {
  case closing_id {
    None -> state
    Some(_) ->
      State(
        ..state,
        confirm: None,
        confirm_refs: RefsLoading,
        confirm_refs_for: None,
      )
  }
}

/// Stand down every open Settings form, editor, and delete confirmation,
/// rotating generation keys for any open dialog and clearing stale drafts,
/// dialog tabs, workspace drafts, errors, and status notices (`F2`). Shared by
/// `select_tab` and every dialog/confirm opener so cancel/close/tab-switch
/// semantics never diverge.
fn stand_down_forms(state: State) -> State {
  State(
    ..state,
    open: False,
    edit: None,
    confirm: None,
    // The discard guard (`F1`) and the delete confirm's reference ask
    // (`F5`) are dialog-confirm transient state — they stand down with
    // everything else. `DeleteRequested` re-arms both after this call.
    confirm_refs: RefsLoading,
    confirm_refs_for: None,
    dialog_dirty: False,
    discard_pending: None,
    last_error: None,
    provider_invalid_field: None,
    add_provider_form_gen: bump_if(state.add_provider_form_gen, state.open),
    edit_provider_gen: bump_if(
      state.edit_provider_gen,
      option.is_some(state.edit),
    ),
    bots_open: False,
    bot_edit: None,
    bot_edit_sync_pending: False,
    bot_tools_seed_defaults: False,
    bot_mcp_picked: [],
    bot_skill_mode: bot.SkillsSelected,
    bot_skills_picked: [],
    bot_tools_filter: "",
    bot_tools_filter_gen: bump_if(
      state.bot_tools_filter_gen,
      state.bot_tools_filter != "",
    ),
    bot_cw_draft: None,
    bot_dialog_tab: BotGeneralTab,
    bot_workspace_mode_draft: None,
    bot_workspace_net_draft: None,
    bot_confirm: None,
    bot_last_error: None,
    bot_invalid_field: None,
    add_bot_form_gen: bump_if(state.add_bot_form_gen, state.bots_open),
    edit_bot_gen: bump_if(state.edit_bot_gen, option.is_some(state.bot_edit)),
    status_notice: None,
    provider_url_draft: "",
    provider_key_field_has_text: False,
    provider_key_stored: False,
    bot_add_model_draft: case state.bots_open {
      True -> ""
      False -> state.bot_add_model_draft
    },
    bot_edit_model_drafts: drop_edit_draft(
      state.bot_edit_model_drafts,
      state.bot_edit,
    ),
    // The combobox slot goes with the forms; the per-provider alias cache
    // survives (still valid for the next open).
    bot_alias_provider: None,
    plugin_edit: None,
    plugin_edit_enabled_draft: None,
    plugin_last_error: None,
    edit_plugin_gen: bump_if(
      state.edit_plugin_gen,
      option.is_some(state.plugin_edit),
    ),
    mcp_open: False,
    mcp_edit: None,
    mcp_confirm: None,
    mcp_last_error: None,
    mcp_invalid_field: None,
    add_mcp_form_gen: bump_if(state.add_mcp_form_gen, state.mcp_open),
    edit_mcp_gen: bump_if(state.edit_mcp_gen, option.is_some(state.mcp_edit)),
    mcp_add_transport: StdioTransport,
    mcp_add_auth_mode: StaticHeaders,
    mcp_edit_transport: None,
    mcp_edit_auth_mode: None,
    mcp_edit_stored_transport: None,
    mcp_oauth_confirm_disconnect: None,
    account_confirm_sign_out_others: False,
    user_add_open: False,
    user_add_form_gen: bump_if(state.user_add_form_gen, state.user_add_open),
    user_reset_pw_for: None,
    user_reset_pw_gen: bump_if(
      state.user_reset_pw_gen,
      option.is_some(state.user_reset_pw_for),
    ),
    user_confirm_disable: None,
    user_confirm_delete: None,
    user_confirm_role: None,
    user_role_select_gen: bump_if(
      state.user_role_select_gen,
      option.is_some(state.user_confirm_role),
    ),
    projects_open: False,
    project_edit: None,
    project_confirm: None,
    project_last_error: None,
    project_invalid_field: None,
    add_project_form_gen: bump_if(
      state.add_project_form_gen,
      state.projects_open,
    ),
    edit_project_gen: bump_if(
      state.edit_project_gen,
      option.is_some(state.project_edit),
    ),
    project_add_slug_draft: "",
    project_add_slug_touched: False,
    skills_open: False,
    skill_edit: None,
    skill_confirm: None,
    skill_last_error: None,
    skill_invalid_field: None,
    add_skill_form_gen: bump_if(state.add_skill_form_gen, state.skills_open),
    edit_skill_gen: bump_if(
      state.edit_skill_gen,
      option.is_some(state.skill_edit),
    ),
    skill_files: [],
    skill_files_loading: False,
    skill_file_editor_open: False,
    skill_file_edit_existing: False,
    skill_file_path_draft: "",
    skill_file_content_draft: "",
    skill_file_executable_draft: False,
    skill_file_error: None,
    skill_file_confirm: None,
    schedules: settings_schedules.State(
      ..state.schedules,
      form: None,
      confirm_delete: None,
      status: None,
    ),
  )
}

/// How long an in-flight Settings CRUD mutation may stay armed before the
/// watchdog releases `pending_op` and surfaces a retryable error.
const pending_op_watchdog_ms = 10_000

fn arm_pending(
  state: State,
  op: PendingOp,
  eff: Effect(Msg),
) -> #(State, Effect(Msg), List(Signal)) {
  let gen = state.pending_op_gen + 1
  #(
    State(
      ..state,
      pending_op: Some(op),
      pending_op_gen: gen,
      status_notice: None,
    ),
    effect.batch([
      effect.map(eff, Settled(gen, _)),
      pending_op_watchdog_effect(gen),
    ]),
    [],
  )
}

/// The `F1` close guard: with uncommitted input in the open dialog, the
/// FIRST close attempt arms the inline discard confirm and keeps the
/// dialog open; a second attempt (the confirm is armed — Esc twice, a
/// second ✕ or backdrop click) proceeds and discards. Uncommitted
/// input is exactly what the confirm strip's "Discard" throws away.
fn guard_close(
  state: State,
  intent: DiscardIntent,
  proceed: fn(State) -> #(State, Effect(Msg), List(Signal)),
) -> #(State, Effect(Msg), List(Signal)) {
  case state.dialog_dirty, state.discard_pending {
    False, _ -> proceed(state)
    True, None -> #(
      State(..state, discard_pending: Some(intent)),
      effect.none(),
      [],
    )
    // Armed already: settle the flags first so the guarded path inside
    // `proceed` cannot re-arm, then run the original close.
    True, Some(_) ->
      proceed(State(..state, dialog_dirty: False, discard_pending: None))
  }
}

fn stale_reply_signals(reply: Msg) -> List(Signal) {
  case reply {
    Created(_) | ProviderEdited(_, _) | Mutated(_) -> [ProvidersChanged]
    BotCreated(_) | BotEdited(_, _) | BotMutated(_) -> [BotsChanged]
    BotDuplicated(_) -> [BotsChanged]
    BotDeletedOk(id, _) -> [BotsChanged, BotRemoved(id)]
    ProjectCreated(Ok(_))
    | ProjectEdited(_, Ok(_))
    | ProjectArchiveUpdated(_, _, Ok(_)) -> [ProjectsChanged]
    ProjectDeletedOk(slug, _) -> [ProjectsChanged, ProjectDeleted(slug)]
    SkillCreated(Ok(_)) | SkillEdited(_, Ok(_)) -> [SkillsChanged]
    SkillDeletedOk(_, _) -> [SkillsChanged, BotsChanged]
    PluginConfigured(_, Ok(_)) | PluginToggled(_, _, Ok(_)) -> [PluginsChanged]
    McpAdded(Ok(_))
    | McpUpdated(_, Ok(_))
    | McpToggled(_, _, Ok(_))
    | McpDeleted(_, Ok(_))
    | McpOAuthDisconnected(_, Ok(_)) -> [McpChanged]
    UserCreated(_, Ok(_))
    | UserRoleUpdated(_, Ok(True))
    | UserDisableUpdated(_, _, Ok(True))
    | UserDeleted(_, Ok(True))
    | UserPasswordReset(_, Ok(True)) -> [AccountsChanged]
    AccountApiKeyRevoked(_, Ok(True)) | UserApiKeyRevoked(_, Ok(True)) -> [
      ApiKeysChanged,
    ]
    _ -> []
  }
}

/// Format a polite Settings status notice naming the mutated entity
/// (`wave7-recritique R8`): every CRUD outcome names what changed,
/// falling back to the generic wording only if a caller supplies no name.
fn named_notice(kind: String, name: String, verb: String) -> String {
  case string.trim(name) {
    "" -> kind <> " " <> verb <> "."
    trimmed -> kind <> " \"" <> trimmed <> "\" " <> verb <> "."
  }
}

fn pending_op_watchdog_effect(gen: Int) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      process.sleep(pending_op_watchdog_ms)
      dispatch(PendingOpTimedOut(gen))
    })
    Nil
  })
}

/// Guard exiting `SettingsView` (`SettingsToggled` → `ChatView`) while an
/// inline editor has unsaved changes: first press arms `DiscardExitSettings`
/// and returns `False` (stay in `SettingsView`); a second press or clean state
/// stands down open editors and returns `True` (exit to `ChatView`).
pub fn guard_exit(state: State) -> #(State, Bool) {
  case state.dialog_dirty, state.discard_pending {
    False, _ -> #(stand_down_forms(state), True)
    True, None -> #(
      State(..state, discard_pending: Some(DiscardExitSettings)),
      False,
    )
    True, Some(_) -> #(stand_down_forms(state), True)
  }
}

/// Switch the active settings tab, standing down any open forms,
/// editors, and delete confirmations if the tab actually changed. Used
/// both by `TabSelected` and by the parent's first-run empty-provider
/// auto-open (which routes a fresh database directly to `ProvidersTab`).
pub fn select_tab(state: State, tab: SettingsTab) -> State {
  case tab == state.tab {
    True -> state
    False -> State(..stand_down_forms(state), tab: tab)
  }
}

/// Reconcile an open bot editor's derived state (tool-picker ticks,
/// Custom switch, and combobox provider scope) when the post-open
/// `BotsLoaded` refresh lands. Only runs while `bot_edit_sync_pending`
/// is armed (cleared on the first user edit to those controls, on
/// editor close, and once this sync lands), so a late refresh can never
/// overwrite the user's own clicks. If the edited bot was deleted in
/// another session, the editor closes cleanly.
pub fn sync_edited_bot(
  state: State,
  bots: List(Bot),
  providers: Subject(provider_registry.Msg),
  models_timeout_ms: Int,
) -> #(State, Effect(Msg)) {
  case state.bot_edit_sync_pending, state.bot_edit {
    True, Some(id) ->
      case list.find(bots, fn(b) { b.id == id }) {
        Ok(b) -> {
          let next =
            State(
              ..state,
              bot_tools_picked: option.unwrap(b.tools, []),
              bot_tools_custom: option.is_some(b.tools),
              bot_mcp_picked: b.mcp_servers,
              bot_skill_mode: b.skill_mode,
              bot_skills_picked: b.skill_ids,
              bot_tools_seed_defaults: False,
              bot_edit_sync_pending: False,
            )
          case state.bot_alias_provider == Some(b.provider_id) {
            True -> #(next, effect.none())
            False ->
              scope_bot_form(
                next,
                Some(b.provider_id),
                providers,
                models_timeout_ms,
              )
          }
        }
        Error(_) -> #(
          State(
            ..state,
            bot_edit: None,
            edit_bot_gen: state.edit_bot_gen + 1,
            bot_alias_provider: None,
            bot_edit_model_drafts: dict.delete(state.bot_edit_model_drafts, id),
            bot_edit_sync_pending: False,
          ),
          effect.none(),
        )
      }
    _, _ -> #(state, effect.none())
  }
}

/// The sub-update. `providers`/`bots` are the registry subjects for this
/// connection's runtime (passed down from the parent model), and
/// `models_timeout_ms` the shared live-model budget
/// (`thread_create.models_timeout`) — every `list_models` call this
/// connection makes uses it, the Test control included. Returns
/// the next state, the sub-effect (already typed to `Msg`; the parent
/// maps it), and the signals the parent must fold.
pub fn update(
  state: State,
  msg: Msg,
  principal: auth.Principal,
  store: store.Store,
  providers: Subject(provider_registry.Msg),
  bots: Subject(bot_registry.Msg),
  plugins: Subject(plugin_registry.Msg),
  mcp: Subject(mcp_registry.Msg),
  projects: Subject(project_registry.Msg),
  skills: Subject(skill_registry.Msg),
  models_timeout_ms: Int,
) -> #(State, Effect(Msg), List(Signal)) {
  // Defense in depth (docs/plans/completed/auth.md §1.5): non-admin roles may only
  // interact with their own Account tab and dismiss banners.
  case auth.can_admin(principal.role) || is_non_admin_allowed_msg(msg) {
    False -> #(state, effect.none(), [])
    True ->
      update_authorized(
        state,
        msg,
        principal,
        store,
        providers,
        bots,
        plugins,
        mcp,
        projects,
        skills,
        models_timeout_ms,
      )
  }
}

fn is_non_admin_allowed_msg(msg: Msg) -> Bool {
  case msg {
    Ignored
    | ErrorDismissed
    | StatusDismissed
    | PendingOpTimedOut(_)
    | TabSelected(AccountTab)
    | LoadRetryApiKeys
    | AccountPasswordSubmitted(_, _, _)
    | AccountPasswordChanged(_)
    | AccountSignOutOthersArmed
    | AccountSignOutOthersCancelled
    | AccountSignOutOthersClicked
    | AccountOtherSessionsCleared(_)
    | AccountApiKeySubmitted(_, _, _)
    | AccountApiKeyCreated(_)
    | AccountApiKeyMintedDismissed
    | AccountApiKeyRevokeArmed(_)
    | AccountApiKeyRevokeCancelled
    | AccountApiKeyRevokeConfirmed(_)
    | AccountApiKeyRevoked(_, _) -> True
    Settled(_, reply) -> is_non_admin_allowed_msg(reply)
    _ -> False
  }
}

fn update_authorized(
  state: State,
  msg: Msg,
  principal: auth.Principal,
  store: store.Store,
  providers: Subject(provider_registry.Msg),
  bots: Subject(bot_registry.Msg),
  plugins: Subject(plugin_registry.Msg),
  mcp: Subject(mcp_registry.Msg),
  projects: Subject(project_registry.Msg),
  skills: Subject(skill_registry.Msg),
  models_timeout_ms: Int,
) -> #(State, Effect(Msg), List(Signal)) {
  case msg {
    Ignored -> #(state, effect.none(), [])

    // Intercepted by `ui.gleam` (which owns `model.schedules`, `model.bot_list`,
    // and `model.default_timezone`).
    SchedulesMsg(_) -> #(state, effect.none(), [])

    ScheduleFormCloseRequested ->
      guard_close(state, DiscardClose(ScheduleFormCloseRequested), fn(s) {
        #(stand_down_forms(s), effect.none(), [])
      })

    // The load retries never reach `update`: the shell's lifted
    // `Settings(msg)` arm intercepts them before delegation (re-critique
    // R1 — the reload effects, seen flags, and surface banner are all
    // shell state). This arm exists only for exhaustiveness; a forwarded
    // retry is a no-op here, never a crash.
    LoadRetryProviders
    | LoadRetryBots
    | LoadRetryProjects
    | LoadRetryPlugins
    | LoadRetryMcp
    | LoadRetryAccounts
    | LoadRetryApiKeys -> #(state, effect.none(), [])

    // Re-clicking the active tab does nothing: a stray double click on
    // a tab must not close a form the user is mid-way through. Only a
    // real switch stands the transient state down.
    TabSelected(tab) if tab == state.tab -> #(state, effect.none(), [])

    // A rail tab switch with uncommitted dialog input is one of the
    // silent-discard paths (`F1`): arm the inline confirm instead of
    // switching. The same-tab re-click above stays a no-op.
    TabSelected(tab) ->
      guard_close(state, DiscardSwitchTab(tab), fn(state) {
        #(
          select_tab(state, tab),
          effect.none(),
          // Refresh lists on tab switch so another session's changes
          // appear without a page reload.
          case auth.can_admin(principal.role) {
            True -> [
              ProvidersChanged,
              BotsChanged,
              ProjectsChanged,
              SkillsChanged,
              PluginsChanged,
              McpChanged,
              AccountsChanged,
            ]
            False -> []
          },
        )
      })

    AddToggled ->
      case state.pending_op {
        Some(AddingProvider) -> #(state, effect.none(), [])
        // When the add dialog is open this is the ✕/backdrop close
        // attempt (`F1`) — guarded like Esc. Opening (from clean state
        // — stand-down always cleared the guard) is not.
        _ ->
          case state.open {
            True ->
              guard_close(state, DiscardClose(AddToggled), fn(state) {
                #(stand_down_forms(state), effect.none(), [])
              })
            False -> #(
              State(..stand_down_forms(state), open: True),
              effect.none(),
              [],
            )
          }
      }

    // The footer Cancel (`F9`): routes through `guard_close` when dirty so
    // Back, Cancel, and Escape obey one consistent discard guard.
    AddCancelled ->
      guard_close(state, DiscardClose(AddCancelled), fn(state) {
        #(stand_down_forms(state), effect.none(), [])
      })

    EditCancelled(id) ->
      guard_close(state, DiscardClose(EditCancelled(id)), fn(state) {
        #(stand_down_forms(state), effect.none(), [])
      })

    BotAddCancelled ->
      guard_close(state, DiscardClose(BotAddCancelled), fn(state) {
        #(stand_down_forms(state), effect.none(), [])
      })

    BotEditCancelled(id) ->
      guard_close(state, DiscardClose(BotEditCancelled(id)), fn(state) {
        #(stand_down_forms(state), effect.none(), [])
      })

    // Any edit inside an open dialog (`F1`): the flag is all that's
    // needed — values stay uncontrolled, read once at submit.
    DialogTouched -> #(State(..state, dialog_dirty: True), effect.none(), [])

    // The provider dialog's footer-summary drafts (`F7`). Display-only:
    // the submit still reads the uncontrolled inputs. The key's VALUE
    // is dropped here — only its presence is kept — so plaintext never
    // lands in state (the submit path is the only carrier).
    ProviderUrlTouched(value) -> #(
      State(..state, dialog_dirty: True, provider_url_draft: value),
      effect.none(),
      [],
    )

    ProviderKeyTouched(value) -> #(
      State(
        ..state,
        dialog_dirty: True,
        provider_key_field_has_text: value != "",
      ),
      effect.none(),
      [],
    )

    // The discard confirm (`F1`): "Discard" replays the armed intent —
    // the close toggle ignores its payloads on the close path, and the
    // tab switch completes through `select_tab` (whose stand-down clears
    // the guard flags). "Keep editing" only disarms; the dialog and its
    // dirty flag stay.
    DiscardConfirmed ->
      case state.discard_pending {
        None -> #(state, effect.none(), [])
        Some(DiscardClose(msg)) ->
          update(
            State(..state, dialog_dirty: False, discard_pending: None),
            msg,
            principal,
            store,
            providers,
            bots,
            plugins,
            mcp,
            projects,
            skills,
            models_timeout_ms,
          )
        Some(DiscardSwitchTab(tab)) -> #(select_tab(state, tab), effect.none(), [
          ProvidersChanged,
          BotsChanged,
          ProjectsChanged,
          SkillsChanged,
          PluginsChanged,
          McpChanged,
          AccountsChanged,
        ])
        Some(DiscardExitSettings) -> #(stand_down_forms(state), effect.none(), [
          ExitSettings,
        ])
      }

    DiscardCancelled -> #(
      State(..state, discard_pending: None),
      effect.none(),
      [],
    )

    Submitted(name, base_url, api_key) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None ->
          // Keep the add form open until `Created` lands: if validation or
          // persistence fails, the form stays visible with the user's typed
          // inputs intact and the offending field highlighted (issue #194).
          arm_pending(
            State(..state, last_error: None, provider_invalid_field: None),
            AddingProvider,
            create_provider_effect(providers, name, base_url, api_key),
          )
      }

    Created(created) -> #(
      State(
        ..state,
        open: False,
        pending_op: None,
        status_notice: Some("Provider \"" <> created.name <> "\" added."),
        last_error: None,
        provider_invalid_field: None,
        add_provider_form_gen: state.add_provider_form_gen + 1,
        // The dialog closed with a save (`F1`): nothing left to discard.
        dialog_dirty: False,
        discard_pending: None,
      ),
      effect.none(),
      [ProvidersChanged],
    )

    EditToggled(id, base_url, has_key) ->
      case state.pending_op {
        Some(EditingProvider(pending_id)) if pending_id == id -> #(
          state,
          effect.none(),
          [],
        )
        // Only the SAME-row toggle is the close attempt (`F1`); opening
        // another row's editor is explicit navigation and proceeds like
        // Cancel.
        _ ->
          case state.edit == Some(id) {
            True ->
              guard_close(
                state,
                DiscardClose(EditToggled(id, "", False)),
                fn(state) { #(stand_down_forms(state), effect.none(), []) },
              )
            False -> #(
              State(
                ..stand_down_forms(state),
                edit: Some(id),
                // Seed the footer-summary drafts (`F7`) from the stored
                // row the click carried; typing re-tracks them live.
                provider_url_draft: base_url,
                provider_key_stored: has_key,
              ),
              effect.none(),
              [],
            )
          }
      }

    EditSubmitted(id, name, base_url, api_key) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          // Required fields REFUSE blank on edit (maintainer decision on
          // the re-critique's Q1): a silent keep-stored PATCH hides a
          // cleared field, so the editor stays open with the field
          // error — exactly the Add dialog's contract. The exception is
          // the PASSWORD field: blank api_key keeps the stored key by
          // construction (write-only field, §12).
          let blank_name = string.trim(name) == ""
          let blank_url = string.trim(base_url) == ""
          case blank_name, blank_url {
            True, _ -> #(
              refuse_edit_field(state, ProviderNameField),
              effect.none(),
              [],
            )
            False, True -> #(
              refuse_edit_field(state, ProviderBaseUrlField),
              effect.none(),
              [],
            )
            False, False -> {
              let patch =
                provider.ProviderUpdate(
                  name: Some(name),
                  base_url: Some(base_url),
                  api_key: blank_as_none(api_key),
                  enabled: None,
                )
              arm_pending(
                State(..state, last_error: None, provider_invalid_field: None),
                EditingProvider(id),
                update_provider_effect(providers, id, patch),
              )
            }
          }
        }
      }

    EnabledToggled(id, enabled) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None ->
          arm_pending(
            state,
            TogglingProvider(id),
            set_provider_enabled_effect(providers, id, enabled),
          )
      }

    DeleteRequested(id) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          // Arming the confirm also asks the registry how many threads
          // and bots pin this provider (`F5`): while referenced, the
          // delete is a deterministic 409, so the confirm withholds it
          // and offers "Disable instead" as the primary. The ask rides
          // a fresh generation so a reply from an earlier confirmation
          // of this same provider can never settle this one.
          let gen = state.confirm_refs_gen + 1
          #(
            State(
              ..stand_down_forms(state),
              confirm: Some(id),
              confirm_refs: RefsLoading,
              confirm_refs_for: Some(id),
              confirm_refs_gen: gen,
            ),
            provider_refs_effect(providers, id, gen),
            [],
          )
        }
      }

    DeleteCancelled ->
      case state.pending_op {
        Some(DeletingProvider(_)) -> #(state, effect.none(), [])
        _ -> #(reset_confirm_refs(state, state.confirm), effect.none(), [])
      }

    // The confirm's reference ask (`F5`): only a live ask for the still-
    // armed confirm settles — a late reply for a superseded confirm, or
    // from an earlier arm of the same provider, is dropped (the Test
    // control's stale-reply rule, generation-tagged).
    ProviderRefsLoaded(id, gen, threads, bots) ->
      case refs_reply_live(state, id, gen) {
        True -> #(
          State(..state, confirm_refs: RefsLoaded(threads, bots)),
          effect.none(),
          [],
        )
        False -> #(state, effect.none(), [])
      }

    ProviderRefsFailed(id, gen) ->
      case refs_reply_live(state, id, gen) {
        True -> #(State(..state, confirm_refs: RefsFailed), effect.none(), [])
        False -> #(state, effect.none(), [])
      }

    DeleteConfirmed(id, name) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None ->
          arm_pending(
            State(..state, confirm: Some(id)),
            DeletingProvider(id),
            delete_provider_effect(providers, id, name),
          )
      }

    ProviderEdited(id, name) -> {
      let closing = state.edit == Some(id)
      #(
        State(
          ..state,
          pending_op: None,
          status_notice: Some(named_notice("Provider", name, "saved")),
          edit: case closing {
            True -> None
            False -> state.edit
          },
          last_error: case closing {
            True -> None
            False -> state.last_error
          },
          provider_invalid_field: case closing {
            True -> None
            False -> state.provider_invalid_field
          },
          edit_provider_gen: state.edit_provider_gen + 1,
          bot_aliases: dict.new(),
          bot_alias_provider: None,
          // Saved and closed (`F1`): nothing left to discard.
          dialog_dirty: False,
          discard_pending: None,
        ),
        effect.none(),
        [ProvidersChanged],
      )
    }

    Mutated(name) -> {
      let was_deleting = case state.pending_op {
        Some(DeletingProvider(_)) -> True
        _ -> False
      }
      // "Disable instead" from the restructured delete confirm (`F5`)
      // rides the ordinary toggle: when it lands for the confirmed
      // provider, the confirm closes with it — its question is answered.
      let disable_cleared_confirm = case state.pending_op {
        Some(TogglingProvider(toggled)) -> state.confirm == Some(toggled)
        _ -> False
      }
      let confirmed_id = case was_deleting || disable_cleared_confirm {
        True -> state.confirm
        False -> None
      }
      #(
        // A row-level provider mutation (enable/disable, delete) landed
        // through this same connection: drop the bot forms' alias cache so
        // a re-selected provider refetches instead of showing the pre-edit
        // list. Leave any unrelated open inline editor AND an unrelated
        // armed delete confirm untouched (cubic PR review) —
        // `reset_confirm_refs` clears only when this mutation answers the
        // confirmed provider (delete or matching "Disable instead").
        State(
          ..reset_confirm_refs(state, confirmed_id),
          pending_op: None,
          status_notice: Some(
            named_notice("Provider", name, case was_deleting {
              True -> "deleted"
              False -> "updated"
            }),
          ),
          last_error: None,
          bot_aliases: dict.new(),
          bot_alias_provider: None,
        ),
        effect.none(),
        [ProvidersChanged],
      )
    }

    MutateFailed(reason, field) -> {
      let was_deleting = case state.pending_op {
        Some(DeletingProvider(_)) -> True
        _ -> False
      }
      let next = case was_deleting {
        // Only a refused DELETE closes its own confirm; an unrelated
        // failure leaves it (and every other dialog) untouched.
        True -> reset_confirm_refs(state, state.confirm)
        False -> state
      }
      #(
        State(
          ..next,
          pending_op: None,
          status_notice: None,
          last_error: Some(reason),
          provider_invalid_field: field,
        ),
        effect.none(),
        [OpFailed("provider operation failed: " <> reason)],
      )
    }

    TestRequested(id) -> #(
      State(..state, models: dict.insert(state.models, id, ModelsLoading(id))),
      models_effect(providers, id, models_timeout_ms),
      [],
    )

    ModelsLoaded(id, aliases) ->
      // A reply is only live while its request is the row's current
      // test: a late reply for a superseded request must not clobber
      // the newer result. The per-id slot (`F14`) keeps independent
      // rows' statuses separate — a settled result is never displaced
      // by another row's Test.
      case dict.get(state.models, id) {
        Ok(ModelsLoading(_)) -> #(
          State(
            ..state,
            models: dict.insert(state.models, id, ModelsOk(id, aliases)),
          ),
          effect.none(),
          [],
        )
        _ -> #(state, effect.none(), [])
      }

    TestFailed(id, reason) ->
      case dict.get(state.models, id) {
        Ok(ModelsLoading(_)) -> #(
          State(
            ..state,
            models: dict.insert(state.models, id, ModelsFailed(id, reason)),
          ),
          effect.none(),
          [],
        )
        _ -> #(state, effect.none(), [])
      }

    // ---- Bots (bots plan P1) ----
    BotAddToggled(provider) ->
      case state.pending_op {
        Some(AddingBot) -> #(state, effect.none(), [])
        // When the add dialog is open this is the ✕/backdrop close
        // attempt (`F1`) — guarded like Esc. Opening is not.
        _ ->
          case state.bots_open {
            True ->
              guard_close(state, DiscardClose(BotAddToggled(None)), fn(state) {
                #(stand_down_forms(state), effect.none(), [])
              })
            False ->
              bot_add_toggle(
                state,
                provider,
                providers,
                bots,
                models_timeout_ms,
              )
          }
      }

    // The add-bot dialog's footer Cancel (`F1`): unconditional close.
    // (Shared arm lives with the other Cancel handlers above.)
    // The open bot form's provider select changed (add or edit — the
    // forms are mutually exclusive, so the pick lands in the same
    // slot): re-scope the model combobox. A stale fetched list must
    // not survive a provider switch (the create panel's ProviderPicked
    // rule); a cached settled list is reused as-is. An edit is input
    // too (`F1`).
    BotAddProviderPicked(provider_id) -> {
      let #(state, fetch) =
        scope_bot_form(
          State(..state, dialog_dirty: True),
          Some(provider_id),
          providers,
          models_timeout_ms,
        )
      #(state, fetch, [])
    }

    BotEditProviderPicked(_bot_id, provider_id) -> {
      let #(state, fetch) =
        scope_bot_form(
          State(..state, bot_edit_sync_pending: False, dialog_dirty: True),
          Some(provider_id),
          providers,
          models_timeout_ms,
        )
      #(state, fetch, [])
    }

    BotModelChanged(model) -> {
      let next = case state.bots_open, state.bot_edit {
        True, _ -> State(..state, bot_add_model_draft: model)
        False, Some(id) ->
          State(
            ..state,
            bot_edit_model_drafts: dict.insert(
              state.bot_edit_model_drafts,
              id,
              model,
            ),
          )
        False, None -> state
      }
      #(
        State(..next, bot_edit_sync_pending: False, dialog_dirty: True),
        effect.none(),
        [],
      )
    }

    BotContextWindowApplied(tokens) -> #(
      State(
        ..state,
        bot_cw_draft: Some(int.to_string(tokens)),
        bot_cw_gen: state.bot_cw_gen + 1,
        // The one-click fill changed what the user would lose (`F1`).
        dialog_dirty: True,
      ),
      effect.none(),
      [],
    )

    BotDialogTabSelected(tab) -> #(
      State(..state, bot_dialog_tab: tab),
      effect.none(),
      [],
    )

    BotWorkspaceModePicked(mode) -> #(
      State(
        ..state,
        bot_workspace_mode_draft: Some(mode),
        bot_edit_sync_pending: False,
        dialog_dirty: True,
      ),
      effect.none(),
      [],
    )

    BotWorkspaceNetPicked(net) -> #(
      State(
        ..state,
        bot_workspace_net_draft: Some(net),
        bot_edit_sync_pending: False,
        dialog_dirty: True,
      ),
      effect.none(),
      [],
    )

    BotSubmitted(
      name,
      description,
      provider_id,
      model,
      system_prompt,
      tools_text,
      context_window_text,
      workspace_mode_text,
      workspace_net_text,
      workspace_domains_text,
    ) ->
      case state.pending_op, waiting_for_tool_defaults(state) {
        Some(_), _ | _, True -> #(state, effect.none(), [])
        None, False ->
          case
            parse_bot_workspace_fields(
              context_window_text,
              workspace_mode_text,
              workspace_net_text,
              workspace_domains_text,
            )
          {
            Error(#(reason, field)) -> #(
              State(
                ..state,
                status_notice: None,
                bot_last_error: Some(reason),
                bot_invalid_field: Some(field),
                bot_dialog_tab: bot_field_tab(field),
              ),
              effect.none(),
              [OpFailed("bot operation failed: " <> reason)],
            )
            Ok(#(
              context_window,
              workspace_mode,
              workspace_net,
              workspace_domains,
            )) -> {
              // The toolset's channel is the Custom switch (issue #121): OFF
              // saves the default set; ON the ticks (or, degraded, the text
              // field) are the toolset, empty = chat-only.
              // Keep the add form open until `BotCreated` lands so registry
              // validation errors preserve typed inputs and highlight the
              // offending field.
              let tools = form_toolset(state, tools_text)
              let #(effective_skill_mode, effective_skill_ids) = case
                tools,
                state.bot_mcp_picked
              {
                Some([]), [] -> #(bot.SkillsSelected, [])
                _, _ -> #(state.bot_skill_mode, state.bot_skills_picked)
              }
              arm_pending(
                State(
                  ..state,
                  bot_last_error: None,
                  bot_invalid_field: None,
                  bot_add_model_draft: model,
                ),
                AddingBot,
                create_bot_effect(
                  bots,
                  name,
                  description,
                  provider_id,
                  model,
                  system_prompt,
                  tools,
                  state.bot_mcp_picked,
                  context_window,
                  workspace_mode,
                  workspace_net,
                  workspace_domains,
                  effective_skill_mode,
                  effective_skill_ids,
                ),
              )
            }
          }
      }

    BotCreated(created) -> #(
      State(
        ..state,
        bots_open: False,
        pending_op: None,
        status_notice: Some("Bot \"" <> created.name <> "\" added."),
        bot_last_error: None,
        bot_invalid_field: None,
        bot_dialog_tab: BotGeneralTab,
        bot_workspace_mode_draft: None,
        bot_workspace_net_draft: None,
        bot_cw_draft: None,
        bot_tools_seed_defaults: False,
        bot_mcp_picked: [],
        bot_skill_mode: bot.SkillsSelected,
        bot_skills_picked: [],
        bot_tools_filter: "",
        bot_tools_filter_gen: bump_if(
          state.bot_tools_filter_gen,
          state.bot_tools_filter != "",
        ),
        bot_alias_provider: None,
        bot_add_model_draft: "",
        add_bot_form_gen: state.add_bot_form_gen + 1,
        // Saved and closed (`F1`): nothing left to discard.
        dialog_dirty: False,
        discard_pending: None,
      ),
      effect.none(),
      [BotsChanged],
    )

    BotEditToggled(
      id,
      provider_id,
      model,
      tools,
      mcp_servers,
      skill_mode,
      skill_ids,
    ) ->
      case state.pending_op {
        Some(EditingBot(pending_id)) if pending_id == id -> #(
          state,
          effect.none(),
          [],
        )
        // Same-row toggle is the close attempt (`F1`); opening another
        // bot's editor is explicit navigation and proceeds like Cancel.
        // The stored close Msg's payloads are ignored on the close path
        // (opening=False), so replaying them is safe.
        _ ->
          case state.bot_edit == Some(id) {
            True ->
              guard_close(
                state,
                DiscardClose(BotEditToggled(
                  id,
                  provider_id,
                  model,
                  tools,
                  mcp_servers,
                  skill_mode,
                  skill_ids,
                )),
                fn(state) { #(stand_down_forms(state), effect.none(), []) },
              )
            False ->
              bot_edit_toggle(
                state,
                id,
                provider_id,
                tools,
                mcp_servers,
                skill_mode,
                skill_ids,
                providers,
                bots,
                models_timeout_ms,
              )
          }
      }

    BotEditSubmitted(
      id,
      name,
      description,
      provider_id,
      model,
      system_prompt,
      tools_text,
      context_window_text,
      workspace_mode_text,
      workspace_net_text,
      workspace_domains_text,
    ) ->
      case state.pending_op, waiting_for_tool_defaults(state) {
        Some(_), _ | _, True -> #(state, effect.none(), [])
        // Required fields REFUSE blank on edit (maintainer decision on
        // the re-critique's Q1): a blank Name or Model can no longer
        // silently keep the stored value — the editor stays open with
        // the field's fixed error, matching Add's contract.
        None, False ->
          case string.trim(name) == "", string.trim(model) == "" {
            True, _ -> #(
              refuse_bot_edit_field(state, BotNameField),
              effect.none(),
              [],
            )
            False, True -> #(
              refuse_bot_edit_field(state, BotModelField),
              effect.none(),
              [],
            )
            False, False ->
              case
                parse_bot_workspace_fields(
                  context_window_text,
                  workspace_mode_text,
                  workspace_net_text,
                  workspace_domains_text,
                )
              {
                Ok(#(
                  context_window,
                  workspace_mode,
                  workspace_net,
                  workspace_domains,
                )) -> {
                  // The toolset's channel is the Custom switch (see
                  // `BotSubmitted`): the ticks are always seeded on open, so an
                  // untouched form resubmits the stored state verbatim (bots plan
                  // P2). Keep the editor open until `BotEdited` lands.
                  let tools = form_toolset(state, tools_text)
                  let #(effective_skill_mode, effective_skill_ids) = case
                    tools,
                    state.bot_mcp_picked
                  {
                    Some([]), [] -> #(bot.SkillsSelected, [])
                    _, _ -> #(state.bot_skill_mode, state.bot_skills_picked)
                  }
                  arm_pending(
                    State(
                      ..state,
                      bot_last_error: None,
                      bot_invalid_field: None,
                      bot_edit_sync_pending: False,
                      bot_edit_model_drafts: dict.insert(
                        state.bot_edit_model_drafts,
                        id,
                        model,
                      ),
                    ),
                    EditingBot(id),
                    update_bot_effect(
                      bots,
                      id,
                      name,
                      description,
                      provider_id,
                      model,
                      system_prompt,
                      tools,
                      state.bot_mcp_picked,
                      context_window,
                      workspace_mode,
                      workspace_net,
                      workspace_domains,
                      effective_skill_mode,
                      effective_skill_ids,
                    ),
                  )
                }
                Error(#(reason, field)) -> #(
                  State(
                    ..state,
                    status_notice: None,
                    bot_last_error: Some(reason),
                    bot_invalid_field: Some(field),
                    bot_dialog_tab: bot_field_tab(field),
                  ),
                  effect.none(),
                  [OpFailed("bot operation failed: " <> reason)],
                )
              }
          }
      }

    BotInboundToggled(id, allow) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None ->
          arm_pending(
            state,
            TogglingBotInbound(id),
            set_bot_inbound_effect(bots, id, allow),
          )
      }

    // One click, no dialog (the delete confirm's shape would buy
    // nothing — a duplicate is additive and reversible by deleting).
    // Deliberately does NOT stand open editors down: the clone is a
    // NEW row, and the list reload rides the reply, so an unrelated
    // open editor survives exactly like it does under `BotMutated`.
    BotDuplicateRequested(id) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None ->
          arm_pending(state, DuplicatingBot(id), duplicate_bot_effect(bots, id))
      }

    BotDeleteRequested(id) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> #(
          State(..stand_down_forms(state), bot_confirm: Some(id)),
          effect.none(),
          [],
        )
      }

    BotDeleteCancelled ->
      case state.pending_op {
        Some(DeletingBot(_)) -> #(state, effect.none(), [])
        _ -> #(State(..state, bot_confirm: None), effect.none(), [])
      }

    BotDeleteConfirmed(id, name) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None ->
          arm_pending(
            State(..state, bot_confirm: Some(id)),
            DeletingBot(id),
            delete_bot_effect(bots, id, name),
          )
      }

    BotEdited(id, name) -> {
      let closing = state.bot_edit == Some(id)
      #(
        State(
          ..state,
          pending_op: None,
          status_notice: Some(named_notice("Bot", name, "saved")),
          edit_bot_gen: state.edit_bot_gen + 1,
          bot_edit: case closing {
            True -> None
            False -> state.bot_edit
          },
          bot_edit_sync_pending: case closing {
            True -> False
            False -> state.bot_edit_sync_pending
          },
          bot_alias_provider: case closing {
            True -> None
            False -> state.bot_alias_provider
          },
          bot_last_error: case closing {
            True -> None
            False -> state.bot_last_error
          },
          bot_invalid_field: case closing {
            True -> None
            False -> state.bot_invalid_field
          },
          bot_dialog_tab: case closing {
            True -> BotGeneralTab
            False -> state.bot_dialog_tab
          },
          bot_workspace_mode_draft: case closing {
            True -> None
            False -> state.bot_workspace_mode_draft
          },
          bot_workspace_net_draft: case closing {
            True -> None
            False -> state.bot_workspace_net_draft
          },
          bot_cw_draft: case closing {
            True -> None
            False -> state.bot_cw_draft
          },
          bot_tools_seed_defaults: case closing {
            True -> False
            False -> state.bot_tools_seed_defaults
          },
          bot_tools_filter: case closing {
            True -> ""
            False -> state.bot_tools_filter
          },
          bot_tools_filter_gen: bump_if(
            state.bot_tools_filter_gen,
            closing && state.bot_tools_filter != "",
          ),
          bot_edit_model_drafts: dict.delete(state.bot_edit_model_drafts, id),
          // Saved and closed (`F1`): nothing left to discard.
          dialog_dirty: case closing {
            True -> False
            False -> state.dialog_dirty
          },
          discard_pending: case closing {
            True -> None
            False -> state.discard_pending
          },
        ),
        effect.none(),
        [BotsChanged],
      )
    }

    BotDuplicated(created) -> #(
      // The clone landed: like a create, the parent reloads the list;
      // the notice names the NEW row so the operator sees which name
      // the registry minted.
      State(
        ..state,
        pending_op: None,
        status_notice: Some(named_notice("Bot", created.name, "duplicated")),
        bot_last_error: None,
        bot_invalid_field: None,
      ),
      effect.none(),
      [BotsChanged],
    )

    BotMutated(name) -> #(
      // A row-level bot mutation (e.g. inbound toggle) landed: leave any
      // unrelated open inline editor untouched.
      State(
        ..state,
        pending_op: None,
        status_notice: Some(named_notice("Bot", name, "updated")),
        bot_last_error: None,
      ),
      effect.none(),
      [BotsChanged],
    )

    BotDeletedOk(id, name) -> #(
      State(
        ..state,
        pending_op: None,
        bot_confirm: case state.bot_confirm == Some(id) {
          True -> None
          False -> state.bot_confirm
        },
        status_notice: Some(named_notice("Bot", name, "deleted")),
        bot_last_error: None,
        bot_invalid_field: None,
        bot_edit_model_drafts: dict.delete(state.bot_edit_model_drafts, id),
      ),
      effect.none(),
      [BotsChanged, BotRemoved(id)],
    )

    BotMutateFailed(reason, field) -> {
      let was_deleting = case state.pending_op {
        Some(DeletingBot(_)) -> True
        _ -> False
      }
      #(
        State(
          ..state,
          pending_op: None,
          bot_confirm: case was_deleting {
            True -> None
            False -> state.bot_confirm
          },
          status_notice: None,
          bot_last_error: Some(reason),
          bot_invalid_field: field,
          bot_dialog_tab: case field {
            Some(f) -> bot_field_tab(f)
            None -> state.bot_dialog_tab
          },
        ),
        effect.none(),
        [OpFailed("bot operation failed: " <> reason)],
      )
    }

    BotAliasesLoaded(id, aliases) ->
      // Only a live fetch settles into the cache: a late reply for a
      // superseded selection finds no waiting Loading entry and is
      // dropped (the Test control's stale-reply rule).
      case dict.get(state.bot_aliases, id) {
        Ok(AliasLoading) -> #(
          State(
            ..state,
            bot_aliases: dict.insert(state.bot_aliases, id, AliasOk(aliases)),
          ),
          effect.none(),
          [],
        )
        _ -> #(state, effect.none(), [])
      }

    BotAliasesFailed(id, reason) ->
      case dict.get(state.bot_aliases, id) {
        Ok(AliasLoading) -> #(
          State(
            ..state,
            bot_aliases: dict.insert(state.bot_aliases, id, AliasFailed(reason)),
          ),
          effect.none(),
          [],
        )
        _ -> #(state, effect.none(), [])
      }

    // The combobox hint's Retry (`F3`): bypass the failed cache entry
    // and fetch the scoped provider's list again. No dirty bump — a
    // retry changes no form input.
    BotAliasesRetry ->
      case state.bot_alias_provider {
        None -> #(state, effect.none(), [])
        Some(id) ->
          case dict.get(state.bot_aliases, id) {
            Ok(AliasFailed(_)) -> #(
              State(
                ..state,
                bot_aliases: dict.insert(state.bot_aliases, id, AliasLoading),
              ),
              bot_aliases_effect(providers, id, models_timeout_ms),
              [],
            )
            _ -> #(state, effect.none(), [])
          }
      }

    // ---- Tool picker (issue #121, Wave 3 F3) ----
    BotToolsCustomToggled ->
      // Flip the Custom switch: OFF folds the picker (the submitted
      // toolset is the DEFAULT set regardless of any ticks), ON unfolds
      // the checkboxes (an empty selection saves as chat-only). When
      // switching OFF → ON with no ticks selected yet, pre-check this
      // deployment's default tools (`F3`) so flipping the switch never
      // silently drops a bot into chat-only mode.
      case state.bot_tools_custom {
        True -> #(
          State(
            ..state,
            bot_tools_custom: False,
            bot_tools_seed_defaults: False,
            bot_tools_filter: "",
            bot_tools_filter_gen: bump_if(
              state.bot_tools_filter_gen,
              state.bot_tools_filter != "",
            ),
            bot_edit_sync_pending: False,
            dialog_dirty: True,
          ),
          effect.none(),
          [],
        )
        False ->
          case state.bot_tools_picked, state.bot_tools {
            [], ToolCatalogOk(catalog) -> #(
              State(
                ..state,
                bot_tools_custom: True,
                bot_tools_picked: catalog_default_names(catalog),
                bot_tools_seed_defaults: False,
                bot_edit_sync_pending: False,
                dialog_dirty: True,
              ),
              effect.none(),
              [],
            )
            [], _ -> #(
              State(
                ..state,
                bot_tools_custom: True,
                bot_tools_seed_defaults: True,
                bot_edit_sync_pending: False,
                dialog_dirty: True,
              ),
              effect.none(),
              [],
            )
            _, _ -> #(
              State(
                ..state,
                bot_tools_custom: True,
                bot_tools_seed_defaults: False,
                bot_edit_sync_pending: False,
                dialog_dirty: True,
              ),
              effect.none(),
              [],
            )
          }
      }

    BotToolToggled(name) ->
      // Flip one tick. The list's order is catalog order for known
      // names (`order_toolset` re-derives it at submit), so insertion
      // order here is irrelevant.
      case list.contains(state.bot_tools_picked, name) {
        True -> #(
          State(
            ..state,
            bot_tools_picked: list.filter(state.bot_tools_picked, fn(picked) {
              picked != name
            }),
            bot_tools_seed_defaults: False,
            bot_edit_sync_pending: False,
            dialog_dirty: True,
          ),
          effect.none(),
          [],
        )
        False -> #(
          State(
            ..state,
            bot_tools_picked: list.append(state.bot_tools_picked, [name]),
            bot_tools_seed_defaults: False,
            bot_edit_sync_pending: False,
            dialog_dirty: True,
          ),
          effect.none(),
          [],
        )
      }

    BotMcpToggled(name) ->
      case list.contains(state.bot_mcp_picked, name) {
        True -> #(
          State(
            ..state,
            bot_mcp_picked: list.filter(state.bot_mcp_picked, fn(picked) {
              picked != name
            }),
            bot_edit_sync_pending: False,
            dialog_dirty: True,
          ),
          effect.none(),
          [],
        )
        False -> #(
          State(
            ..state,
            bot_mcp_picked: list.append(state.bot_mcp_picked, [name]),
            bot_edit_sync_pending: False,
            dialog_dirty: True,
          ),
          effect.none(),
          [],
        )
      }

    BotSkillModePicked(mode) -> #(
      State(
        ..state,
        bot_skill_mode: mode,
        bot_edit_sync_pending: False,
        dialog_dirty: True,
      ),
      effect.none(),
      [],
    )

    BotSkillToggled(id) ->
      case list.contains(state.bot_skills_picked, id) {
        True -> #(
          State(
            ..state,
            bot_skills_picked: list.filter(state.bot_skills_picked, fn(picked) {
              picked != id
            }),
            bot_edit_sync_pending: False,
            dialog_dirty: True,
          ),
          effect.none(),
          [],
        )
        False -> #(
          State(
            ..state,
            bot_skills_picked: list.append(state.bot_skills_picked, [id]),
            bot_edit_sync_pending: False,
            dialog_dirty: True,
          ),
          effect.none(),
          [],
        )
      }

    BotToolsDefaults ->
      case state.bot_tools {
        ToolCatalogOk(catalog) -> #(
          State(
            ..state,
            bot_tools_picked: catalog_default_names(catalog),
            bot_tools_seed_defaults: False,
            bot_edit_sync_pending: False,
            dialog_dirty: True,
          ),
          effect.none(),
          [],
        )
        _ -> #(state, effect.none(), [])
      }

    BotToolsAll ->
      // Tick every catalog name. With no settled catalog there is
      // nothing to tick (the buttons render only over the settled
      // list anyway).
      case state.bot_tools {
        ToolCatalogOk(bot_registry.ToolCatalog(tools)) -> #(
          State(
            ..state,
            bot_tools_picked: list.map(tools, fn(t) { t.name }),
            bot_tools_seed_defaults: False,
            bot_edit_sync_pending: False,
            dialog_dirty: True,
          ),
          effect.none(),
          [],
        )
        _ -> #(state, effect.none(), [])
      }

    BotToolsNone -> #(
      State(
        ..state,
        bot_tools_picked: [],
        bot_tools_seed_defaults: False,
        bot_edit_sync_pending: False,
        dialog_dirty: True,
      ),
      effect.none(),
      [],
    )

    // Tool picker filter (wave7-recritique R4): display-only — never
    // alters `bot_tools_picked` and never bumps `dialog_dirty`. Clear
    // rotates `bot_tools_filter_gen` so the uncontrolled input resets
    // cleanly (the chat `.filter-box` pattern).
    BotToolsFilterChanged(query) -> #(
      State(..state, bot_tools_filter: query),
      effect.none(),
      [],
    )

    BotToolsFilterCleared -> #(
      State(
        ..state,
        bot_tools_filter: "",
        bot_tools_filter_gen: state.bot_tools_filter_gen + 1,
      ),
      effect.none(),
      [],
    )

    ErrorDismissed -> #(
      State(
        ..state,
        last_error: None,
        provider_invalid_field: None,
        bot_last_error: None,
        bot_invalid_field: None,
        project_last_error: None,
        project_invalid_field: None,
        plugin_last_error: None,
        mcp_last_error: None,
        user_last_error: None,
        user_add_invalid_field: None,
        account_pw_error: None,
        api_key_error: None,
        api_key_error_in_form: False,
        schedules: settings_schedules.dismiss_error(state.schedules),
      ),
      effect.none(),
      [ErrorCleared],
    )

    StatusDismissed -> #(
      State(
        ..state,
        status_notice: None,
        schedules: settings_schedules.clear_status(state.schedules),
      ),
      effect.none(),
      [],
    )

    PendingOpTimedOut(gen) ->
      case state.pending_op, gen == state.pending_op_gen {
        Some(op), True -> {
          let reason = "operation timed out — please retry"
          let next_gen = state.pending_op_gen + 1
          case op {
            AddingProvider
            | EditingProvider(_)
            | TogglingProvider(_)
            | DeletingProvider(_) -> {
              let next = case op {
                DeletingProvider(id) -> reset_confirm_refs(state, Some(id))
                _ -> state
              }
              #(
                State(
                  ..next,
                  pending_op: None,
                  pending_op_gen: next_gen,
                  status_notice: None,
                  last_error: Some(reason),
                  provider_invalid_field: None,
                ),
                effect.none(),
                [OpFailed("provider operation failed: " <> reason)],
              )
            }
            AddingBot
            | EditingBot(_)
            | TogglingBotInbound(_)
            | DuplicatingBot(_)
            | DeletingBot(_) -> #(
              State(
                ..state,
                pending_op: None,
                pending_op_gen: next_gen,
                bot_confirm: case op {
                  DeletingBot(_) -> None
                  _ -> state.bot_confirm
                },
                status_notice: None,
                bot_last_error: Some(reason),
                bot_invalid_field: None,
              ),
              effect.none(),
              [OpFailed("bot operation failed: " <> reason)],
            )
            AddingProject
            | EditingProject(_)
            | ArchivingProject(_)
            | RestoringProject(_)
            | DeletingProject(_) -> #(
              State(
                ..state,
                pending_op: None,
                pending_op_gen: next_gen,
                project_confirm: case op {
                  DeletingProject(_) -> None
                  _ -> state.project_confirm
                },
                status_notice: None,
                project_last_error: Some(reason),
                project_invalid_field: None,
              ),
              effect.none(),
              [OpFailed("project operation failed: " <> reason)],
            )
            AddingSkill
            | EditingSkill(_)
            | DeletingSkill(_)
            | SavingSkillFile(_, _)
            | DeletingSkillFile(_, _) -> #(
              State(
                ..state,
                pending_op: None,
                pending_op_gen: next_gen,
                skill_confirm: case op {
                  DeletingSkill(_) -> None
                  _ -> state.skill_confirm
                },
                status_notice: None,
                skill_last_error: Some(reason),
                skill_invalid_field: None,
              ),
              effect.none(),
              [OpFailed("skill operation failed: " <> reason)],
            )
            ConfiguringPlugin(_) | TogglingPlugin(_) -> #(
              State(
                ..state,
                pending_op: None,
                pending_op_gen: next_gen,
                status_notice: None,
                plugin_last_error: Some(reason),
              ),
              effect.none(),
              [OpFailed("plugin operation failed: " <> reason)],
            )
            AddingMcp
            | EditingMcp(_)
            | TogglingMcp(_)
            | DeletingMcp(_)
            | DisconnectingMcpOAuth(_) -> #(
              State(
                ..state,
                pending_op: None,
                pending_op_gen: next_gen,
                mcp_confirm: case op {
                  DeletingMcp(_) -> None
                  _ -> state.mcp_confirm
                },
                mcp_oauth_confirm_disconnect: case op {
                  DisconnectingMcpOAuth(_) -> None
                  _ -> state.mcp_oauth_confirm_disconnect
                },
                status_notice: None,
                mcp_last_error: Some(reason),
              ),
              effect.none(),
              [OpFailed("MCP server operation failed: " <> reason)],
            )
            ChangingAccountPassword -> #(
              State(
                ..state,
                pending_op: None,
                pending_op_gen: next_gen,
                account_pw_error: Some("Password change " <> reason <> "."),
                api_key_error: None,
                api_key_error_in_form: False,
                status_notice: None,
              ),
              effect.none(),
              [],
            )
            SigningOutOtherSessions -> #(
              State(
                ..state,
                pending_op: None,
                pending_op_gen: next_gen,
                account_confirm_sign_out_others: False,
                status_notice: None,
              ),
              effect.none(),
              [OpFailed("Could not sign out other sessions: " <> reason)],
            )
            AddingUser -> #(
              State(
                ..state,
                pending_op: None,
                pending_op_gen: next_gen,
                user_last_error: Some("Could not create user: " <> reason),
                status_notice: None,
              ),
              effect.none(),
              [],
            )
            ResettingUserPassword(_) -> #(
              State(
                ..state,
                pending_op: None,
                pending_op_gen: next_gen,
                user_last_error: Some("Could not reset password: " <> reason),
                status_notice: None,
              ),
              effect.none(),
              [],
            )
            DisablingUser(_) -> #(
              State(
                ..state,
                pending_op: None,
                pending_op_gen: next_gen,
                user_confirm_disable: None,
                user_last_error: Some(
                  "Could not update user status: " <> reason,
                ),
                status_notice: None,
              ),
              effect.none(),
              [],
            )
            DeletingUser(_) -> #(
              State(
                ..state,
                pending_op: None,
                pending_op_gen: next_gen,
                user_confirm_delete: None,
                user_last_error: Some("Could not delete user: " <> reason),
                status_notice: None,
              ),
              effect.none(),
              [],
            )
            UpdatingUserRole(_) -> #(
              State(
                ..state,
                pending_op: None,
                pending_op_gen: next_gen,
                user_confirm_role: None,
                user_role_select_gen: state.user_role_select_gen + 1,
                user_last_error: Some("Could not update user role: " <> reason),
                status_notice: None,
              ),
              effect.none(),
              [],
            )
            RevokingApiKey(_, UsersTab) -> #(
              State(
                ..state,
                pending_op: None,
                pending_op_gen: next_gen,
                api_key_confirm_revoke: None,
                user_last_error: Some("Could not revoke API key: " <> reason),
                status_notice: None,
              ),
              effect.none(),
              [],
            )
            RevokingApiKey(_, _) -> #(
              State(
                ..state,
                pending_op: None,
                pending_op_gen: next_gen,
                api_key_confirm_revoke: None,
                account_pw_error: None,
                api_key_error: Some("Could not revoke API key: " <> reason),
                api_key_error_in_form: False,
                status_notice: None,
              ),
              effect.none(),
              [],
            )
          }
        }
        _, _ -> #(state, effect.none(), [])
      }

    Settled(gen, reply) ->
      case gen == state.pending_op_gen {
        True ->
          update(
            state,
            reply,
            principal,
            store,
            providers,
            bots,
            plugins,
            mcp,
            projects,
            skills,
            models_timeout_ms,
          )
        False -> #(state, effect.none(), stale_reply_signals(reply))
      }

    BotToolsLoaded(catalog) -> {
      // Settles the one picker slot (add and edit are mutually
      // exclusive). Picked ticks are preserved unless the user flipped
      // Custom tools OFF → ON while the catalog was still loading with
      // no ticks selected yet (`bot_tools_seed_defaults`), in which case
      // we pre-check deployment defaults now (`F3`).
      let picked = case
        state.bot_tools_seed_defaults
        && state.bot_tools_custom
        && state.bot_tools_picked == []
      {
        True -> catalog_default_names(catalog)
        False -> state.bot_tools_picked
      }
      #(
        State(
          ..state,
          bot_tools: ToolCatalogOk(catalog),
          bot_tools_picked: picked,
          bot_tools_seed_defaults: False,
        ),
        effect.none(),
        [],
      )
    }

    BotToolsFetchFailed ->
      // The picker degrades to the free-text field (the combobox's
      // graceful-degradation rule); the next form open retries.
      #(
        State(
          ..state,
          bot_tools: ToolCatalogFailed,
          bot_tools_seed_defaults: False,
        ),
        effect.none(),
        [],
      )

    // ---- Plugins (docs/plans/completed/plugin-config.md, Phase 3) ----
    PluginEditToggled(name) ->
      case state.pending_op {
        Some(ConfiguringPlugin(n)) if n == name -> #(state, effect.none(), [])
        _ ->
          case state.plugin_edit == Some(name) {
            True ->
              guard_close(state, DiscardClose(PluginEditToggled(name)), fn(s) {
                #(stand_down_forms(s), effect.none(), [])
              })
            False -> #(
              State(..stand_down_forms(state), plugin_edit: Some(name)),
              effect.none(),
              [ErrorCleared],
            )
          }
      }

    PluginEditCancelled(name) ->
      guard_close(state, DiscardClose(PluginEditCancelled(name)), fn(s) {
        #(
          State(
            ..s,
            plugin_edit: None,
            plugin_edit_enabled_draft: None,
            edit_plugin_gen: bump_if(
              s.edit_plugin_gen,
              option.is_some(s.plugin_edit),
            ),
            dialog_dirty: False,
            discard_pending: None,
            plugin_last_error: None,
          ),
          effect.none(),
          [],
        )
      })

    PluginEditEnabledToggled(enabled) ->
      case state.plugin_edit {
        Some(_) -> #(
          State(
            ..state,
            plugin_edit_enabled_draft: Some(enabled),
            dialog_dirty: True,
          ),
          effect.none(),
          [],
        )
        None -> #(state, effect.none(), [])
      }

    PluginEnabledToggled(name, enabled) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          let next_gen = state.pending_op_gen + 1
          #(
            State(
              ..state,
              pending_op: Some(TogglingPlugin(name)),
              pending_op_gen: next_gen,
              plugin_last_error: None,
              status_notice: None,
            ),
            effect.batch([
              toggle_plugin_effect(plugins, next_gen, name, enabled),
              pending_op_watchdog_effect(next_gen),
            ]),
            [ErrorCleared],
          )
        }
      }

    PluginConfigureSubmitted(name, params) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          let next_gen = state.pending_op_gen + 1
          #(
            State(
              ..state,
              pending_op: Some(ConfiguringPlugin(name)),
              pending_op_gen: next_gen,
              plugin_last_error: None,
              status_notice: None,
            ),
            effect.batch([
              configure_plugin_effect(plugins, next_gen, name, params),
              pending_op_watchdog_effect(next_gen),
            ]),
            [ErrorCleared],
          )
        }
      }

    PluginConfigured(name, Ok(info)) -> {
      let #(next_bot_tools, catalog_eff) =
        refresh_bot_tools_after_plugin(state, bots)
      let closing_this = state.plugin_edit == Some(name)
      #(
        State(
          // Close ONLY when this plugin's own dialog is still open; an
          // unrelated dialog (another plugin, bot, or provider) survives.
          ..state,
          plugin_edit: case closing_this {
            True -> None
            False -> state.plugin_edit
          },
          plugin_edit_enabled_draft: case closing_this {
            True -> None
            False -> state.plugin_edit_enabled_draft
          },
          edit_plugin_gen: bump_if(state.edit_plugin_gen, closing_this),
          dialog_dirty: case closing_this {
            True -> False
            False -> state.dialog_dirty
          },
          discard_pending: case closing_this {
            True -> None
            False -> state.discard_pending
          },
          plugin_last_error: None,
          pending_op: None,
          bot_tools: next_bot_tools,
          status_notice: Some(named_notice("Plugin", info.title, "saved")),
        ),
        catalog_eff,
        [PluginsChanged, ErrorCleared],
      )
    }

    PluginConfigured(_name, Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        status_notice: None,
        plugin_last_error: Some(reason),
      ),
      effect.none(),
      [OpFailed("plugin operation failed: " <> reason)],
    )

    PluginToggled(_name, enabled, Ok(info)) -> {
      let verb = case enabled {
        True -> "enabled"
        False -> "disabled"
      }
      let #(next_bot_tools, catalog_eff) =
        refresh_bot_tools_after_plugin(state, bots)
      #(
        State(
          ..state,
          pending_op: None,
          plugin_last_error: None,
          bot_tools: next_bot_tools,
          status_notice: Some(named_notice("Plugin", info.title, verb)),
        ),
        catalog_eff,
        [PluginsChanged, ErrorCleared],
      )
    }

    PluginToggled(_name, _enabled, Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        status_notice: None,
        plugin_last_error: Some(reason),
      ),
      effect.none(),
      [OpFailed("plugin operation failed: " <> reason)],
    )

    // ---- MCP servers (docs/plans/completed/plugin-config.md, Phase 4) ----
    McpAddToggled ->
      case state.pending_op {
        Some(AddingMcp) -> #(state, effect.none(), [])
        _ ->
          case state.mcp_open {
            True ->
              guard_close(state, DiscardClose(McpAddToggled), fn(s) {
                #(stand_down_forms(s), effect.none(), [])
              })
            False -> #(
              State(..stand_down_forms(state), mcp_open: True),
              effect.none(),
              [ErrorCleared],
            )
          }
      }

    McpAddCancelled ->
      guard_close(state, DiscardClose(McpAddCancelled), fn(s) {
        #(stand_down_forms(s), effect.none(), [])
      })

    McpAddTransportChanged(transport) ->
      case transport == state.mcp_add_transport {
        True -> #(state, effect.none(), [])
        False -> #(
          State(
            ..state,
            mcp_add_transport: transport,
            dialog_dirty: True,
            mcp_last_error: None,
          ),
          effect.none(),
          [],
        )
      }

    McpAddAuthModeChanged(auth_mode) ->
      case auth_mode == state.mcp_add_auth_mode {
        True -> #(state, effect.none(), [])
        False -> #(
          State(
            ..state,
            mcp_add_auth_mode: auth_mode,
            dialog_dirty: True,
            mcp_last_error: None,
          ),
          effect.none(),
          [],
        )
      }

    McpEditToggled(name, stored_transport) ->
      case state.pending_op {
        Some(EditingMcp(n)) if n == name -> #(state, effect.none(), [])
        _ ->
          case state.mcp_edit == Some(name) {
            True ->
              guard_close(
                state,
                DiscardClose(McpEditToggled(name, stored_transport)),
                fn(s) { #(stand_down_forms(s), effect.none(), []) },
              )
            False -> #(
              State(
                ..stand_down_forms(state),
                mcp_edit: Some(name),
                mcp_edit_stored_transport: Some(stored_transport),
              ),
              effect.none(),
              [ErrorCleared],
            )
          }
      }

    McpEditCancelled(name) ->
      guard_close(state, DiscardClose(McpEditCancelled(name)), fn(s) {
        #(stand_down_forms(s), effect.none(), [])
      })

    McpEditTransportChanged(transport) ->
      case state.mcp_edit_transport == Some(transport) {
        True -> #(state, effect.none(), [])
        False -> #(
          State(
            ..state,
            mcp_edit_transport: Some(transport),
            mcp_oauth_confirm_disconnect: None,
            dialog_dirty: True,
            mcp_last_error: None,
          ),
          effect.none(),
          [],
        )
      }

    McpEditAuthModeChanged(auth_mode) ->
      case state.mcp_edit_auth_mode == Some(auth_mode) {
        True -> #(state, effect.none(), [])
        False -> #(
          State(
            ..state,
            mcp_edit_auth_mode: Some(auth_mode),
            mcp_oauth_confirm_disconnect: None,
            dialog_dirty: True,
            mcp_last_error: None,
          ),
          effect.none(),
          [],
        )
      }

    McpOAuthDisconnectArmed(name) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> #(
          State(..state, mcp_oauth_confirm_disconnect: Some(name)),
          effect.none(),
          [],
        )
      }

    McpOAuthDisconnectCancelled -> #(
      State(..state, mcp_oauth_confirm_disconnect: None),
      effect.none(),
      [],
    )

    McpOAuthDisconnectRequested(name) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          let next_gen = state.pending_op_gen + 1
          #(
            State(
              ..state,
              pending_op: Some(DisconnectingMcpOAuth(name)),
              pending_op_gen: next_gen,
              mcp_last_error: None,
              status_notice: None,
            ),
            effect.batch([
              disconnect_mcp_oauth_effect(mcp, next_gen, name),
              pending_op_watchdog_effect(next_gen),
            ]),
            [ErrorCleared],
          )
        }
      }

    McpOAuthDisconnected(_name, Ok(info)) -> {
      let #(next_bot_tools, catalog_eff) =
        refresh_bot_tools_after_plugin(state, bots)
      #(
        State(
          ..state,
          pending_op: None,
          mcp_oauth_confirm_disconnect: None,
          mcp_last_error: None,
          bot_tools: next_bot_tools,
          status_notice: Some(named_notice(
            "MCP server",
            info.name,
            "disconnected",
          )),
        ),
        catalog_eff,
        [McpChanged, ErrorCleared],
      )
    }

    McpOAuthDisconnected(_name, Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        mcp_oauth_confirm_disconnect: None,
        status_notice: None,
        mcp_last_error: Some(reason),
      ),
      effect.none(),
      [OpFailed("MCP server operation failed: " <> reason)],
    )

    McpDeleteArmed(name) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> #(
          State(..stand_down_forms(state), mcp_confirm: Some(name)),
          effect.none(),
          [],
        )
      }

    McpDeleteCancelled -> #(
      State(..state, mcp_confirm: None),
      effect.none(),
      [],
    )

    McpDeleteConfirmed(name) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          let next_gen = state.pending_op_gen + 1
          #(
            State(
              ..state,
              pending_op: Some(DeletingMcp(name)),
              pending_op_gen: next_gen,
              mcp_last_error: None,
              status_notice: None,
            ),
            effect.batch([
              delete_mcp_effect(mcp, next_gen, name),
              pending_op_watchdog_effect(next_gen),
            ]),
            [ErrorCleared],
          )
        }
      }

    McpEnabledToggled(name, enabled) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          let next_gen = state.pending_op_gen + 1
          #(
            State(
              ..state,
              pending_op: Some(TogglingMcp(name)),
              pending_op_gen: next_gen,
              mcp_last_error: None,
              status_notice: None,
            ),
            effect.batch([
              toggle_mcp_effect(mcp, next_gen, name, enabled),
              pending_op_watchdog_effect(next_gen),
            ]),
            [ErrorCleared],
          )
        }
      }

    McpAddSubmitted(Error(reason)) -> #(
      State(
        ..state,
        mcp_last_error: Some(reason),
        mcp_invalid_field: classify_mcp_error(reason, True),
        status_notice: None,
      ),
      effect.none(),
      [OpFailed("MCP server operation failed: " <> reason)],
    )

    McpAddSubmitted(Ok(params)) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          let next_gen = state.pending_op_gen + 1
          #(
            State(
              ..state,
              pending_op: Some(AddingMcp),
              pending_op_gen: next_gen,
              mcp_last_error: None,
              mcp_invalid_field: None,
              status_notice: None,
            ),
            effect.batch([
              add_mcp_effect(mcp, next_gen, params),
              pending_op_watchdog_effect(next_gen),
            ]),
            [ErrorCleared],
          )
        }
      }

    McpEditSubmitted(_name, Error(reason)) -> #(
      State(
        ..state,
        mcp_last_error: Some(reason),
        mcp_invalid_field: classify_mcp_error(reason, False),
        status_notice: None,
      ),
      effect.none(),
      [OpFailed("MCP server operation failed: " <> reason)],
    )

    McpEditSubmitted(name, Ok(params)) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          let next_gen = state.pending_op_gen + 1
          #(
            State(
              ..state,
              pending_op: Some(EditingMcp(name)),
              pending_op_gen: next_gen,
              mcp_last_error: None,
              mcp_invalid_field: None,
              status_notice: None,
            ),
            effect.batch([
              update_mcp_effect(mcp, next_gen, name, params),
              pending_op_watchdog_effect(next_gen),
            ]),
            [ErrorCleared],
          )
        }
      }

    McpAdded(Ok(info)) -> {
      let #(next_bot_tools, catalog_eff) =
        refresh_bot_tools_after_plugin(state, bots)
      let closing_add = state.mcp_open
      #(
        State(
          ..state,
          mcp_open: False,
          add_mcp_form_gen: bump_if(state.add_mcp_form_gen, closing_add),
          mcp_add_transport: case closing_add {
            True -> StdioTransport
            False -> state.mcp_add_transport
          },
          mcp_add_auth_mode: case closing_add {
            True -> StaticHeaders
            False -> state.mcp_add_auth_mode
          },
          dialog_dirty: case closing_add {
            True -> False
            False -> state.dialog_dirty
          },
          discard_pending: case closing_add {
            True -> None
            False -> state.discard_pending
          },
          mcp_last_error: None,
          mcp_invalid_field: None,
          pending_op: None,
          bot_tools: next_bot_tools,
          status_notice: Some(named_notice("MCP server", info.name, "added")),
        ),
        catalog_eff,
        [McpChanged, ErrorCleared],
      )
    }

    McpAdded(Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        status_notice: None,
        mcp_last_error: Some(reason),
        mcp_invalid_field: classify_mcp_error(reason, True),
      ),
      effect.none(),
      [OpFailed("MCP server operation failed: " <> reason)],
    )

    McpUpdated(name, Ok(info)) -> {
      let #(next_bot_tools, catalog_eff) =
        refresh_bot_tools_after_plugin(state, bots)
      let closing_this = state.mcp_edit == Some(name)
      #(
        State(
          ..state,
          mcp_edit: case closing_this {
            True -> None
            False -> state.mcp_edit
          },
          edit_mcp_gen: bump_if(state.edit_mcp_gen, closing_this),
          mcp_edit_transport: case closing_this {
            True -> None
            False -> state.mcp_edit_transport
          },
          mcp_edit_auth_mode: case closing_this {
            True -> None
            False -> state.mcp_edit_auth_mode
          },
          mcp_edit_stored_transport: case closing_this {
            True -> None
            False -> state.mcp_edit_stored_transport
          },
          dialog_dirty: case closing_this {
            True -> False
            False -> state.dialog_dirty
          },
          discard_pending: case closing_this {
            True -> None
            False -> state.discard_pending
          },
          mcp_last_error: None,
          mcp_invalid_field: None,
          pending_op: None,
          bot_tools: next_bot_tools,
          status_notice: Some(named_notice("MCP server", info.name, "saved")),
        ),
        catalog_eff,
        [McpChanged, ErrorCleared],
      )
    }

    McpUpdated(_name, Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        status_notice: None,
        mcp_last_error: Some(reason),
        mcp_invalid_field: classify_mcp_error(reason, False),
      ),
      effect.none(),
      [OpFailed("MCP server operation failed: " <> reason)],
    )

    McpToggled(_name, enabled, Ok(info)) -> {
      let verb = case enabled {
        True -> "enabled"
        False -> "disabled"
      }
      let #(next_bot_tools, catalog_eff) =
        refresh_bot_tools_after_plugin(state, bots)
      #(
        State(
          ..state,
          pending_op: None,
          mcp_last_error: None,
          bot_tools: next_bot_tools,
          status_notice: Some(named_notice("MCP server", info.name, verb)),
        ),
        catalog_eff,
        [McpChanged, ErrorCleared],
      )
    }

    McpToggled(_name, _enabled, Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        status_notice: None,
        mcp_last_error: Some(reason),
      ),
      effect.none(),
      [OpFailed("MCP server operation failed: " <> reason)],
    )

    McpDeleted(name, Ok(Nil)) -> {
      let #(next_bot_tools, catalog_eff) =
        refresh_bot_tools_after_plugin(state, bots)
      #(
        State(
          ..state,
          pending_op: None,
          mcp_confirm: None,
          mcp_last_error: None,
          bot_tools: next_bot_tools,
          status_notice: Some(named_notice("MCP server", name, "deleted")),
        ),
        catalog_eff,
        [McpChanged, ErrorCleared],
      )
    }

    McpDeleted(_name, Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        mcp_confirm: None,
        status_notice: None,
        mcp_last_error: Some(reason),
      ),
      effect.none(),
      [OpFailed("MCP server operation failed: " <> reason)],
    )

    // ---- Account (self-service, all roles) ----
    AccountPasswordSubmitted(current, next_pw, confirm) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None ->
          case principal.account_id {
            None -> #(
              State(
                ..state,
                account_pw_error: Some(
                  "Password change is unavailable for static token sessions.",
                ),
                api_key_error: None,
                api_key_error_in_form: False,
              ),
              effect.none(),
              [],
            )
            Some(account_id) ->
              case auth.valid_password(next_pw), next_pw == confirm {
                Error(msg), _ -> #(
                  State(
                    ..state,
                    account_pw_error: Some(msg),
                    api_key_error: None,
                    api_key_error_in_form: False,
                  ),
                  effect.none(),
                  [],
                )
                Ok(Nil), False -> #(
                  State(
                    ..state,
                    account_pw_error: Some("New passwords do not match."),
                    api_key_error: None,
                    api_key_error_in_form: False,
                  ),
                  effect.none(),
                  [],
                )
                Ok(Nil), True -> {
                  let keep_session = case principal.method {
                    auth.SessionCookie(sid) -> Some(sid)
                    auth.StaticToken | auth.ApiKey(_) -> None
                  }
                  let eff =
                    effect.from(fn(dispatch) {
                      process.spawn_unlinked(fn() {
                        let outcome = case
                          rescue.rescue(fn() {
                            case store.get_account(account_id) {
                              Error(err) ->
                                Error("Could not load account: " <> err)
                              Ok(None) -> Error("Account not found.")
                              Ok(Some(acct)) ->
                                case
                                  auth.verify_password(
                                    current,
                                    acct.password_hash,
                                  )
                                {
                                  False ->
                                    Error("Current password is incorrect.")
                                  True ->
                                    case auth.hash_password(next_pw) {
                                      Error(err) -> Error(err)
                                      Ok(new_hash) -> {
                                        let now_s = timing.wall_now_s()
                                        case
                                          store.update_account_password(
                                            account_id,
                                            new_hash,
                                            now_s,
                                          )
                                        {
                                          Error(err) ->
                                            Error(
                                              "Could not update password: "
                                              <> err,
                                            )
                                          Ok(False) ->
                                            Error("Account not found.")
                                          Ok(True) ->
                                            case keep_session {
                                              Some(sid) ->
                                                case
                                                  store.delete_other_account_sessions(
                                                    account_id,
                                                    sid,
                                                  )
                                                {
                                                  Ok(Nil) -> Ok(Nil)
                                                  Error(err) ->
                                                    Error(
                                                      "Password updated, but could not sign out other sessions: "
                                                      <> err,
                                                    )
                                                }
                                              None ->
                                                case
                                                  store.delete_account_sessions_for_account(
                                                    account_id,
                                                  )
                                                {
                                                  Ok(Nil) -> Ok(Nil)
                                                  Error(err) ->
                                                    Error(
                                                      "Password updated, but could not sign out browser sessions: "
                                                      <> err,
                                                    )
                                                }
                                            }
                                        }
                                      }
                                    }
                                }
                            }
                          })
                        {
                          Ok(res) -> res
                          Error(_) -> Error("Store is unavailable.")
                        }
                        dispatch(AccountPasswordChanged(outcome))
                      })
                      Nil
                    })
                  arm_pending(
                    State(
                      ..state,
                      account_pw_error: None,
                      api_key_error: None,
                      api_key_error_in_form: False,
                    ),
                    ChangingAccountPassword,
                    eff,
                  )
                }
              }
          }
      }

    AccountPasswordChanged(Ok(Nil)) -> #(
      State(
        ..state,
        pending_op: None,
        account_pw_error: None,
        account_pw_form_gen: state.account_pw_form_gen + 1,
        status_notice: Some(
          "Password updated. Other sessions have been signed out.",
        ),
      ),
      effect.none(),
      [],
    )

    AccountPasswordChanged(Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        account_pw_error: Some(reason),
        api_key_error: None,
        api_key_error_in_form: False,
        status_notice: None,
      ),
      effect.none(),
      [],
    )

    AccountSignOutOthersArmed ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> #(
          State(..state, account_confirm_sign_out_others: True),
          effect.none(),
          [],
        )
      }

    AccountSignOutOthersCancelled -> #(
      State(..state, account_confirm_sign_out_others: False),
      effect.none(),
      [],
    )

    AccountSignOutOthersClicked ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None ->
          case principal.account_id, principal.method {
            Some(account_id), auth.SessionCookie(sid) -> {
              let eff =
                effect.from(fn(dispatch) {
                  process.spawn_unlinked(fn() {
                    let res = case
                      rescue.rescue(fn() {
                        store.delete_other_account_sessions(account_id, sid)
                      })
                    {
                      Ok(r) -> r
                      Error(_) -> Error("store is unavailable")
                    }
                    dispatch(AccountOtherSessionsCleared(res))
                  })
                  Nil
                })
              arm_pending(state, SigningOutOtherSessions, eff)
            }
            _, _ -> #(state, effect.none(), [])
          }
      }

    AccountOtherSessionsCleared(Ok(Nil)) -> #(
      State(
        ..state,
        pending_op: None,
        account_confirm_sign_out_others: False,
        status_notice: Some("All other sessions have been signed out."),
      ),
      effect.none(),
      [ErrorCleared],
    )

    AccountOtherSessionsCleared(Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        account_confirm_sign_out_others: False,
        status_notice: None,
      ),
      effect.none(),
      [OpFailed("Could not sign out other sessions: " <> reason)],
    )

    // ---- Users (admin-only) ----
    UserAddToggled ->
      case state.pending_op {
        Some(AddingUser) -> #(state, effect.none(), [])
        _ ->
          case state.user_add_open {
            True ->
              guard_close(state, DiscardClose(UserAddToggled), fn(state) {
                #(stand_down_forms(state), effect.none(), [])
              })
            False -> #(
              State(
                ..stand_down_forms(state),
                user_add_open: True,
                user_last_error: None,
              ),
              effect.none(),
              [],
            )
          }
      }

    UserAddCancelled ->
      case state.pending_op {
        Some(AddingUser) -> #(state, effect.none(), [])
        _ ->
          guard_close(state, DiscardClose(UserAddCancelled), fn(s) {
            #(stand_down_forms(s), effect.none(), [])
          })
      }

    UserAddSubmitted(raw_username, role_raw, password) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None ->
          case
            auth.valid_username(raw_username),
            auth.role_from_string(role_raw),
            auth.valid_password(password)
          {
            Error(msg), _, _ -> #(
              State(
                ..state,
                user_last_error: Some(msg),
                user_add_invalid_field: Some(UserAddUsernameField),
              ),
              effect.none(),
              [],
            )
            Ok(_), Error(msg), _ -> #(
              State(
                ..state,
                user_last_error: Some(msg),
                user_add_invalid_field: Some(UserAddRoleField),
              ),
              effect.none(),
              [],
            )
            Ok(_), Ok(_), Error(msg) -> #(
              State(
                ..state,
                user_last_error: Some(msg),
                user_add_invalid_field: Some(UserAddPasswordField),
              ),
              effect.none(),
              [],
            )
            Ok(username), Ok(role), Ok(Nil) -> {
              let eff =
                effect.from(fn(dispatch) {
                  process.spawn_unlinked(fn() {
                    let outcome = case
                      rescue.rescue(fn() {
                        case auth.hash_password(password) {
                          Error(err) -> Error(err)
                          Ok(pw_hash) -> {
                            let now_s = timing.wall_now_s()
                            let account =
                              auth.Account(
                                id: auth.mint_account_id(),
                                username: username,
                                password_hash: pw_hash,
                                role: role,
                                disabled_at: None,
                                created_at: now_s,
                                updated_at: now_s,
                              )
                            store.insert_account(account)
                          }
                        }
                      })
                    {
                      Ok(r) -> r
                      Error(_) -> Error("store is unavailable")
                    }
                    dispatch(UserCreated(username, outcome))
                  })
                  Nil
                })
              arm_pending(
                State(
                  ..state,
                  user_last_error: None,
                  user_add_invalid_field: None,
                ),
                AddingUser,
                eff,
              )
            }
          }
      }

    UserCreated(username, Ok(Nil)) -> #(
      State(
        ..state,
        pending_op: None,
        user_add_open: False,
        user_add_form_gen: state.user_add_form_gen + 1,
        dialog_dirty: False,
        discard_pending: None,
        user_last_error: None,
        user_add_invalid_field: None,
        status_notice: Some(named_notice("User", username, "created")),
      ),
      effect.none(),
      [AccountsChanged, ErrorCleared],
    )

    UserCreated(_username, Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        user_last_error: Some(reason),
        user_add_invalid_field: classify_user_add_error(reason),
        status_notice: None,
      ),
      effect.none(),
      [],
    )

    UserRoleChanged(id, role_raw) ->
      case option.is_some(state.pending_op) {
        True -> #(state, effect.none(), [])
        False ->
          case principal.account_id == Some(id) {
            True -> #(
              State(
                ..state,
                user_last_error: Some("You cannot change your own role."),
              ),
              effect.none(),
              [],
            )
            False ->
              case auth.role_from_string(role_raw) {
                Error(msg) -> #(
                  State(..state, user_last_error: Some(msg)),
                  effect.none(),
                  [],
                )
                Ok(role) -> {
                  let switching_user = case state.user_confirm_role {
                    Some(#(prev_id, _)) if prev_id != id -> True
                    _ -> False
                  }
                  #(
                    State(
                      ..state,
                      user_confirm_role: Some(#(id, role)),
                      user_role_select_gen: bump_if(
                        state.user_role_select_gen,
                        switching_user,
                      ),
                      user_confirm_disable: None,
                      user_confirm_delete: None,
                      user_reset_pw_for: None,
                      user_reset_pw_gen: bump_if(
                        state.user_reset_pw_gen,
                        option.is_some(state.user_reset_pw_for),
                      ),
                      user_last_error: None,
                    ),
                    effect.none(),
                    [],
                  )
                }
              }
          }
      }

    UserRoleCancelled -> #(
      State(
        ..state,
        user_confirm_role: None,
        user_role_select_gen: state.user_role_select_gen + 1,
        user_last_error: None,
      ),
      effect.none(),
      [],
    )

    UserRoleConfirmed(id, role) ->
      case option.is_some(state.pending_op) {
        True -> #(state, effect.none(), [])
        False ->
          case principal.account_id == Some(id) {
            True -> #(
              State(
                ..state,
                user_confirm_role: None,
                user_role_select_gen: bump_if(
                  state.user_role_select_gen,
                  option.is_some(state.user_confirm_role),
                ),
                user_last_error: Some("You cannot change your own role."),
              ),
              effect.none(),
              [],
            )
            False -> {
              let eff =
                effect.from(fn(dispatch) {
                  process.spawn_unlinked(fn() {
                    let res = case
                      rescue.rescue(fn() {
                        store.update_account_role(id, role, timing.wall_now_s())
                      })
                    {
                      Ok(r) -> r
                      Error(_) -> Error("store is unavailable")
                    }
                    dispatch(UserRoleUpdated(id, res))
                  })
                  Nil
                })
              arm_pending(
                State(..state, user_last_error: None),
                UpdatingUserRole(id),
                eff,
              )
            }
          }
      }

    UserRoleUpdated(_id, Ok(True)) -> #(
      State(
        ..state,
        pending_op: None,
        user_confirm_role: None,
        user_last_error: None,
        status_notice: Some("User role updated."),
      ),
      effect.none(),
      [AccountsChanged, ErrorCleared],
    )

    UserRoleUpdated(_id, Ok(False)) -> #(
      State(
        ..state,
        pending_op: None,
        user_confirm_role: None,
        user_role_select_gen: state.user_role_select_gen + 1,
        user_last_error: Some("Cannot demote the last active admin account."),
        status_notice: None,
      ),
      effect.none(),
      [AccountsChanged],
    )

    UserRoleUpdated(_id, Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        user_confirm_role: None,
        user_role_select_gen: state.user_role_select_gen + 1,
        user_last_error: Some(reason),
        status_notice: None,
      ),
      effect.none(),
      [],
    )

    UserDisableArmed(id) ->
      case
        principal.account_id == Some(id) || option.is_some(state.pending_op)
      {
        True -> #(state, effect.none(), [])
        False -> #(
          State(
            ..state,
            user_confirm_disable: Some(id),
            user_confirm_delete: None,
            user_confirm_role: None,
            user_role_select_gen: bump_if(
              state.user_role_select_gen,
              option.is_some(state.user_confirm_role),
            ),
            user_reset_pw_for: None,
            user_reset_pw_gen: bump_if(
              state.user_reset_pw_gen,
              option.is_some(state.user_reset_pw_for),
            ),
            user_last_error: None,
          ),
          effect.none(),
          [],
        )
      }

    UserDisableCancelled -> #(
      State(..state, user_confirm_disable: None),
      effect.none(),
      [],
    )

    UserDisableToggled(id, disable) ->
      case
        { disable && principal.account_id == Some(id) }
        || option.is_some(state.pending_op)
      {
        True -> #(state, effect.none(), [])
        False -> {
          let eff =
            effect.from(fn(dispatch) {
              process.spawn_unlinked(fn() {
                let res = case
                  rescue.rescue(fn() {
                    let now_s = timing.wall_now_s()
                    case disable {
                      True -> store.disable_account(id, now_s)
                      False -> store.enable_account(id, now_s)
                    }
                  })
                {
                  Ok(r) -> r
                  Error(_) -> Error("store is unavailable")
                }
                dispatch(UserDisableUpdated(id, disable, res))
              })
              Nil
            })
          arm_pending(
            State(..state, user_last_error: None),
            DisablingUser(id),
            eff,
          )
        }
      }

    UserDisableUpdated(_id, disabled, Ok(True)) -> #(
      State(
        ..state,
        pending_op: None,
        user_confirm_disable: None,
        user_last_error: None,
        status_notice: Some(case disabled {
          True -> "User disabled and active sessions revoked."
          False -> "User enabled."
        }),
      ),
      effect.none(),
      [AccountsChanged, ErrorCleared],
    )

    UserDisableUpdated(_id, _disabled, Ok(False)) -> #(
      State(
        ..state,
        pending_op: None,
        user_confirm_disable: None,
        user_last_error: Some("Cannot disable the last active admin account."),
        status_notice: None,
      ),
      effect.none(),
      [AccountsChanged],
    )

    UserDisableUpdated(_id, _disabled, Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        user_confirm_disable: None,
        user_last_error: Some(reason),
        status_notice: None,
      ),
      effect.none(),
      [],
    )

    UserResetPwToggled(id) -> #(
      State(
        ..state,
        user_reset_pw_for: case state.user_reset_pw_for == Some(id) {
          True -> None
          False -> Some(id)
        },
        user_reset_pw_gen: state.user_reset_pw_gen + 1,
        user_confirm_role: None,
        user_role_select_gen: bump_if(
          state.user_role_select_gen,
          option.is_some(state.user_confirm_role),
        ),
        user_last_error: None,
      ),
      effect.none(),
      [],
    )

    UserResetPwCancelled -> #(
      State(
        ..state,
        user_reset_pw_for: None,
        user_reset_pw_gen: state.user_reset_pw_gen + 1,
        user_last_error: None,
      ),
      effect.none(),
      [],
    )

    UserResetPwSubmitted(id, password) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None ->
          case auth.valid_password(password) {
            Error(msg) -> #(
              State(..state, user_last_error: Some(msg)),
              effect.none(),
              [],
            )
            Ok(Nil) -> {
              let eff =
                effect.from(fn(dispatch) {
                  process.spawn_unlinked(fn() {
                    let res = case
                      rescue.rescue(fn() {
                        case auth.hash_password(password) {
                          Error(err) -> Error(err)
                          Ok(pw_hash) ->
                            case
                              store.update_account_password(
                                id,
                                pw_hash,
                                timing.wall_now_s(),
                              )
                            {
                              Error(err) -> Error(err)
                              Ok(False) -> Ok(False)
                              Ok(True) ->
                                case
                                  store.delete_account_sessions_for_account(id)
                                {
                                  Ok(Nil) -> Ok(True)
                                  Error(err) ->
                                    Error(
                                      "Password reset, but could not revoke sessions: "
                                      <> err,
                                    )
                                }
                            }
                        }
                      })
                    {
                      Ok(r) -> r
                      Error(_) -> Error("store is unavailable")
                    }
                    dispatch(UserPasswordReset(id, res))
                  })
                  Nil
                })
              arm_pending(
                State(..state, user_last_error: None),
                ResettingUserPassword(id),
                eff,
              )
            }
          }
      }

    UserPasswordReset(_id, Ok(True)) -> #(
      State(
        ..state,
        pending_op: None,
        user_reset_pw_for: None,
        user_reset_pw_gen: state.user_reset_pw_gen + 1,
        user_last_error: None,
        status_notice: Some("Password reset and existing sessions revoked."),
      ),
      effect.none(),
      [AccountsChanged, ErrorCleared],
    )

    UserPasswordReset(_id, Ok(False)) -> #(
      State(
        ..state,
        pending_op: None,
        user_last_error: Some("User account not found."),
        status_notice: None,
      ),
      effect.none(),
      [AccountsChanged],
    )

    UserPasswordReset(_id, Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        user_last_error: Some(reason),
        status_notice: None,
      ),
      effect.none(),
      [],
    )

    UserDeleteArmed(id) ->
      case
        principal.account_id == Some(id) || option.is_some(state.pending_op)
      {
        True -> #(state, effect.none(), [])
        False -> #(
          State(
            ..state,
            user_confirm_delete: Some(id),
            user_confirm_disable: None,
            user_confirm_role: None,
            user_role_select_gen: bump_if(
              state.user_role_select_gen,
              option.is_some(state.user_confirm_role),
            ),
            user_reset_pw_for: None,
            user_reset_pw_gen: bump_if(
              state.user_reset_pw_gen,
              option.is_some(state.user_reset_pw_for),
            ),
            user_last_error: None,
          ),
          effect.none(),
          [],
        )
      }

    UserDeleteCancelled -> #(
      State(..state, user_confirm_delete: None),
      effect.none(),
      [],
    )

    UserDeleteConfirmed(id) ->
      case
        principal.account_id == Some(id) || option.is_some(state.pending_op)
      {
        True -> #(state, effect.none(), [])
        False -> {
          let eff =
            effect.from(fn(dispatch) {
              process.spawn_unlinked(fn() {
                let res = case
                  rescue.rescue(fn() { store.delete_account(id) })
                {
                  Ok(r) -> r
                  Error(_) -> Error("store is unavailable")
                }
                dispatch(UserDeleted(id, res))
              })
              Nil
            })
          arm_pending(
            State(..state, user_last_error: None),
            DeletingUser(id),
            eff,
          )
        }
      }

    UserDeleted(id, Ok(True)) -> #(
      State(
        ..state,
        pending_op: None,
        user_confirm_delete: case state.user_confirm_delete == Some(id) {
          True -> None
          False -> state.user_confirm_delete
        },
        user_last_error: None,
        status_notice: Some("User deleted."),
      ),
      effect.none(),
      [AccountsChanged, ErrorCleared],
    )

    UserDeleted(id, Ok(False)) -> #(
      State(
        ..state,
        pending_op: None,
        user_confirm_delete: case state.user_confirm_delete == Some(id) {
          True -> None
          False -> state.user_confirm_delete
        },
        user_last_error: Some("Cannot delete the last active admin account."),
        status_notice: None,
      ),
      effect.none(),
      [AccountsChanged],
    )

    UserDeleted(id, Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        user_confirm_delete: case state.user_confirm_delete == Some(id) {
          True -> None
          False -> state.user_confirm_delete
        },
        user_last_error: Some(reason),
        status_notice: None,
      ),
      effect.none(),
      [],
    )

    // ---- Scoped API keys (Account self-service + Users admin revoke) ----
    AccountApiKeySubmitted(raw_name, role_raw, expiry_days_raw) ->
      case state.api_key_creating {
        True -> #(state, effect.none(), [])
        False ->
          case principal.account_id {
            None -> #(
              State(
                ..state,
                account_pw_error: None,
                api_key_error: Some(
                  "API key creation is unavailable for static token sessions.",
                ),
                api_key_error_in_form: False,
              ),
              effect.none(),
              [],
            )
            Some(account_id) -> {
              let now_s = timing.wall_now_s()
              case
                auth.valid_api_key_name(raw_name),
                auth.role_from_string(role_raw),
                parse_api_key_expiry(expiry_days_raw, now_s)
              {
                Error(msg), _, _ -> #(
                  State(
                    ..state,
                    account_pw_error: None,
                    api_key_error: Some(msg),
                    api_key_error_in_form: True,
                  ),
                  effect.none(),
                  [],
                )
                Ok(_), Error(msg), _ -> #(
                  State(
                    ..state,
                    account_pw_error: None,
                    api_key_error: Some(msg),
                    api_key_error_in_form: True,
                  ),
                  effect.none(),
                  [],
                )
                Ok(_), Ok(_), Error(msg) -> #(
                  State(
                    ..state,
                    account_pw_error: None,
                    api_key_error: Some(msg),
                    api_key_error_in_form: True,
                  ),
                  effect.none(),
                  [],
                )
                Ok(name), Ok(role), Ok(expires_at) ->
                  case auth.role_allowed_for(role, principal.role) {
                    False -> #(
                      State(
                        ..state,
                        account_pw_error: None,
                        api_key_error: Some(
                          "Cannot mint a key with a higher role than your account.",
                        ),
                        api_key_error_in_form: True,
                      ),
                      effect.none(),
                      [],
                    )
                    True -> {
                      let eff =
                        effect.from(fn(dispatch) {
                          process.spawn_unlinked(fn() {
                            let outcome = case
                              rescue.rescue(fn() {
                                case store.get_account(account_id) {
                                  Error(err) ->
                                    Error("Could not load account: " <> err)
                                  Ok(None) -> Error("Account not found.")
                                  Ok(Some(acct)) ->
                                    case
                                      auth.account_active(acct),
                                      auth.role_allowed_for(role, acct.role)
                                    {
                                      False, _ -> Error("Account is disabled.")
                                      True, False ->
                                        Error(
                                          "Cannot mint a key with a higher role than your account.",
                                        )
                                      True, True -> {
                                        let #(plaintext, record) =
                                          auth.mint_api_key(
                                            account_id,
                                            name,
                                            role,
                                            now_s,
                                            expires_at,
                                          )
                                        case store.insert_api_key(record) {
                                          Ok(Nil) -> Ok(#(name, plaintext))
                                          Error(err) ->
                                            Error(
                                              "Could not create API key: "
                                              <> err,
                                            )
                                        }
                                      }
                                    }
                                }
                              })
                            {
                              Ok(res) -> res
                              Error(_) -> Error("Store is unavailable.")
                            }
                            dispatch(AccountApiKeyCreated(outcome))
                          })
                          Nil
                        })
                      #(
                        State(
                          ..state,
                          api_key_creating: True,
                          api_key_error: None,
                          api_key_error_in_form: False,
                          api_key_minted: None,
                          status_notice: None,
                        ),
                        eff,
                        [],
                      )
                    }
                  }
              }
            }
          }
      }

    AccountApiKeyCreated(Ok(#(name, plaintext))) -> #(
      State(
        ..state,
        api_key_form_gen: state.api_key_form_gen + 1,
        api_key_creating: False,
        api_key_error: None,
        api_key_error_in_form: False,
        api_key_minted: Some(#(name, plaintext)),
        status_notice: None,
      ),
      effect.none(),
      [ApiKeysChanged, ErrorCleared],
    )

    AccountApiKeyCreated(Error(reason)) -> #(
      State(
        ..state,
        api_key_creating: False,
        account_pw_error: None,
        api_key_error: Some(reason),
        api_key_error_in_form: True,
        status_notice: None,
      ),
      effect.none(),
      [],
    )

    AccountApiKeyMintedDismissed -> #(
      State(..state, api_key_minted: None),
      effect.none(),
      [],
    )

    AccountApiKeyRevokeArmed(id) ->
      case option.is_some(state.pending_op) {
        True -> #(state, effect.none(), [])
        False -> #(
          State(
            ..state,
            api_key_confirm_revoke: Some(id),
            account_pw_error: None,
            api_key_error: None,
            api_key_error_in_form: False,
          ),
          effect.none(),
          [],
        )
      }

    AccountApiKeyRevokeCancelled -> #(
      State(..state, api_key_confirm_revoke: None),
      effect.none(),
      [],
    )

    AccountApiKeyRevokeConfirmed(id) ->
      case option.is_some(state.pending_op), principal.account_id {
        True, _ -> #(state, effect.none(), [])
        False, None -> #(
          State(..state, api_key_confirm_revoke: None),
          effect.none(),
          [],
        )
        False, Some(account_id) -> {
          let eff =
            effect.from(fn(dispatch) {
              process.spawn_unlinked(fn() {
                let res = case
                  rescue.rescue(fn() {
                    store.delete_api_key_for_account(id, account_id)
                  })
                {
                  Ok(r) -> r
                  Error(_) -> Error("store is unavailable")
                }
                dispatch(AccountApiKeyRevoked(id, res))
              })
              Nil
            })
          arm_pending(
            State(
              ..state,
              account_pw_error: None,
              api_key_error: None,
              api_key_error_in_form: False,
            ),
            RevokingApiKey(id, AccountTab),
            eff,
          )
        }
      }

    AccountApiKeyRevoked(id, Ok(True)) -> #(
      State(
        ..state,
        pending_op: None,
        api_key_confirm_revoke: case state.api_key_confirm_revoke == Some(id) {
          True -> None
          False -> state.api_key_confirm_revoke
        },
        api_key_error: None,
        api_key_error_in_form: False,
        status_notice: Some("API key revoked."),
      ),
      effect.none(),
      [ApiKeysChanged, ErrorCleared],
    )

    AccountApiKeyRevoked(id, Ok(False)) -> #(
      State(
        ..state,
        pending_op: None,
        api_key_confirm_revoke: case state.api_key_confirm_revoke == Some(id) {
          True -> None
          False -> state.api_key_confirm_revoke
        },
        account_pw_error: None,
        api_key_error: Some("API key not found."),
        api_key_error_in_form: False,
        status_notice: None,
      ),
      effect.none(),
      [ApiKeysChanged],
    )

    AccountApiKeyRevoked(id, Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        api_key_confirm_revoke: case state.api_key_confirm_revoke == Some(id) {
          True -> None
          False -> state.api_key_confirm_revoke
        },
        account_pw_error: None,
        api_key_error: Some("Could not revoke API key: " <> reason),
        api_key_error_in_form: False,
        status_notice: None,
      ),
      effect.none(),
      [ApiKeysChanged],
    )

    UserApiKeyRevokeArmed(id) ->
      case option.is_some(state.pending_op) {
        True -> #(state, effect.none(), [])
        False -> #(
          State(
            ..state,
            api_key_confirm_revoke: Some(id),
            user_reset_pw_for: None,
            user_reset_pw_gen: bump_if(
              state.user_reset_pw_gen,
              option.is_some(state.user_reset_pw_for),
            ),
            user_confirm_role: None,
            user_role_select_gen: bump_if(
              state.user_role_select_gen,
              option.is_some(state.user_confirm_role),
            ),
            user_confirm_disable: None,
            user_confirm_delete: None,
            user_last_error: None,
          ),
          effect.none(),
          [],
        )
      }

    UserApiKeyRevokeCancelled -> #(
      State(..state, api_key_confirm_revoke: None),
      effect.none(),
      [],
    )

    UserApiKeyRevokeConfirmed(id) ->
      case option.is_some(state.pending_op) {
        True -> #(state, effect.none(), [])
        False -> {
          let eff =
            effect.from(fn(dispatch) {
              process.spawn_unlinked(fn() {
                let res = case
                  rescue.rescue(fn() { store.delete_api_key(id) })
                {
                  Ok(r) -> r
                  Error(_) -> Error("store is unavailable")
                }
                dispatch(UserApiKeyRevoked(id, res))
              })
              Nil
            })
          arm_pending(
            State(..state, user_last_error: None),
            RevokingApiKey(id, UsersTab),
            eff,
          )
        }
      }

    UserApiKeyRevoked(id, Ok(True)) -> #(
      State(
        ..state,
        pending_op: None,
        api_key_confirm_revoke: case state.api_key_confirm_revoke == Some(id) {
          True -> None
          False -> state.api_key_confirm_revoke
        },
        user_last_error: None,
        status_notice: Some("API key revoked."),
      ),
      effect.none(),
      [ApiKeysChanged, ErrorCleared],
    )

    UserApiKeyRevoked(id, Ok(False)) -> #(
      State(
        ..state,
        pending_op: None,
        api_key_confirm_revoke: case state.api_key_confirm_revoke == Some(id) {
          True -> None
          False -> state.api_key_confirm_revoke
        },
        user_last_error: Some("API key not found."),
        status_notice: None,
      ),
      effect.none(),
      [ApiKeysChanged],
    )

    UserApiKeyRevoked(id, Error(reason)) -> #(
      State(
        ..state,
        pending_op: None,
        api_key_confirm_revoke: case state.api_key_confirm_revoke == Some(id) {
          True -> None
          False -> state.api_key_confirm_revoke
        },
        user_last_error: Some("Could not revoke API key: " <> reason),
        status_notice: None,
      ),
      effect.none(),
      [ApiKeysChanged],
    )

    // ---- Projects (docs/plans/completed/projects.md, Phase 4) ----
    ProjectAddToggled ->
      case state.projects_open {
        True ->
          guard_close(state, DiscardClose(ProjectAddToggled), fn(s) {
            #(stand_down_forms(s), effect.none(), [])
          })
        False -> {
          let base = stand_down_forms(state)
          #(
            State(
              ..base,
              projects_open: True,
              add_project_form_gen: base.add_project_form_gen + 1,
              project_add_slug_draft: "",
              project_add_slug_touched: False,
            ),
            effect.none(),
            [],
          )
        }
      }

    ProjectAddCancelled ->
      guard_close(state, DiscardClose(ProjectAddToggled), fn(s) {
        #(stand_down_forms(s), effect.none(), [])
      })

    ProjectAddNameTyped(name) -> {
      let next_slug = case state.project_add_slug_touched {
        True -> state.project_add_slug_draft
        False -> project.suggest_slug(name)
      }
      #(
        State(
          ..state,
          dialog_dirty: True,
          discard_pending: None,
          project_add_slug_draft: next_slug,
        ),
        effect.none(),
        [],
      )
    }

    ProjectAddSlugTyped(slug) -> #(
      State(
        ..state,
        dialog_dirty: True,
        discard_pending: None,
        project_add_slug_draft: slug,
        project_add_slug_touched: True,
      ),
      effect.none(),
      [],
    )

    ProjectAddSubmitted(name, slug, brief) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          let effective_slug = case string.trim(slug) {
            "" -> state.project_add_slug_draft
            raw -> raw
          }
          let params =
            ProjectParams(slug: effective_slug, name: name, brief: brief)
          let next =
            State(
              ..state,
              project_last_error: None,
              project_invalid_field: None,
              discard_pending: None,
            )
          arm_pending(
            next,
            AddingProject,
            create_project_effect(projects, params),
          )
        }
      }

    ProjectCreated(Ok(created)) -> {
      let base = stand_down_forms(state)
      #(
        State(
          ..base,
          pending_op: None,
          status_notice: Some(named_notice("Project", created.name, "created")),
        ),
        effect.none(),
        [ProjectsChanged],
      )
    }

    ProjectCreated(Error(err)) -> {
      let reason = project_registry.describe(err)
      let field = project_error_field(err)
      #(
        State(
          ..state,
          pending_op: None,
          project_last_error: Some(reason),
          project_invalid_field: field,
          status_notice: None,
        ),
        effect.none(),
        [OpFailed("project operation failed: " <> reason)],
      )
    }

    ProjectEditToggled(slug) ->
      case state.project_edit == Some(slug) {
        True ->
          guard_close(state, DiscardClose(ProjectEditToggled(slug)), fn(s) {
            #(stand_down_forms(s), effect.none(), [])
          })
        False -> {
          let base = stand_down_forms(state)
          #(
            State(
              ..base,
              project_edit: Some(slug),
              edit_project_gen: base.edit_project_gen + 1,
            ),
            effect.none(),
            [],
          )
        }
      }

    ProjectEditCancelled ->
      case state.project_edit {
        Some(slug) ->
          guard_close(state, DiscardClose(ProjectEditToggled(slug)), fn(s) {
            #(stand_down_forms(s), effect.none(), [])
          })
        None -> #(state, effect.none(), [])
      }

    ProjectEditSubmitted(slug, name, brief) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None ->
          case project.validate_name(name) {
            Error(err) -> {
              let reason = project.describe(err)
              #(
                State(
                  ..state,
                  project_last_error: Some(reason),
                  project_invalid_field: Some(ProjectNameField),
                  status_notice: None,
                ),
                effect.none(),
                [OpFailed("project operation failed: " <> reason)],
              )
            }
            Ok(valid_name) -> {
              let patch =
                ProjectUpdate(name: Some(valid_name), brief: Some(brief))
              let next =
                State(
                  ..state,
                  project_last_error: None,
                  project_invalid_field: None,
                  discard_pending: None,
                )
              arm_pending(
                next,
                EditingProject(slug),
                update_project_effect(projects, slug, patch),
              )
            }
          }
      }

    ProjectEdited(_slug, Ok(updated)) -> {
      let base = stand_down_forms(state)
      #(
        State(
          ..base,
          pending_op: None,
          status_notice: Some(named_notice("Project", updated.name, "saved")),
        ),
        effect.none(),
        [ProjectsChanged],
      )
    }

    ProjectEdited(_slug, Error(err)) -> {
      let reason = project_registry.describe(err)
      let field = project_error_field(err)
      #(
        State(
          ..state,
          pending_op: None,
          project_last_error: Some(reason),
          project_invalid_field: field,
          status_notice: None,
        ),
        effect.none(),
        [OpFailed("project operation failed: " <> reason)],
      )
    }

    ProjectArchiveToggled(slug, archive) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          let op = case archive {
            True -> ArchivingProject(slug)
            False -> RestoringProject(slug)
          }
          let next =
            State(
              ..state,
              project_confirm: None,
              project_last_error: None,
              project_invalid_field: None,
            )
          arm_pending(next, op, archive_project_effect(projects, slug, archive))
        }
      }

    ProjectArchiveUpdated(_slug, archive, Ok(updated)) -> #(
      State(
        ..state,
        pending_op: None,
        project_last_error: None,
        project_invalid_field: None,
        status_notice: Some(
          named_notice("Project", updated.name, case archive {
            True -> "archived"
            False -> "restored"
          }),
        ),
      ),
      effect.none(),
      [ProjectsChanged],
    )

    ProjectArchiveUpdated(_slug, _archive, Error(err)) -> {
      let reason = project_registry.describe(err)
      #(
        State(
          ..state,
          pending_op: None,
          project_last_error: Some(reason),
          project_invalid_field: None,
          status_notice: None,
        ),
        effect.none(),
        [OpFailed("project operation failed: " <> reason)],
      )
    }

    ProjectDeleteRequested(slug) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          let base = stand_down_forms(state)
          #(State(..base, project_confirm: Some(slug)), effect.none(), [])
        }
      }

    ProjectDeleteCancelled ->
      case state.pending_op {
        Some(DeletingProject(_)) -> #(state, effect.none(), [])
        _ -> #(State(..state, project_confirm: None), effect.none(), [])
      }

    ProjectDeleteConfirmed(slug, name) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          let next =
            State(
              ..state,
              project_last_error: None,
              project_invalid_field: None,
            )
          arm_pending(
            next,
            DeletingProject(slug),
            delete_project_effect(projects, slug, name),
          )
        }
      }

    ProjectDeletedOk(slug, name) -> #(
      State(
        ..state,
        pending_op: None,
        project_confirm: case state.project_confirm == Some(slug) {
          True -> None
          False -> state.project_confirm
        },
        project_edit: case state.project_edit == Some(slug) {
          True -> None
          False -> state.project_edit
        },
        project_last_error: None,
        project_invalid_field: None,
        status_notice: Some(named_notice("Project", name, "deleted")),
      ),
      effect.none(),
      [ProjectsChanged, ProjectDeleted(slug)],
    )

    ProjectDeleteFailed(slug, err) -> {
      let reason = project_registry.describe(err)
      #(
        State(
          ..state,
          pending_op: None,
          project_confirm: case state.project_confirm == Some(slug) {
            True -> None
            False -> state.project_confirm
          },
          project_last_error: Some(reason),
          project_invalid_field: None,
          status_notice: None,
        ),
        effect.none(),
        [OpFailed("project operation failed: " <> reason)],
      )
    }

    // ---- Skills (`docs/plans/skills.md`, Phase 1) ----
    LoadRetrySkills -> #(state, effect.none(), [])

    SkillAddToggled ->
      case state.skills_open {
        True ->
          guard_close(state, DiscardClose(SkillAddToggled), fn(s) {
            #(stand_down_forms(s), effect.none(), [])
          })
        False -> {
          let base = stand_down_forms(state)
          #(
            State(
              ..base,
              skills_open: True,
              add_skill_form_gen: base.add_skill_form_gen + 1,
            ),
            effect.none(),
            [],
          )
        }
      }

    SkillAddCancelled ->
      guard_close(state, DiscardClose(SkillAddToggled), fn(s) {
        #(stand_down_forms(s), effect.none(), [])
      })

    SkillAddSubmitted(name, description, body) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          let params =
            SkillParams(name: name, description: description, body: body)
          let next =
            State(
              ..state,
              skill_last_error: None,
              skill_invalid_field: None,
              discard_pending: None,
            )
          arm_pending(next, AddingSkill, create_skill_effect(skills, params))
        }
      }

    SkillCreated(Ok(created)) -> {
      let base = stand_down_forms(state)
      #(
        State(
          ..base,
          pending_op: None,
          status_notice: Some(named_notice("Skill", created.name, "added")),
        ),
        effect.none(),
        [SkillsChanged],
      )
    }

    SkillCreated(Error(err)) -> {
      let reason = skill_registry.describe(err)
      let field = skill_error_field(err)
      #(
        State(
          ..state,
          pending_op: None,
          skill_last_error: Some(reason),
          skill_invalid_field: field,
          status_notice: None,
        ),
        effect.none(),
        [OpFailed("skill operation failed: " <> reason)],
      )
    }

    SkillEditToggled(id) ->
      case state.skill_edit == Some(id) {
        True ->
          guard_close(state, DiscardClose(SkillEditToggled(id)), fn(s) {
            #(stand_down_forms(s), effect.none(), [])
          })
        False -> {
          let base = stand_down_forms(state)
          let next_gen = base.edit_skill_gen + 1
          #(
            State(
              ..base,
              skill_edit: Some(id),
              edit_skill_gen: next_gen,
              skill_files: [],
              skill_files_loading: True,
              skill_file_error: None,
            ),
            list_skill_files_effect(skills, id, next_gen),
            [],
          )
        }
      }

    SkillEditCancelled ->
      case state.skill_edit {
        None -> #(state, effect.none(), [])
        Some(id) ->
          guard_close(state, DiscardClose(SkillEditToggled(id)), fn(s) {
            #(stand_down_forms(s), effect.none(), [])
          })
      }

    SkillEditSubmitted(id, name, description, body) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          let patch =
            SkillUpdate(
              name: Some(name),
              description: Some(description),
              body: Some(body),
            )
          let next =
            State(
              ..state,
              skill_last_error: None,
              skill_invalid_field: None,
              discard_pending: None,
            )
          arm_pending(
            next,
            EditingSkill(id),
            update_skill_effect(skills, id, patch),
          )
        }
      }

    SkillEdited(id, Ok(updated)) -> {
      let base = case state.skill_edit == Some(id) {
        True -> stand_down_forms(state)
        False -> state
      }
      #(
        State(
          ..base,
          pending_op: None,
          status_notice: Some(named_notice("Skill", updated.name, "saved")),
        ),
        effect.none(),
        [SkillsChanged],
      )
    }

    SkillEdited(_id, Error(err)) -> {
      let reason = skill_registry.describe(err)
      let field = skill_error_field(err)
      #(
        State(
          ..state,
          pending_op: None,
          skill_last_error: Some(reason),
          skill_invalid_field: field,
          status_notice: None,
        ),
        effect.none(),
        [OpFailed("skill operation failed: " <> reason)],
      )
    }

    SkillDeleteRequested(id) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> #(
          State(
            ..state,
            skill_confirm: toggle_open(state.skill_confirm, id),
            skill_last_error: None,
            status_notice: None,
          ),
          effect.none(),
          [],
        )
      }

    SkillDeleteCancelled -> #(
      State(..state, skill_confirm: None),
      effect.none(),
      [],
    )

    SkillDeleteConfirmed(id, name) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None ->
          arm_pending(
            State(..state, skill_last_error: None),
            DeletingSkill(id),
            delete_skill_effect(skills, id, name),
          )
      }

    SkillDeletedOk(id, name) -> #(
      State(
        ..state,
        pending_op: None,
        skill_confirm: case state.skill_confirm == Some(id) {
          True -> None
          False -> state.skill_confirm
        },
        status_notice: Some(named_notice("Skill", name, "deleted")),
      ),
      effect.none(),
      [SkillsChanged, BotsChanged],
    )

    SkillDeleteFailed(id, err) -> {
      let reason = skill_registry.describe(err)
      #(
        State(
          ..state,
          pending_op: None,
          skill_confirm: case state.skill_confirm == Some(id) {
            True -> None
            False -> state.skill_confirm
          },
          skill_last_error: Some(reason),
          skill_invalid_field: None,
          status_notice: None,
        ),
        effect.none(),
        [OpFailed("skill operation failed: " <> reason)],
      )
    }

    SkillFilesLoaded(skill_id, gen, Ok(files)) ->
      case state.skill_edit == Some(skill_id) && state.edit_skill_gen == gen {
        True -> #(
          State(
            ..state,
            skill_files: files,
            skill_files_loading: False,
            skill_file_error: None,
          ),
          effect.none(),
          [],
        )
        False -> #(state, effect.none(), [])
      }

    SkillFilesLoaded(skill_id, gen, Error(err)) ->
      case state.skill_edit == Some(skill_id) && state.edit_skill_gen == gen {
        True -> #(
          State(
            ..state,
            skill_files_loading: False,
            skill_file_error: Some(skill_registry.describe(err)),
          ),
          effect.none(),
          [],
        )
        False -> #(state, effect.none(), [])
      }

    SkillFileNewClicked -> #(
      State(
        ..state,
        skill_file_editor_open: True,
        skill_file_edit_existing: False,
        skill_file_path_draft: "",
        skill_file_content_draft: "",
        skill_file_executable_draft: False,
        skill_file_error: None,
        skill_file_confirm: None,
      ),
      effect.none(),
      [],
    )

    SkillFileEditClicked(path) ->
      case
        state.skill_file_editor_open
        && state.skill_file_edit_existing
        && state.skill_file_path_draft == path
      {
        True -> #(
          // Collapse without wiping unsaved drafts so a misclick never
          // discards edits; re-opening the same path restores the draft.
          State(..state, skill_file_editor_open: False),
          effect.none(),
          [],
        )
        False ->
          case
            state.skill_file_edit_existing
            && state.skill_file_path_draft == path
          {
            True -> #(
              State(
                ..state,
                skill_file_editor_open: True,
                skill_file_error: None,
              ),
              effect.none(),
              [],
            )
            False ->
              case list.find(state.skill_files, fn(f) { f.path == path }) {
                Ok(found) -> #(
                  State(
                    ..state,
                    skill_file_editor_open: True,
                    skill_file_edit_existing: True,
                    skill_file_path_draft: found.path,
                    skill_file_content_draft: found.content,
                    skill_file_executable_draft: found.executable,
                    skill_file_error: None,
                  ),
                  effect.none(),
                  [],
                )
                Error(Nil) -> #(state, effect.none(), [])
              }
          }
      }

    SkillFileEditorCancelled -> #(
      State(
        ..state,
        skill_file_editor_open: False,
        skill_file_edit_existing: False,
        skill_file_path_draft: "",
        skill_file_content_draft: "",
        skill_file_executable_draft: False,
        skill_file_error: None,
      ),
      effect.none(),
      [],
    )

    SkillFilePathChanged(path) -> #(
      State(
        ..state,
        dialog_dirty: True,
        skill_file_path_draft: path,
        skill_file_error: None,
      ),
      effect.none(),
      [],
    )

    SkillFileContentChanged(content) -> #(
      State(
        ..state,
        dialog_dirty: True,
        skill_file_content_draft: content,
        skill_file_error: None,
      ),
      effect.none(),
      [],
    )

    SkillFileExecutableChanged(exec) -> #(
      State(..state, dialog_dirty: True, skill_file_executable_draft: exec),
      effect.none(),
      [],
    )

    SkillFileSaveClicked(skill_id) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> {
          let input =
            SkillFileInput(
              path: string.trim(state.skill_file_path_draft),
              content: state.skill_file_content_draft,
              executable: state.skill_file_executable_draft,
            )
          arm_pending(
            State(..state, skill_file_error: None),
            SavingSkillFile(skill_id, input.path),
            upsert_skill_file_effect(skills, skill_id, input),
          )
        }
      }

    SkillFileSaved(skill_id, Ok(saved)) -> {
      let next_files =
        [
          saved,
          ..list.filter(state.skill_files, fn(f) { f.path != saved.path })
        ]
        |> list.sort(fn(a, b) { string.compare(a.path, b.path) })
      #(
        State(
          ..state,
          pending_op: None,
          skill_files: case state.skill_edit == Some(skill_id) {
            True -> next_files
            False -> state.skill_files
          },
          skill_file_editor_open: False,
          skill_file_edit_existing: False,
          skill_file_path_draft: "",
          skill_file_content_draft: "",
          skill_file_executable_draft: False,
          skill_file_error: None,
          status_notice: Some(named_notice("Skill file", saved.path, "saved")),
        ),
        effect.none(),
        [],
      )
    }

    SkillFileSaved(_skill_id, Error(err)) -> {
      let reason = skill_registry.describe(err)
      #(
        State(
          ..state,
          pending_op: None,
          skill_file_error: Some(reason),
          status_notice: None,
        ),
        effect.none(),
        [OpFailed("skill file operation failed: " <> reason)],
      )
    }

    SkillFileDeleteRequested(path) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None -> #(
          State(
            ..state,
            skill_file_confirm: toggle_open(state.skill_file_confirm, path),
            skill_file_error: None,
            status_notice: None,
          ),
          effect.none(),
          [],
        )
      }

    SkillFileDeleteCancelled -> #(
      State(..state, skill_file_confirm: None),
      effect.none(),
      [],
    )

    SkillFileDeleteConfirmed(skill_id, path) ->
      case state.pending_op {
        Some(_) -> #(state, effect.none(), [])
        None ->
          arm_pending(
            State(..state, skill_file_error: None),
            DeletingSkillFile(skill_id, path),
            delete_skill_file_effect(skills, skill_id, path),
          )
      }

    SkillFileDeleted(skill_id, path, Ok(Nil)) -> {
      let next_files = list.filter(state.skill_files, fn(f) { f.path != path })
      let closing_editor =
        state.skill_file_editor_open && state.skill_file_path_draft == path
      #(
        State(
          ..state,
          pending_op: None,
          skill_files: case state.skill_edit == Some(skill_id) {
            True -> next_files
            False -> state.skill_files
          },
          skill_file_editor_open: case closing_editor {
            True -> False
            False -> state.skill_file_editor_open
          },
          skill_file_confirm: case state.skill_file_confirm == Some(path) {
            True -> None
            False -> state.skill_file_confirm
          },
          skill_file_error: None,
          status_notice: Some(named_notice("Skill file", path, "deleted")),
        ),
        effect.none(),
        [],
      )
    }

    SkillFileDeleted(_skill_id, path, Error(err)) -> {
      let reason = skill_registry.describe(err)
      #(
        State(
          ..state,
          pending_op: None,
          skill_file_confirm: case state.skill_file_confirm == Some(path) {
            True -> None
            False -> state.skill_file_confirm
          },
          skill_file_error: Some(reason),
          status_notice: None,
        ),
        effect.none(),
        [OpFailed("skill file operation failed: " <> reason)],
      )
    }
  }
}

fn parse_api_key_expiry(
  raw: String,
  now_s: Int,
) -> Result(Option(Int), String) {
  let trimmed = string.lowercase(string.trim(raw))
  case trimmed == "" || trimmed == "0" || trimmed == "never" {
    True -> Ok(None)
    False ->
      case int.parse(trimmed) {
        Ok(days) if days >= 1 && days <= 3650 -> Ok(Some(now_s + days * 86_400))
        _ ->
          Error(
            "expiry must be empty (never) or a number of days between 1 and 3650",
          )
      }
  }
}

// ---------------------------------------------------------------------------
// View
// ---------------------------------------------------------------------------

/// The whole settings page: a left-hand tab rail (one entry per
/// settings category) beside the category sections. Both sections stay
/// in the DOM — the inactive one carries `hidden` and CSS-displayed
/// none, mirroring the forms — so the uncontrolled inputs keep typed
/// values across tab switches, and the keyed bot list never unmounts.
///
/// `shell_error` carries any parent-held `OpFailed` or Settings-view load
/// failure (Wave 6 F13), surfaced in a visible bordered `#settings-alert`
/// banner at the top of `.settings-body` whenever no open form is already
/// rendering that same error inline. Load failures (`could not load
/// providers/bots: …`, re-critique R1) additionally render a Retry on the
/// banner; the seen flags are the `LoadSeen` tri-state, so a failed load
/// settles the sections into their failed states instead of the
/// false-empty copy.
pub fn view(
  state: State,
  principal: auth.Principal,
  provider_list: List(Provider),
  bot_list: List(Bot),
  project_list: List(Project),
  skill_list: List(SkillView),
  plugin_list: List(PluginInfo),
  mcp_list: List(McpServerInfo),
  account_list: List(auth.Account),
  api_key_list: List(auth.ApiKeyRecord),
  providers_seen: LoadSeen,
  bots_seen: LoadSeen,
  projects_seen: LoadSeen,
  skills_seen: LoadSeen,
  plugins_seen: LoadSeen,
  mcp_seen: LoadSeen,
  accounts_seen: LoadSeen,
  api_keys_seen: LoadSeen,
  shell_error: Option(String),
) -> Element(Msg) {
  let is_admin = auth.can_admin(principal.role)
  let active_tab = case is_admin {
    True -> state.tab
    False -> AccountTab
  }
  html.div([attr.id("settings-page"), attr.class("settings-page")], [
    settings_nav(
      is_admin,
      active_tab,
      nav_count(bots_seen, bot_list),
      nav_count(projects_seen, project_list),
      nav_count(skills_seen, skill_list),
      case
        state.schedules.loaded && option.is_none(state.schedules.load_error)
      {
        True -> Some(list.length(state.schedules.schedules))
        False -> None
      },
      nav_count(providers_seen, provider_list),
      nav_count(plugins_seen, plugin_list),
      nav_count(mcp_seen, mcp_list),
      nav_count(accounts_seen, account_list),
    ),
    html.div([attr.class("settings-body")], [
      settings_offline_banner(),
      settings_alert_banner(
        state,
        active_tab,
        provider_list,
        bot_list,
        project_list,
        skill_list,
        plugin_list,
        mcp_list,
        account_list,
        option.is_some(principal.account_id),
        shell_error,
      ),
      settings_status_banner(state),
      ..case is_admin {
        True -> [
          bots_section(
            state,
            provider_list,
            bot_list,
            mcp_list,
            skill_list,
            providers_seen,
            bots_seen,
            mcp_seen,
            skills_seen,
          ),
          projects_section(state, project_list, projects_seen),
          skills_section(state, skill_list, skills_seen),
          schedules_section(
            state,
            bot_list,
            project_list,
            active_tab == SchedulesTab,
          ),
          providers_section(state, provider_list, bot_list, providers_seen),
          plugins_section(state, plugin_list, plugins_seen),
          mcp_section(state, mcp_list, mcp_seen),
          users_section(
            state,
            principal,
            account_list,
            api_key_list,
            accounts_seen,
          ),
          account_section(
            state,
            principal,
            active_tab,
            api_key_list,
            api_keys_seen,
          ),
        ]
        False -> [
          account_section(
            state,
            principal,
            active_tab,
            api_key_list,
            api_keys_seen,
          ),
        ]
      }
    ]),
  ])
}

/// In-flow Settings offline banner (`F7`): stays hidden while online and is
/// revealed at the top of `.settings-body` when `indicator_js` marks
/// `#app[data-offline="true"]`. Carries Settings-specific copy and uses the
/// delegated `[data-offline-reload]` link (no `#offline-reload` id — the chat
/// copy owns that id so IDs stay unique).
fn settings_offline_banner() -> Element(Msg) {
  html.div(
    [
      attr.id("offline-banner-settings"),
      attr.class("offline-banner settings-offline-banner"),
      attr.role("alert"),
      attr.aria("live", "assertive"),
    ],
    [
      html.span([attr.class("offline-banner-text")], [
        html.span(
          [attr.class("offline-banner-glyph"), attr.aria("hidden", "true")],
          [html.text("!")],
        ),
        html.text(
          "Disconnected from nexus — reconnecting… Settings changes are paused.",
        ),
      ]),
      html.a(
        [
          attr.class("offline-reload"),
          attr.href(""),
          attr.attribute("data-offline-reload", "true"),
        ],
        [html.text("Reload")],
      ),
    ],
  )
}

/// Polite CRUD confirmation notice (`F5`): always-mounted `role="status"` /
/// `aria-live="polite"` region at the top of `.settings-body` so screen readers
/// observe the live region before text is injected. Visually collapsed via
/// `.settings-status-region:empty` (not `display: none`) when idle; all names
/// render as hostile-text-safe Lustre text nodes.
fn settings_status_banner(state: State) -> Element(Msg) {
  let notice = case state.tab {
    SchedulesTab -> option.or(state.schedules.status, state.status_notice)
    _ -> state.status_notice
  }
  html.div(
    [
      attr.class("settings-status-region"),
      attr.role("status"),
      attr.aria("live", "polite"),
      attr.aria("atomic", "true"),
    ],
    case notice {
      None -> []
      Some(text) -> [
        html.div([attr.id("settings-status"), attr.class("settings-status")], [
          html.span(
            [attr.class("settings-status-glyph"), attr.aria("hidden", "true")],
            [html.text("✓")],
          ),
          html.span([attr.class("settings-status-msg")], [html.text(text)]),
          html.button(
            [
              attr.id("settings-status-dismiss"),
              attr.type_("button"),
              attr.class("close"),
              attr.aria("label", "Dismiss notice"),
              attr.title("Dismiss"),
              event.on_click(StatusDismissed),
            ],
            [html.text("×")],
          ),
        ]),
      ]
    },
  )
}

/// Visible Settings-level alert banner (`#settings-alert`, Wave 6 F13).
/// Suppressed while an open form on the active tab is already displaying
/// that exact failure inline so field/form validation errors never render
/// twice; surfaces refused deletes (409), toggle failures, and Settings
/// load failures directly inside `SettingsView`. Load failures (re-critique
/// R1) also render a Retry that re-asks the failed list — mutation
/// failures don't (their remedy is re-running the operation from its own
/// controls).
fn settings_alert_banner(
  state: State,
  active_tab: SettingsTab,
  provider_list: List(Provider),
  bot_list: List(Bot),
  project_list: List(Project),
  skill_list: List(SkillView),
  plugin_list: List(PluginInfo),
  mcp_list: List(McpServerInfo),
  account_list: List(auth.Account),
  has_account: Bool,
  shell_error: Option(String),
) -> Element(Msg) {
  let provider_form_open =
    active_tab == ProvidersTab
    && {
      state.open
      || case state.edit {
        Some(id) -> list.any(provider_list, fn(p) { p.id == id })
        None -> False
      }
    }
  let bot_form_open =
    active_tab == BotsTab
    && {
      { state.bots_open && provider_list != [] }
      || case state.bot_edit {
        Some(id) -> list.any(bot_list, fn(b) { b.id == id })
        None -> False
      }
    }
  let project_form_open =
    active_tab == ProjectsTab
    && {
      state.projects_open
      || case state.project_edit {
        Some(slug) -> list.any(project_list, fn(p) { p.slug == slug })
        None -> False
      }
    }
  let skill_form_open =
    active_tab == SkillsTab
    && {
      state.skills_open
      || case state.skill_edit {
        Some(id) -> list.any(skill_list, fn(s) { s.id == id && !s.read_only })
        None -> False
      }
    }
  let plugin_form_open =
    active_tab == PluginsTab
    && case state.plugin_edit {
      Some(name) -> list.any(plugin_list, fn(p) { p.name == name })
      None -> False
    }
  let mcp_form_open =
    active_tab == McpTab
    && {
      state.mcp_open
      || case state.mcp_edit {
        Some(name) -> list.any(mcp_list, fn(s) { s.name == name })
        None -> False
      }
    }
  let user_form_open =
    active_tab == UsersTab
    && {
      state.user_add_open
      || case state.user_reset_pw_for {
        Some(id) -> list.any(account_list, fn(a) { a.id == id })
        None -> False
      }
    }
  let account_pw_inline = active_tab == AccountTab && has_account
  let api_key_inline =
    active_tab == AccountTab && has_account && state.api_key_error_in_form
  let inline_covered = case provider_form_open, state.last_error {
    True, Some(err) -> Some("provider operation failed: " <> err)
    _, _ ->
      case bot_form_open, state.bot_last_error {
        True, Some(err) -> Some("bot operation failed: " <> err)
        _, _ ->
          case project_form_open, state.project_last_error {
            True, Some(err) -> Some("project operation failed: " <> err)
            _, _ ->
              case skill_form_open, state.skill_last_error {
                True, Some(err) -> Some("skill operation failed: " <> err)
                _, _ ->
                  case plugin_form_open, state.plugin_last_error {
                    True, Some(err) -> Some("plugin operation failed: " <> err)
                    _, _ ->
                      case mcp_form_open, state.mcp_last_error {
                        True, Some(err) ->
                          Some("MCP server operation failed: " <> err)
                        _, _ ->
                          case user_form_open, state.user_last_error {
                            True, Some(err) -> Some(err)
                            _, _ ->
                              case account_pw_inline, state.account_pw_error {
                                True, Some(err) -> Some(err)
                                _, _ ->
                                  case api_key_inline, state.api_key_error {
                                    True, Some(err) -> Some(err)
                                    _, _ -> None
                                  }
                              }
                          }
                      }
                  }
              }
          }
      }
  }
  let tab_error = case active_tab {
    ProvidersTab ->
      option.map(state.last_error, fn(err) {
        "provider operation failed: " <> err
      })
    BotsTab ->
      option.map(state.bot_last_error, fn(err) {
        "bot operation failed: " <> err
      })
    ProjectsTab ->
      option.map(state.project_last_error, fn(err) {
        "project operation failed: " <> err
      })
    SkillsTab ->
      option.map(state.skill_last_error, fn(err) {
        "skill operation failed: " <> err
      })
    SchedulesTab ->
      case state.schedules.error {
        Some(err) -> Some(err)
        None ->
          case
            state.schedules.load_error,
            state.schedules.load_error_dismissed
          {
            Some(err), False ->
              Some(settings_schedules.load_error_prefix <> err)
            _, _ -> None
          }
      }
    PluginsTab ->
      option.map(state.plugin_last_error, fn(err) {
        "plugin operation failed: " <> err
      })
    McpTab ->
      option.map(state.mcp_last_error, fn(err) {
        "MCP server operation failed: " <> err
      })
    UsersTab -> state.user_last_error
    AccountTab -> option.or(state.account_pw_error, state.api_key_error)
  }
  let banner_text = case shell_error, inline_covered, tab_error {
    Some(text), Some(covered), _ if text == covered -> None
    Some(text), Some(_), _ -> Some(text)
    None, Some(_), _ -> None
    _, None, Some(err) -> Some(err)
    Some(text), None, None -> Some(text)
    None, None, None -> None
  }
  case banner_text {
    None -> element.none()
    Some(text) -> {
      let retry = load_retry_for(text)
      html.div(
        [
          attr.id("settings-alert"),
          attr.class("settings-alert settings-error"),
          attr.role("alert"),
        ],
        [
          html.span(
            [attr.class("note-err-glyph"), attr.aria("hidden", "true")],
            [html.text("✕")],
          ),
          html.span([attr.class("settings-alert-msg")], [html.text(text)]),
          ..case retry {
            Some(msg) -> [
              html.button(
                [
                  attr.id("settings-alert-retry"),
                  attr.type_("button"),
                  attr.class("open-settings-btn retry-load-btn"),
                  event.on_click(msg),
                ],
                [html.text("Retry")],
              ),
              dismiss_button(),
            ]
            None -> [dismiss_button()]
          }
        ],
      )
    }
  }
}

/// The banner's dismiss ✕, factored so the Retry arm above can reuse it.
fn dismiss_button() -> Element(Msg) {
  html.button(
    [
      attr.id("settings-alert-dismiss"),
      attr.type_("button"),
      attr.class("close"),
      attr.aria("label", "Dismiss error"),
      attr.title("Dismiss"),
      event.on_click(ErrorDismissed),
    ],
    [html.text("×")],
  )
}

/// A section's failed-settled load state (re-critique R1): the section
/// admits the failure and carries its own Retry — recovery survives even
/// after the `#settings-alert` banner is dismissed (the dismissal clears
/// the banner, but the section's `LoadFailed` state and its button
/// stay). The same `.settings-empty-row` shape as the no-providers
/// dependency row, so both read as one state language.
fn load_failed_row(copy: String, id: String, msg: Msg) -> Element(Msg) {
  html.div([attr.class("settings-empty-row")], [
    html.p([attr.class("muted")], [html.text(copy)]),
    html.button(
      [
        attr.id(id),
        attr.type_("button"),
        attr.class("open-settings-btn retry-load-btn"),
        event.on_click(msg),
      ],
      [html.text("Retry")],
    ),
  ])
}

/// The shared "loading…" line (`F11`): a polite live region so screen
/// readers observe it before the settled state replaces it. Serves both
/// the pristine first load and a retry in flight — the sections cannot
/// tell them apart, and don't need to (the shell's first-load rules do).
fn loading_line() -> Element(Msg) {
  html.p([attr.class("muted"), attr.role("status")], [
    html.text("Loading…"),
  ])
}

/// The stale-refresh strip (OCR review of R1): a failed REFRESH keeps
/// the last known cards, but the failure still needs a recovery control
/// that survives banner dismissal. Same row language as the
/// failed-settled state, with honest copy about WHAT is stale. Shares
/// the failed-settled row's ids safely: the empty-list and stale-list
/// states are mutually exclusive within a section, so only one instance
/// can ever render.
fn stale_refresh_row(id: String, msg: Msg) -> Element(Msg) {
  html.div([attr.class("settings-empty-row")], [
    html.p([attr.class("muted")], [
      html.text("The last refresh failed — showing the last known list."),
    ]),
    html.button(
      [
        attr.id(id),
        attr.type_("button"),
        attr.class("open-settings-btn retry-load-btn"),
        event.on_click(msg),
      ],
      [html.text("Retry")],
    ),
  ])
}

/// The banner's Retry action (re-critique R1): only the list-load
/// failures carry one — the same prefixes `clear_surface_error` matches
/// on the shell side, so the banner's button and the shell's cleanup
/// agree on what a load failure is.
fn load_retry_for(text: String) -> Option(Msg) {
  case string.starts_with(text, load_providers_error_prefix) {
    True -> Some(LoadRetryProviders)
    False ->
      case string.starts_with(text, load_bots_error_prefix) {
        True -> Some(LoadRetryBots)
        False ->
          case string.starts_with(text, load_projects_error_prefix) {
            True -> Some(LoadRetryProjects)
            False ->
              case string.starts_with(text, load_skills_error_prefix) {
                True -> Some(LoadRetrySkills)
                False ->
                  case string.starts_with(text, load_plugins_error_prefix) {
                    True -> Some(LoadRetryPlugins)
                    False ->
                      case string.starts_with(text, load_mcp_error_prefix) {
                        True -> Some(LoadRetryMcp)
                        False ->
                          case
                            string.starts_with(text, load_accounts_error_prefix)
                          {
                            True -> Some(LoadRetryAccounts)
                            False ->
                              case
                                string.starts_with(
                                  text,
                                  load_api_keys_error_prefix,
                                )
                              {
                                True -> Some(LoadRetryApiKeys)
                                False ->
                                  case
                                    string.starts_with(
                                      text,
                                      settings_schedules.load_error_prefix,
                                    )
                                  {
                                    True ->
                                      Some(SchedulesMsg(
                                        settings_schedules.LoadRequested,
                                      ))
                                    False -> None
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

/// The tab rail. An ARIA `tablist`/`tab`/`tabpanel` group (Wave 4, F21):
/// `aria-selected` + a roving `tabindex` replace the old `aria-pressed`
/// pair, the panels carry `aria-labelledby`, and `settings_tabs_js()`
/// moves focus and activation across the tabs with Arrow/Home/End keys
/// (the same semantics the dialogs' `dlg-tablist` get from `dialog_js`).
fn nav_count(seen: LoadSeen, items: List(a)) -> Option(Int) {
  case seen, items {
    Loading, [] | Retrying, [] | LoadFailed, [] -> None
    _, _ -> Some(list.length(items))
  }
}

fn settings_nav(
  is_admin: Bool,
  active: SettingsTab,
  bot_count: Option(Int),
  project_count: Option(Int),
  skill_count: Option(Int),
  schedule_count: Option(Int),
  provider_count: Option(Int),
  plugin_count: Option(Int),
  mcp_count: Option(Int),
  account_count: Option(Int),
) -> Element(Msg) {
  html.div(
    [
      attr.id("settings-nav"),
      attr.class("settings-nav"),
      attr.role("tablist"),
      attr.aria("label", "Settings sections"),
    ],
    case is_admin {
      True -> [
        html.span(
          [
            attr.class("group-label settings-nav-group"),
            attr.aria("hidden", "true"),
          ],
          [html.text("Assistant")],
        ),
        tab_button("bots", "Bots", BotsTab, active, bot_count),
        tab_button("projects", "Projects", ProjectsTab, active, project_count),
        tab_button("skills", "Skills", SkillsTab, active, skill_count),
        tab_button(
          "schedules",
          "Schedules",
          SchedulesTab,
          active,
          schedule_count,
        ),
        tab_button(
          "providers",
          "Providers",
          ProvidersTab,
          active,
          provider_count,
        ),
        tab_button("plugins", "Plugins", PluginsTab, active, plugin_count),
        tab_button("mcp", "MCP", McpTab, active, mcp_count),
        html.span(
          [
            attr.class("group-label settings-nav-group"),
            attr.aria("hidden", "true"),
          ],
          [html.text("Access")],
        ),
        tab_button("users", "Users", UsersTab, active, account_count),
        tab_button("account", "Account", AccountTab, active, None),
      ]
      False -> [tab_button("account", "Account", AccountTab, active, None)]
    },
  )
}

fn tab_button(
  slug: String,
  label: String,
  tab: SettingsTab,
  active: SettingsTab,
  count: Option(Int),
) -> Element(Msg) {
  let on = tab == active
  html.button(
    [
      attr.id("tab-" <> slug),
      attr.type_("button"),
      attr.class(case on {
        True -> "settings-tab on"
        False -> "settings-tab"
      }),
      attr.role("tab"),
      attr.aria("selected", case on {
        True -> "true"
        False -> "false"
      }),
      // Roving tabindex: the active tab is the only stop in the Tab
      // order; Arrow keys (settings_tabs_js) move focus within the group.
      attr.attribute("aria-controls", slug <> "-panel"),
      attr.attribute("tabindex", case on {
        True -> "0"
        False -> "-1"
      }),
      event.on_click(TabSelected(tab)),
    ],
    [
      html.text(label),
      case count {
        Some(n) ->
          html.span([attr.class("settings-tab-count")], [
            html.text(int.to_string(n)),
          ])
        None -> element.none()
      },
    ],
  )
}

// ---------------------------------------------------------------------------
// Account section (all roles) & Users section (admin only)
// ---------------------------------------------------------------------------

fn account_section(
  state: State,
  principal: auth.Principal,
  active_tab: SettingsTab,
  api_key_list: List(auth.ApiKeyRecord),
  api_keys_seen: LoadSeen,
) -> Element(Msg) {
  let has_account = option.is_some(principal.account_id)
  let own_keys = case principal.account_id {
    None -> []
    Some(acct_id) ->
      list.filter(api_key_list, fn(k) { k.account_id == acct_id })
  }
  let has_cookie_session = case principal.method {
    auth.SessionCookie(_) -> True
    auth.StaticToken | auth.ApiKey(_) -> False
  }
  let pw_saving = state.pending_op == Some(ChangingAccountPassword)
  let signing_out_others = state.pending_op == Some(SigningOutOtherSessions)
  let busy = option.is_some(state.pending_op)
  html.section(
    [
      attr.id("account-panel"),
      attr.role("tabpanel"),
      attr.aria("labelledby", "tab-account"),
      attr.hidden(active_tab != AccountTab),
    ],
    [
      html.header([attr.class("settings-sec-head")], [
        html.div([], [
          html.h2([], [html.text("Account")]),
          html.p([attr.class("settings-sec-sub")], [
            html.text(case has_account {
              True ->
                "Manage your password, scoped API keys, and active browser sessions."
              False -> "Current authentication session."
            }),
          ]),
        ]),
      ]),
      html.div([attr.class("account-summary")], [
        html.p([], [
          html.strong([], [html.text("Signed in as: ")]),
          html.span([attr.id("account-username")], [
            html.text(principal.username),
          ]),
          html.text(" "),
          html.span([attr.id("account-role"), attr.class("badge")], [
            html.text(auth.role_to_string(principal.role)),
          ]),
        ]),
        case has_account {
          True -> element.none()
          False ->
            html.p([attr.class("muted")], [
              html.text(
                "Authenticated with a static server token (NEXUS_UI_TOKEN). Passwords, scoped API keys, and browser session management require user accounts.",
              ),
            ])
        },
      ]),
      case has_account {
        False -> element.none()
        True -> {
          let pw_open = option.is_some(state.account_pw_error) || pw_saving
          let pw_field =
            option.then(state.account_pw_error, classify_account_pw_error)
          let current_pw_err =
            active_field_error(
              True,
              state.account_pw_error,
              pw_field,
              AccountCurrentPwField,
            )
          let new_pw_err =
            active_field_error(
              True,
              state.account_pw_error,
              pw_field,
              AccountNewPwField,
            )
          let confirm_pw_err =
            active_field_error(
              True,
              state.account_pw_error,
              pw_field,
              AccountConfirmPwField,
            )
          let pw_general_err = case pw_field {
            None -> state.account_pw_error
            Some(_) -> None
          }
          html.details(
            [
              attr.id("account-password-details"),
              attr.class("account-password-box"),
              attr.open(pw_open),
            ],
            [
              html.summary([attr.class("account-password-summary")], [
                html.text("Change password"),
              ]),
              html.div([attr.class("account-password-body")], [
                keyed.element(
                  "form",
                  [
                    attr.id("account-password-form"),
                    attr.action("#"),
                    account_password_submitted(),
                  ],
                  [
                    #(
                      "acct-pw-" <> int.to_string(state.account_pw_form_gen),
                      html.div([], [
                        html.label([], [
                          html.text("Current password"),
                          html.input([
                            attr.id("account-current-password"),
                            attr.name("current_password"),
                            attr.type_("password"),
                            attr.required(True),
                            attr.attribute("autocomplete", "current-password"),
                            ..invalid_field_attrs(
                              option.is_some(current_pw_err),
                              "account-current-pw-err",
                            )
                          ]),
                          field_error("account-current-pw-err", current_pw_err),
                        ]),
                        html.label([], [
                          html.text("New password (at least 10 characters)"),
                          html.input([
                            attr.id("account-new-password"),
                            attr.name("new_password"),
                            attr.type_("password"),
                            attr.required(True),
                            attr.attribute("minlength", "10"),
                            attr.attribute("autocomplete", "new-password"),
                            ..invalid_field_attrs(
                              option.is_some(new_pw_err),
                              "account-new-pw-err",
                            )
                          ]),
                          field_error("account-new-pw-err", new_pw_err),
                        ]),
                        html.label([], [
                          html.text("Confirm new password"),
                          html.input([
                            attr.id("account-confirm-password"),
                            attr.name("confirm_password"),
                            attr.type_("password"),
                            attr.required(True),
                            attr.attribute("minlength", "10"),
                            attr.attribute("autocomplete", "new-password"),
                            ..invalid_field_attrs(
                              option.is_some(confirm_pw_err),
                              "account-confirm-pw-err",
                            )
                          ]),
                          field_error("account-confirm-pw-err", confirm_pw_err),
                        ]),
                        html.button(
                          [
                            attr.id("account-pw-submit"),
                            attr.type_("submit"),
                            attr.disabled(busy),
                            ..busy_attrs(pw_saving)
                          ],
                          [
                            html.text(case pw_saving {
                              True -> "Saving…"
                              False -> "Update password"
                            }),
                          ],
                        ),
                      ]),
                    ),
                    #("form-err", form_error("", pw_general_err)),
                  ],
                ),
              ]),
            ],
          )
        }
      },
      case has_account {
        False -> element.none()
        True -> account_api_keys_box(state, principal, own_keys, api_keys_seen)
      },
      html.div([attr.class("account-sessions-actions")], [
        case has_account && has_cookie_session {
          False -> element.none()
          True ->
            html.button(
              [
                attr.id("account-sign-out-others"),
                attr.type_("button"),
                attr.disabled(busy),
                event.on_click(AccountSignOutOthersArmed),
              ],
              [html.text("Sign out other sessions")],
            )
        },
        html.form(
          [
            attr.class("account-logout-form"),
            attr.method("post"),
            attr.action("/logout"),
          ],
          [
            html.button(
              [
                attr.id("account-logout"),
                attr.type_("submit"),
              ],
              [html.text("Sign out")],
            ),
          ],
        ),
        case has_account && has_cookie_session {
          False -> element.none()
          True ->
            html.div(
              [
                attr.id("account-sign-out-others-confirm"),
                attr.class("confirm-delete"),
                attr.role("status"),
                attr.aria("live", "polite"),
                attr.hidden(!state.account_confirm_sign_out_others),
              ],
              [
                html.span([], [
                  html.text(
                    "Sign out all other browser sessions? You will stay signed in here.",
                  ),
                ]),
                html.button(
                  [
                    attr.id("account-sign-out-others-confirm-btn"),
                    attr.type_("button"),
                    attr.class("danger"),
                    attr.aria("label", "Sign out all other sessions"),
                    attr.disabled(busy),
                    event.on_click(AccountSignOutOthersClicked),
                    ..busy_attrs(signing_out_others)
                  ],
                  [
                    html.text(case signing_out_others {
                      True -> "Signing out…"
                      False -> "Sign out others"
                    }),
                  ],
                ),
                keep_button(
                  "other sessions",
                  signing_out_others,
                  AccountSignOutOthersCancelled,
                ),
              ],
            )
        },
      ]),
    ],
  )
}

fn account_api_keys_box(
  state: State,
  principal: auth.Principal,
  own_keys: List(auth.ApiKeyRecord),
  seen: LoadSeen,
) -> Element(Msg) {
  let roles = auth.mintable_roles(principal.role)
  let now_s = timing.wall_now_s()
  let key_form_err = case state.api_key_error_in_form {
    True -> state.api_key_error
    False -> None
  }
  let key_field = option.then(key_form_err, classify_api_key_error)
  let key_name_err =
    active_field_error(True, key_form_err, key_field, ApiKeyNameField)
  let key_role_err =
    active_field_error(True, key_form_err, key_field, ApiKeyRoleField)
  let key_expiry_err =
    active_field_error(True, key_form_err, key_field, ApiKeyExpiryField)
  let key_general_err = case key_field {
    None -> key_form_err
    Some(_) -> None
  }
  html.div(
    [attr.id("account-api-keys-box"), attr.class("account-api-keys-box")],
    [
      html.div([], [
        html.h3([], [html.text("API Keys")]),
        html.p([attr.class("settings-sec-sub")], [
          html.text(
            "Create scoped Bearer tokens for scripts and automation. Plaintext keys are shown once at creation.",
          ),
        ]),
      ]),
      case state.api_key_minted {
        None -> element.none()
        Some(#(name, plaintext)) ->
          html.div(
            [
              attr.id("api-key-minted-banner"),
              attr.class("api-key-minted-banner"),
              attr.role("status"),
            ],
            [
              html.p([], [
                html.strong([], [
                  html.text("API key created (" <> name <> "): "),
                ]),
                html.text("Copy it now — it will not be shown again."),
              ]),
              html.div([attr.class("api-key-minted-row")], [
                html.code([attr.id("api-key-minted-value")], [
                  html.text(plaintext),
                ]),
                html.button(
                  [
                    attr.id("api-key-minted-copy"),
                    attr.type_("button"),
                    attr.class("ctl"),
                    attr.data("api-key-copy", "true"),
                    attr.aria("label", "Copy API key"),
                  ],
                  [html.text("Copy")],
                ),
                html.button(
                  [
                    attr.id("api-key-minted-dismiss"),
                    attr.type_("button"),
                    attr.class("ctl"),
                    event.on_click(AccountApiKeyMintedDismissed),
                  ],
                  [html.text("Dismiss")],
                ),
              ]),
            ],
          )
      },
      keyed.element(
        "form",
        [
          attr.id("api-key-create-form"),
          attr.action("#"),
          account_api_key_submitted(),
        ],
        [
          #(
            "api-key-create-" <> int.to_string(state.api_key_form_gen),
            html.div([attr.class("api-key-create-fields")], [
              html.label([], [
                html.span([], [html.text("Name"), required_mark()]),
                html.input([
                  attr.id("api-key-name"),
                  attr.name("name"),
                  attr.type_("text"),
                  attr.placeholder("e.g. ci-script"),
                  attr.required(True),
                  attr.attribute("maxlength", "64"),
                  ..invalid_field_attrs(
                    option.is_some(key_name_err),
                    "api-key-name-err",
                  )
                ]),
                field_error("api-key-name-err", key_name_err),
              ]),
              html.label([], [
                html.text("Role"),
                html.select(
                  [
                    attr.id("api-key-role"),
                    attr.name("role"),
                    ..invalid_field_attrs(
                      option.is_some(key_role_err),
                      "api-key-role-err",
                    )
                  ],
                  list.map(roles, fn(r) {
                    let label = auth.role_to_string(r)
                    html.option([attr.value(label)], label)
                  }),
                ),
                field_error("api-key-role-err", key_role_err),
              ]),
              html.label([], [
                html.text("Expiry"),
                html.select(
                  [
                    attr.id("api-key-expiry"),
                    attr.name("expiry_days"),
                    ..invalid_field_attrs(
                      option.is_some(key_expiry_err),
                      "api-key-expiry-err",
                    )
                  ],
                  [
                    html.option([attr.value("")], "Never"),
                    html.option([attr.value("30")], "30 days"),
                    html.option([attr.value("90")], "90 days"),
                    html.option([attr.value("365")], "365 days"),
                  ],
                ),
                field_error("api-key-expiry-err", key_expiry_err),
              ]),
              html.button(
                [
                  attr.id("api-key-create-submit"),
                  attr.type_("submit"),
                  attr.disabled(state.api_key_creating),
                  ..busy_attrs(state.api_key_creating)
                ],
                [
                  html.text(case state.api_key_creating {
                    True -> "Creating…"
                    False -> "Create API key"
                  }),
                ],
              ),
            ]),
          ),
          #("form-err", form_error("", key_general_err)),
        ],
      ),
      case seen, own_keys {
        Loading, [] | Retrying, [] -> loading_line()
        LoadFailed, [] ->
          load_failed_row(
            "Could not load API keys.",
            "retry-api-keys-load",
            LoadRetryApiKeys,
          )
        _, [] -> html.p([attr.class("muted")], [html.text("No API keys yet.")])
        _, rows ->
          element.fragment([
            html.ul(
              [attr.id("account-api-keys-list"), attr.class("api-keys-list")],
              list.map(rows, fn(k) {
                // For cookie sessions, `principal.role` is the owning account's
                // role. For an API-key-authenticated view, `principal.role` is
                // the viewing key's clamped role rather than the account's, so
                // pass `k.role` to avoid mislabeling higher-scoped sibling keys.
                let owner_role = case principal.method {
                  auth.ApiKey(_) -> k.role
                  auth.SessionCookie(_) | auth.StaticToken -> principal.role
                }
                api_key_row(
                  state,
                  k,
                  owner_role,
                  now_s,
                  AccountApiKeyRevokeArmed,
                  AccountApiKeyRevokeConfirmed,
                  AccountApiKeyRevokeCancelled,
                )
              }),
            ),
            ..case seen {
              LoadFailed -> [
                stale_refresh_row("retry-api-keys-load", LoadRetryApiKeys),
              ]
              _ -> []
            }
          ])
      },
    ],
  )
}

fn api_key_row(
  state: State,
  k: auth.ApiKeyRecord,
  owner_role: auth.Role,
  now_s: Int,
  on_arm: fn(String) -> Msg,
  on_confirm: fn(String) -> Msg,
  on_cancel: Msg,
) -> Element(Msg) {
  let confirming = state.api_key_confirm_revoke == Some(k.id)
  let revoking = case state.pending_op {
    Some(RevokingApiKey(id, _)) if id == k.id -> True
    _ -> False
  }
  let busy = option.is_some(state.pending_op)
  let expired = !auth.api_key_live(k, now_s)
  let effective_role = auth.clamp_role(k.role, owner_role)
  let last_used_el = case k.last_used_at {
    None -> html.text("never used")
    Some(ts) ->
      element.fragment([
        html.text("last used "),
        relative_time_el(now_s, ts),
      ])
  }
  let expiry_el = case k.expires_at {
    None -> html.text("no expiry")
    Some(ts) -> expiry_time_el(now_s, ts)
  }
  html.li([attr.class("api-key-row"), attr.data("api-key-id", k.id)], [
    html.div([attr.class("settings-row-main")], [
      html.strong([], [html.text(k.name)]),
      html.code([], [html.text(auth.api_key_prefix <> k.key_prefix <> "…")]),
      html.span([attr.class("badge")], [html.text(auth.role_to_string(k.role))]),
      case effective_role == k.role {
        True -> element.none()
        False ->
          html.span([attr.class("badge")], [
            html.text("effective: " <> auth.role_to_string(effective_role)),
          ])
      },
      case expired {
        True -> span_badge("off", "expired")
        False -> element.none()
      },
    ]),
    html.div([attr.class("api-key-meta muted")], [
      last_used_el,
      html.text(" · "),
      expiry_el,
    ]),
    html.div([attr.class("settings-row-actions")], [
      html.button(
        [
          attr.type_("button"),
          attr.class("ctl danger-quiet"),
          attr.aria("label", "Revoke API key " <> k.name),
          attr.disabled(busy),
          event.on_click(on_arm(k.id)),
          ..busy_attrs(revoking)
        ],
        [html.text("Revoke")],
      ),
    ]),
    html.div(
      [
        attr.class("confirm-delete"),
        attr.role("status"),
        attr.aria("live", "polite"),
        attr.hidden(!confirming),
      ],
      [
        html.span([], [
          html.text(
            "Revoke API key \""
            <> k.name
            <> "\"? Scripts using it will lose access immediately.",
          ),
        ]),
        html.button(
          [
            attr.type_("button"),
            attr.class("danger"),
            attr.aria("label", "Revoke API key " <> k.name),
            attr.disabled(busy),
            event.on_click(on_confirm(k.id)),
            ..busy_attrs(revoking)
          ],
          [
            html.text(case revoking {
              True -> "Revoking…"
              False -> "Revoke"
            }),
          ],
        ),
        keep_button(k.name, revoking, on_cancel),
      ],
    ),
  ])
}

fn users_section(
  state: State,
  principal: auth.Principal,
  accounts: List(auth.Account),
  api_keys: List(auth.ApiKeyRecord),
  seen: LoadSeen,
) -> Element(Msg) {
  html.section(
    [
      attr.id("users-panel"),
      attr.role("tabpanel"),
      attr.aria("labelledby", "tab-users"),
      attr.hidden(state.tab != UsersTab),
    ],
    case state.user_add_open {
      True -> [user_add_editor(state)]
      False -> [
        html.header([attr.class("settings-sec-head")], [
          html.div([], [
            html.h2([], [html.text("Users")]),
            html.p([attr.class("settings-sec-sub")], [
              html.text("Manage user accounts and roles for this instance."),
            ]),
          ]),
          html.button(
            [
              attr.id("user-add-toggle"),
              attr.type_("button"),
              attr.class("settings-add-btn"),
              event.on_click(UserAddToggled),
            ],
            [html.text("Add user")],
          ),
        ]),
        case seen, accounts {
          Loading, [] | Retrying, [] -> loading_line()
          LoadFailed, [] ->
            load_failed_row(
              "Could not load users.",
              "retry-accounts-load",
              LoadRetryAccounts,
            )
          _, [] ->
            html.p([attr.class("muted")], [html.text("No user accounts found.")])
          _, rows ->
            element.fragment([
              html.ul(
                [attr.id("users-list"), attr.class("settings-list")],
                list.map(rows, fn(acct) {
                  user_row(state, principal, acct, api_keys)
                }),
              ),
              ..case seen {
                LoadFailed -> [
                  stale_refresh_row("retry-accounts-load", LoadRetryAccounts),
                ]
                _ -> []
              }
            ])
        },
      ]
    },
  )
}

fn user_add_editor(state: State) -> Element(Msg) {
  let user_add_saving = state.pending_op == Some(AddingUser)
  let busy = option.is_some(state.pending_op)
  let gen = int.to_string(state.user_add_form_gen)
  let username_err =
    active_field_error(
      True,
      state.user_last_error,
      state.user_add_invalid_field,
      UserAddUsernameField,
    )
  let role_err =
    active_field_error(
      True,
      state.user_last_error,
      state.user_add_invalid_field,
      UserAddRoleField,
    )
  let password_err =
    active_field_error(
      True,
      state.user_last_error,
      state.user_add_invalid_field,
      UserAddPasswordField,
    )
  let general_err =
    active_form_error(True, state.user_last_error, state.user_add_invalid_field)
  settings_editor_shell(
    EditorShellConfig(
      id: "add-user-editor",
      extra_class: "",
      data_tab: None,
      title_id: "add-user-editor-title",
      back_label: "Back to Users",
      title: "Add user",
      entity: None,
      back_msg: UserAddToggled,
      cancel_msg: UserAddCancelled,
      cancel_id: Some("user-add-cancel"),
      form_id: "user-add-form",
      on_submit: user_add_submitted(),
      submit_id: Some("user-add-submit"),
      submit_label: "Create user",
      submit_title: None,
      saving: user_add_saving,
      submit_disabled: busy,
      sub_tabs: None,
      discard_pending: state.discard_pending,
      summary: "new account · local auth",
      summary_compact: "new account",
    ),
    [
      #(
        "identity-pair",
        html.div([attr.class("form-grid-2")], [
          keyed.element("div", [attr.class("form-field")], [
            #(
              "lbl",
              html.label([attr.for("user-add-username")], [
                html.text("Username"),
                required_mark(),
              ]),
            ),
            #(
              "username-" <> gen,
              html.input([
                attr.id("user-add-username"),
                attr.name("username"),
                attr.type_("text"),
                attr.required(True),
                attr.aria("required", "true"),
                attr.attribute("maxlength", "64"),
                attr.attribute("autocomplete", "off"),
                attr.data("editor-autofocus", ""),
                event.on_input(fn(_) { DialogTouched }),
                ..invalid_field_attrs(
                  option.is_some(username_err),
                  "user-add-username-err",
                )
              ]),
            ),
            #("err", field_error("user-add-username-err", username_err)),
          ]),
          keyed.element("div", [attr.class("form-field")], [
            #(
              "lbl",
              html.label([attr.for("user-add-role")], [html.text("Role")]),
            ),
            #(
              "role-" <> gen,
              html.select(
                [
                  attr.id("user-add-role"),
                  attr.name("role"),
                  event.on_change(fn(_) { DialogTouched }),
                  ..invalid_field_attrs(
                    option.is_some(role_err),
                    "user-add-role-err",
                  )
                ],
                [
                  html.option([attr.value("member")], "member"),
                  html.option([attr.value("admin")], "admin"),
                  html.option([attr.value("readonly")], "readonly"),
                ],
              ),
            ),
            #("err", field_error("user-add-role-err", role_err)),
          ]),
        ]),
      ),
      #(
        "password-field",
        keyed.element("div", [attr.class("form-field")], [
          #(
            "lbl",
            html.label([attr.for("user-add-password")], [
              html.text("Initial password (at least 10 characters)"),
              required_mark(),
            ]),
          ),
          #(
            "password-" <> gen,
            html.input([
              attr.id("user-add-password"),
              attr.name("password"),
              attr.type_("password"),
              attr.required(True),
              attr.aria("required", "true"),
              attr.attribute("minlength", "10"),
              attr.attribute("autocomplete", "new-password"),
              event.on_input(fn(_) { DialogTouched }),
              ..invalid_field_attrs(
                option.is_some(password_err),
                "user-add-password-err",
              )
            ]),
          ),
          #("err", field_error("user-add-password-err", password_err)),
        ]),
      ),
      #("form-err", case general_err {
        None -> element.none()
        Some(err) ->
          html.p(
            [
              attr.id("users-error"),
              attr.role("alert"),
              attr.class("form-error"),
            ],
            [html.text(err)],
          )
      }),
    ],
  )
}

fn user_row(
  state: State,
  principal: auth.Principal,
  acct: auth.Account,
  all_api_keys: List(auth.ApiKeyRecord),
) -> Element(Msg) {
  let is_disabled = option.is_some(acct.disabled_at)
  let is_self = principal.account_id == Some(acct.id)
  let confirming_disable = state.user_confirm_disable == Some(acct.id)
  let disabling = state.pending_op == Some(DisablingUser(acct.id))
  let confirming_delete = state.user_confirm_delete == Some(acct.id)
  let deleting = state.pending_op == Some(DeletingUser(acct.id))
  let pending_role = case state.user_confirm_role {
    Some(#(uid, role)) if uid == acct.id -> Some(role)
    _ -> None
  }
  let selected_role = option.unwrap(pending_role, acct.role)
  let updating_role = state.pending_op == Some(UpdatingUserRole(acct.id))
  let resetting_pw = state.user_reset_pw_for == Some(acct.id)
  let saving_pw = state.pending_op == Some(ResettingUserPassword(acct.id))
  let busy = option.is_some(state.pending_op)
  let acct_keys = list.filter(all_api_keys, fn(k) { k.account_id == acct.id })
  let now_s = timing.wall_now_s()
  html.li(
    [
      attr.class("settings-row user-row"),
      attr.data("account-id", acct.id),
    ],
    [
      html.div([attr.class("settings-row-main")], [
        html.strong([], [html.text(acct.username)]),
        case is_self {
          True -> html.span([attr.class("badge")], [html.text("you")])
          False -> element.none()
        },
        case is_disabled {
          True -> span_badge("off", "disabled")
          False -> span_badge("ok", "active")
        },
      ]),
      keyed.element("div", [attr.class("settings-row-actions")], [
        #(
          "role-" <> acct.id <> "-" <> int.to_string(state.user_role_select_gen),
          html.select(
            list.flatten([
              [
                attr.aria("label", "Role for " <> acct.username),
                attr.disabled(is_self || busy),
                event.on_change(fn(val) {
                  case auth.role_from_string(val) == Ok(acct.role) {
                    True -> UserRoleCancelled
                    False -> UserRoleChanged(acct.id, val)
                  }
                }),
              ],
              busy_attrs(updating_role),
              case is_self {
                True -> [attr.title("You cannot change your own role")]
                False -> []
              },
            ]),
            [
              html.option(
                [
                  attr.value("admin"),
                  attr.selected(selected_role == auth.Admin),
                ],
                "admin",
              ),
              html.option(
                [
                  attr.value("member"),
                  attr.selected(selected_role == auth.Member),
                ],
                "member",
              ),
              html.option(
                [
                  attr.value("readonly"),
                  attr.selected(selected_role == auth.ReadOnly),
                ],
                "readonly",
              ),
            ],
          ),
        ),
        #(
          "disable",
          html.button(
            [
              attr.type_("button"),
              attr.class("ctl"),
              attr.aria("label", case is_disabled {
                True -> "Enable user " <> acct.username
                False -> "Disable user " <> acct.username
              }),
              attr.disabled(is_self || busy),
              event.on_click(case is_disabled {
                True -> UserDisableToggled(acct.id, False)
                False -> UserDisableArmed(acct.id)
              }),
              ..case is_self {
                True -> [attr.title("You cannot disable your own account")]
                False -> []
              }
            ],
            [
              html.text(case is_disabled {
                True -> "Enable"
                False -> "Disable"
              }),
            ],
          ),
        ),
        #(
          "reset-pw",
          html.button(
            [
              attr.type_("button"),
              attr.class("ctl"),
              attr.aria("label", "Reset password for " <> acct.username),
              attr.attribute("data-reset-pw-trigger", "true"),
              attr.disabled(busy),
              event.on_click(UserResetPwToggled(acct.id)),
            ],
            [html.text("Reset password")],
          ),
        ),
        #(
          "delete",
          html.button(
            list.flatten([
              [
                attr.type_("button"),
                attr.class("ctl danger-quiet"),
                attr.aria("label", "Delete " <> acct.username),
                attr.disabled(is_self || busy),
                event.on_click(UserDeleteArmed(acct.id)),
              ],
              busy_attrs(deleting),
              case is_self {
                True -> [attr.title("You cannot delete your own account")]
                False -> []
              },
            ]),
            [html.text("Delete")],
          ),
        ),
      ]),
      case is_self {
        True -> element.none()
        False -> {
          let role_label = auth.role_to_string(selected_role)
          html.div(
            [
              attr.class("confirm-delete"),
              attr.data("confirm-return", "role"),
              attr.role("status"),
              attr.aria("live", "polite"),
              attr.hidden(option.is_none(pending_role)),
            ],
            [
              html.span([], [
                html.text(
                  "Change "
                  <> acct.username
                  <> "'s role from "
                  <> auth.role_to_string(acct.role)
                  <> " to "
                  <> role_label
                  <> "?",
                ),
              ]),
              html.button(
                [
                  attr.type_("button"),
                  attr.class("danger"),
                  attr.aria(
                    "label",
                    "Confirm role change for "
                      <> acct.username
                      <> " to "
                      <> role_label,
                  ),
                  attr.disabled(busy),
                  event.on_click(UserRoleConfirmed(acct.id, selected_role)),
                  ..busy_attrs(updating_role)
                ],
                [
                  html.text(case updating_role {
                    True -> "Updating…"
                    False -> "Change role"
                  }),
                ],
              ),
              keep_button(
                acct.username <> "'s role",
                updating_role,
                UserRoleCancelled,
              ),
            ],
          )
        }
      },
      case is_self {
        True -> element.none()
        False ->
          html.div(
            [
              attr.class("confirm-delete"),
              attr.role("status"),
              attr.aria("live", "polite"),
              attr.hidden(!confirming_delete),
            ],
            [
              html.span([], [
                html.text(
                  "Delete "
                  <> acct.username
                  <> "? This permanently removes the account and its API keys.",
                ),
              ]),
              html.button(
                [
                  attr.type_("button"),
                  attr.class("danger"),
                  attr.aria("label", "Delete " <> acct.username),
                  attr.disabled(busy),
                  event.on_click(UserDeleteConfirmed(acct.id)),
                  ..busy_attrs(deleting)
                ],
                [
                  html.text(case deleting {
                    True -> "Deleting…"
                    False -> "Delete"
                  }),
                ],
              ),
              keep_button(acct.username, deleting, UserDeleteCancelled),
            ],
          )
      },
      case is_self || is_disabled {
        True -> element.none()
        False ->
          html.div(
            [
              attr.class("confirm-delete"),
              attr.role("status"),
              attr.aria("live", "polite"),
              attr.hidden(!confirming_disable),
            ],
            [
              html.span([], [
                html.text(
                  "Disable "
                  <> acct.username
                  <> "? Active sessions will be revoked immediately.",
                ),
              ]),
              html.button(
                [
                  attr.type_("button"),
                  attr.class("danger"),
                  attr.aria("label", "Disable " <> acct.username),
                  attr.disabled(busy),
                  event.on_click(UserDisableToggled(acct.id, True)),
                  ..busy_attrs(disabling)
                ],
                [
                  html.text(case disabling {
                    True -> "Disabling…"
                    False -> "Disable"
                  }),
                ],
              ),
              keep_button(acct.username, disabling, UserDisableCancelled),
            ],
          )
      },
      case resetting_pw {
        False -> element.none()
        True -> {
          let reset_err_id = "user-reset-pw-err-" <> acct.id
          let reset_pw_err = state.user_last_error
          keyed.element(
            "form",
            [
              attr.class("user-reset-pw-form"),
              attr.action("#"),
              user_reset_pw_submitted(acct.id),
            ],
            [
              #(
                "reset-pw-"
                  <> acct.id
                  <> "-"
                  <> int.to_string(state.user_reset_pw_gen),
                html.div([], [
                  html.label([attr.class("user-reset-pw-field")], [
                    html.span([], [
                      html.text("New password for " <> acct.username),
                    ]),
                    html.input([
                      attr.name("password"),
                      attr.type_("password"),
                      attr.aria("label", "New password for " <> acct.username),
                      attr.placeholder("At least 10 characters"),
                      attr.required(True),
                      attr.attribute("minlength", "10"),
                      attr.attribute("autocomplete", "new-password"),
                      ..invalid_field_attrs(
                        option.is_some(reset_pw_err),
                        reset_err_id,
                      )
                    ]),
                    field_error(reset_err_id, reset_pw_err),
                  ]),
                  html.div([attr.class("user-reset-pw-actions")], [
                    html.button(
                      [
                        attr.type_("submit"),
                        attr.class("ctl"),
                        attr.disabled(busy),
                        ..busy_attrs(saving_pw)
                      ],
                      [
                        html.text(case saving_pw {
                          True -> "Saving…"
                          False -> "Save password"
                        }),
                      ],
                    ),
                    html.button(
                      [
                        attr.type_("button"),
                        attr.class("ctl"),
                        attr.disabled(saving_pw),
                        attr.aria(
                          "label",
                          "Cancel password reset for " <> acct.username,
                        ),
                        event.on_click(UserResetPwCancelled),
                      ],
                      [html.text("Cancel")],
                    ),
                  ]),
                ]),
              ),
            ],
          )
        }
      },
      case acct_keys {
        [] -> element.none()
        keys ->
          html.details([attr.class("user-api-keys")], [
            html.summary([attr.class("user-api-keys-summary muted")], [
              html.text("API keys (" <> int.to_string(list.length(keys)) <> ")"),
            ]),
            html.ul(
              [attr.class("api-keys-list user-api-keys-list")],
              list.map(keys, fn(k) {
                api_key_row(
                  state,
                  k,
                  acct.role,
                  now_s,
                  UserApiKeyRevokeArmed,
                  UserApiKeyRevokeConfirmed,
                  UserApiKeyRevokeCancelled,
                )
              }),
            ),
          ])
      },
    ],
  )
}

fn account_api_key_submitted() -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    AccountApiKeySubmitted(
      name: result.unwrap(form_field(entries, "name"), ""),
      role_raw: result.unwrap(form_field(entries, "role"), "readonly"),
      expiry_days_raw: result.unwrap(form_field(entries, "expiry_days"), ""),
    )
  })
  |> server_component.include(["detail.formData"])
}

fn account_password_submitted() -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    AccountPasswordSubmitted(
      current: result.unwrap(form_field(entries, "current_password"), ""),
      next: result.unwrap(form_field(entries, "new_password"), ""),
      confirm: result.unwrap(form_field(entries, "confirm_password"), ""),
    )
  })
  |> server_component.include(["detail.formData"])
}

fn user_add_submitted() -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    UserAddSubmitted(
      username: result.unwrap(form_field(entries, "username"), ""),
      role_raw: result.unwrap(form_field(entries, "role"), "member"),
      password: result.unwrap(form_field(entries, "password"), ""),
    )
  })
  |> server_component.include(["detail.formData"])
}

fn user_reset_pw_submitted(id: String) -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    UserResetPwSubmitted(
      id: id,
      password: result.unwrap(form_field(entries, "password"), ""),
    )
  })
  |> server_component.include(["detail.formData"])
}

/// The Providers section, verbatim from the pre-bots settings page.
fn providers_section(
  state: State,
  provider_list: List(Provider),
  bot_list: List(Bot),
  providers_seen: LoadSeen,
) -> Element(Msg) {
  let editing_provider = case state.edit {
    Some(id) ->
      list.find(provider_list, fn(p) { p.id == id }) |> option.from_result
    None -> None
  }
  html.section(
    [
      attr.id("providers-panel"),
      attr.role("tabpanel"),
      attr.aria("labelledby", "tab-providers"),
      attr.hidden(state.tab != ProvidersTab),
    ],
    case state.open, editing_provider {
      True, _ -> [add_provider_form(state)]
      False, Some(p) -> [provider_edit_form(state, p)]
      False, None -> [
        html.header([attr.class("settings-sec-head")], [
          html.div([], [
            html.h2([], [html.text("Providers")]),
            html.p([attr.class("settings-sec-sub")], [
              html.text(
                "Providers are OpenAI-compatible endpoints. Keys are encrypted "
                <> "at rest and never shown\u{a0}back.",
              ),
            ]),
          ]),
          html.button(
            [
              attr.id("add-provider"),
              attr.type_("button"),
              attr.class("settings-add-btn"),
              event.on_click(AddToggled),
            ],
            [html.text("Add provider")],
          ),
        ]),
        ..case provider_list, providers_seen {
          [], Loading -> [loading_line()]
          [], Retrying -> [loading_line()]
          [], LoadFailed -> [
            load_failed_row(
              "Providers could not be loaded.",
              "retry-providers-load",
              LoadRetryProviders,
            ),
          ]
          [], Loaded -> [
            html.p([attr.class("muted")], [
              html.text("No providers yet. Add one to start chatting."),
            ]),
          ]
          providers, _ -> [
            html.div(
              [attr.class("provider-list")],
              list.map(providers, provider_row(state, _, bot_list)),
            ),
            ..case providers_seen {
              LoadFailed -> [
                stale_refresh_row("retry-providers-load", LoadRetryProviders),
              ]
              _ -> []
            }
          ]
        }
      ]
    },
  )
}

/// The Bots section (bots plan P1): per-row inline editor, add form,
/// two-step delete — mirroring the provider rows. Everything bot-fed
/// (names, descriptions, prompts) is hostile text under the UI
/// contract: Lustre text nodes, never innerHTML.
fn bots_section(
  state: State,
  provider_list: List(Provider),
  bot_list: List(Bot),
  mcp_list: List(McpServerInfo),
  skill_list: List(SkillView),
  providers_seen: LoadSeen,
  bots_seen: LoadSeen,
  mcp_seen: LoadSeen,
  skills_seen: LoadSeen,
) -> Element(Msg) {
  let no_providers = provider_list == []
  let editing_bot = case state.bot_edit {
    Some(id) -> list.find(bot_list, fn(b) { b.id == id }) |> option.from_result
    None -> None
  }
  html.section(
    [
      attr.id("bots-panel"),
      attr.role("tabpanel"),
      attr.aria("labelledby", "tab-bots"),
      attr.hidden(state.tab != BotsTab),
    ],
    case state.bots_open && !no_providers, editing_bot {
      True, _ -> [
        add_bot_form(
          state,
          provider_list,
          mcp_list,
          skill_list,
          mcp_seen,
          skills_seen,
        ),
      ]
      False, Some(b) -> [
        bot_edit_form(
          state,
          b,
          provider_list,
          mcp_list,
          skill_list,
          mcp_seen,
          skills_seen,
        ),
      ]
      False, None -> [
        html.header([attr.class("settings-sec-head")], [
          html.div([], [
            html.h2([], [html.text("Bots")]),
            html.p([attr.class("settings-sec-sub")], [
              html.text(
                "A bot is a named profile — provider, model, system prompt — "
                <> "that a new thread is created from. Existing threads keep "
                <> "what they froze at creation.",
              ),
            ]),
          ]),
          html.button(
            [
              attr.id("add-bot"),
              attr.type_("button"),
              attr.class("settings-add-btn"),
              attr.disabled(no_providers),
              attr.title(case no_providers {
                True -> "Add a provider first"
                False -> "Add a new bot"
              }),
              event.on_click(
                BotAddToggled(case provider_list {
                  [] -> None
                  [first, ..] -> Some(first.id)
                }),
              ),
            ],
            [html.text("Add bot")],
          ),
        ]),
        case provider_list, bot_list, providers_seen, bots_seen {
          [], _, Loading, _ -> loading_line()
          [], _, Retrying, _ -> loading_line()
          [], _, LoadFailed, _ ->
            load_failed_row(
              "Providers could not be loaded.",
              "retry-providers-load-bots",
              LoadRetryProviders,
            )
          [], _, Loaded, _ ->
            html.div([attr.class("settings-empty-row")], [
              html.p([attr.class("muted")], [
                html.text("No providers yet — add one before creating bots."),
              ]),
              html.button(
                [
                  attr.id("go-to-providers"),
                  attr.type_("button"),
                  attr.class("open-settings-btn"),
                  event.on_click(TabSelected(ProvidersTab)),
                ],
                [html.text("Go to Providers")],
              ),
            ])
          _, [], _, Loading -> loading_line()
          _, [], _, Retrying -> loading_line()
          _, [], _, LoadFailed ->
            load_failed_row(
              "Bots could not be loaded.",
              "retry-bots-load",
              LoadRetryBots,
            )
          _, [], _, Loaded ->
            html.p([attr.class("muted")], [
              html.text(
                "No bots yet. Add one to start threads from a preset "
                <> "provider, model, and prompt.",
              ),
            ])
          _, bots, _, _ ->
            element.fragment([
              keyed.element(
                "div",
                [attr.class("bot-list")],
                list.map(bots, fn(bot) {
                  #(bot.id, bot_row(state, bot, provider_list))
                }),
              ),
              ..case bots_seen {
                LoadFailed -> [
                  stale_refresh_row("retry-bots-load", LoadRetryBots),
                ]
                _ -> []
              }
            ])
        },
      ]
    },
  )
}

/// One bot row: name, description, provider/model identity, the edit +
/// delete controls, the hidden inline editor, and the two-step delete
/// confirmation — the provider-row shape. The prompt (explicit or the
/// default) shows as a truncated preview under the identity line.
fn bot_row(
  state: State,
  b: Bot,
  provider_list: List(Provider),
) -> Element(Msg) {
  let id = b.id
  let provider_name = case
    list.find(provider_list, fn(p) { p.id == b.provider_id })
  {
    Ok(provider) -> provider.name
    // The provider cannot be deleted while a bot pins it (RESTRICT), so
    // this is a list-lag cosmetic fallback only.
    Error(_) -> b.provider_id
  }
  html.div([attr.class("bot-row"), attr.data("bot-id", id)], [
    html.div(
      [attr.class("provider-main")],
      list.flatten([
        [
          html.div([attr.class("provider-head")], [
            html.strong([attr.class("provider-name")], [html.text(b.name)]),
            // The blocked-gate badge (bots plan P3a, Wave 3 F17), mirroring the
            // provider row's "off" badge: the open gate is the normal
            // state and says nothing.
            case b.allow_inbound {
              True -> element.none()
              False -> span_badge("off", "bot DMs off")
            },
          ]),
          // Wave 5 (F14): the identity line reads as data — mono face,
          // tabular figures — and the description keeps its own prose line.
          html.span([attr.class("provider-sub mono-meta")], [
            html.text(provider_name <> " · " <> b.model),
          ]),
          case b.description {
            "" -> element.none()
            description ->
              html.span([attr.class("provider-sub")], [html.text(description)])
          },
        ],
        // Bot-card meta hierarchy (`F6`): UNcustomized defaults collapse
        // into one dimmer line ("default prompt · default tools"), while
        // overrides — a prompt excerpt, an explicit toolset — render at
        // full weight, so a customized bot visually differs from a stock
        // one at a glance.
        bot_meta_lines(b.system_prompt, b.tools, b.mcp_servers),
        [
          case b.context_window {
            Some(window) ->
              html.span([attr.class("provider-sub mono-meta")], [
                html.text(
                  "context window: " <> format_int_commas(window) <> " tokens",
                ),
              ])
            None -> element.none()
          },
          bot_workspace_summary(b),
        ],
      ]),
    ),
    html.div([attr.class("row-controls")], [
      // The inbound gate toggle (bots plan P3a): the button names the
      // action, Enable/Disable style — clicking an open gate closes it.
      {
        let toggling = state.pending_op == Some(TogglingBotInbound(id))
        let busy = option.is_some(state.pending_op)
        settings_control(
          case toggling, b.allow_inbound {
            True, _ -> "Saving…"
            False, True -> "Block bot DMs"
            False, False -> "Allow bot DMs"
          },
          case b.allow_inbound {
            True -> "Block direct messages from other bots to this bot"
            False -> "Allow direct messages from other bots to this bot"
          },
          case b.allow_inbound {
            True -> "Block bot DMs for " <> b.name
            False -> "Allow bot DMs for " <> b.name
          },
          busy,
          toggling,
          BotInboundToggled(id, !b.allow_inbound),
          [],
        )
      },
      settings_control(
        "Edit",
        "Edit this bot",
        "Edit bot " <> b.name,
        pending_targets_bot(state.pending_op, id),
        False,
        BotEditToggled(
          id,
          b.provider_id,
          b.model,
          b.tools,
          b.mcp_servers,
          b.skill_mode,
          b.skill_ids,
        ),
        [],
      ),
      // Duplicate (nexus-twxl): one click copies the whole config into
      // a new row named "<name> copy" — the only busy state is this
      // very op targeting this row.
      {
        let duplicating = state.pending_op == Some(DuplicatingBot(id))
        let busy = option.is_some(state.pending_op)
        settings_control(
          case duplicating {
            True -> "Duplicating…"
            False -> "Duplicate"
          },
          "Duplicate this bot into a new bot with the same settings",
          "Duplicate bot " <> b.name,
          busy,
          duplicating,
          BotDuplicateRequested(id),
          [],
        )
      },
      settings_danger_control(
        "Delete",
        "Delete this bot forever",
        "Delete bot " <> b.name <> " forever",
        option.is_some(state.pending_op),
        state.pending_op == Some(DeletingBot(id)),
        BotDeleteRequested(id),
      ),
    ]),
    // Two-step delete: no guard behind it — a bot's threads keep their
    // frozen columns (bot_id SET NULL), which the copy makes explicit.
    {
      let deleting = state.pending_op == Some(DeletingBot(id))
      let busy = option.is_some(state.pending_op)
      html.div(
        [
          attr.class("confirm-delete"),
          // Polite live region (Wave 4, F13), same as the provider row's.
          attr.role("status"),
          attr.aria("live", "polite"),
          attr.hidden(state.bot_confirm != Some(id)),
        ],
        [
          html.span([], [
            html.text(case b.workspace_mode {
              bot.WorkspaceBot ->
                "Delete "
                <> b.name
                <> "? Existing threads keep their settings. Its shared workspace will be cleaned up once no threads use it. This can't be undone."
              bot.WorkspaceThread ->
                "Delete "
                <> b.name
                <> "? Threads already created from it keep their settings. This can't be undone."
            }),
          ]),
          html.button(
            [
              attr.type_("button"),
              attr.class("danger"),
              // Label-in-Name (WCAG 2.5.3), same recipe as the provider
              // confirm above.
              attr.aria("label", "Delete forever — " <> b.name),
              attr.disabled(busy),
              event.on_click(BotDeleteConfirmed(id, b.name)),
              ..busy_attrs(deleting)
            ],
            [
              html.text(case deleting {
                True -> "Deleting…"
                False -> "Delete forever"
              }),
            ],
          ),
          keep_button(b.name, deleting, BotDeleteCancelled),
        ],
      )
    },
  ])
}

/// The bot card's prompt/tools meta lines (`F6`): uncustomized
/// defaults collapse into ONE dim line; any override — a custom
/// system prompt, an explicit toolset (chips, the Thread Info pane's
/// chip language), or an explicit chat-only — renders at full weight
/// so a customized bot visually differs from a stock one.
fn bot_meta_lines(
  prompt: Option(String),
  tools: Option(List(String)),
  mcp_servers: List(String),
) -> List(Element(Msg)) {
  let prompt_line = case prompt {
    // The override's excerpt reads at full weight — the same truncated
    // preview as before, just not dimmed — and carries a mono `prompt:`
    // key (wave7-recritique R2): plain `.provider-sub` shares the muted
    // color with the defaults and description lines, so without the key
    // a stock defaults line, a custom excerpt, and the description all
    // computed identically. The label rides F14's mono-meta face, like
    // the card's other facts (`provider · model`, `context window: N`).
    Some(p) ->
      html.span([attr.class("provider-sub override")], [
        html.span([attr.class("mono-meta")], [html.text("prompt: ")]),
        html.text(truncate_preview(p, 120)),
      ])
    None ->
      html.span([attr.class("provider-sub muted")], [
        html.text("default prompt"),
      ])
  }
  let tools_line = case tools {
    None ->
      html.span([attr.class("provider-sub muted")], [
        html.text("default tools"),
      ])
    // Chat-only is an explicit override, not a default: promoted ink so
    // the choice stands out. Qualify when MCP servers are still enabled.
    Some([]) ->
      html.span([attr.class("provider-sub override")], [
        html.text(case mcp_servers {
          [] -> "chat-only (no tools)"
          _ -> "no built-in/plugin tools"
        }),
      ])
    Some(names) ->
      html.div(
        [attr.class("info-tools")],
        list.map(names, fn(name) {
          html.span([attr.class("tool-chip")], [html.text(name)])
        }),
      )
  }
  let mcp_lines = case mcp_servers {
    [] -> []
    servers -> [
      html.div(
        [attr.class("info-tools")],
        list.map(servers, fn(server) {
          html.span([attr.class("tool-chip")], [html.text("mcp: " <> server)])
        }),
      ),
    ]
  }
  case prompt, tools, mcp_servers {
    None, None, [] -> [
      html.span([attr.class("provider-sub muted")], [
        html.text("default prompt · default tools"),
      ]),
    ]
    _, _, _ -> list.append([prompt_line, tools_line], mcp_lines)
  }
}

/// Does an in-flight op target THIS bot row (`F14`)? Only the row's
/// own op disables its Edit control — unrelated rows stay usable.
fn pending_targets_bot(pending: Option(PendingOp), id: String) -> Bool {
  case pending {
    Some(EditingBot(pending_id))
    | Some(TogglingBotInbound(pending_id))
    | Some(DuplicatingBot(pending_id))
    | Some(DeletingBot(pending_id)) -> pending_id == id
    _ -> False
  }
}

/// Does an in-flight op target THIS provider row (`F14`)? Same rule as
/// `pending_targets_bot` for the provider rows' Edit control.
fn pending_targets_provider(pending: Option(PendingOp), id: String) -> Bool {
  case pending {
    Some(EditingProvider(pending_id))
    | Some(TogglingProvider(pending_id))
    | Some(DeletingProvider(pending_id)) -> pending_id == id
    _ -> False
  }
}

/// One bot row's edit dialog: a tabbed `<dialog open>` (`General` · `Tools`
/// · `Workspace`) with sticky header, scrollable body, and sticky Save/Cancel
/// footer. Inactive tab panels stay mounted inside `<form>` under `hidden`
/// so Lustre's submit decoder receives every field in one request, and field
/// error slots stay at fixed VDOM positions so showing/clearing an error
/// never shifts sibling uncontrolled inputs.
fn bot_edit_form(
  state: State,
  b: Bot,
  provider_list: List(Provider),
  mcp_list: List(McpServerInfo),
  skill_list: List(SkillView),
  mcp_seen: LoadSeen,
  skills_seen: LoadSeen,
) -> Element(Msg) {
  let id = b.id
  let is_open = state.bot_edit == Some(id)
  let close_msg =
    BotEditToggled(
      id,
      b.provider_id,
      b.model,
      b.tools,
      b.mcp_servers,
      b.skill_mode,
      b.skill_ids,
    )
  let active_tab = case is_open {
    True -> state.bot_dialog_tab
    False -> BotGeneralTab
  }
  let effective_mode = case is_open {
    True -> option.unwrap(state.bot_workspace_mode_draft, b.workspace_mode)
    False -> b.workspace_mode
  }
  let effective_net = case is_open {
    True -> option.unwrap(state.bot_workspace_net_draft, b.workspace_net)
    False -> b.workspace_net
  }
  let selected_provider_id = case is_open {
    True -> state.bot_alias_provider |> option.or(Some(b.provider_id))
    False -> Some(b.provider_id)
  }
  let effective_provider_name =
    combobox_provider_name(provider_list, selected_provider_id)
    |> option.unwrap(b.provider_id)
  let selected_provider_disabled =
    provider_is_disabled(provider_list, selected_provider_id)
  let stored_cw = case b.context_window {
    Some(window) -> int.to_string(window)
    None -> ""
  }
  let cw_value = case is_open, state.bot_cw_draft {
    True, Some(v) -> v
    _, _ -> stored_cw
  }
  let name_err =
    active_field_error(
      is_open,
      state.bot_last_error,
      state.bot_invalid_field,
      BotNameField,
    )
  let model_err =
    active_field_error(
      is_open,
      state.bot_last_error,
      state.bot_invalid_field,
      BotModelField,
    )
  let cw_err =
    active_field_error(
      is_open,
      state.bot_last_error,
      state.bot_invalid_field,
      BotContextWindowField,
    )
  let tools_err =
    active_field_error(
      is_open,
      state.bot_last_error,
      state.bot_invalid_field,
      BotToolsField,
    )
  let ws_mode_err =
    active_field_error(
      is_open,
      state.bot_last_error,
      state.bot_invalid_field,
      BotWorkspaceModeField,
    )
  let ws_net_err =
    active_field_error(
      is_open,
      state.bot_last_error,
      state.bot_invalid_field,
      BotWorkspaceNetField,
    )
  let ws_domains_err =
    active_field_error(
      is_open,
      state.bot_last_error,
      state.bot_invalid_field,
      BotWorkspaceDomainsField,
    )
  let general_err =
    active_form_error(is_open, state.bot_last_error, state.bot_invalid_field)
  let prefix = "edit-bot-" <> id
  let title_id = prefix <> "-editor-title"
  let edit_gen = int.to_string(state.edit_bot_gen)
  let cw_key = "cw-" <> edit_gen <> "-" <> int.to_string(state.bot_cw_gen)
  let saving = state.pending_op == Some(EditingBot(id))
  let busy = option.is_some(state.pending_op)
  settings_editor_shell(
    EditorShellConfig(
      id: prefix <> "-editor",
      extra_class: "bot-editor",
      data_tab: Some(dialog_tab_slug(active_tab)),
      title_id: title_id,
      back_label: "Back to Bots",
      title: "Edit bot",
      entity: Some(b.name),
      back_msg: close_msg,
      cancel_msg: BotEditCancelled(id),
      cancel_id: None,
      form_id: prefix <> "-form",
      on_submit: bot_edit_submitted(id),
      submit_id: None,
      submit_label: "Save",
      submit_title: case waiting_for_tool_defaults(state) {
        True -> Some("Waiting for tool list to load…")
        False -> None
      },
      saving: saving,
      submit_disabled: busy || waiting_for_tool_defaults(state),
      sub_tabs: Some(bot_editor_subtabs(
        prefix,
        active_tab,
        state,
        True,
        effective_net,
      )),
      discard_pending: state.discard_pending,
      summary: bot_dialog_summary(
        effective_provider_name,
        state,
        effective_mode,
        effective_net,
      ),
      summary_compact: bot_dialog_summary(
        "",
        state,
        effective_mode,
        effective_net,
      ),
    ),
    [
      #(
        "general",
        keyed.element(
          "div",
          [
            attr.id(prefix <> "-panel-general"),
            attr.class("editor-tabpanel"),
            attr.role("tabpanel"),
            attr.aria("labelledby", prefix <> "-tab-general"),
            attr.hidden(active_tab != BotGeneralTab),
          ],
          [
            #(
              "name-desc-pair",
              html.div([attr.class("form-grid-2")], [
                keyed.element("div", [attr.class("form-field")], [
                  #(
                    "lbl",
                    html.label([attr.for("bot-name-" <> id)], [
                      html.text("Name"),
                      required_mark(),
                    ]),
                  ),
                  #(
                    "name-" <> edit_gen,
                    html.input([
                      attr.id("bot-name-" <> id),
                      attr.type_("text"),
                      attr.name("name"),
                      attr.aria("required", "true"),
                      attr.value(b.name),
                      attr.placeholder("Name"),
                      attr.aria("label", "Name for " <> b.name),
                      attr.data("editor-autofocus", ""),
                      touched_input(),
                      ..invalid_field_attrs(
                        option.is_some(name_err),
                        "bot-" <> id <> "-name-err",
                      )
                    ]),
                  ),
                  #(
                    "name-err",
                    field_error("bot-" <> id <> "-name-err", name_err),
                  ),
                ]),
                keyed.element("div", [attr.class("form-field")], [
                  #(
                    "lbl",
                    html.label([attr.for("bot-description-" <> id)], [
                      html.text("Description (optional)"),
                    ]),
                  ),
                  #(
                    "desc-" <> edit_gen,
                    html.input([
                      attr.id("bot-description-" <> id),
                      attr.type_("text"),
                      attr.name("description"),
                      attr.value(b.description),
                      attr.placeholder("Short summary shown in bot picker"),
                      attr.aria("label", "Description for " <> b.name),
                      touched_input(),
                    ]),
                  ),
                ]),
              ]),
            ),
            #(
              "prov-model-pair",
              html.div([attr.class("form-grid-2")], [
                keyed.element("div", [attr.class("form-field")], [
                  #(
                    "prov-lbl",
                    html.label([attr.for("bot-provider-" <> id)], [
                      html.text("Provider"),
                    ]),
                  ),
                  #(
                    "prov-" <> edit_gen,
                    html.select(
                      [
                        attr.id("bot-provider-" <> id),
                        attr.name("provider"),
                        attr.aria("label", "Provider for " <> b.name),
                        bot_edit_provider_change(id),
                      ],
                      list.map(provider_list, fn(p) {
                        html.option(
                          [
                            attr.value(p.id),
                            attr.selected(p.id == b.provider_id),
                          ],
                          provider_option_label(p),
                        )
                      }),
                    ),
                  ),
                  #(
                    "prov-warn",
                    disabled_provider_warning(selected_provider_disabled),
                  ),
                ]),
                keyed.element("div", [attr.class("form-field")], [
                  #(
                    "lbl",
                    html.label([attr.for("bot-model-" <> id)], [
                      html.text("Model"),
                      required_mark(),
                    ]),
                  ),
                  #(
                    "model-" <> edit_gen,
                    html.div([attr.class("combo-wrap")], [
                      html.input([
                        attr.id("bot-model-" <> id),
                        attr.type_("text"),
                        attr.name("model"),
                        attr.value(b.model),
                        attr.class(case model_combo_live(state) {
                          True -> "combo"
                          False -> "combo combo-plain"
                        }),
                        attr.attribute("autocomplete", "off"),
                        attr.placeholder("Pick or type a model"),
                        attr.aria("label", "Model for " <> b.name),
                        bot_model_changed(),
                        ..case model_combo_live(state) {
                          True ->
                            combobox_field_attrs(
                              "bot-model-" <> id <> "-list",
                              option.is_some(model_err),
                              "bot-" <> id <> "-model-err",
                            )
                          False ->
                            list.append(
                              [attr.aria("required", "true")],
                              invalid_field_attrs(
                                option.is_some(model_err),
                                "bot-" <> id <> "-model-err",
                              ),
                            )
                        }
                      ]),
                      bot_model_suggestions(
                        state,
                        True,
                        "bot-model-" <> id <> "-list",
                      ),
                    ]),
                  ),
                  #(
                    "model-err",
                    field_error("bot-" <> id <> "-model-err", model_err),
                  ),
                  #(
                    "model-opts",
                    bot_model_options(
                      state,
                      True,
                      combobox_provider_name(
                        provider_list,
                        state.bot_alias_provider,
                      ),
                    ),
                  ),
                ]),
              ]),
            ),
            #(
              "cw-field",
              keyed.element("div", [attr.class("form-field")], [
                #(
                  "cw-lbl",
                  html.label([attr.for("bot-context-window-" <> id)], [
                    html.text("Context window (tokens, optional)"),
                  ]),
                ),
                #(
                  cw_key,
                  html.input([
                    attr.id("bot-context-window-" <> id),
                    attr.type_("number"),
                    attr.name("context_window"),
                    attr.value(cw_value),
                    attr.attribute("min", int.to_string(bot.min_context_window)),
                    attr.attribute("max", int.to_string(bot.max_context_window)),
                    attr.attribute("step", "1"),
                    attr.placeholder("e.g. 131072 (blank = server default)"),
                    attr.aria(
                      "label",
                      "Context window in tokens for " <> b.name,
                    ),
                    touched_input(),
                    ..invalid_field_attrs(
                      option.is_some(cw_err),
                      "bot-" <> id <> "-cw-err",
                    )
                  ]),
                ),
                #("cw-err", field_error("bot-" <> id <> "-cw-err", cw_err)),
                #(
                  "cw-hint",
                  bot_context_window_hint(
                    state,
                    is_open,
                    dict.get(state.bot_edit_model_drafts, id)
                      |> result.unwrap(b.model),
                  ),
                ),
              ]),
            ),
            #(
              "prompt-field",
              keyed.element("div", [attr.class("form-field")], [
                #(
                  "lbl",
                  html.label([attr.for("bot-system-prompt-" <> id)], [
                    html.text("System prompt (optional)"),
                  ]),
                ),
                #(
                  "prompt-" <> edit_gen,
                  html.textarea(
                    [
                      attr.id("bot-system-prompt-" <> id),
                      attr.name("system_prompt"),
                      attr.class("bot-system-prompt"),
                      attr.rows(6),
                      attr.placeholder(
                        "Leave blank to use the default system prompt",
                      ),
                      attr.aria("label", "System prompt for " <> b.name),
                      touched_input(),
                    ],
                    case b.system_prompt {
                      Some(prompt) -> prompt
                      None -> ""
                    },
                  ),
                ),
              ]),
            ),
          ],
        ),
      ),
      #(
        "tools",
        html.div(
          [
            attr.id(prefix <> "-panel-tools"),
            attr.class("editor-tabpanel"),
            attr.role("tabpanel"),
            attr.aria("labelledby", prefix <> "-tab-tools"),
            attr.hidden(active_tab != BotToolsTab),
          ],
          [
            bot_tools_picker(
              state,
              tools_err,
              edit_gen,
              "bot-tools-raw-" <> id,
              "bot-" <> id <> "-tools-err",
            ),
            bot_mcp_picker(state, mcp_list, mcp_seen),
            field_error("bot-" <> id <> "-tools-err", tools_err),
          ],
        ),
      ),
      #(
        "skills",
        html.div(
          [
            attr.id(prefix <> "-panel-skills"),
            attr.class("editor-tabpanel"),
            attr.role("tabpanel"),
            attr.aria("labelledby", prefix <> "-tab-skills"),
            attr.hidden(active_tab != BotSkillsTab),
          ],
          [
            bot_skills_picker(
              state,
              skill_list,
              skills_seen,
              "bot-" <> id <> "-skills",
              active_field_error(
                is_open,
                state.bot_last_error,
                state.bot_invalid_field,
                BotSkillsField,
              ),
            ),
          ],
        ),
      ),
      #(
        "workspace",
        keyed.element(
          "div",
          [
            attr.id(prefix <> "-panel-workspace"),
            attr.class("editor-tabpanel"),
            attr.role("tabpanel"),
            attr.aria("labelledby", prefix <> "-tab-workspace"),
            attr.hidden(active_tab != BotWorkspaceTab),
          ],
          [
            #(
              "ws-" <> edit_gen,
              bot_workspace_fields(
                "bot-ws-" <> id,
                b.name,
                effective_mode,
                effective_net,
                b.workspace_domains,
                ws_mode_err,
                ws_net_err,
                ws_domains_err,
              ),
            ),
          ],
        ),
      ),
      #("form-err", form_error("bot operation failed: ", general_err)),
    ],
  )
}

/// The add-bot dialog: same tabbed `<dialog open>` structure as Edit Bot,
/// with blank defaults and the provider select defaulting to the first
/// provider. Inputs are keyed on `add_bot_form_gen` so failed submits
/// preserve user input while successful `BotCreated` resets cleanly.
fn add_bot_form(
  state: State,
  provider_list: List(Provider),
  mcp_list: List(McpServerInfo),
  skill_list: List(SkillView),
  mcp_seen: LoadSeen,
  skills_seen: LoadSeen,
) -> Element(Msg) {
  let gen = int.to_string(state.add_bot_form_gen)
  let is_open = state.bots_open
  let close_msg = BotAddToggled(None)
  let active_tab = case is_open {
    True -> state.bot_dialog_tab
    False -> BotGeneralTab
  }
  let effective_mode = case is_open {
    True -> option.unwrap(state.bot_workspace_mode_draft, bot.WorkspaceThread)
    False -> bot.WorkspaceThread
  }
  let effective_net = case is_open {
    True -> option.unwrap(state.bot_workspace_net_draft, bot.NetNone)
    False -> bot.NetNone
  }
  let default_provider = case provider_list {
    [first, ..] -> Some(first.id)
    [] -> None
  }
  let selected_provider_id = case is_open {
    True -> state.bot_alias_provider |> option.or(default_provider)
    False -> default_provider
  }
  let effective_provider_name =
    combobox_provider_name(provider_list, selected_provider_id)
    |> option.unwrap("")
  let selected_provider_disabled =
    provider_is_disabled(provider_list, selected_provider_id)
  let cw_value = case is_open, state.bot_cw_draft {
    True, Some(v) -> v
    _, _ -> ""
  }
  let cw_key = case is_open {
    True -> "cw-" <> gen <> "-" <> int.to_string(state.bot_cw_gen)
    False -> "cw-" <> gen
  }
  let name_err =
    active_field_error(
      is_open,
      state.bot_last_error,
      state.bot_invalid_field,
      BotNameField,
    )
  let model_err =
    active_field_error(
      is_open,
      state.bot_last_error,
      state.bot_invalid_field,
      BotModelField,
    )
  let cw_err =
    active_field_error(
      is_open,
      state.bot_last_error,
      state.bot_invalid_field,
      BotContextWindowField,
    )
  let tools_err =
    active_field_error(
      is_open,
      state.bot_last_error,
      state.bot_invalid_field,
      BotToolsField,
    )
  let ws_mode_err =
    active_field_error(
      is_open,
      state.bot_last_error,
      state.bot_invalid_field,
      BotWorkspaceModeField,
    )
  let ws_net_err =
    active_field_error(
      is_open,
      state.bot_last_error,
      state.bot_invalid_field,
      BotWorkspaceNetField,
    )
  let ws_domains_err =
    active_field_error(
      is_open,
      state.bot_last_error,
      state.bot_invalid_field,
      BotWorkspaceDomainsField,
    )
  let general_err =
    active_form_error(is_open, state.bot_last_error, state.bot_invalid_field)
  let prefix = "add-bot"
  let title_id = "add-bot-editor-title"
  let saving = state.pending_op == Some(AddingBot)
  let busy = option.is_some(state.pending_op)
  settings_editor_shell(
    EditorShellConfig(
      id: "add-bot-editor",
      extra_class: "bot-editor",
      data_tab: Some(dialog_tab_slug(active_tab)),
      title_id: title_id,
      back_label: "Back to Bots",
      title: "Add bot",
      entity: None,
      back_msg: close_msg,
      cancel_msg: BotAddCancelled,
      cancel_id: None,
      form_id: "add-bot-form",
      on_submit: bot_submitted(),
      submit_id: None,
      submit_label: "Add bot",
      submit_title: case waiting_for_tool_defaults(state) {
        True -> Some("Waiting for tool list to load…")
        False -> None
      },
      saving: saving,
      submit_disabled: busy || waiting_for_tool_defaults(state),
      sub_tabs: Some(bot_editor_subtabs(
        prefix,
        active_tab,
        state,
        True,
        effective_net,
      )),
      discard_pending: state.discard_pending,
      summary: bot_dialog_summary(
        effective_provider_name,
        state,
        effective_mode,
        effective_net,
      ),
      summary_compact: bot_dialog_summary(
        "",
        state,
        effective_mode,
        effective_net,
      ),
    ),
    [
      #(
        "general",
        keyed.element(
          "div",
          [
            attr.id(prefix <> "-panel-general"),
            attr.class("editor-tabpanel"),
            attr.role("tabpanel"),
            attr.aria("labelledby", prefix <> "-tab-general"),
            attr.hidden(active_tab != BotGeneralTab),
          ],
          [
            #(
              "name-desc-pair",
              html.div([attr.class("form-grid-2")], [
                keyed.element("div", [attr.class("form-field")], [
                  #(
                    "lbl",
                    html.label([attr.for("add-bot-name")], [
                      html.text("Name"),
                      required_mark(),
                    ]),
                  ),
                  #(
                    "name-" <> gen,
                    html.input([
                      attr.id("add-bot-name"),
                      attr.type_("text"),
                      attr.name("name"),
                      attr.aria("required", "true"),
                      attr.placeholder("e.g. research assistant"),
                      attr.aria("label", "New bot name"),
                      attr.data("editor-autofocus", ""),
                      touched_input(),
                      ..invalid_field_attrs(
                        option.is_some(name_err),
                        "add-bot-name-err",
                      )
                    ]),
                  ),
                  #("name-err", field_error("add-bot-name-err", name_err)),
                ]),
                keyed.element("div", [attr.class("form-field")], [
                  #(
                    "lbl",
                    html.label([attr.for("add-bot-description")], [
                      html.text("Description (optional)"),
                    ]),
                  ),
                  #(
                    "desc-" <> gen,
                    html.input([
                      attr.id("add-bot-description"),
                      attr.type_("text"),
                      attr.name("description"),
                      attr.placeholder("Short summary shown in bot picker"),
                      attr.aria("label", "New bot description"),
                      touched_input(),
                    ]),
                  ),
                ]),
              ]),
            ),
            #(
              "prov-model-pair",
              html.div([attr.class("form-grid-2")], [
                keyed.element("div", [attr.class("form-field")], [
                  #(
                    "prov-lbl",
                    html.label([attr.for("add-bot-provider")], [
                      html.text("Provider"),
                    ]),
                  ),
                  #(
                    "prov-" <> gen,
                    html.select(
                      [
                        attr.id("add-bot-provider"),
                        attr.name("provider"),
                        attr.aria("label", "Provider"),
                        bot_add_provider_change(),
                      ],
                      case provider_list {
                        [] -> [
                          html.option([attr.value("")], "no providers"),
                        ]
                        [first, ..] as providers ->
                          list.map(providers, fn(p) {
                            html.option(
                              [
                                attr.value(p.id),
                                attr.selected(p.id == first.id),
                              ],
                              provider_option_label(p),
                            )
                          })
                      },
                    ),
                  ),
                  #(
                    "prov-warn",
                    disabled_provider_warning(selected_provider_disabled),
                  ),
                ]),
                keyed.element("div", [attr.class("form-field")], [
                  #(
                    "lbl",
                    html.label([attr.for("add-bot-model")], [
                      html.text("Model"),
                      required_mark(),
                    ]),
                  ),
                  #(
                    "model-" <> gen,
                    html.div([attr.class("combo-wrap")], [
                      html.input([
                        attr.id("add-bot-model"),
                        attr.type_("text"),
                        attr.name("model"),
                        attr.class(case model_combo_live(state) {
                          True -> "combo"
                          False -> "combo combo-plain"
                        }),
                        attr.attribute("autocomplete", "off"),
                        attr.placeholder("Pick or type a model"),
                        attr.aria("label", "New bot model"),
                        bot_model_changed(),
                        ..case model_combo_live(state) {
                          True ->
                            combobox_field_attrs(
                              "add-bot-model-list",
                              option.is_some(model_err),
                              "add-bot-model-err",
                            )
                          False ->
                            list.append(
                              [attr.aria("required", "true")],
                              invalid_field_attrs(
                                option.is_some(model_err),
                                "add-bot-model-err",
                              ),
                            )
                        }
                      ]),
                      bot_model_suggestions(state, True, "add-bot-model-list"),
                    ]),
                  ),
                  #("model-err", field_error("add-bot-model-err", model_err)),
                  #(
                    "model-opts",
                    bot_model_options(
                      state,
                      True,
                      combobox_provider_name(
                        provider_list,
                        state.bot_alias_provider,
                      ),
                    ),
                  ),
                ]),
              ]),
            ),
            #(
              "cw-field",
              keyed.element("div", [attr.class("form-field")], [
                #(
                  "cw-lbl",
                  html.label([attr.for("add-bot-context-window")], [
                    html.text("Context window (tokens, optional)"),
                  ]),
                ),
                #(
                  cw_key,
                  html.input([
                    attr.id("add-bot-context-window"),
                    attr.type_("number"),
                    attr.name("context_window"),
                    attr.value(cw_value),
                    attr.attribute("min", int.to_string(bot.min_context_window)),
                    attr.attribute("max", int.to_string(bot.max_context_window)),
                    attr.attribute("step", "1"),
                    attr.placeholder("e.g. 131072 (blank = server default)"),
                    attr.aria("label", "New bot context window in tokens"),
                    touched_input(),
                    ..invalid_field_attrs(
                      option.is_some(cw_err),
                      "add-bot-cw-err",
                    )
                  ]),
                ),
                #("cw-err", field_error("add-bot-cw-err", cw_err)),
                #(
                  "cw-hint",
                  bot_context_window_hint(
                    state,
                    is_open,
                    state.bot_add_model_draft,
                  ),
                ),
              ]),
            ),
            #(
              "prompt-field",
              keyed.element("div", [attr.class("form-field")], [
                #(
                  "lbl",
                  html.label([attr.for("add-bot-system-prompt")], [
                    html.text("System prompt (optional)"),
                  ]),
                ),
                #(
                  "prompt-" <> gen,
                  html.textarea(
                    [
                      attr.id("add-bot-system-prompt"),
                      attr.name("system_prompt"),
                      attr.class("bot-system-prompt"),
                      attr.rows(6),
                      attr.placeholder(
                        "Leave blank to use the default system prompt",
                      ),
                      attr.aria("label", "New bot system prompt"),
                      touched_input(),
                    ],
                    "",
                  ),
                ),
              ]),
            ),
          ],
        ),
      ),
      #(
        "tools",
        html.div(
          [
            attr.id(prefix <> "-panel-tools"),
            attr.class("editor-tabpanel"),
            attr.role("tabpanel"),
            attr.aria("labelledby", prefix <> "-tab-tools"),
            attr.hidden(active_tab != BotToolsTab),
          ],
          [
            bot_tools_picker(
              state,
              tools_err,
              gen,
              "add-bot-tools-raw",
              "add-bot-tools-err",
            ),
            bot_mcp_picker(state, mcp_list, mcp_seen),
            field_error("add-bot-tools-err", tools_err),
          ],
        ),
      ),
      #(
        "skills",
        html.div(
          [
            attr.id(prefix <> "-panel-skills"),
            attr.class("editor-tabpanel"),
            attr.role("tabpanel"),
            attr.aria("labelledby", prefix <> "-tab-skills"),
            attr.hidden(active_tab != BotSkillsTab),
          ],
          [
            bot_skills_picker(
              state,
              skill_list,
              skills_seen,
              "add-bot-skills",
              active_field_error(
                is_open,
                state.bot_last_error,
                state.bot_invalid_field,
                BotSkillsField,
              ),
            ),
          ],
        ),
      ),
      #(
        "workspace",
        keyed.element(
          "div",
          [
            attr.id(prefix <> "-panel-workspace"),
            attr.class("editor-tabpanel"),
            attr.role("tabpanel"),
            attr.aria("labelledby", prefix <> "-tab-workspace"),
            attr.hidden(active_tab != BotWorkspaceTab),
          ],
          [
            #(
              "ws-" <> gen,
              bot_workspace_fields(
                "add-bot-ws",
                "new bot",
                effective_mode,
                effective_net,
                [],
                ws_mode_err,
                ws_net_err,
                ws_domains_err,
              ),
            ),
          ],
        ),
      ),
      #("form-err", form_error("bot operation failed: ", general_err)),
    ],
  )
}

/// Horizontal ARIA tablist shared by Add Bot and Edit Bot editors (`F16`).
fn bot_editor_subtabs(
  prefix: String,
  active_tab: BotDialogTab,
  state: State,
  is_open: Bool,
  net: bot.WorkspaceNet,
) -> Element(Msg) {
  let err_tab = case is_open, state.bot_invalid_field {
    True, Some(field) -> Some(bot_field_tab(field))
    _, _ -> None
  }
  let base_tools_badge = case state.bot_tools_custom {
    False -> "default"
    True ->
      case list.length(state.bot_tools_picked), state.bot_mcp_picked {
        0, [] -> "chat-only"
        0, _ -> "0 tools"
        n, _ -> int.to_string(n)
      }
  }
  let tools_badge = case list.length(state.bot_mcp_picked) {
    0 -> base_tools_badge
    1 -> base_tools_badge <> " + 1 MCP"
    m -> base_tools_badge <> " + " <> int.to_string(m) <> " MCPs"
  }
  html.div(
    [
      attr.class("editor-tablist"),
      attr.role("tablist"),
      attr.aria("label", "Bot configuration sections"),
    ],
    [
      bot_dialog_tab_btn(
        prefix,
        "general",
        "General",
        None,
        False,
        BotGeneralTab,
        active_tab,
        err_tab == Some(BotGeneralTab),
      ),
      bot_dialog_tab_btn(
        prefix,
        "tools",
        "Tools",
        Some(tools_badge),
        False,
        BotToolsTab,
        active_tab,
        err_tab == Some(BotToolsTab),
      ),
      bot_dialog_tab_btn(
        prefix,
        "skills",
        "Skills",
        Some(case state.bot_skill_mode, list.length(state.bot_skills_picked) {
          bot.SkillsAll, _ -> "all"
          bot.SkillsSelected, 0 -> "none"
          bot.SkillsSelected, n -> int.to_string(n)
        }),
        False,
        BotSkillsTab,
        active_tab,
        err_tab == Some(BotSkillsTab),
      ),
      bot_dialog_tab_btn(
        prefix,
        "workspace",
        "Workspace",
        Some(case net {
          bot.NetNone -> "offline"
          bot.NetProxy -> "proxy"
          bot.NetHost -> "host"
        }),
        net == bot.NetHost,
        BotWorkspaceTab,
        active_tab,
        err_tab == Some(BotWorkspaceTab),
      ),
    ],
  )
}

fn bot_dialog_tab_btn(
  prefix: String,
  slug: String,
  label: String,
  badge: Option(String),
  badge_warn: Bool,
  tab: BotDialogTab,
  active: BotDialogTab,
  has_error: Bool,
) -> Element(Msg) {
  let selected = tab == active
  html.button(
    [
      attr.id(prefix <> "-tab-" <> slug),
      attr.type_("button"),
      attr.class(case has_error {
        True -> "editor-tab has-error"
        False -> "editor-tab"
      }),
      attr.role("tab"),
      attr.aria("selected", case selected {
        True -> "true"
        False -> "false"
      }),
      attr.attribute("tabindex", case selected {
        True -> "0"
        False -> "-1"
      }),
      attr.aria("controls", prefix <> "-panel-" <> slug),
      event.on_click(BotDialogTabSelected(tab)),
    ],
    [
      html.text(label),
      case badge {
        Some(text) ->
          html.span(
            [
              attr.class(case badge_warn {
                True -> "editor-tab-count warn"
                False -> "editor-tab-count"
              }),
            ],
            [html.text(text)],
          )
        None -> element.none()
      },
      case has_error {
        True ->
          html.span(
            [
              attr.class("editor-tab-err"),
              attr.aria("label", "has validation error"),
            ],
            [html.text("!")],
          )
        False -> element.none()
      },
    ],
  )
}

fn bot_dialog_summary(
  provider_name: String,
  state: State,
  mode: bot.WorkspaceMode,
  net: bot.WorkspaceNet,
) -> String {
  let base_tool_part = case state.bot_tools_custom {
    False -> "default tools"
    True ->
      case list.length(state.bot_tools_picked), state.bot_mcp_picked {
        0, [] -> "chat-only"
        0, _ -> "no built-in/plugin tools"
        1, _ -> "1 custom tool"
        n, _ -> int.to_string(n) <> " custom tools"
      }
  }
  let tool_part = case list.length(state.bot_mcp_picked) {
    0 -> base_tool_part
    1 -> base_tool_part <> " · 1 MCP"
    m -> base_tool_part <> " · " <> int.to_string(m) <> " MCPs"
  }
  let mode_part = case mode {
    bot.WorkspaceThread -> "isolated"
    bot.WorkspaceBot -> "shared"
  }
  let net_part = case net {
    bot.NetNone -> "offline"
    bot.NetProxy -> "proxy"
    bot.NetHost -> "host"
  }
  let ws_part = mode_part <> " " <> net_part
  case provider_name {
    "" -> tool_part <> " · " <> ws_part
    name -> name <> " · " <> tool_part <> " · " <> ws_part
  }
}

/// The provider dialog's mono footer summary (`F7`): key state
/// (presence-only — plaintext never renders) and the live-tracked base
/// URL draft, mirroring the bot dialogs' summary line.
fn provider_dialog_summary(
  url: String,
  field_has_text: Bool,
  key_stored: Bool,
) -> String {
  case url {
    "" ->
      provider_dialog_summary_key(field_has_text, key_stored)
      <> " · no base URL yet"
    u -> provider_dialog_summary_key(field_has_text, key_stored) <> " · " <> u
  }
}

/// The summary's compact half (`F13`): under 560px only the key state
/// survives — it is the one fact the scrolled-away key field holds.
/// "Key set" is honest while the field holds a replacement OR a stored
/// key remains (a blank replacement field keeps the stored key — cubic
/// PR review); only a keyless row with a blank field is keyless.
fn provider_dialog_summary_key(
  field_has_text: Bool,
  key_stored: Bool,
) -> String {
  case field_has_text || key_stored {
    True -> "key set"
    False -> "keyless"
  }
}

/// The dialog tab's slug for `data-tab` (`F15`): CSS scopes the body's
/// min-height to the General panel so the folded Tools tab's well
/// closes.
fn dialog_tab_slug(tab: BotDialogTab) -> String {
  case tab {
    BotGeneralTab -> "general"
    BotToolsTab -> "tools"
    BotSkillsTab -> "skills"
    BotWorkspaceTab -> "workspace"
  }
}

/// The muted "(required)" visual marker (`F9`): the four required
/// fields — provider name/base URL, bot name/model — carry `aria-required`
/// since Wave 3; this gives sighted users the same fact. Part of the
/// label so screen readers' label reading keeps working unchanged.
fn required_mark() -> Element(Msg) {
  html.span([attr.class("req-mark")], [html.text(" (required)")])
}

fn bot_field_tab(field: BotField) -> BotDialogTab {
  case field {
    BotNameField | BotModelField | BotContextWindowField -> BotGeneralTab
    BotToolsField -> BotToolsTab
    BotSkillsField -> BotSkillsTab
    BotWorkspaceModeField | BotWorkspaceNetField | BotWorkspaceDomainsField ->
      BotWorkspaceTab
  }
}

/// The tool picker (issue #121): the pinnable catalog as checkboxes
/// with All/None toggles over the current ticks. Stored-but-unknown
/// names ticked on open render as extra checked boxes marked "(not in
/// catalog)" — keeping one resubmits it verbatim and refuses loudly at
/// save (never silently narrowed); dropping it is the user's untick.
/// A failed catalog fetch degrades to the free-text field (the
/// combobox's graceful-degradation rule); while loading the seeded
/// ticks render over a muted loading note. No box carries a `name`:
/// the picker is controlled state — only the degraded field rides the
/// submit's form data (as `tools`).
fn bot_tools_picker(
  state: State,
  tools_err: Option(String),
  tools_gen: String,
  raw_input_id: String,
  err_id: String,
) -> Element(Msg) {
  // The Custom switch folds the picker (issue #121, toggle edition; Wave 3 F3).
  // OFF the bot saves as the DEFAULT set — every tool that works in
  // this deployment, including ones added later — and only the switch
  // and that promise render. ON the boxes unfold (pre-checked with
  // deployment defaults when flipping OFF → ON with no picks); an EMPTY
  // selection saves as chat-only and shows an explicit warning so empty
  // is never a hidden trap. A failed catalog fetch degrades ON to the
  // free-text field (the combobox's graceful-degradation rule). The
  // switch is a Pico `role=switch` — the vendored theme styles it as a
  // toggle, no custom CSS.
  html.fieldset(
    [
      attr.class("tool-picker"),
      ..invalid_field_attrs(option.is_some(tools_err), err_id)
    ],
    list.append(
      [
        html.legend([], [html.text("Tools")]),
        html.label([attr.class("checkbox-field tool-picker-switch")], [
          html.input([
            attr.type_("checkbox"),
            attr.attribute("role", "switch"),
            attr.checked(state.bot_tools_custom),
            attr.aria("label", "Custom tools"),
            event.on_click(BotToolsCustomToggled),
          ]),
          html.text("Custom tools"),
        ]),
      ],
      case state.bot_tools_custom {
        False -> [
          // The default set's naming stays compact ("default tools") in
          // the row and footer; here the form spells out the LIVING
          // semantics (`F2`'s design question): it follows the
          // deployment and auto-includes later tools, which is why the
          // set is a reference, not a frozen list.
          html.span([attr.class("muted")], [
            html.text(
              "Follows this deployment's defaults: every built-in tool "
              <> "that works here, auto-including ones added later",
            ),
          ]),
          // The collapsed preview (`F2`): the default set's names are
          // readable without flipping Custom. Previewing mutates
          // nothing — these are inert chips, not checkboxes.
          ..case state.bot_tools {
            ToolCatalogOk(catalog) -> [
              html.details([attr.class("tool-defaults-preview")], [
                html.summary([], [html.text("Preview the default set")]),
                html.div(
                  [attr.class("info-tools")],
                  case catalog_default_names(catalog) {
                    [] -> [
                      html.span([attr.class("muted")], [
                        html.text("No built-in tools in this deployment."),
                      ]),
                    ]
                    names ->
                      list.map(names, fn(name) {
                        html.span([attr.class("tool-chip")], [html.text(name)])
                      })
                  },
                ),
              ]),
            ]
            ToolCatalogFailed -> [
              html.span([attr.class("muted")], [
                html.text(
                  "The tool list is unavailable, so the preview can't load.",
                ),
              ]),
            ]
            _ -> [
              html.span([attr.class("muted")], [
                html.text("Loading tool list…"),
              ]),
            ]
          }
        ]
        True ->
          case state.bot_tools {
            ToolCatalogFailed -> [
              keyed.element("div", [attr.class("form-field")], [
                #(
                  "tools-raw-lbl",
                  html.label([attr.for(raw_input_id)], [
                    html.text("Tools (comma-separated)"),
                  ]),
                ),
                #(
                  "tools-raw-" <> tools_gen,
                  html.input([
                    attr.id(raw_input_id),
                    attr.type_("text"),
                    attr.name("tools"),
                    attr.value(string.join(state.bot_tools_picked, ", ")),
                    attr.placeholder(
                      "Tools, comma-separated (blank = chat-only)",
                    ),
                    attr.aria("label", "Bot tools"),
                    touched_input(),
                    ..invalid_field_attrs(option.is_some(tools_err), err_id)
                  ]),
                ),
                #(
                  "tools-raw-note",
                  html.span([attr.class("muted")], [
                    html.text(
                      "Tool list unavailable — enter names, comma-separated.",
                    ),
                  ]),
                ),
              ]),
            ]
            catalog -> {
              let picked_count = list.length(state.bot_tools_picked)
              let #(boxes, unknown_count, total_count) = case catalog {
                ToolCatalogOk(bot_registry.ToolCatalog(tools)) -> {
                  let known_names = list.map(tools, fn(t) { t.name })
                  let unknown =
                    list.filter(state.bot_tools_picked, fn(name) {
                      !list.contains(known_names, name)
                    })
                  #(
                    render_catalog_tools(
                      tools,
                      unknown,
                      state.bot_tools_picked,
                      state.bot_tools_filter,
                    ),
                    list.length(unknown),
                    Some(list.length(tools)),
                  )
                }
                // Idle/loading: the seeded ticks render alone — a tick
                // is only "not in catalog" once there is a catalog to
                // be absent from; the full list joins when the fetch
                // settles.
                _ -> #(
                  list.map(state.bot_tools_picked, fn(name) {
                    tool_checkbox(name, True, "", "", False)
                  }),
                  0,
                  None,
                )
              }
              let selection_summary = case
                picked_count,
                total_count,
                unknown_count
              {
                0, _, _ -> element.none()
                n, Some(total), 0 ->
                  html.span([attr.class("tool-picker-count muted")], [
                    html.text(
                      int.to_string(n)
                      <> " of "
                      <> int.to_string(total)
                      <> " selected",
                    ),
                  ])
                n, _, unk if unk > 0 ->
                  html.span([attr.class("tool-picker-count muted")], [
                    html.text(
                      int.to_string(n)
                      <> " selected ("
                      <> int.to_string(unk)
                      <> " not in catalog)",
                    ),
                  ])
                n, _, _ ->
                  html.span([attr.class("tool-picker-count muted")], [
                    html.text(int.to_string(n) <> " selected"),
                  ])
              }
              let chat_only_warn = case
                picked_count == 0 && !waiting_for_tool_defaults(state)
              {
                True ->
                  html.div(
                    [attr.class("tool-picker-warn"), attr.role("status")],
                    [
                      html.text(case state.bot_mcp_picked {
                        [] -> "0 selected — saves as chat-only (no tools)"
                        _ ->
                          "0 built-in/plugin tools selected (enabled MCP servers still apply)"
                      }),
                    ],
                  )
                False -> element.none()
              }
              let controls = case catalog {
                ToolCatalogOk(_) -> [
                  html.button(
                    [
                      attr.type_("button"),
                      attr.title("Select this deployment's default tools"),
                      event.on_click(BotToolsDefaults),
                    ],
                    [html.text("Defaults")],
                  ),
                  html.button(
                    [
                      attr.type_("button"),
                      attr.title("Select every listed tool"),
                      event.on_click(BotToolsAll),
                    ],
                    [html.text("All")],
                  ),
                  html.button(
                    [
                      attr.type_("button"),
                      attr.title(case state.bot_mcp_picked {
                        [] ->
                          "Deselect all — saving with nothing selected sends no tools at all"
                        _ ->
                          "Deselect all built-in/plugin tools (enabled MCP servers still apply)"
                      }),
                      event.on_click(BotToolsNone),
                    ],
                    [html.text("None")],
                  ),
                  selection_summary,
                ]
                _ -> [selection_summary]
              }
              let filter_row = case catalog {
                ToolCatalogOk(_) -> tool_picker_filter_row(state)
                _ -> element.none()
              }
              list.append(
                [
                  html.div([attr.class("tool-picker-controls")], controls),
                  filter_row,
                  chat_only_warn,
                  html.div([attr.class("tool-picker-list")], boxes),
                ],
                case catalog {
                  ToolCatalogOk(_) -> []
                  _ -> [
                    html.span([attr.class("muted")], [
                      html.text("Loading tool list…"),
                    ]),
                  ]
                },
              )
            }
          }
      },
    ),
  )
}

fn waiting_for_tool_defaults(state: State) -> Bool {
  state.bot_tools_custom && state.bot_tools_seed_defaults
}

fn catalog_default_names(catalog: bot_registry.ToolCatalog) -> List(String) {
  catalog.tools
  |> list.filter(fn(t) { t.is_default })
  |> list.map(fn(t) { t.name })
}

/// Tool picker filter input (`wave7-recritique R4`, `.filter-box` pattern):
/// uncontrolled input keyed on `bot_tools_filter_gen` so programmatic clears
/// replace the element cleanly without racing typing, plus a clear `×` button
/// floated inside the right edge. No `name` attribute — never rides form submit.
fn tool_picker_filter_row(state: State) -> Element(Msg) {
  keyed.element("div", [attr.class("tool-picker-filter")], [
    #(
      "tool-filter-" <> int.to_string(state.bot_tools_filter_gen),
      html.div([attr.class("filter-box")], [
        html.input([
          attr.type_("text"),
          attr.value(state.bot_tools_filter),
          attr.placeholder("Filter tools…"),
          attr.aria("label", "Filter tools"),
          event.on_input(BotToolsFilterChanged),
        ]),
        case string.trim(state.bot_tools_filter) {
          "" -> element.none()
          _ ->
            html.button(
              [
                attr.class("filter-clear"),
                attr.type_("button"),
                attr.title("Clear tool filter"),
                attr.aria("label", "Clear tool filter"),
                event.on_click(BotToolsFilterCleared),
              ],
              [html.text("×")],
            )
        },
      ]),
    ),
  ])
}

fn tool_source_label(source: bot_registry.ToolSource) -> String {
  case source {
    bot_registry.Builtin -> "built-in"
    bot_registry.Plugin(p) -> "plugin: " <> p
  }
}

fn tool_matches_filter(tool: bot_registry.CatalogTool, needle: String) -> Bool {
  case needle {
    "" -> True
    q ->
      string.contains(string.lowercase(tool.name), q)
      || string.contains(string.lowercase(tool.title), q)
      || string.contains(string.lowercase(tool.description), q)
      || string.contains(string.lowercase(tool_source_label(tool.source)), q)
  }
}

/// Render the settled catalog tools plus any stored-but-unknown picks.
/// When only built-in tools exist, renders a flat list (zero header
/// clutter); once any plugin or MCP server contributes tools, groups by
/// source (`Built-in`, `Plugin: <name>`, `MCP: <server>`) in a single
/// linear pass so external catalogs stay scannable without rescanning per
/// provider or altering `order_toolset`'s canonical wire order.
fn render_catalog_tools(
  tools: List(bot_registry.CatalogTool),
  unknown: List(String),
  picked: List(String),
  filter_query: String,
) -> List(Element(Msg)) {
  let trimmed = string.trim(filter_query)
  let needle = string.lowercase(trimmed)
  let visible_tools =
    list.filter(tools, fn(t) { tool_matches_filter(t, needle) })
  let visible_unknown = case needle {
    "" -> unknown
    q ->
      list.filter(unknown, fn(name) {
        string.contains(string.lowercase(name), q)
      })
  }
  case visible_tools, visible_unknown, trimmed {
    [], [], q if q != "" -> [
      html.span([attr.class("muted tool-picker-empty")], [
        html.text("No tools match \"" <> q <> "\"."),
      ]),
    ]
    _, _, _ -> {
      let picked_set =
        list.fold(picked, dict.new(), fn(acc, name) {
          dict.insert(acc, name, Nil)
        })
      let has_external =
        list.any(tools, fn(t) { t.source != bot_registry.Builtin })
      let unknown_boxes =
        list.map(visible_unknown, fn(name) {
          tool_checkbox(name, True, "(not in catalog)", "", False)
        })
      case has_external {
        False ->
          list.append(
            list.map(visible_tools, fn(t) {
              tool_checkbox(
                t.name,
                dict.has_key(picked_set, t.name),
                t.title,
                t.description,
                t.is_default,
              )
            }),
            unknown_boxes,
          )
        True -> {
          // Single pass: bucket visible tools by source in reverse order,
          // then reverse each bucket when emitting Built-in → Plugin
          // sections (empty groups are omitted automatically).
          let #(builtins_rev, plugin_map) =
            list.fold(visible_tools, #([], dict.new()), fn(acc, t) {
              let #(builtins, plugins) = acc
              case t.source {
                bot_registry.Builtin -> #([t, ..builtins], plugins)
                bot_registry.Plugin(p) -> {
                  let existing = result.unwrap(dict.get(plugins, p), [])
                  #(builtins, dict.insert(plugins, p, [t, ..existing]))
                }
              }
            })
          let render_bucket = fn(items_rev: List(bot_registry.CatalogTool)) {
            items_rev
            |> list.reverse
            |> list.map(fn(t) {
              tool_checkbox(
                t.name,
                dict.has_key(picked_set, t.name),
                t.title,
                t.description,
                t.is_default,
              )
            })
          }
          let builtin_section = case builtins_rev {
            [] -> []
            _ -> [group_heading("Built-in"), ..render_bucket(builtins_rev)]
          }
          let plugin_sections =
            plugin_map
            |> dict.keys
            |> list.sort(string.compare)
            |> list.flat_map(fn(provider) {
              let items_rev = result.unwrap(dict.get(plugin_map, provider), [])
              [
                group_heading("Plugin: " <> provider),
                ..render_bucket(items_rev)
              ]
            })
          let unknown_section = case unknown_boxes {
            [] -> []
            _ -> [group_heading("Not in catalog"), ..unknown_boxes]
          }
          list.flatten([
            builtin_section,
            plugin_sections,
            unknown_section,
          ])
        }
      }
    }
  }
}

/// Per-bot MCP server toggles: each configured MCP server is on or off as a
/// whole server for this bot, exposing all of its tools at thread creation.
fn bot_mcp_picker(
  state: State,
  mcp_list: List(McpServerInfo),
  mcp_seen: LoadSeen,
) -> Element(Msg) {
  let known_names = list.map(mcp_list, fn(s) { s.name })
  let unknown_picked =
    list.filter(state.bot_mcp_picked, fn(name) {
      !list.contains(known_names, name)
    })
  let list_settled = mcp_seen == Loaded
  html.fieldset([attr.class("tool-picker mcp-picker")], [
    html.legend([], [html.text("MCP servers")]),
    case mcp_list, unknown_picked, mcp_seen {
      [], [], Loaded ->
        html.span([attr.class("muted")], [
          html.text("No MCP servers configured. Add servers in Settings → MCP."),
        ])
      [], [], Loading | [], [], Retrying ->
        html.span([attr.class("muted")], [
          html.text("Loading MCP servers…"),
        ])
      [], [], LoadFailed ->
        html.span([attr.class("muted")], [
          html.text("MCP servers could not be loaded."),
        ])
      _, _, _ -> {
        let server_rows =
          list.map(mcp_list, fn(s) {
            let checked = list.contains(state.bot_mcp_picked, s.name)
            let badge = case s.status {
              mcp_registry.Running ->
                case list.length(s.tools) {
                  1 ->
                    html.span([attr.class("badge tool-default-badge")], [
                      html.text("1 tool"),
                    ])
                  n ->
                    html.span([attr.class("badge tool-default-badge")], [
                      html.text(int.to_string(n) <> " tools"),
                    ])
                }
              mcp_registry.Disabled -> span_badge("off", "disabled")
              mcp_registry.NeedsAuth -> span_badge("warn", "needs auth")
              mcp_registry.Errored(_) -> span_badge("err", "error")
            }
            let detail = case s.status {
              mcp_registry.Errored(reason) -> truncate_preview(reason, 120)
              mcp_registry.NeedsAuth -> "OAuth authorization required"
              _ ->
                case s.transport {
                  StdioInfo(command:, ..) -> command
                  HttpInfo(url:, ..) -> url
                }
            }
            html.label([attr.class("checkbox-field tool-option")], [
              html.input([
                attr.type_("checkbox"),
                attr.checked(checked),
                attr.aria("label", "Enable MCP server " <> s.name),
                event.on_click(BotMcpToggled(s.name)),
              ]),
              html.span([attr.class("tool-option-body")], [
                html.span([attr.class("tool-option-head")], [
                  html.span([attr.class("tool-option-name")], [
                    html.text(s.name),
                  ]),
                  badge,
                ]),
                case detail {
                  "" -> element.none()
                  text ->
                    html.span([attr.class("muted tool-option-title")], [
                      html.text(text),
                    ])
                },
              ]),
            ])
          })
        let unknown_rows =
          list.map(unknown_picked, fn(name) {
            html.label([attr.class("checkbox-field tool-option")], [
              html.input([
                attr.type_("checkbox"),
                attr.checked(True),
                attr.aria("label", "Enable MCP server " <> name),
                event.on_click(BotMcpToggled(name)),
              ]),
              html.span([attr.class("tool-option-body")], [
                html.span([attr.class("tool-option-head")], [
                  html.span([attr.class("tool-option-name")], [
                    html.text(name),
                  ]),
                  case list_settled {
                    True -> span_badge("off", "not configured")
                    False -> element.none()
                  },
                ]),
              ]),
            ])
          })
        let status_note = case mcp_list, mcp_seen {
          [], Loading | [], Retrying -> [
            html.span([attr.class("muted")], [
              html.text("Loading MCP servers…"),
            ]),
          ]
          [], LoadFailed -> [
            html.span([attr.class("muted")], [
              html.text("MCP servers could not be loaded."),
            ]),
          ]
          _, _ -> []
        }
        element.fragment([
          html.div(
            [attr.class("tool-picker-list")],
            list.append(server_rows, unknown_rows),
          ),
          ..status_note
        ])
      }
    },
  ])
}

fn group_heading(label: String) -> Element(Msg) {
  html.div([attr.class("tool-picker-group-label")], [html.text(label)])
}

/// Cap on the hover-tooltip `title=` attribute so full LLM prompts stay
/// out of the DOM (the picker mounts once per form instance).
const max_tooltip_chars = 300

/// One picker checkbox (issues #121, #162). Hostile-text rule: tool
/// names, titles, and full descriptions (from store seeds, plugins, or
/// external MCP servers) are strictly Lustre text nodes / escaped
/// attributes, never markup.
fn tool_checkbox(
  name: String,
  checked: Bool,
  title: String,
  full_description: String,
  is_default: Bool,
) -> Element(Msg) {
  let label_attrs = case truncate_preview(full_description, max_tooltip_chars) {
    "" -> [attr.class("checkbox-field tool-option")]
    tooltip -> [
      attr.class("checkbox-field tool-option"),
      attr.title(tooltip),
    ]
  }
  let name_row =
    html.span([attr.class("tool-option-head")], [
      html.span([attr.class("tool-option-name")], [html.text(name)]),
      case is_default {
        True ->
          html.span([attr.class("badge tool-default-badge")], [
            html.text("(default)"),
          ])
        False -> element.none()
      },
    ])
  html.label(label_attrs, [
    html.input([
      attr.type_("checkbox"),
      attr.checked(checked),
      event.on_click(BotToolToggled(name)),
    ]),
    html.span([attr.class("tool-option-body")], case title {
      "" -> [name_row]
      _ -> [
        name_row,
        html.span([attr.class("muted tool-option-title")], [html.text(title)]),
      ]
    }),
  ])
}

/// The add-provider form. The key input is a password field with
/// autocomplete off — it never carries a value and never echoes one
/// back; the registry is the only place plaintext exists. Inputs are
/// keyed on `add_provider_form_gen` so failed submits keep the user's
/// typed values intact while successful `Created` resets the form
/// cleanly for the next add.
fn add_provider_form(state: State) -> Element(Msg) {
  let gen = int.to_string(state.add_provider_form_gen)
  let name_err =
    active_field_error(
      True,
      state.last_error,
      state.provider_invalid_field,
      ProviderNameField,
    )
  let url_err =
    active_field_error(
      True,
      state.last_error,
      state.provider_invalid_field,
      ProviderBaseUrlField,
    )
  let key_err =
    active_field_error(
      True,
      state.last_error,
      state.provider_invalid_field,
      ProviderApiKeyField,
    )
  let general_err =
    active_form_error(True, state.last_error, state.provider_invalid_field)
  let saving = state.pending_op == Some(AddingProvider)
  let busy = option.is_some(state.pending_op)
  settings_editor_shell(
    EditorShellConfig(
      id: "add-provider-editor",
      extra_class: "",
      data_tab: None,
      title_id: "add-provider-editor-title",
      back_label: "Back to Providers",
      title: "Add provider",
      entity: None,
      back_msg: AddToggled,
      cancel_msg: AddCancelled,
      cancel_id: None,
      form_id: "add-provider-form",
      on_submit: provider_submitted(),
      submit_id: None,
      submit_label: "Add provider",
      submit_title: None,
      saving: saving,
      submit_disabled: busy,
      sub_tabs: None,
      discard_pending: state.discard_pending,
      summary: provider_dialog_summary(
        state.provider_url_draft,
        state.provider_key_field_has_text,
        state.provider_key_stored,
      ),
      summary_compact: provider_dialog_summary_key(
        state.provider_key_field_has_text,
        state.provider_key_stored,
      ),
    ),
    [
      #(
        "identity-pair",
        html.div([attr.class("form-grid-2")], [
          keyed.element("div", [attr.class("form-field")], [
            #(
              "lbl",
              html.label([attr.for("add-provider-name")], [
                html.text("Name"),
                required_mark(),
              ]),
            ),
            #(
              "name-" <> gen,
              html.input([
                attr.id("add-provider-name"),
                attr.type_("text"),
                attr.name("name"),
                attr.aria("required", "true"),
                attr.placeholder("e.g. bifrost"),
                attr.aria("label", "New provider name"),
                attr.data("editor-autofocus", ""),
                touched_input(),
                ..invalid_field_attrs(
                  option.is_some(name_err),
                  "add-provider-name-err",
                )
              ]),
            ),
            #("name-err", field_error("add-provider-name-err", name_err)),
          ]),
          keyed.element("div", [attr.class("form-field")], [
            #(
              "lbl",
              html.label([attr.for("add-provider-base-url")], [
                html.text("Base URL"),
                required_mark(),
              ]),
            ),
            #(
              "url-" <> gen,
              html.input([
                attr.id("add-provider-base-url"),
                attr.type_("text"),
                attr.name("base_url"),
                attr.aria("required", "true"),
                attr.placeholder("https://…/v1"),
                attr.aria("label", "New provider base URL"),
                event.on_input(ProviderUrlTouched),
                ..invalid_field_attrs(
                  option.is_some(url_err),
                  "add-provider-url-err",
                )
              ]),
            ),
            #("url-err", field_error("add-provider-url-err", url_err)),
          ]),
        ]),
      ),
      #(
        "key-field",
        keyed.element("div", [attr.class("form-field")], [
          #(
            "lbl",
            html.label([attr.for("add-provider-api-key")], [
              html.text("API key (optional)"),
            ]),
          ),
          #(
            "key-" <> gen,
            html.input([
              attr.id("add-provider-api-key"),
              attr.type_("password"),
              attr.name("api_key"),
              attr.placeholder("Leave blank for keyless endpoint"),
              attr.aria("label", "New provider API key"),
              attr.autocomplete("off"),
              event.on_input(ProviderKeyTouched),
              ..invalid_field_attrs(
                option.is_some(key_err),
                "add-provider-key-err",
              )
            ]),
          ),
          #("key-err", field_error("add-provider-key-err", key_err)),
        ]),
      ),
      #("form-err", form_error("provider operation failed: ", general_err)),
    ],
  )
}

fn provider_edit_form(state: State, p: Provider) -> Element(Msg) {
  let id = p.id
  let name_err =
    active_field_error(
      True,
      state.last_error,
      state.provider_invalid_field,
      ProviderNameField,
    )
  let url_err =
    active_field_error(
      True,
      state.last_error,
      state.provider_invalid_field,
      ProviderBaseUrlField,
    )
  let key_err =
    active_field_error(
      True,
      state.last_error,
      state.provider_invalid_field,
      ProviderApiKeyField,
    )
  let general_err =
    active_form_error(True, state.last_error, state.provider_invalid_field)
  let edit_gen = int.to_string(state.edit_provider_gen)
  let saving = state.pending_op == Some(EditingProvider(id))
  let busy = option.is_some(state.pending_op)
  settings_editor_shell(
    EditorShellConfig(
      id: "edit-provider-" <> id <> "-editor",
      extra_class: "",
      data_tab: None,
      title_id: "edit-provider-" <> id <> "-editor-title",
      back_label: "Back to Providers",
      title: "Edit provider",
      entity: Some(p.name),
      back_msg: EditToggled(id, p.base_url, p.has_key),
      cancel_msg: EditCancelled(id),
      cancel_id: None,
      form_id: "edit-provider-" <> id <> "-form",
      on_submit: provider_edit_submitted(id),
      submit_id: None,
      submit_label: "Save",
      submit_title: None,
      saving: saving,
      submit_disabled: busy,
      sub_tabs: None,
      discard_pending: state.discard_pending,
      summary: provider_dialog_summary(
        state.provider_url_draft,
        state.provider_key_field_has_text,
        state.provider_key_stored,
      ),
      summary_compact: provider_dialog_summary_key(
        state.provider_key_field_has_text,
        state.provider_key_stored,
      ),
    ),
    [
      #(
        "identity-pair",
        html.div([attr.class("form-grid-2")], [
          keyed.element("div", [attr.class("form-field")], [
            #(
              "lbl",
              html.label([attr.for("edit-provider-" <> id <> "-name")], [
                html.text("Name"),
                required_mark(),
              ]),
            ),
            #(
              "name-" <> edit_gen,
              html.input([
                attr.id("edit-provider-" <> id <> "-name"),
                attr.type_("text"),
                attr.name("name"),
                attr.aria("required", "true"),
                attr.value(p.name),
                attr.placeholder("Name"),
                attr.aria("label", "Name for " <> p.name),
                attr.data("editor-autofocus", ""),
                touched_input(),
                ..invalid_field_attrs(
                  option.is_some(name_err),
                  "edit-provider-" <> id <> "-name-err",
                )
              ]),
            ),
            #(
              "name-err",
              field_error("edit-provider-" <> id <> "-name-err", name_err),
            ),
          ]),
          keyed.element("div", [attr.class("form-field")], [
            #(
              "lbl",
              html.label([attr.for("edit-provider-" <> id <> "-base-url")], [
                html.text("Base URL"),
                required_mark(),
              ]),
            ),
            #(
              "url-" <> edit_gen,
              html.input([
                attr.id("edit-provider-" <> id <> "-base-url"),
                attr.type_("text"),
                attr.name("base_url"),
                attr.aria("required", "true"),
                attr.value(p.base_url),
                attr.placeholder("https://…/v1"),
                attr.aria("label", "Base URL for " <> p.name),
                event.on_input(ProviderUrlTouched),
                ..invalid_field_attrs(
                  option.is_some(url_err),
                  "edit-provider-" <> id <> "-url-err",
                )
              ]),
            ),
            #(
              "url-err",
              field_error("edit-provider-" <> id <> "-url-err", url_err),
            ),
          ]),
        ]),
      ),
      #(
        "key-field",
        keyed.element("div", [attr.class("form-field")], [
          #(
            "lbl",
            html.label([attr.for("edit-provider-" <> id <> "-api-key")], [
              html.text("API key (optional)"),
            ]),
          ),
          #(
            "key-" <> edit_gen,
            html.input([
              attr.id("edit-provider-" <> id <> "-api-key"),
              attr.type_("password"),
              attr.name("api_key"),
              attr.placeholder(case p.has_key {
                True -> "Enter a new API key"
                False -> "Enter an API key"
              }),
              attr.aria("label", "Replacement API key for " <> p.name),
              attr.autocomplete("off"),
              event.on_input(ProviderKeyTouched),
              ..invalid_field_attrs(
                option.is_some(key_err),
                "edit-provider-" <> id <> "-key-err",
              )
            ]),
          ),
          #(
            "key-err",
            field_error("edit-provider-" <> id <> "-key-err", key_err),
          ),
          #(
            "key-hint",
            html.small([attr.class("muted")], [
              html.text(case p.has_key {
                True ->
                  "A key is stored (encrypted at rest). Leave blank to keep it, or enter a new key to replace it."
                False ->
                  "No key is stored (keyless). Enter a key to add authentication, or leave blank to stay keyless."
              }),
            ]),
          ),
        ]),
      ),
      #("form-err", form_error("provider operation failed: ", general_err)),
    ],
  )
}

/// Configuration for the shared full-screen inline Settings editor shell
/// (`F1`, `F5`, `F11`, `F16`). Renders inline inside the active Settings
/// section (replacing the list view while editing) with a Back button, `<h2>`
/// title, optional entity-name pill, optional sub-tabs, `.discard-confirm`
/// strip, keyed form body, and sticky bottom action bar with monospace config
/// summary + Cancel/Save actions.
type EditorShellConfig {
  EditorShellConfig(
    id: String,
    extra_class: String,
    data_tab: Option(String),
    title_id: String,
    back_label: String,
    title: String,
    entity: Option(String),
    back_msg: Msg,
    cancel_msg: Msg,
    cancel_id: Option(String),
    form_id: String,
    on_submit: attr.Attribute(Msg),
    submit_id: Option(String),
    submit_label: String,
    submit_title: Option(String),
    saving: Bool,
    submit_disabled: Bool,
    sub_tabs: Option(Element(Msg)),
    discard_pending: Option(DiscardIntent),
    summary: String,
    summary_compact: String,
  )
}

fn settings_editor_shell(
  cfg: EditorShellConfig,
  body_children: List(#(String, Element(Msg))),
) -> Element(Msg) {
  let root_class = case cfg.extra_class {
    "" -> "settings-editor"
    extra -> "settings-editor " <> extra
  }
  let head_class = case cfg.sub_tabs {
    Some(_) -> "settings-editor-head has-tabs"
    None -> "settings-editor-head"
  }
  let root_attrs =
    list.flatten([
      [
        attr.id(cfg.id),
        attr.class(root_class),
        attr.role("region"),
        attr.attribute("data-settings-editor", "true"),
        attr.aria("labelledby", cfg.title_id),
      ],
      case cfg.data_tab {
        Some(tab_slug) -> [attr.data("tab", tab_slug)]
        None -> []
      },
    ])
  let cancel_attrs =
    list.flatten([
      case cfg.cancel_id {
        Some(cid) -> [attr.id(cid)]
        None -> []
      },
      [
        attr.type_("button"),
        attr.disabled(cfg.saving),
        event.on_click(cfg.cancel_msg),
      ],
    ])
  let submit_attrs =
    list.flatten([
      case cfg.submit_id {
        Some(sid) -> [attr.id(sid)]
        None -> []
      },
      case cfg.submit_title {
        Some(t) -> [attr.title(t)]
        None -> []
      },
      [attr.type_("submit"), attr.disabled(cfg.submit_disabled)],
      busy_attrs(cfg.saving),
    ])
  html.div(root_attrs, [
    html.header([attr.class(head_class)], [
      html.div([attr.class("settings-editor-nav")], [
        html.button(
          [
            attr.type_("button"),
            attr.class("settings-editor-back"),
            attr.attribute("data-editor-back", "true"),
            attr.disabled(cfg.saving),
            event.on_click(cfg.back_msg),
          ],
          [
            html.span([attr.aria("hidden", "true")], [html.text("←")]),
            html.text(" " <> cfg.back_label),
          ],
        ),
      ]),
      html.div([attr.class("settings-editor-title-row")], [
        html.h2([attr.id(cfg.title_id)], [html.text(cfg.title)]),
        case cfg.entity {
          Some(name) ->
            html.span([attr.class("settings-editor-entity")], [html.text(name)])
          None -> element.none()
        },
      ]),
      case cfg.sub_tabs {
        Some(tabs) -> tabs
        None -> element.none()
      },
    ]),
    case cfg.discard_pending {
      Some(_) -> discard_confirm_strip()
      None -> element.none()
    },
    html.form(
      [
        attr.id(cfg.form_id),
        attr.class("settings-editor-form provider-form"),
        attr.action("#"),
        cfg.on_submit,
      ],
      [
        keyed.element(
          "div",
          [attr.class("settings-editor-body")],
          body_children,
        ),
        html.footer([attr.class("settings-editor-foot")], [
          html.span([attr.class("settings-editor-summary")], [
            html.text(cfg.summary),
          ]),
          html.span([attr.class("settings-editor-summary-compact")], [
            html.text(cfg.summary_compact),
          ]),
          html.div([attr.class("settings-editor-actions")], [
            html.button(cancel_attrs, [html.text("Cancel")]),
            html.button(submit_attrs, [
              html.text(case cfg.saving {
                True -> "Saving…"
                False -> cfg.submit_label
              }),
            ]),
          ]),
        ]),
      ],
    ),
  ])
}

fn mcp_rendered_invalid_field(
  field: Option(McpField),
  allow_name: Bool,
  transport: TransportKind,
  auth_mode: HttpAuthMode,
) -> Option(McpField) {
  case field {
    None -> None
    Some(McpNameField) ->
      case allow_name {
        True -> Some(McpNameField)
        False -> None
      }
    Some(McpCommandField) | Some(McpEnvField) ->
      case transport {
        StdioTransport -> field
        HttpTransport -> None
      }
    Some(McpUrlField) ->
      case transport {
        HttpTransport -> field
        StdioTransport -> None
      }
    Some(McpHeadersField) ->
      case transport, auth_mode {
        HttpTransport, StaticHeaders -> field
        _, _ -> None
      }
    Some(McpOAuthClientIdField) ->
      case transport, auth_mode {
        HttpTransport, OAuth -> field
        _, _ -> None
      }
    Some(McpTimeoutField) -> field
  }
}

fn classify_mcp_error(reason: String, allow_name: Bool) -> Option(McpField) {
  let lower = string.lowercase(reason)
  case
    string.contains(lower, "environment variable")
    || string.contains(lower, "env ")
  {
    True -> Some(McpEnvField)
    False ->
      case string.contains(lower, "header") {
        True -> Some(McpHeadersField)
        False ->
          case
            string.starts_with(lower, "timeout")
            || string.contains(lower, "timeout_ms")
          {
            True -> Some(McpTimeoutField)
            False ->
              case string.contains(lower, "command") {
                True -> Some(McpCommandField)
                False ->
                  case
                    string.contains(lower, "url")
                    || string.contains(lower, "http://")
                    || string.contains(lower, "https://")
                    || string.contains(lower, "endpoint")
                  {
                    True -> Some(McpUrlField)
                    False ->
                      case string.contains(lower, "client_id") {
                        True -> Some(McpOAuthClientIdField)
                        False ->
                          case
                            allow_name
                            && {
                              string.contains(lower, "name")
                              || string.contains(lower, "already exists")
                            }
                          {
                            True -> Some(McpNameField)
                            False -> None
                          }
                      }
                  }
              }
          }
      }
  }
}

fn classify_user_add_error(reason: String) -> Option(UserAddField) {
  let lower = string.lowercase(reason)
  case
    string.contains(lower, "username")
    || string.contains(lower, "already exists")
    || string.contains(lower, "taken")
  {
    True -> Some(UserAddUsernameField)
    False ->
      case string.contains(lower, "password") {
        True -> Some(UserAddPasswordField)
        False ->
          case string.contains(lower, "role") {
            True -> Some(UserAddRoleField)
            False -> None
          }
      }
  }
}

fn classify_account_pw_error(reason: String) -> Option(AccountPwField) {
  let lower = string.lowercase(reason)
  case string.contains(lower, "current password") {
    True -> Some(AccountCurrentPwField)
    False ->
      case string.contains(lower, "do not match") {
        True -> Some(AccountConfirmPwField)
        False ->
          case
            string.contains(lower, "at least")
            || string.contains(lower, "at most")
          {
            True -> Some(AccountNewPwField)
            False -> None
          }
      }
  }
}

fn classify_api_key_error(reason: String) -> Option(ApiKeyField) {
  let lower = string.lowercase(reason)
  case string.contains(lower, "key name") {
    True -> Some(ApiKeyNameField)
    False ->
      case string.contains(lower, "role") {
        True -> Some(ApiKeyRoleField)
        False ->
          case string.contains(lower, "expiry") {
            True -> Some(ApiKeyExpiryField)
            False -> None
          }
      }
  }
}

fn match_plugin_error_field(
  err: Option(String),
  schema: List(ConfigField),
) -> Option(String) {
  case err {
    None -> None
    Some(reason) -> {
      let lower = string.lowercase(reason)
      list.find(schema, fn(f) {
        let lbl = string.lowercase(f.label)
        let key = string.lowercase(f.key)
        string.starts_with(lower, lbl <> " ")
        || string.starts_with(lower, key <> " ")
        || string.contains(lower, lbl)
        || string.contains(lower, key)
      })
      |> result.map(fn(f) { f.key })
      |> option.from_result
    }
  }
}

/// The one-step inline discard confirm (`F1`): rendered inside the open
/// editor between header and form when a close attempt (Esc/Back/rail tab
/// switch) landed while the editor held uncommitted input.
/// `role="alert"` announces the question; the buttons sit between the
/// header's ✕ and the body in DOM order, so Tab from wherever focus was
/// reaches them first. "Discard" replays the armed intent; "Keep
/// editing" disarms. Hostile text: only fixed copy, no entity names.
/// wave7-recritique R3: Discard carries the shared `.danger` tint (the
/// CSS comment promised it; both buttons rendered as identical ghost
/// buttons), and `data-confirm-cancel` marks Keep editing as the safe
/// action for `inline_focus_js` — the strip now gets the same
/// focus-on-open/restore treatment as the row delete confirms.
fn discard_confirm_strip() -> Element(Msg) {
  html.div(
    [
      attr.class("discard-confirm"),
      attr.role("alert"),
      attr.aria("live", "assertive"),
    ],
    [
      html.span([attr.class("discard-confirm-msg")], [
        html.text("Discard changes?"),
      ]),
      html.div([attr.class("discard-confirm-actions")], [
        html.button(
          [
            attr.type_("button"),
            attr.class("discard-confirm-discard danger"),
            attr.title("Discard the changes and close"),
            event.on_click(DiscardConfirmed),
          ],
          [html.text("Discard")],
        ),
        html.button(
          [
            attr.type_("button"),
            attr.class("discard-confirm-keep"),
            attr.data("confirm-cancel", ""),
            attr.title("Keep the dialog open and keep editing"),
            event.on_click(DiscardCancelled),
          ],
          [html.text("Keep editing")],
        ),
      ]),
    ],
  )
}

/// One provider row: name, badges (key/keyless, off), base URL, the
/// enable/disable + edit + test + delete controls, the hidden inline
/// editor, the two-step delete confirmation, and (after a Test) the
/// connection-test result. Mirrors the thread rows.
fn provider_row(
  state: State,
  p: Provider,
  bot_list: List(Bot),
) -> Element(Msg) {
  let id = p.id
  let is_edit = state.edit == Some(id)
  let pinning_bots = list.count(bot_list, fn(b) { b.provider_id == id })
  // Tests are per-row (`F14`): independent rows may test in parallel,
  // so only THIS row's in-flight test disables ITS button.
  let testing_this = case dict.get(state.models, id) {
    Ok(ModelsLoading(_)) -> True
    _ -> False
  }
  let toggling = state.pending_op == Some(TogglingProvider(id))
  let deleting = state.pending_op == Some(DeletingProvider(id))
  let busy = option.is_some(state.pending_op)
  html.div([attr.class("provider-row"), attr.data("provider-id", id)], [
    html.div([attr.class("provider-main")], [
      // The row head: name and badges on one line, base URL under it —
      // the thread-row shape (title line, subtitle line). Badges used
      // to sit on their own line, which read as loose text (F7).
      html.div([attr.class("provider-head")], [
        html.strong([attr.class("provider-name")], [html.text(p.name)]),
        case p.enabled {
          True -> element.none()
          False -> span_badge("off", "disabled")
        },
        case p.has_key {
          True -> span_badge("", "key")
          False -> span_badge("", "keyless")
        },
      ]),
      html.span([attr.class("provider-sub mono-meta")], [
        html.text(p.base_url),
      ]),
    ]),
    html.div([attr.class("row-controls")], [
      settings_control(
        case toggling, p.enabled {
          True, _ -> "Saving…"
          False, True -> "Disable"
          False, False -> "Enable"
        },
        case p.enabled {
          True -> "Disable this provider (reversible)"
          False -> "Re-enable this provider"
        },
        case p.enabled {
          True -> "Disable provider " <> p.name
          False -> "Re-enable provider " <> p.name
        },
        busy,
        toggling,
        EnabledToggled(id, !p.enabled),
        [],
      ),
      settings_control(
        "Edit",
        "Edit this provider",
        "Edit provider " <> p.name,
        pending_targets_provider(state.pending_op, id),
        False,
        EditToggled(id, p.base_url, p.has_key),
        [],
      ),
      html.button(
        [
          attr.class("ctl"),
          attr.type_("button"),
          attr.title("Test this provider (fetch its live model list)"),
          attr.aria("label", "Test provider " <> p.name),
          attr.disabled(testing_this || is_edit || deleting),
          event.on_click(TestRequested(id)),
          ..busy_attrs(testing_this)
        ],
        [
          html.text(case testing_this {
            True -> "Testing…"
            False -> "Test"
          }),
        ],
      ),
      settings_danger_control(
        "Delete",
        "Delete this provider forever",
        "Delete provider " <> p.name <> " forever",
        busy,
        deleting,
        DeleteRequested(id),
      ),
    ]),
    // Two-step delete confirmation, restructured by the reference ask
    // (Wave 6 `F5`): while threads or bots pin the provider (either FK
    // is RESTRICT — the delete would deterministically 409), the
    // destructive action is withheld and "Disable instead" is the
    // primary. Unreferenced (or the ask failed — the 409 stays as
    // backstop) the guarded delete renders as before.
    {
      let refs_live =
        state.confirm == Some(id) && state.confirm_refs_for == Some(id)
      let refs = case refs_live {
        True -> state.confirm_refs
        False -> RefsFailed
      }
      let referenced = case refs {
        RefsLoaded(threads, bots) -> threads > 0 || bots > 0
        _ -> False
      }
      let explanation = case refs {
        RefsLoading -> "Checking what still uses " <> p.name <> "…"
        // Irreversibility is stated in the confirm itself (`F12`):
        // settings deletion has no undo affordance — the chat's
        // archive-undo banner cannot restore a deleted row (the
        // store's FK scrubbing is not reversible), so the honest
        // contract is explicit permanence, not a fake undo.
        RefsLoaded(0, 0) ->
          "Delete "
          <> p.name
          <> "? Nothing references it. This can't be undone."
        RefsLoaded(threads, bots) -> {
          // Precise counts: "2 threads and 1 bot pin it", with the
          // singular forms when one of the counts is 1.
          let thread_part = case threads {
            1 -> "1 thread"
            n -> int.to_string(n) <> " threads"
          }
          let bot_part = case bots {
            1 -> "1 bot"
            n -> int.to_string(n) <> " bots"
          }
          let pins = case threads > 0 && bots > 0 {
            True -> thread_part <> " and " <> bot_part <> " pin it"
            False ->
              case threads > 0 {
                True ->
                  thread_part
                  <> " pin"
                  <> case threads {
                    1 -> "s it"
                    _ -> " it"
                  }
                False ->
                  bot_part
                  <> " pin"
                  <> case bots {
                    1 -> "s it"
                    _ -> " it"
                  }
              }
          }
          // Wave 7 re-critique R6: name the remedy so both enabled and
          // already-disabled referenced providers tell the user the next
          // step (matching the RefsFailed branch).
          let remedy = case threads > 0, bots > 0 {
            True, True ->
              case bots {
                1 ->
                  " Switch that bot to another provider or delete those first."
                _ ->
                  " Switch those bots to another provider or delete those first."
              }
            False, True ->
              case bots {
                1 -> " Switch that bot to another provider or delete it first."
                _ ->
                  " Switch those bots to another provider or delete them first."
              }
            True, False ->
              case threads {
                1 -> " Delete that thread first."
                _ -> " Delete those threads first."
              }
            False, False -> ""
          }
          p.name
          <> " is in use — "
          <> pins
          <> ", so deleting it now is refused."
          <> remedy
        }
        RefsFailed ->
          // The ask failed: fall back to the guarded delete with the
          // standing caveat — the registry's 409 remains the backstop.
          case pinning_bots {
            0 -> "Delete " <> p.name <> "? Threads pinning it block the delete."
            1 ->
              "Delete "
              <> p.name
              <> "? 1 bot pins this provider (switch it to another provider or delete it first, or disable this provider instead). Threads pinning it also block deletion."
            n ->
              "Delete "
              <> p.name
              <> "? "
              <> int.to_string(n)
              <> " bots pin this provider (switch them to another provider or delete them first, or disable this provider instead). Threads pinning it also block deletion."
          }
      }
      html.div(
        [
          attr.class("confirm-delete"),
          // Polite live region (Wave 4, F13): the confirmation landing
          // (and its outcome) is announced without moving focus.
          attr.role("status"),
          attr.aria("live", "polite"),
          attr.hidden(state.confirm != Some(id)),
        ],
        list.append(
          [html.span([], [html.text(explanation)])],
          // Once the delete IS confirmed (the button shows "Deleting…"),
          // the withholding is moot — the delete arm renders so the
          // in-flight feedback stays on the same button.
          case refs, referenced, deleting {
            // Referenced: withhold the delete. The reversible
            // alternative is the primary — matching the 409 copy's
            // advice. An ALREADY-disabled provider has no disable left
            // to offer: the honest action is "keep it until unreferenced".
            RefsLoaded(_, _), True, False ->
              list.append(
                case p.enabled {
                  True -> [
                    html.button(
                      [
                        attr.type_("button"),
                        attr.class("confirm-disable"),
                        attr.title(
                          "Disable this provider (reversible) — delete stays refused until nothing references it",
                        ),
                        attr.aria("label", "Disable instead — " <> p.name),
                        attr.disabled(busy),
                        event.on_click(EnabledToggled(id, False)),
                        ..busy_attrs(toggling)
                      ],
                      [
                        html.text(case toggling {
                          True -> "Disabling…"
                          False -> "Disable instead"
                        }),
                      ],
                    ),
                  ]
                  False -> []
                },
                [keep_button(p.name, deleting, DeleteCancelled)],
              )
            // Still checking: no destructive action yet — the ask is a
            // local registry COUNT, so this state never lingers (a
            // confirmed in-flight delete renders its own arm below).
            RefsLoading, False, False -> [
              keep_button(p.name, deleting, DeleteCancelled),
            ]
            // Unreferenced, ask-failed, or a confirmed in-flight delete:
            // the guarded delete.
            _, _, _ -> [
              html.button(
                [
                  attr.type_("button"),
                  attr.class("danger"),
                  // Label-in-Name (WCAG 2.5.3): the visible text "Delete forever"
                  // leads the accessible name so speech input matches it; the
                  // entity follows the dash.
                  attr.aria("label", "Delete forever — " <> p.name),
                  attr.disabled(busy),
                  event.on_click(DeleteConfirmed(id, p.name)),
                  ..busy_attrs(deleting)
                ],
                [
                  html.text(case deleting {
                    True -> "Deleting…"
                    False -> "Delete forever"
                  }),
                ],
              ),
              keep_button(p.name, deleting, DeleteCancelled),
            ]
          },
        ),
      )
    },
    // On-demand connection test result, only under the tested row.
    models_status(state.models, id),
  ])
}

/// Threshold above which Provider `Test` model lists collapse into a
/// `<details>` disclosure (`F16`) so large endpoints never flood the row.
const inline_test_models_limit = 5

/// The connection-test result for `id`'s row: a marker while loading,
/// ok plus the model list (empty handled cleanly, `>5` collapsed inside
/// `<details>`), or the fixed failure reason. Model names and reasons are
/// text nodes — inert by construction. Each row renders its own slot
/// from the per-provider state (`F14`), so parallel tests never
/// displace each other.
fn models_status(
  models: Dict(String, ModelsState),
  id: String,
) -> Element(Msg) {
  // Every branch renders inside one polite live region (Wave 4, F13):
  // a Test result lands in a DIFFERENT row's subtree, so the SR user's
  // focus never moves — the region itself must announce the outcome.
  let live = [attr.role("status"), attr.aria("live", "polite")]
  case dict.get(models, id) {
    Error(_) -> element.none()
    Ok(state) ->
      case state {
        ModelsIdle -> element.none()
        ModelsLoading(_) ->
          html.div([attr.class("models-status loading"), ..live], [
            html.text("Testing…"),
          ])
        ModelsOk(_, []) ->
          html.div([attr.class("models-status ok"), ..live], [
            html.text("OK · connected (0 models advertised)"),
          ])
        ModelsOk(_, aliases) -> {
          let count = list.length(aliases)
          case count > inline_test_models_limit {
            False ->
              html.div([attr.class("models-status ok"), ..live], [
                html.text("OK · models: " <> string.join(aliases, ", ")),
              ])
            True ->
              html.div([attr.class("models-status ok"), ..live], [
                html.details([attr.class("models-details")], [
                  html.summary([], [
                    html.text("OK · " <> int.to_string(count) <> " models"),
                  ]),
                  html.div([attr.class("models-details-list")], [
                    html.text(string.join(aliases, ", ")),
                  ]),
                ]),
              ])
          }
        }
        ModelsFailed(_, reason) ->
          html.div([attr.class("models-status failed"), ..live], [
            html.text("Failed · " <> reason),
          ])
      }
  }
}

fn span_badge(class: String, label: String) -> Element(Msg) {
  let cls = case class {
    "" -> "badge"
    c -> "badge " <> c
  }
  html.span([attr.class(cls)], [html.text(label)])
}

/// Relative-time formatting for Settings `<time class="ts">` elements.
///
/// DRIFT WARNING: `settings.gleam` cannot import `nexus/ui` (circular —
/// `ui.gleam` imports `settings.gleam`). Keep the thresholds and wording in
/// `past_time_label` and `future_time_label` aligned with `ui.rel_time` /
/// `ui.age_label` and `page.timestamps_js` (`compactLabel`, `label`,
/// `expiryLabel`) so server-rendered text matches client rehydration with no
/// visible text jump on mount.
fn past_time_label(now_s: Int, at: Int) -> String {
  let delta = now_s - at
  case delta {
    d if d < 60 -> "just now"
    d if d < 3600 -> int.to_string(d / 60) <> "m ago"
    d if d < 86_400 -> int.to_string(d / 3600) <> "h ago"
    d if d < 604_800 -> int.to_string(d / 86_400) <> "d ago"
    d if d < 31_536_000 -> int.to_string(d / 604_800) <> "w ago"
    d -> int.to_string(d / 31_536_000) <> "y ago"
  }
}

fn future_time_label(now_s: Int, at: Int) -> String {
  let delta = at - now_s
  case delta {
    d if d < 60 -> "in <1m"
    d if d < 3600 -> "in " <> int.to_string(d / 60) <> "m"
    d if d < 86_400 -> "in " <> int.to_string(d / 3600) <> "h"
    d if d < 604_800 -> "in " <> int.to_string(d / 86_400) <> "d"
    d if d < 31_536_000 -> "in " <> int.to_string(d / 604_800) <> "w"
    d -> "in " <> int.to_string(d / 31_536_000) <> "y"
  }
}

/// Live-aging `<time class="ts">` for past timestamps handled by
/// `page.timestamps_js`. Carries RFC3339 `datetime` + `title` (localized on
/// client mount) and `data-epoch`.
fn relative_time_el(now_s: Int, epoch_s: Int) -> Element(Msg) {
  let iso = timing.wall_to_rfc3339(epoch_s)
  html.time(
    [
      attr.class("ts"),
      attr.attribute("datetime", iso),
      attr.attribute("data-epoch", int.to_string(epoch_s)),
      attr.title(iso),
    ],
    [html.text(past_time_label(now_s, epoch_s))],
  )
}

/// Live-aging `<time class="ts" data-future="true">` for expiry timestamps
/// (API keys, MCP OAuth tokens). Includes the `"expires "` / `"expired "`
/// prefix inside `<time>` so `page.timestamps_js` (`expiryLabel`) transitions
/// cleanly across expiry without waiting for a server re-render.
fn expiry_time_el(now_s: Int, epoch_s: Int) -> Element(Msg) {
  let iso = timing.wall_to_rfc3339(epoch_s)
  let text = case epoch_s <= now_s {
    True -> "expired " <> past_time_label(now_s, epoch_s)
    False -> "expires " <> future_time_label(now_s, epoch_s)
  }
  html.time(
    [
      attr.class("ts"),
      attr.attribute("datetime", iso),
      attr.attribute("data-epoch", int.to_string(epoch_s)),
      attr.attribute("data-future", "true"),
      attr.title(iso),
    ],
    [html.text(text)],
  )
}

fn settings_control(
  label: String,
  title: String,
  aria_label: String,
  disabled: Bool,
  busy: Bool,
  msg: Msg,
  disclosure: List(attr.Attribute(Msg)),
) -> Element(Msg) {
  html.button(
    [
      attr.class("ctl"),
      attr.type_("button"),
      attr.title(title),
      // Entity-qualified accessible name (Wave 4, F4): a row of 8 small
      // buttons reads as "Block bot DMs, Helper, button" — never a bare
      // "Block bot DMs" the listener cannot place.
      attr.aria("label", aria_label),
      attr.disabled(disabled),
      event.on_click(msg),
      // Wave 5 (F10): Edit toggles a dialog, so it carries the
      // disclosure contract — aria-expanded plus aria-controls. The
      // Enable/Disable and Block/Allow switches pass [] (state toggles,
      // not disclosures).
      ..list.append(disclosure, busy_attrs(busy))
    ],
    [html.text(label)],
  )
}

fn settings_danger_control(
  label: String,
  title: String,
  aria_label: String,
  disabled: Bool,
  busy: Bool,
  msg: Msg,
) -> Element(Msg) {
  html.button(
    [
      // The row Delete's chrome steps down to ink until hover/focus
      // (`F6b`): a card's quiet row should not carry its loudest
      // element before the pointer asks for it. The danger color
      // belongs to the two-step confirm's buttons, which keep
      // `.danger` untouched.
      attr.class("ctl danger-quiet"),
      attr.type_("button"),
      attr.title(title),
      attr.aria("label", aria_label),
      attr.disabled(disabled),
      event.on_click(msg),
      ..busy_attrs(busy)
    ],
    [html.text(label)],
  )
}

fn busy_attrs(busy: Bool) -> List(attr.Attribute(Msg)) {
  case busy {
    True -> [attr.aria("busy", "true")]
    False -> []
  }
}

/// A delete-confirm strip's safe action ("Keep"): the shared shape for
/// both rows' two-step confirms — `data-confirm-cancel` marks it for
/// `inline_focus_js`'s safe-action targeting, and the aria label names
/// what is kept (Label-in-Name, WCAG 2.5.3).
fn keep_button(kept: String, disabled: Bool, msg: Msg) -> Element(Msg) {
  html.button(
    [
      attr.type_("button"),
      attr.aria("label", "Keep " <> kept),
      attr.data("confirm-cancel", ""),
      attr.disabled(disabled),
      event.on_click(msg),
    ],
    [html.text("Keep")],
  )
}

/// One compact row-control button. Generic in the message type so the
/// parent's thread rows reuse the same builder (ui.gleam imports this
/// module; the reverse would be circular).
pub fn control(label: String, title: String, msg: a) -> Element(a) {
  html.button(
    [
      attr.class("ctl"),
      attr.type_("button"),
      attr.title(title),
      event.on_click(msg),
    ],
    [html.text(label)],
  )
}

/// One compact row-control button with an explicit accessible name so
/// screen readers hear which row the action targets (e.g. "Rename Deploy notes").
pub fn control_labeled(
  label: String,
  title: String,
  aria_label: String,
  msg: a,
) -> Element(a) {
  html.button(
    [
      attr.class("ctl"),
      attr.type_("button"),
      attr.title(title),
      attr.aria("label", aria_label),
      event.on_click(msg),
    ],
    [html.text(label)],
  )
}

/// One destructive compact row-control button styled with `.ctl.danger`.
pub fn danger_control(label: String, title: String, msg: a) -> Element(a) {
  html.button(
    [
      attr.class("ctl danger"),
      attr.type_("button"),
      attr.title(title),
      event.on_click(msg),
    ],
    [html.text(label)],
  )
}

/// Destructive compact row-control button with an explicit accessible name.
pub fn danger_control_labeled(
  label: String,
  title: String,
  aria_label: String,
  msg: a,
) -> Element(a) {
  html.button(
    [
      attr.class("ctl danger"),
      attr.type_("button"),
      attr.title(title),
      attr.aria("label", aria_label),
      event.on_click(msg),
    ],
    [html.text(label)],
  )
}

// ---------------------------------------------------------------------------
// Effects (provider registry glue; §11 semantics via the registry — the
// UI never sees key material, only blank-or-present)
// ---------------------------------------------------------------------------

/// Create a provider from the add-form's fields. A blank key is a
/// KEYLESS provider (local endpoints); the plaintext exists only inside
/// the registry call.
fn create_provider_effect(
  providers: Subject(provider_registry.Msg),
  name: String,
  base_url: String,
  api_key: String,
) -> Effect(Msg) {
  let params =
    provider.ProviderParams(
      name: name,
      base_url: base_url,
      api_key: blank_as_none(api_key),
    )
  effect.from(fn(dispatch) {
    case rescue.rescue(fn() { provider_registry.create(providers, params) }) {
      Ok(Ok(created)) -> dispatch(Created(created))
      Ok(Error(error)) ->
        dispatch(MutateFailed(
          provider_registry.describe(error),
          provider_error_field(error),
        ))
      Error(_) -> dispatch(MutateFailed("request failed — please retry", None))
    }
  })
}

/// Submit the edit form as a PATCH: blank fields keep the stored values,
/// and a blank key keeps the stored envelope (there is deliberately no
/// "remove the key" path — §11). All-blank no-ops are short-circuited
/// in `update` before this effect runs.
fn update_provider_effect(
  providers: Subject(provider_registry.Msg),
  id: String,
  patch: provider.ProviderUpdate,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    case
      rescue.rescue(fn() { provider_registry.update(providers, id, patch) })
    {
      Ok(Ok(updated)) -> dispatch(ProviderEdited(id, updated.name))
      Ok(Error(error)) ->
        dispatch(MutateFailed(
          provider_registry.describe(error),
          provider_error_field(error),
        ))
      Error(_) -> dispatch(MutateFailed("request failed — please retry", None))
    }
  })
}

/// Flip the reversible off-switch from a row control; the parent's
/// reload carries the new flag (and re-aims the picker if the disabled
/// row was its target).
fn set_provider_enabled_effect(
  providers: Subject(provider_registry.Msg),
  id: String,
  enabled: Bool,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    case
      rescue.rescue(fn() {
        provider_registry.set_enabled(providers, id, enabled)
      })
    {
      Ok(Ok(updated)) -> dispatch(Mutated(updated.name))
      Ok(Error(error)) ->
        dispatch(MutateFailed(provider_registry.describe(error), None))
      Error(_) -> dispatch(MutateFailed("request failed — please retry", None))
    }
  })
}

/// Hard delete (two-step confirmed): the registry's 409 guard surfaces
/// as a Settings alert banner when threads still pin the provider.
fn delete_provider_effect(
  providers: Subject(provider_registry.Msg),
  id: String,
  name: String,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    case rescue.rescue(fn() { provider_registry.delete(providers, id) }) {
      Ok(Ok(_)) -> dispatch(Mutated(name))
      Ok(Error(error)) ->
        dispatch(MutateFailed(provider_registry.describe(error), None))
      Error(_) -> dispatch(MutateFailed("request failed — please retry", None))
    }
  })
}

/// The provider delete confirm's reference ask (`F5`): off the runtime
/// loop (`models_effect`'s rule — a blocking actor call must never run
/// on the component's message loop), same CRUD budget as the mutations.
fn provider_refs_effect(
  providers: Subject(provider_registry.Msg),
  id: String,
  gen: Int,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      case rescue.rescue(fn() { provider_registry.references(providers, id) }) {
        Ok(Ok(#(threads, bots))) ->
          dispatch(ProviderRefsLoaded(id, gen, threads, bots))
        Ok(Error(_)) -> dispatch(ProviderRefsFailed(id, gen))
        Error(_) -> dispatch(ProviderRefsFailed(id, gen))
      }
    })
    Nil
  })
}

fn provider_error_field(
  error: provider_registry.RegistryError,
) -> Option(ProviderField) {
  case error {
    provider_registry.InvalidName | provider_registry.DuplicateName ->
      Some(ProviderNameField)
    provider_registry.InvalidBaseUrl -> Some(ProviderBaseUrlField)
    provider_registry.KeyOperationFailed -> Some(ProviderApiKeyField)
    _ -> None
  }
}

/// The Test control's fetch: the registry's live model list. Lustre
/// performs `effect.from` tasks inline in the component runtime's
/// message loop, and `list_models` is a blocking actor call that waits
/// out its timeout when the endpoint hangs (the registry replies from
/// an unlinked fetch process) — so the call must NOT run on the
/// runtime: spawn it unlinked and dispatch the reply back (the same
/// off-loop shape the registry itself uses for the fetch). The timeout
/// is the shared live-model budget, same rule as the create-panel
/// aliases path and the create preflight.
fn models_effect(
  providers: Subject(provider_registry.Msg),
  id: String,
  models_timeout_ms: Int,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      case provider_registry.list_models(providers, id, models_timeout_ms) {
        Ok(aliases) -> dispatch(ModelsLoaded(id, aliases))
        Error(error) ->
          dispatch(TestFailed(id, provider_registry.describe(error)))
      }
    })
    Nil
  })
}

/// The add-bot dialog's open/close body, extracted behind the `F1`
/// discard guard: opening scopes the model combobox to the select's
/// default (the first provider) and fetches its live list unless a
/// usable copy is already cached; closing clears the slot and rotates
/// the generation key so Cancel guarantees clean DOM reset (`F2`).
fn bot_add_toggle(
  state: State,
  provider: Option(String),
  providers: Subject(provider_registry.Msg),
  bots: Subject(bot_registry.Msg),
  models_timeout_ms: Int,
) -> #(State, Effect(Msg), List(Signal)) {
  let opening = !state.bots_open
  let #(state, fetch) =
    scope_bot_form(
      State(..stand_down_forms(state), bots_open: opening),
      case opening {
        True -> provider
        False -> None
      },
      providers,
      models_timeout_ms,
    )
  // The tool picker (issue #121): a fresh form starts with the
  // switch OFF (default set), and the catalog fetches on the first
  // open (cached per connection).
  let #(state, tools_fetch) = case opening {
    True ->
      ensure_tool_catalog(
        State(
          ..state,
          bot_tools_picked: [],
          bot_tools_custom: False,
          bot_mcp_picked: [],
          bot_skill_mode: bot.SkillsSelected,
          bot_skills_picked: [],
        ),
        bots,
      )
    False -> #(state, effect.none())
  }
  let signals = case opening {
    True -> [ProvidersChanged, BotsChanged, McpChanged, SkillsChanged]
    False -> []
  }
  #(state, effect.batch([fetch, tools_fetch]), signals)
}

/// The edit dialog's open/close body, extracted behind the `F1`
/// discard guard: opening scopes the model combobox to the bot's own
/// provider (the select's preselected value), seeds the picker from the
/// bot's stored toolset — switch ON for any explicit set (a chat-only
/// bot unfolds to an empty grid), OFF for the default — and fetches the
/// catalog unless cached; closing clears the slot and rotates
/// `edit_bot_gen` so Cancel guarantees clean DOM reset (`F2`).
fn bot_edit_toggle(
  state: State,
  id: String,
  provider_id: String,
  tools: Option(List(String)),
  mcp_servers: List(String),
  skill_mode: bot.SkillMode,
  skill_ids: List(String),
  providers: Subject(provider_registry.Msg),
  bots: Subject(bot_registry.Msg),
  models_timeout_ms: Int,
) -> #(State, Effect(Msg), List(Signal)) {
  let opening = state.bot_edit != Some(id)
  let #(state, fetch) =
    scope_bot_form(
      State(
        ..stand_down_forms(state),
        bot_edit: toggle_open(state.bot_edit, id),
        bot_edit_sync_pending: opening,
      ),
      case opening {
        True -> Some(provider_id)
        False -> None
      },
      providers,
      models_timeout_ms,
    )
  let #(state, tools_fetch) = case opening {
    True ->
      ensure_tool_catalog(
        State(
          ..state,
          bot_tools_picked: option.unwrap(tools, []),
          bot_tools_custom: option.is_some(tools),
          bot_mcp_picked: mcp_servers,
          bot_skill_mode: skill_mode,
          bot_skills_picked: skill_ids,
        ),
        bots,
      )
    False -> #(state, effect.none())
  }
  let signals = case opening {
    True -> [ProvidersChanged, BotsChanged, McpChanged, SkillsChanged]
    False -> []
  }
  #(state, effect.batch([fetch, tools_fetch]), signals)
}

/// Scope the OPEN bot form's model combobox to `provider`: remember
/// the slot, and fetch the provider's live model list only when this
/// connection has no usable copy cached — a settled list is reused
/// without a second network call, an in-flight fetch is left alone,
/// and a failed one retries on the next selection (the static failure
/// note stands until then). The add form and the single inline editor
/// are mutually exclusive, so one slot serves whichever form is open.
fn scope_bot_form(
  state: State,
  provider: Option(String),
  providers: Subject(provider_registry.Msg),
  models_timeout_ms: Int,
) -> #(State, Effect(Msg)) {
  case provider {
    None -> #(State(..state, bot_alias_provider: None), effect.none())
    Some(id) ->
      case dict.get(state.bot_aliases, id) {
        Ok(AliasOk(_)) | Ok(AliasLoading) -> #(
          State(..state, bot_alias_provider: Some(id)),
          effect.none(),
        )
        _ -> #(
          State(
            ..state,
            bot_alias_provider: Some(id),
            bot_aliases: dict.insert(state.bot_aliases, id, AliasLoading),
          ),
          bot_aliases_effect(providers, id, models_timeout_ms),
        )
      }
  }
}

/// Fetch a provider's live model list for the bot forms' combobox. Off
/// the runtime loop (`models_effect` states the rule — a blocking
/// actor call must never run on the component's message loop), same
/// shared live-model budget.
fn bot_aliases_effect(
  providers: Subject(provider_registry.Msg),
  id: String,
  models_timeout_ms: Int,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      case
        provider_registry.list_model_infos(providers, id, models_timeout_ms)
      {
        Ok(models) -> dispatch(BotAliasesLoaded(id, models))
        Error(error) ->
          dispatch(BotAliasesFailed(id, provider_registry.describe(error)))
      }
    })
    Nil
  })
}

/// The picker catalog's ask budget (issue #121). The registry-side
/// closure blocks once for the whole concurrent per-server collection
/// (~freeze_ask_ms + slack, regardless of server count), so this fixed
/// budget is generous with room for the registry's own queueing.
const catalog_ask_ms = 15_000

/// Fetch the pinnable tool catalog unless the slot already holds a
/// usable state (the alias-cache rule): Idle fetches, Loading waits,
/// Ok is cached for the connection, Failed retries on the next form
/// open.
fn ensure_tool_catalog(
  state: State,
  bots: Subject(bot_registry.Msg),
) -> #(State, Effect(Msg)) {
  case state.bot_tools {
    ToolCatalogOk(_) | ToolCatalogLoading -> #(state, effect.none())
    _ -> #(
      State(..state, bot_tools: ToolCatalogLoading),
      bot_tools_effect(bots),
    )
  }
}

/// Fetch the pinnable tool catalog off the runtime loop (the
/// `models_effect` rule — a blocking actor call must never run on the
/// component's message loop).
fn bot_tools_effect(bots: Subject(bot_registry.Msg)) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      // The ask panics (gleam_erlang call semantics) if the registry
      // never answers within the budget — a wedged catalog worker or a
      // dead registry. Rescue turns that into the degraded field
      // instead of a stuck "loading tool list…".
      case
        rescue.rescue(fn() { bot_registry.tool_catalog(bots, catalog_ask_ms) })
      {
        Ok(catalog) -> dispatch(BotToolsLoaded(catalog))
        Error(_) -> dispatch(BotToolsFetchFailed)
      }
    })
    Nil
  })
}

// ---------------------------------------------------------------------------
// Bot effects (bots plan P1; §bot semantics via the bot registry — no
// key material anywhere, so nothing to mask)
// ---------------------------------------------------------------------------

/// Create a bot from the add-form's fields. A blank system prompt is
/// the global default (resolved when a thread is created from the bot);
/// `provider_id` arrives from a select built over the parent's provider
/// list, so it is valid by construction — the FK is the backstop. The
/// toolset arrives pre-parsed from the form's picker/degrade channel
/// (`form_toolset`).
fn create_bot_effect(
  bots: Subject(bot_registry.Msg),
  name: String,
  description: String,
  provider_id: String,
  model: String,
  system_prompt: String,
  tools: Option(List(String)),
  mcp_servers: List(String),
  context_window: Option(Int),
  workspace_mode: bot.WorkspaceMode,
  workspace_net: bot.WorkspaceNet,
  workspace_domains: List(String),
  skill_mode: bot.SkillMode,
  skill_ids: List(String),
) -> Effect(Msg) {
  let params =
    bot.BotParams(
      name: name,
      description: description,
      provider_id: provider_id,
      model: model,
      system_prompt: case string.trim(system_prompt) {
        "" -> None
        prompt -> Some(prompt)
      },
      tools: tools,
      mcp_servers: mcp_servers,
      context_window: context_window,
      workspace_mode: workspace_mode,
      workspace_net: workspace_net,
      workspace_domains: workspace_domains,
      skill_mode: skill_mode,
      skill_ids: skill_ids,
    )
  effect.from(fn(dispatch) {
    case rescue.rescue(fn() { bot_registry.create_bot(bots, params) }) {
      Ok(Ok(created)) -> dispatch(BotCreated(created))
      Ok(Error(error)) ->
        dispatch(BotMutateFailed(
          bot_registry.describe(error),
          bot_error_field(error),
        ))
      Error(_) ->
        dispatch(BotMutateFailed("request failed — please retry", None))
    }
  })
}

/// Submit the edit form as a PATCH. The identity fields (name, model,
/// provider) keep their stored value when blank; the free-text fields
/// (description, system prompt) always replace — blank CLEARS (back to
/// "" and back to the default prompt), the two field classes in
/// `bot.BotUpdate`.
fn update_bot_effect(
  bots: Subject(bot_registry.Msg),
  id: String,
  name: String,
  description: String,
  provider_id: String,
  model: String,
  system_prompt: String,
  tools: Option(List(String)),
  mcp_servers: List(String),
  context_window: Option(Int),
  workspace_mode: bot.WorkspaceMode,
  workspace_net: bot.WorkspaceNet,
  workspace_domains: List(String),
  skill_mode: bot.SkillMode,
  skill_ids: List(String),
) -> Effect(Msg) {
  let patch =
    bot.BotUpdate(
      name: keep_blank(name),
      description: Some(description),
      provider_id: keep_blank(provider_id),
      model: keep_blank(model),
      system_prompt: Some(system_prompt),
      // The toolset always replaces (picker ticks or the degraded
      // field, pre-parsed) — an untouched form resubmits the stored
      // list verbatim, because the picker seeds its ticks from the
      // stored set on open (bots plan P2, issue #121).
      tools: Some(tools),
      mcp_servers: Some(mcp_servers),
      // The gate has no form field (bots plan P3a): the row's toggle
      // patches it on its own.
      allow_inbound: None,
      // Context window always replaces from the form field (blank = clear
      // back to server default, integer = set).
      context_window: Some(context_window),
      workspace_mode: Some(workspace_mode),
      workspace_net: Some(workspace_net),
      workspace_domains: Some(workspace_domains),
      skill_mode: Some(skill_mode),
      skill_ids: Some(skill_ids),
    )
  effect.from(fn(dispatch) {
    case rescue.rescue(fn() { bot_registry.update_bot(bots, id, patch) }) {
      Ok(Ok(updated)) -> dispatch(BotEdited(id, updated.name))
      Ok(Error(error)) ->
        dispatch(BotMutateFailed(
          bot_registry.describe(error),
          bot_error_field(error),
        ))
      Error(_) ->
        dispatch(BotMutateFailed("request failed — please retry", None))
    }
  })
}

/// Flip the inbound gate (bots plan P3a): a one-field PATCH — the
/// registry merges it onto the stored row and writes through, and the
/// reply reloads the list like every other bot mutation.
fn set_bot_inbound_effect(
  bots: Subject(bot_registry.Msg),
  id: String,
  allow: Bool,
) -> Effect(Msg) {
  let patch =
    bot.BotUpdate(
      name: None,
      description: None,
      provider_id: None,
      model: None,
      system_prompt: None,
      tools: None,
      mcp_servers: None,
      allow_inbound: Some(allow),
      context_window: None,
      workspace_mode: None,
      workspace_net: None,
      workspace_domains: None,
      skill_mode: None,
      skill_ids: None,
    )
  effect.from(fn(dispatch) {
    case rescue.rescue(fn() { bot_registry.update_bot(bots, id, patch) }) {
      Ok(Ok(updated)) -> dispatch(BotMutated(updated.name))
      Ok(Error(error)) ->
        dispatch(BotMutateFailed(bot_registry.describe(error), None))
      Error(_) ->
        dispatch(BotMutateFailed("request failed — please retry", None))
    }
  })
}

/// Local refusal for a blank REQUIRED field on provider edit (the
/// re-critique Q1 decision): the dialog stays open with the field's
/// fixed error — the same contract as Add — instead of silently
/// keeping the stored value. The password key field never lands here:
/// blank legitimately keeps the stored key (write-only field, §12).
fn refuse_edit_field(state: State, field: ProviderField) -> State {
  let reason = case field {
    ProviderNameField -> provider.describe(provider.InvalidName)
    ProviderBaseUrlField -> provider.describe(provider.InvalidBaseUrl)
    ProviderApiKeyField -> ""
  }
  State(..state, last_error: Some(reason), provider_invalid_field: Some(field))
}

/// Same refusal for the bot edit dialog (Q1): blank Name or Model is
/// refused with the registry's fixed humanized text instead of a
/// silent keep-stored PATCH.
fn refuse_bot_edit_field(state: State, field: BotField) -> State {
  let reason = case field {
    BotNameField -> bot.describe(bot.InvalidName)
    BotModelField -> bot.describe(bot.InvalidModel)
    _ -> ""
  }
  State(
    ..state,
    bot_last_error: Some(reason),
    bot_invalid_field: Some(field),
    bot_dialog_tab: bot_field_tab(field),
  )
}

fn bot_error_field(error: bot_registry.RegistryError) -> Option(BotField) {
  case error {
    bot_registry.InvalidName
    | bot_registry.ReservedName
    | bot_registry.DuplicateName -> Some(BotNameField)
    bot_registry.InvalidModel -> Some(BotModelField)
    bot_registry.InvalidTools(_) | bot_registry.InvalidMcpServers(_) ->
      Some(BotToolsField)
    bot_registry.InvalidContextWindow -> Some(BotContextWindowField)
    bot_registry.InvalidWorkspaceDomains(_) -> Some(BotWorkspaceDomainsField)
    bot_registry.InvalidSkills(_) -> Some(BotSkillsField)
    bot_registry.Unknown
    | bot_registry.ReferencedBySchedules(_)
    | bot_registry.StoreFailed(_) -> None
  }
}

fn bot_workspace_summary(b: Bot) -> Element(Msg) {
  let mode_part = case b.workspace_mode {
    bot.WorkspaceThread -> []
    bot.WorkspaceBot -> ["workspace: shared per bot"]
  }
  // Wave 5 (F14): the host-network state is the one warning here — it
  // rides an Ochre badge instead of dissolving into the meta text.
  let net_part = case b.workspace_net {
    bot.NetNone -> []
    bot.NetHost -> []
    bot.NetProxy ->
      case b.workspace_domains {
        [] -> ["network: proxy (public internet)"]
        domains -> ["network: proxy (" <> string.join(domains, ", ") <> ")"]
      }
  }
  let host = b.workspace_net == bot.NetHost
  case string.join(list.append(mode_part, net_part), " · "), host {
    "", False -> element.none()
    text, False ->
      html.span([attr.class("provider-sub override")], [html.text(text)])
    // The badge always rides INSIDE the meta span: as a direct child of
    // the column-flex .provider-main it would pick up .badge's
    // align-self: center and float mid-card instead of leading the line.
    "", True -> html.span([attr.class("provider-sub override")], [host_badge()])
    text, True ->
      html.span([attr.class("provider-sub override")], [
        html.text(text <> " · "),
        host_badge(),
      ])
  }
}

fn host_badge() -> Element(Msg) {
  html.span(
    [
      attr.class("badge warn"),
      attr.title(
        "This bot's workspace commands run with unrestricted host network "
        <> "access",
      ),
    ],
    [html.text("network: host")],
  )
}

fn bot_workspace_fields(
  prefix: String,
  label_subject: String,
  mode: bot.WorkspaceMode,
  net: bot.WorkspaceNet,
  domains: List(String),
  mode_err: Option(String),
  net_err: Option(String),
  domains_err: Option(String),
) -> Element(Msg) {
  let show_domains = net == bot.NetProxy || option.is_some(domains_err)
  // Per-field error ids (Wave 4, F13): the selects/textarea link their
  // invalid state to the matching field_error slot via aria-describedby.
  let mode_err_id = prefix <> "-mode-err"
  let net_err_id = prefix <> "-net-err"
  let domains_err_id = prefix <> "-domains-err"
  html.fieldset([attr.class("workspace-fieldset")], [
    html.legend([], [html.text("Workspace")]),
    html.div([attr.class("workspace-field")], [
      html.label([attr.for(prefix <> "-mode")], [html.text("Workspace mode")]),
      html.select(
        [
          attr.id(prefix <> "-mode"),
          attr.name("workspace_mode"),
          attr.aria("label", "Workspace mode for " <> label_subject),
          bot_workspace_mode_change(),
          ..invalid_field_attrs(option.is_some(mode_err), mode_err_id)
        ],
        [
          html.option(
            [attr.value("thread"), attr.selected(mode == bot.WorkspaceThread)],
            "Per thread (isolated, deleted with thread)",
          ),
          html.option(
            [attr.value("bot"), attr.selected(mode == bot.WorkspaceBot)],
            "Shared across bot's threads (persistent)",
          ),
        ],
      ),
      field_error(mode_err_id, mode_err),
    ]),
    html.div([attr.class("workspace-field")], [
      html.label([attr.for(prefix <> "-net")], [html.text("Workspace network")]),
      html.select(
        [
          attr.id(prefix <> "-net"),
          attr.name("workspace_net"),
          attr.aria("label", "Workspace network for " <> label_subject),
          bot_workspace_net_change(),
          ..invalid_field_attrs(option.is_some(net_err), net_err_id)
        ],
        [
          html.option(
            [attr.value("none"), attr.selected(net == bot.NetNone)],
            "Offline (no outbound network)",
          ),
          html.option(
            [attr.value("proxy"), attr.selected(net == bot.NetProxy)],
            "Proxy (HTTP/HTTPS only, blocks private networks)",
          ),
          html.option(
            [attr.value("host"), attr.selected(net == bot.NetHost)],
            "Host (unrestricted outbound network)",
          ),
        ],
      ),
      field_error(net_err_id, net_err),
    ]),
    // Kept mounted under `hidden` when non-Proxy so FormData always carries
    // `workspace_domains` and switching Proxy -> Offline -> Proxy keeps text.
    html.div(
      [
        attr.class("workspace-field workspace-domains-wrap"),
        attr.hidden(!show_domains),
      ],
      [
        html.label([attr.for(prefix <> "-domains")], [
          html.text("Allowed domains (proxy mode, optional)"),
        ]),
        html.textarea(
          [
            attr.id(prefix <> "-domains"),
            attr.name("workspace_domains"),
            attr.rows(3),
            attr.placeholder(
              "One domain per line, e.g. api.github.com or *.pypi.org (blank = public internet)",
            ),
            attr.aria("label", "Allowed domains for " <> label_subject),
            touched_input(),
            ..invalid_field_attrs(option.is_some(domains_err), domains_err_id)
          ],
          string.join(domains, "\n"),
        ),
        field_error(domains_err_id, domains_err),
      ],
    ),
    case net == bot.NetHost {
      True ->
        html.div([attr.class("workspace-host-warn"), attr.role("note")], [
          html.strong([], [html.text("Unrestricted host network: ")]),
          html.text(
            "bash commands inside this bot's workspace can reach LAN and "
            <> "internet hosts directly.",
          ),
        ])
      False -> element.none()
    },
  ])
}

/// Parse the bot form's optional `context_window`, `workspace_mode`,
/// `workspace_net`, and `workspace_domains` fields.
fn parse_bot_workspace_fields(
  context_window_raw: String,
  workspace_mode_raw: String,
  workspace_net_raw: String,
  workspace_domains_raw: String,
) -> Result(
  #(Option(Int), bot.WorkspaceMode, bot.WorkspaceNet, List(String)),
  #(String, BotField),
) {
  use context_window <- result.try(
    parse_context_window_field(context_window_raw)
    |> result.map_error(fn(reason) { #(reason, BotContextWindowField) }),
  )
  use workspace_mode <- result.try(case string.trim(workspace_mode_raw) {
    "" -> Ok(bot.WorkspaceThread)
    raw ->
      bot.workspace_mode_from_string(raw)
      |> result.replace_error(#(
        "workspace mode must be 'thread' or 'bot'",
        BotWorkspaceModeField,
      ))
  })
  use workspace_net <- result.try(case string.trim(workspace_net_raw) {
    "" -> Ok(bot.NetNone)
    raw ->
      bot.workspace_net_from_string(raw)
      |> result.replace_error(#(
        "workspace network must be 'none', 'proxy', or 'host'",
        BotWorkspaceNetField,
      ))
  })
  let domains = parse_workspace_domains_field(workspace_domains_raw)
  Ok(#(context_window, workspace_mode, workspace_net, domains))
}

/// Split the bot form's `workspace_domains` textarea on newlines and commas,
/// dropping blank lines so an empty textarea saves `[]` (public internet).
/// Individual entries are validated by `bot_registry`.
pub fn parse_workspace_domains_field(raw: String) -> List(String) {
  raw
  |> string.replace(",", "\n")
  |> string.split("\n")
  |> list.map(string.trim)
  |> list.filter(fn(entry) { entry != "" })
}

/// Parse the bot form's optional `context_window` numeric field: blank
/// clears/unsets (`Ok(None)`), an integer passes through (`Ok(Some(n))`,
/// where the registry enforces `>= bot.min_context_window`), and anything
/// else fails with a clear message before calling the registry.
pub fn parse_context_window_field(raw: String) -> Result(Option(Int), String) {
  case string.trim(raw) {
    "" -> Ok(None)
    trimmed ->
      case int.parse(trimmed) {
        Ok(n) -> Ok(Some(n))
        Error(_) -> Error("context window must be a whole number of tokens")
      }
  }
}

/// Format an integer with thousands commas (e.g. `131072` → `"131,072"`).
/// Shared with `nexus/ui` for usage tooltips.
pub fn format_int_commas(n: Int) -> String {
  case n < 0 {
    True -> "-" <> format_positive_commas(-n)
    False -> format_positive_commas(n)
  }
}

fn format_positive_commas(n: Int) -> String {
  let digits = int.to_string(n)
  digits
  |> string.to_graphemes
  |> list.reverse
  |> list.sized_chunk(3)
  |> list.map(fn(chunk) { chunk |> list.reverse |> string.concat })
  |> list.reverse
  |> string.join(",")
}

/// The degraded free-text field → an explicit name list (trimmed,
/// blanks dropped); blank is `None`, which `form_toolset` lifts to
/// chat-only in the switch-ON mode this field only renders in. The
/// DEFAULT state is unreachable here by construction — the switch is
/// OFF and the whole field is folded away.
fn parse_tools_field(text: String) -> Option(List(String)) {
  case
    text
    |> string.split(",")
    |> list.map(string.trim)
    |> list.filter(fn(name) { name != "" })
  {
    [] -> None
    names -> Some(names)
  }
}

/// The submitted form's toolset — the Custom switch is the channel
/// (issue #121, toggle edition). OFF: the DEFAULT set (`None`), the
/// folded picker ignored entirely. ON: the ticks are the toolset, and
/// an EMPTY selection is chat-only (`Some([])`) — the switch is what
/// disambiguates empty from default, which is why the old chat-only
/// checkbox retired. The degraded free-text field (only rendered ON)
/// parses the same rule: blank text = chat-only.
fn form_toolset(state: State, tools_text: String) -> Option(List(String)) {
  case state.bot_tools_custom {
    False -> None
    True ->
      case state.bot_tools {
        ToolCatalogFailed ->
          case parse_tools_field(tools_text) {
            None -> Some([])
            some -> some
          }
        _ -> picked_to_toolset(state.bot_tools_picked, state.bot_tools)
      }
  }
}

/// The picker's ticks → the toolset: empty = chat-only (the Custom
/// switch is ON — see `form_toolset`), else the ticks in catalog
/// order.
fn picked_to_toolset(
  picked: List(String),
  catalog: ToolCatalogState,
) -> Option(List(String)) {
  case picked {
    [] -> Some([])
    names -> Some(order_toolset(names, catalog))
  }
}

/// The saved toolset's order — the envelope order of the resolved
/// schemas — follows the picker's catalog order (sorted display
/// order), with any stored-but-unknown name a user kept ticked
/// appended after. Keeping one refuses loudly at save (the registry's
/// catalog check), never silently narrowed; dropping it is the user's
/// untick.
fn order_toolset(
  picked: List(String),
  catalog: ToolCatalogState,
) -> List(String) {
  let known = case catalog {
    ToolCatalogOk(bot_registry.ToolCatalog(tools)) ->
      list.map(tools, fn(t) { t.name })
    _ -> []
  }
  list.append(
    list.filter(known, fn(name) { list.contains(picked, name) }),
    list.filter(picked, fn(name) { !list.contains(known, name) }),
  )
}

/// Hard delete (two-step confirmed): no guard — a bot's threads keep
/// their frozen columns (bot_id SET NULL).
fn delete_bot_effect(
  bots: Subject(bot_registry.Msg),
  id: String,
  name: String,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    case rescue.rescue(fn() { bot_registry.delete_bot(bots, id) }) {
      // The id rides the reply: the parent scrubs the thread registry's
      // provenance mirror for exactly this bot (BotRemoved).
      Ok(Ok(_)) -> dispatch(BotDeletedOk(id, name))
      Ok(Error(error)) ->
        dispatch(BotMutateFailed(bot_registry.describe(error), None))
      Error(_) ->
        dispatch(BotMutateFailed("request failed — please retry", None))
    }
  })
}

/// Duplicate one bot's config (the registry mints the id and the
/// `"<name> copy"` name); the clone row rides the success reply for
/// the status notice.
fn duplicate_bot_effect(
  bots: Subject(bot_registry.Msg),
  id: String,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    case rescue.rescue(fn() { bot_registry.clone_bot(bots, id) }) {
      Ok(Ok(created)) -> dispatch(BotDuplicated(created))
      Ok(Error(error)) ->
        dispatch(BotMutateFailed(bot_registry.describe(error), None))
      Error(_) ->
        dispatch(BotMutateFailed("request failed — please retry", None))
    }
  })
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// Attribute list marking a form control invalid (`aria-invalid="true"`).
/// Omitted when valid — Pico styles `aria-invalid="false"` as a green
/// checkmark, so only invalid fields carry the attribute.
/// The invalid-state pair with its error link (Wave 4, F13):
/// `aria-invalid` plus `aria-describedby` pointing at the field's
/// `field_error` slot id. The link rides ONLY the invalid state — when
/// valid, the error slot renders `element.none()` (no element carries
/// that id), so a permanent reference would dangle.
fn invalid_field_attrs(
  invalid: Bool,
  err_id: String,
) -> List(attr.Attribute(Msg)) {
  case invalid {
    True -> [
      attr.aria("invalid", "true"),
      attr.aria("describedby", err_id),
    ]
    False -> []
  }
}

/// Is the open bot form's model field a live combobox (`F3`)? Only over
/// a settled, non-empty alias list — or while a fetch that may still
/// land is running. A failed or empty scope drops the dropdown
/// affordance: the chevron and combobox ARIA would advertise a popup
/// that can never open, and `aria-controls` would point at a list that
/// does not render.
fn model_combo_live(state: State) -> Bool {
  case state.bot_alias_provider {
    None -> False
    Some(id) ->
      case dict.get(state.bot_aliases, id) {
        Ok(AliasOk(models)) -> models != []
        Ok(AliasLoading) -> True
        _ -> False
      }
  }
}

/// ARIA combobox attributes (Wave 4, F13) for the bot forms' model
/// fields: the popup is announced (`aria-expanded` starts collapsed;
/// `combobox_js` flips it in step with the `.open` class), owned via
/// `aria-controls`, and list-typed. `aria-expanded="false"` is CONSTANT
/// across renders — the same trick as the list's `aria-hidden`: the
/// client flips it, and a server re-render (no diff on an unchanged
/// attribute) never clobbers the client-managed value.
fn combobox_field_attrs(
  list_id: String,
  invalid: Bool,
  err_id: String,
) -> List(attr.Attribute(Msg)) {
  list.append(
    [
      attr.role("combobox"),
      attr.attribute("aria-autocomplete", "list"),
      attr.attribute("aria-expanded", "false"),
      attr.attribute("aria-controls", list_id),
      // Wave 5 (F28): the model is a required field in both bot forms —
      // the attribute is on the shared builder so both comboboxes carry
      // it identically.
      attr.aria("required", "true"),
    ],
    invalid_field_attrs(invalid, err_id),
  )
}

/// Fixed-slot inline field error. Always returns a VDOM node (or
/// `element.none()`, a `Text("")` node) so sibling uncontrolled inputs
/// never shift positions during VDOM diffing. The `err_id` exists only
/// while the error renders — `invalid_field_attrs` links inputs to it
/// over the same condition, so the reference never dangles.
fn field_error(err_id: String, reason: Option(String)) -> Element(Msg) {
  case reason {
    Some(text) ->
      html.small(
        [
          attr.id(err_id),
          attr.class("settings-error field-error"),
          attr.role("alert"),
        ],
        [html.text(text)],
      )
    None -> element.none()
  }
}

/// Fixed-slot form-level error for failures that do not map to a single
/// field (e.g. a store error while a form is open).
fn form_error(prefix: String, reason: Option(String)) -> Element(Msg) {
  form_error_with_id(None, prefix, reason)
}

fn form_error_with_id(
  id: Option(String),
  prefix: String,
  reason: Option(String),
) -> Element(Msg) {
  case reason {
    Some(text) ->
      html.p(
        case id {
          Some(err_id) -> [
            attr.id(err_id),
            attr.class("form-error"),
            attr.role("alert"),
          ]
          None -> [attr.class("form-error"), attr.role("alert")]
        },
        [html.text(prefix <> text)],
      )
    None -> element.none()
  }
}

fn active_field_error(
  is_open: Bool,
  last_error: Option(String),
  invalid_field: Option(a),
  field: a,
) -> Option(String) {
  case is_open, last_error, invalid_field {
    True, Some(reason), Some(f) if f == field -> Some(reason)
    _, _, _ -> None
  }
}

fn active_form_error(
  is_open: Bool,
  last_error: Option(String),
  invalid_field: Option(a),
) -> Option(String) {
  case is_open, last_error, invalid_field {
    True, Some(reason), None -> Some(reason)
    _, _, _ -> None
  }
}

/// Toggle a per-row editor open-state: clicking the same row closes
/// it. Shared with the parent's thread rows (ui.gleam imports this
/// module; the reverse would be circular).
pub fn toggle_open(current: Option(String), id: String) -> Option(String) {
  case current {
    Some(open) if open == id -> None
    _ -> Some(id)
  }
}

/// A present-but-blank field is the same as an absent one: keyless on
/// create, keep-on-patch.
fn blank_as_none(value: String) -> Option(String) {
  case string.trim(value) {
    "" -> None
    _ -> Some(value)
  }
}

/// PATCH "keep" semantics for text fields: blank keeps the stored value.
fn keep_blank(value: String) -> Option(String) {
  blank_as_none(value)
}

// ---------------------------------------------------------------------------
// Event decoders
// ---------------------------------------------------------------------------

/// The add-provider form submits with its three fields riding the form
/// data (the composer pattern). The key field is a password input — its
/// value crosses here once and exists in the clear only inside the
/// registry call.
fn provider_submitted() -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    case
      form_field(entries, "name"),
      form_field(entries, "base_url"),
      form_field(entries, "api_key")
    {
      Ok(name), Ok(base_url), api_key ->
        Submitted(name, base_url, result.unwrap(api_key, ""))
      _, _, _ -> Ignored
    }
  })
  |> server_component.include(["detail.formData"])
}

/// The edit form: blank fields keep the stored values (name, base URL,
/// and key alike — §11 PATCH semantics).
fn provider_edit_submitted(id: String) -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    case
      form_field(entries, "name"),
      form_field(entries, "base_url"),
      form_field(entries, "api_key")
    {
      Ok(name), Ok(base_url), api_key ->
        EditSubmitted(id, name, base_url, result.unwrap(api_key, ""))
      _, _, _ -> Ignored
    }
  })
  |> server_component.include(["detail.formData"])
}

/// One required form field; an optional field defaults to "".
fn form_field(
  entries: List(#(String, String)),
  name: String,
) -> Result(String, Nil) {
  case list.find(entries, fn(entry) { entry.0 == name }) {
    Ok(#(_, value)) -> Ok(value)
    Error(_) -> Error(Nil)
  }
}

/// The open bot form's suggestion list (bots section): the scoped
/// provider's live aliases as server-rendered options inside the
/// field's `.combo-wrap`. Hidden by default — `combobox_js` opens it on
/// focus, filters as you type, and fills the field on pick — so unlike
/// the browser's datalist popup it stays anchored to the field and only
/// covers following fields while open. Manual entry stays possible in
/// every state; the save rule stays non-empty-only, and thread create
/// does not validate aliases at all (a dead alias fails its first
/// turn).
fn bot_model_suggestions(
  state: State,
  open: Bool,
  list_id: String,
) -> Element(Msg) {
  case open {
    False -> element.none()
    True ->
      case state.bot_alias_provider {
        None -> element.none()
        Some(id) ->
          case dict.get(state.bot_aliases, id) {
            // Only a non-empty settled list renders the popup: a failed
            // or empty scope has nothing to open, so the field drops
            // the combobox affordance entirely (`F3` — the input's
            // attrs stay in sync via `model_combo_live`).
            Ok(AliasOk(models)) if models != [] ->
              html.div(
                [
                  attr.id(list_id),
                  attr.class("combo-list"),
                  // ARIA combobox pattern (Wave 4, F13): the popup is a
                  // `listbox` of `option`s owned by the role=combobox
                  // field (its `aria-controls`). Collapsed renders
                  // aria-hidden=true — `combobox_js` flips both the
                  // class and this attribute on open — so AT users hear
                  // the collapsed state from the field's aria-expanded,
                  // never a phantom list.
                  attr.role("listbox"),
                  attr.attribute("aria-hidden", "true"),
                  attr.aria("label", "Model suggestions"),
                ],
                list.map(models, fn(model) {
                  html.button(
                    [
                      attr.type_("button"),
                      attr.class("combo-opt"),
                      attr.role("option"),
                      attr.attribute("aria-selected", "false"),
                      attr.attribute("tabindex", "-1"),
                      attr.data("value", model.id),
                    ],
                    [html.text(model.id)],
                  )
                }),
              )
            _ -> element.none()
          }
      }
  }
}

/// Best-effort non-binding context-length helper text under the bot
/// form's `context_window` input: when the scoped provider's `/v1/models`
/// list reported a context length for the currently typed/picked model,
/// show `"Provider reports X tokens"` with a 1-click `"Use X"` button
/// (`F20`) when within valid bounds. Renders nothing when no hint is
/// available (never blocks save or thread creation).
fn bot_context_window_hint(
  state: State,
  open: Bool,
  model_draft: String,
) -> Element(Msg) {
  case open, state.bot_alias_provider, string.trim(model_draft) {
    True, Some(id), model_id if model_id != "" ->
      case dict.get(state.bot_aliases, id) {
        Ok(AliasOk(models)) ->
          case list.find(models, fn(m) { m.id == model_id }) {
            Ok(openai.ModelInfo(_, Some(length))) -> {
              let formatted = format_int_commas(length)
              let valid_range =
                length >= bot.min_context_window
                && length <= bot.max_context_window
              html.div([attr.class("context-window-hint-row")], [
                html.small([attr.class("muted context-window-hint")], [
                  html.text("Provider reports " <> formatted <> " tokens"),
                ]),
                case valid_range {
                  True ->
                    html.button(
                      [
                        attr.type_("button"),
                        attr.class("ctl context-window-use"),
                        attr.title("Fill context window with " <> formatted),
                        event.on_click(BotContextWindowApplied(length)),
                      ],
                      [html.text("Use " <> formatted)],
                    )
                  False -> element.none()
                },
              ])
            }
            _ -> element.none()
          }
        _ -> element.none()
      }
    _, _, _ -> element.none()
  }
}

/// The open bot form's model input change handler: tracks the form's model
/// draft so `bot_context_window_hint` updates live while typing or picking
/// from the combobox.
fn bot_model_changed() -> attr.Attribute(Msg) {
  let decoder =
    decode.at(["target", "value"], decode.string)
    |> decode.map(BotModelChanged)
  event.on("input", decoder)
  |> server_component.include(["target.value"])
}

/// Every text-like input in an open settings dialog reports the fact of
/// an edit (`F1`): the dirty flag is all the wire needs — values stay
/// uncontrolled and are read once at submit. `decode.success` ignores
/// the (empty) event payload, so nothing is included.
fn touched_input() -> attr.Attribute(Msg) {
  event.on("input", decode.success(DialogTouched))
}

/// The open bot form's model-combobox hint: names the source of the
/// suggestions once loaded, and offers manual entry while loading /
/// after a failure. The list itself renders inside the field's wrap
/// (see `bot_model_suggestions`).
fn bot_model_options(
  state: State,
  open: Bool,
  provider_name: Option(String),
) -> Element(Msg) {
  case open {
    False -> element.none()
    True ->
      case state.bot_alias_provider {
        None -> element.none()
        Some(id) ->
          case dict.get(state.bot_aliases, id) {
            Ok(AliasOk(models)) if models != [] ->
              html.small([attr.class("muted")], [
                html.text(
                  "Live suggestions: "
                  <> option.unwrap(provider_name, "the provider")
                  <> " model list — type to filter, pick one, or enter any model",
                ),
              ])
            Ok(AliasOk(_)) ->
              // Settled but empty: the provider reports no models. No
              // Retry — the list is not broken, it is empty (`F3`).
              html.small([attr.class("muted")], [
                html.text(
                  "The provider reports no models — type the model manually.",
                ),
              ])
            Ok(AliasLoading) ->
              html.small([attr.class("muted")], [
                html.text("Loading the model list…"),
              ])
            Ok(AliasFailed(reason)) ->
              // The failure surfaces here with its fixed reason and a
              // one-click Retry (`F3`) — the hint is where the user is
              // standing when the fetch was needed.
              html.div([attr.class("combo-hint-row")], [
                html.small([attr.class("muted")], [
                  html.text(
                    "Could not load the model list ("
                    <> reason
                    <> ") — type the model manually.",
                  ),
                ]),
                html.button(
                  [
                    attr.type_("button"),
                    attr.class("ctl combo-retry"),
                    attr.title("Fetch the model list again"),
                    attr.aria("label", "Retry fetching the model list"),
                    event.on_click(BotAliasesRetry),
                  ],
                  [html.text("Retry")],
                ),
              ])
            Error(_) -> element.none()
          }
      }
  }
}

fn provider_option_label(p: Provider) -> String {
  case p.enabled {
    True -> p.name
    False -> p.name <> " (disabled)"
  }
}

fn provider_is_disabled(
  provider_list: List(Provider),
  slot: Option(String),
) -> Bool {
  case slot {
    None -> False
    Some(id) ->
      case list.find(provider_list, fn(p) { p.id == id }) {
        Ok(p) -> !p.enabled
        Error(_) -> False
      }
  }
}

fn disabled_provider_warning(disabled: Bool) -> Element(Msg) {
  case disabled {
    False -> element.none()
    True ->
      html.small([attr.class("settings-warn-inline"), attr.role("note")], [
        html.text(
          "This provider is disabled — new threads using this bot cannot start until it is re-enabled.",
        ),
      ])
  }
}

/// The display name of the provider an open bot form's combobox is
/// scoped to, for the source hint under the field. `None` (no slot or
/// no match in the masked list) falls back to the generic wording at
/// the call site.
fn combobox_provider_name(
  provider_list: List(Provider),
  slot: Option(String),
) -> Option(String) {
  case slot {
    None -> None
    Some(id) ->
      case list.find(provider_list, fn(p) { p.id == id }) {
        Ok(p) -> Some(p.name)
        Error(_) -> None
      }
  }
}

/// The add-bot form's provider select: switching providers re-scopes
/// the model combobox's datalist (the picker-re-scope rule the old
/// create panel carried; the bot forms are its surviving surface).
fn bot_add_provider_change() -> attr.Attribute(Msg) {
  let decoder =
    decode.at(["target", "value"], decode.string)
    |> decode.map(BotAddProviderPicked)
  event.on("change", decoder)
  |> server_component.include(["target.value"])
}

/// The edit form's provider select (same rule, carrying the bot id so
/// the pick is unambiguous per row).
fn bot_edit_provider_change(id: String) -> attr.Attribute(Msg) {
  let decoder =
    decode.at(["target", "value"], decode.string)
    |> decode.map(BotEditProviderPicked(id, _))
  event.on("change", decoder)
  |> server_component.include(["target.value"])
}

fn bot_workspace_mode_change() -> attr.Attribute(Msg) {
  let decoder =
    decode.at(["target", "value"], decode.string)
    |> decode.map(fn(raw) {
      case bot.workspace_mode_from_string(raw) {
        Ok(mode) -> BotWorkspaceModePicked(mode)
        Error(_) -> Ignored
      }
    })
  event.on("change", decoder)
  |> server_component.include(["target.value"])
}

fn bot_workspace_net_change() -> attr.Attribute(Msg) {
  let decoder =
    decode.at(["target", "value"], decode.string)
    |> decode.map(fn(raw) {
      case bot.workspace_net_from_string(raw) {
        Ok(net) -> BotWorkspaceNetPicked(net)
        Error(_) -> Ignored
      }
    })
  event.on("change", decoder)
  |> server_component.include(["target.value"])
}

/// The add-bot form submits with its fields riding the form data (the
/// composer pattern). A select's chosen option rides form data the same
/// way an input's value does, so the provider picks up from `provider`.
/// The prompt is optional (blank = the global default).
fn bot_submitted() -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    case
      form_field(entries, "name"),
      form_field(entries, "description"),
      form_field(entries, "provider"),
      form_field(entries, "model"),
      form_field(entries, "system_prompt"),
      form_field(entries, "tools"),
      form_field(entries, "context_window"),
      form_field(entries, "workspace_mode"),
      form_field(entries, "workspace_net"),
      form_field(entries, "workspace_domains")
    {
      Ok(name),
        description,
        Ok(provider_id),
        Ok(model),
        prompt,
        tools,
        context_window,
        Ok(workspace_mode),
        Ok(workspace_net),
        Ok(workspace_domains)
      ->
        BotSubmitted(
          name,
          result.unwrap(description, ""),
          provider_id,
          model,
          result.unwrap(prompt, ""),
          result.unwrap(tools, ""),
          result.unwrap(context_window, ""),
          workspace_mode,
          workspace_net,
          workspace_domains,
        )
      _, _, _, _, _, _, _, _, _, _ -> Ignored
    }
  })
  |> server_component.include(["detail.formData"])
}

/// The edit form: blank name/model/provider keep the stored values; a
/// blank system prompt CLEARS back to the default (a real change).
/// Missing workspace policy inputs drop the submission (`Ignored`, matching
/// missing name/model) so a stale or partial form can never silently reset
/// a bot's workspace sharing or network tier.
fn bot_edit_submitted(id: String) -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    case
      form_field(entries, "name"),
      form_field(entries, "description"),
      form_field(entries, "provider"),
      form_field(entries, "model"),
      form_field(entries, "system_prompt"),
      form_field(entries, "tools"),
      form_field(entries, "context_window"),
      form_field(entries, "workspace_mode"),
      form_field(entries, "workspace_net"),
      form_field(entries, "workspace_domains")
    {
      Ok(name),
        description,
        provider_id,
        Ok(model),
        prompt,
        tools,
        context_window,
        Ok(workspace_mode),
        Ok(workspace_net),
        Ok(workspace_domains)
      ->
        BotEditSubmitted(
          id,
          name,
          result.unwrap(description, ""),
          result.unwrap(provider_id, ""),
          model,
          result.unwrap(prompt, ""),
          result.unwrap(tools, ""),
          result.unwrap(context_window, ""),
          workspace_mode,
          workspace_net,
          workspace_domains,
        )
      _, _, _, _, _, _, _, _, _, _ -> Ignored
    }
  })
  |> server_component.include(["detail.formData"])
}

/// One-line preview of a bot's prompt for the row's subtitle: collapse
/// whitespace runs (tabs and newlines too — the shared
/// `utility.collapse_whitespace`), then truncate with an ellipsis at
/// `limit` characters — the same shaping as `utility.shape_title`,
/// applied to presentation, not stored metadata.
fn truncate_preview(text: String, limit: Int) -> String {
  let collapsed = utility.collapse_whitespace(text)
  case string.length(collapsed) > limit {
    True -> string.slice(collapsed, 0, limit) <> "…"
    False -> collapsed
  }
}

// ---------------------------------------------------------------------------
// Plugins section (docs/plans/completed/plugin-config.md, Phase 3)
// ---------------------------------------------------------------------------

fn plugins_section(
  state: State,
  plugin_list: List(PluginInfo),
  plugins_seen: LoadSeen,
) -> Element(Msg) {
  let editing_plugin = case state.plugin_edit {
    Some(name) ->
      list.find(plugin_list, fn(p) { p.name == name }) |> option.from_result
    None -> None
  }
  html.section(
    [
      attr.id("plugins-panel"),
      attr.role("tabpanel"),
      attr.aria("labelledby", "tab-plugins"),
      attr.hidden(state.tab != PluginsTab),
    ],
    case editing_plugin {
      Some(p) -> [
        plugin_edit_editor(
          state,
          p,
          state.pending_op == Some(ConfiguringPlugin(p.name)),
        ),
      ]
      None -> [
        html.header([attr.class("settings-sec-head")], [
          html.div([], [
            html.h2([], [html.text("Plugins")]),
            html.p([attr.class("settings-sec-sub")], [
              html.text(
                "Enable and configure compiled-in plugins. Enabled plugin tools "
                <> "appear in the Bot tool picker.",
              ),
            ]),
          ]),
        ]),
        case plugin_list, plugins_seen {
          [], Loading | [], Retrying -> loading_line()
          [], LoadFailed ->
            load_failed_row(
              "Plugins could not be loaded.",
              "retry-plugins-load",
              LoadRetryPlugins,
            )
          [], Loaded ->
            html.p([attr.class("muted")], [
              html.text("No compiled-in plugins are available."),
            ])
          plugins, _ ->
            element.fragment([
              keyed.element(
                "div",
                [attr.class("provider-list")],
                list.map(plugins, fn(p) { #(p.name, plugin_row(state, p)) }),
              ),
              ..case plugins_seen {
                LoadFailed -> [
                  stale_refresh_row("retry-plugins-load", LoadRetryPlugins),
                ]
                _ -> []
              }
            ])
        },
      ]
    },
  )
}

fn plugin_row(state: State, p: PluginInfo) -> Element(Msg) {
  let saving = state.pending_op == Some(ConfiguringPlugin(p.name))
  let toggling = state.pending_op == Some(TogglingPlugin(p.name))
  let busy = option.is_some(state.pending_op)
  let tool_names =
    list.map(p.tools, fn(t) { tool_provider.qualified(p.name, t.name) })
  html.div([attr.class("provider-row"), attr.data("plugin-name", p.name)], [
    html.div([attr.class("provider-main")], [
      html.div([attr.class("provider-head")], [
        html.strong([attr.class("provider-name")], [html.text(p.title)]),
        case p.status {
          plugin_registry.Running -> span_badge("ok", "enabled")
          plugin_registry.Disabled -> span_badge("off", "disabled")
          plugin_registry.Errored(_) -> span_badge("err", "error")
        },
      ]),
      html.span([attr.class("provider-sub")], [html.text(p.description)]),
      case p.status {
        plugin_registry.Errored(reason) ->
          html.p([attr.class("settings-error"), attr.role("alert")], [
            html.text("Error: " <> reason),
          ])
        _ -> element.none()
      },
      case tool_names {
        [] -> element.none()
        names ->
          html.span([attr.class("provider-sub mono-meta")], [
            html.text("Tools: " <> string.join(names, ", ")),
          ])
      },
    ]),
    html.div([attr.class("row-controls")], [
      settings_control(
        case toggling, p.enabled {
          True, _ -> "Saving…"
          False, True -> "Disable"
          False, False -> "Enable"
        },
        case p.enabled {
          True -> "Disable this plugin"
          False -> "Enable this plugin"
        },
        case p.enabled {
          True -> "Disable plugin " <> p.title
          False -> "Enable plugin " <> p.title
        },
        busy,
        toggling,
        PluginEnabledToggled(p.name, !p.enabled),
        [],
      ),
      settings_control(
        "Configure",
        "Configure this plugin",
        "Configure plugin " <> p.title,
        saving || toggling,
        False,
        PluginEditToggled(p.name),
        [],
      ),
    ]),
  ])
}

fn plugin_edit_editor(
  state: State,
  p: PluginInfo,
  saving: Bool,
) -> Element(Msg) {
  let edit_gen = int.to_string(state.edit_plugin_gen)
  let editor_id = "edit-plugin-" <> p.name <> "-editor"
  let title_id = editor_id <> "-title"
  let invalid_key =
    match_plugin_error_field(state.plugin_last_error, p.config_schema)
  let general_err = case invalid_key {
    Some(_) -> None
    None -> state.plugin_last_error
  }
  let effective_enabled =
    option.unwrap(state.plugin_edit_enabled_draft, p.enabled)
  let state_word = case effective_enabled {
    True -> "enabled"
    False -> "disabled"
  }
  let tool_count = list.length(p.tools)
  let tools_label = case tool_count {
    1 -> "1 tool"
    n -> int.to_string(n) <> " tools"
  }
  let schema_section = case p.config_schema {
    [] -> []
    fields -> [
      #(
        "config-fields-" <> edit_gen,
        html.div(
          [attr.class("form-grid-2")],
          list.map(fields, fn(field) {
            let err = case invalid_key == Some(field.key) {
              True -> state.plugin_last_error
              False -> None
            }
            plugin_config_field(p, field, err)
          }),
        ),
      ),
    ]
  }
  settings_editor_shell(
    EditorShellConfig(
      id: editor_id,
      extra_class: "",
      data_tab: None,
      title_id: title_id,
      back_label: "Back to Plugins",
      title: "Configure plugin",
      entity: Some(p.title),
      back_msg: PluginEditToggled(p.name),
      cancel_msg: PluginEditCancelled(p.name),
      cancel_id: None,
      form_id: "edit-plugin-" <> p.name <> "-form",
      on_submit: plugin_config_submitted(p.name, p.config_schema),
      submit_id: None,
      submit_label: "Save",
      submit_title: None,
      saving: saving,
      submit_disabled: saving,
      sub_tabs: None,
      discard_pending: state.discard_pending,
      summary: p.name <> " · " <> state_word <> " · " <> tools_label,
      summary_compact: state_word <> " · " <> tools_label,
    ),
    list.flatten([
      [
        #(
          "enabled-" <> edit_gen,
          html.div([attr.class("form-field")], [
            html.label(
              [
                attr.class("checkbox-field"),
                attr.for("edit-plugin-" <> p.name <> "-enabled"),
              ],
              [
                html.input([
                  attr.id("edit-plugin-" <> p.name <> "-enabled"),
                  attr.type_("checkbox"),
                  attr.role("switch"),
                  attr.name("enabled"),
                  attr.checked(effective_enabled),
                  attr.data("editor-autofocus", ""),
                  event.on_check(PluginEditEnabledToggled),
                ]),
                html.text(" Enable " <> p.title),
              ],
            ),
          ]),
        ),
      ],
      schema_section,
      [
        #(
          "plugin-err",
          form_error_with_id(
            Some("edit-plugin-" <> p.name <> "-error"),
            "",
            general_err,
          ),
        ),
      ],
    ]),
  )
}

fn plugin_config_field(
  p: PluginInfo,
  field: ConfigField,
  err: Option(String),
) -> Element(Msg) {
  let input_id = "edit-plugin-" <> p.name <> "-field-" <> field.key
  let err_id = input_id <> "-err"
  let current =
    dict.get(p.settings, field.key)
    |> result.unwrap(option.unwrap(field.default, ""))
  case field.kind {
    BoolField -> {
      let checked = string.lowercase(string.trim(current)) == "true"
      html.div([attr.class("form-field")], [
        html.label([attr.for(input_id)], [
          html.input([
            attr.id(input_id),
            attr.type_("checkbox"),
            attr.name("bool:" <> field.key),
            attr.checked(checked),
            touched_input(),
            ..invalid_field_attrs(option.is_some(err), err_id)
          ]),
          html.text(" " <> field.label),
        ]),
        field_error(err_id, err),
        html.small([attr.class("muted")], [html.text(field.description)]),
      ])
    }

    SecretField -> {
      let has_secret = list.contains(p.configured_secrets, field.key)
      html.div([attr.class("form-field")], [
        html.label([attr.for(input_id)], [
          html.text(field.label),
          case field.required {
            True -> required_mark()
            False -> element.none()
          },
        ]),
        html.input([
          attr.id(input_id),
          attr.type_("password"),
          attr.name("secret:" <> field.key),
          attr.value(""),
          attr.placeholder(case has_secret {
            True -> "Configured (leave blank to keep)"
            False -> "Not set"
          }),
          attr.autocomplete("new-password"),
          touched_input(),
          ..invalid_field_attrs(option.is_some(err), err_id)
        ]),
        field_error(err_id, err),
        html.small([attr.class("muted")], [html.text(field.description)]),
        case has_secret {
          True ->
            html.label([attr.for(input_id <> "-clear")], [
              html.input([
                attr.id(input_id <> "-clear"),
                attr.type_("checkbox"),
                attr.name("clear:" <> field.key),
                touched_input(),
              ]),
              html.text(" Clear saved secret"),
            ])
          False -> element.none()
        },
      ])
    }

    StringField | UrlField | IntField -> {
      let input_type = case field.kind {
        UrlField -> "url"
        IntField -> "number"
        _ -> "text"
      }
      html.div([attr.class("form-field")], [
        html.label([attr.for(input_id)], [
          html.text(field.label),
          case field.required {
            True -> required_mark()
            False -> element.none()
          },
        ]),
        html.input([
          attr.id(input_id),
          attr.type_(input_type),
          attr.name("setting:" <> field.key),
          attr.value(current),
          attr.aria("required", case field.required {
            True -> "true"
            False -> "false"
          }),
          touched_input(),
          ..invalid_field_attrs(option.is_some(err), err_id)
        ]),
        field_error(err_id, err),
        html.small([attr.class("muted")], [html.text(field.description)]),
      ])
    }
  }
}

fn plugin_config_submitted(
  plugin_name: String,
  schema: List(ConfigField),
) -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    let enabled = result.is_ok(form_field(entries, "enabled"))
    let #(settings, secret_updates, clear_secrets) =
      list.fold(schema, #(dict.new(), dict.new(), []), fn(acc, field) {
        let #(s_acc, sec_acc, clr_acc) = acc
        case field.kind {
          BoolField -> {
            let val = case form_field(entries, "bool:" <> field.key) {
              Ok(_) -> "true"
              Error(_) -> "false"
            }
            #(dict.insert(s_acc, field.key, val), sec_acc, clr_acc)
          }
          SecretField ->
            case form_field(entries, "clear:" <> field.key) {
              Ok(_) -> #(s_acc, sec_acc, [field.key, ..clr_acc])
              Error(_) ->
                case form_field(entries, "secret:" <> field.key) {
                  Ok(raw) ->
                    case string.trim(raw) {
                      "" -> #(s_acc, sec_acc, clr_acc)
                      trimmed -> #(
                        s_acc,
                        dict.insert(sec_acc, field.key, trimmed),
                        clr_acc,
                      )
                    }
                  Error(_) -> #(s_acc, sec_acc, clr_acc)
                }
            }
          StringField | UrlField | IntField -> {
            let val =
              form_field(entries, "setting:" <> field.key)
              |> result.unwrap("")
            #(dict.insert(s_acc, field.key, val), sec_acc, clr_acc)
          }
        }
      })
    PluginConfigureSubmitted(
      plugin_name,
      ConfigureParams(
        enabled: enabled,
        settings: settings,
        secret_updates: secret_updates,
        clear_secrets: list.reverse(clear_secrets),
      ),
    )
  })
  |> server_component.include(["detail.formData"])
}

fn configure_plugin_effect(
  plugins: Subject(plugin_registry.Msg),
  gen: Int,
  name: String,
  params: ConfigureParams,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() { plugin_registry.configure(plugins, name, params) })
      {
        Ok(Ok(info)) -> Ok(info)
        Ok(Error(err)) -> Error(plugin_registry.describe(err))
        Error(_) -> Error("plugin registry is unavailable")
      }
      dispatch(Settled(gen, PluginConfigured(name, outcome)))
    })
    Nil
  })
}

fn toggle_plugin_effect(
  plugins: Subject(plugin_registry.Msg),
  gen: Int,
  name: String,
  enabled: Bool,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() {
          plugin_registry.set_enabled(plugins, name, enabled)
        })
      {
        Ok(Ok(info)) -> Ok(info)
        Ok(Error(err)) -> Error(plugin_registry.describe(err))
        Error(_) -> Error("plugin registry is unavailable")
      }
      dispatch(Settled(gen, PluginToggled(name, enabled, outcome)))
    })
    Nil
  })
}

/// If a Bot dialog is already open when a plugin mutation lands, trigger an
/// immediate catalog refresh instead of leaving the open picker stuck in
/// `ToolCatalogIdle`. Otherwise reset to `ToolCatalogIdle` so the next Bot
/// dialog open fetches the updated plugin tools.
fn refresh_bot_tools_after_plugin(
  state: State,
  bots: Subject(bot_registry.Msg),
) -> #(ToolCatalogState, Effect(Msg)) {
  case state.bots_open || option.is_some(state.bot_edit) {
    True -> #(ToolCatalogLoading, bot_tools_effect(bots))
    False -> #(ToolCatalogIdle, effect.none())
  }
}

// ---------------------------------------------------------------------------
// MCP Servers section (docs/plans/completed/plugin-config.md, Phase 4)
// ---------------------------------------------------------------------------

fn mcp_section(
  state: State,
  mcp_list: List(McpServerInfo),
  mcp_seen: LoadSeen,
) -> Element(Msg) {
  let adding = state.pending_op == Some(AddingMcp)
  let editing_mcp = case state.mcp_edit {
    Some(name) ->
      list.find(mcp_list, fn(s) { s.name == name }) |> option.from_result
    None -> None
  }
  html.section(
    [
      attr.id("mcp-panel"),
      attr.role("tabpanel"),
      attr.aria("labelledby", "tab-mcp"),
      attr.hidden(state.tab != McpTab),
    ],
    case state.mcp_open, editing_mcp {
      True, _ -> [mcp_add_editor(state, adding)]
      False, Some(s) -> [
        mcp_edit_editor(state, s, state.pending_op == Some(EditingMcp(s.name))),
      ]
      False, None -> [
        html.header([attr.class("settings-sec-head")], [
          html.div([], [
            html.h2([], [html.text("MCP Servers")]),
            html.p([attr.class("settings-sec-sub")], [
              html.text(
                "Connect local (stdio) or remote (HTTP) MCP tool servers. "
                <> "Enabled servers can be attached to bots in Settings → Bots → Tools. "
                <> "Secrets are encrypted at rest, and local servers receive "
                <> "only a minimal base environment plus the variables you "
                <> "configure.",
              ),
            ]),
          ]),
          html.button(
            [
              attr.id("add-mcp-btn"),
              attr.type_("button"),
              attr.class("settings-add-btn"),
              attr.disabled(option.is_some(state.pending_op)),
              event.on_click(McpAddToggled),
            ],
            [html.text("Add MCP server")],
          ),
        ]),
        case mcp_list, mcp_seen {
          [], Loading | [], Retrying -> loading_line()
          [], LoadFailed ->
            load_failed_row(
              "MCP servers could not be loaded.",
              "retry-mcp-load",
              LoadRetryMcp,
            )
          [], Loaded ->
            html.p([attr.class("muted")], [
              html.text("No MCP servers configured yet."),
            ])
          servers, _ ->
            element.fragment([
              keyed.element(
                "div",
                [attr.class("provider-list")],
                list.map(servers, fn(s) { #(s.name, mcp_row(state, s)) }),
              ),
              ..case mcp_seen {
                LoadFailed -> [
                  stale_refresh_row("retry-mcp-load", LoadRetryMcp),
                ]
                _ -> []
              }
            ])
        },
      ]
    },
  )
}

fn mcp_row(state: State, s: McpServerInfo) -> Element(Msg) {
  let is_confirm = state.mcp_confirm == Some(s.name)
  let saving = state.pending_op == Some(EditingMcp(s.name))
  let toggling = state.pending_op == Some(TogglingMcp(s.name))
  let deleting = state.pending_op == Some(DeletingMcp(s.name))
  let disconnecting = state.pending_op == Some(DisconnectingMcpOAuth(s.name))
  let busy = option.is_some(state.pending_op)
  let oauth_connected = case s.transport {
    HttpInfo(auth_mode: OAuth, oauth: Some(OAuthInfo(connected: True, ..)), ..) ->
      True
    _ -> False
  }
  let tool_names =
    list.map(s.tools, fn(t) { tool_provider.qualified(s.name, t.name) })
  let cmd_preview = case s.transport {
    StdioInfo(command:, args: [], ..) -> command
    StdioInfo(command:, args:, ..) -> command <> " " <> string.join(args, " ")
    HttpInfo(url:, ..) -> url
  }
  let secret_meta = case s.transport {
    StdioInfo(configured_env_keys: [], ..) -> element.none()
    StdioInfo(configured_env_keys: keys, ..) ->
      html.span([attr.class("provider-sub mono-meta")], [
        html.text("Env keys: " <> string.join(keys, ", ")),
      ])
    HttpInfo(auth_mode: OAuth, oauth:, ..) -> {
      let now_s = timing.wall_now_s()
      let conn_parts = case oauth, s.status {
        Some(OAuthInfo(connected: True, token_expires_at: Some(ts), ..)), _ -> [
          html.text("OAuth: connected · "),
          expiry_time_el(now_s, ts),
        ]
        Some(OAuthInfo(connected: True, token_expires_at: None, ..)), _ -> [
          html.text("OAuth: connected"),
        ]
        _, mcp_registry.NeedsAuth -> [
          html.text("OAuth: authorization required"),
        ]
        _, _ -> [html.text("OAuth: not connected")]
      }
      let client_suffix = case oauth {
        Some(OAuthInfo(client_id: Some(cid), ..)) if cid != "" -> [
          html.text(" · client " <> cid),
        ]
        _ -> []
      }
      html.span(
        [attr.class("provider-sub mono-meta")],
        list.append(conn_parts, client_suffix),
      )
    }
    HttpInfo(configured_header_names: [], ..) -> element.none()
    HttpInfo(configured_header_names: names, ..) ->
      html.span([attr.class("provider-sub mono-meta")], [
        html.text("Headers: " <> string.join(names, ", ")),
      ])
  }
  let oauth_controls = case s.transport {
    HttpInfo(auth_mode: OAuth, ..) -> [
      html.a(
        [
          attr.class("ctl"),
          attr.role("button"),
          attr.href("/mcp/" <> uri.percent_encode(s.name) <> "/oauth/start"),
          attr.title(case oauth_connected {
            True -> "Re-authorize this MCP server via OAuth 2.1"
            False -> "Authorize this MCP server via OAuth 2.1"
          }),
          attr.aria("label", case oauth_connected {
            True -> "Reconnect OAuth for MCP server " <> s.name
            False -> "Connect OAuth for MCP server " <> s.name
          }),
        ],
        [
          html.text(case oauth_connected {
            True -> "Reconnect"
            False -> "Connect"
          }),
        ],
      ),
    ]
    _ -> []
  }
  html.div([attr.class("provider-row"), attr.data("mcp-name", s.name)], [
    html.div([attr.class("provider-main")], [
      html.div([attr.class("provider-head")], [
        html.strong([attr.class("provider-name")], [html.text(s.name)]),
        case s.transport {
          StdioInfo(..) -> span_badge("", "stdio")
          HttpInfo(..) -> span_badge("", "http")
        },
        case s.transport {
          HttpInfo(auth_mode: OAuth, ..) -> span_badge("", "oauth")
          _ -> element.none()
        },
        case s.status {
          mcp_registry.Running -> span_badge("ok", "enabled")
          mcp_registry.Disabled -> span_badge("off", "disabled")
          mcp_registry.NeedsAuth -> span_badge("warn", "needs auth")
          mcp_registry.Errored(_) -> span_badge("err", "error")
        },
      ]),
      html.span([attr.class("provider-sub mono-meta")], [html.text(cmd_preview)]),
      case s.status {
        mcp_registry.Errored(reason) ->
          html.p([attr.class("settings-error"), attr.role("alert")], [
            html.text("Error: " <> reason),
          ])
        _ -> element.none()
      },
      case tool_names {
        [] -> element.none()
        names ->
          html.span([attr.class("provider-sub mono-meta")], [
            html.text("Tools: " <> string.join(names, ", ")),
          ])
      },
      secret_meta,
    ]),
    html.div(
      [attr.class("row-controls")],
      list.append(oauth_controls, [
        settings_control(
          case toggling, s.enabled {
            True, _ -> "Saving…"
            False, True -> "Disable"
            False, False -> "Enable"
          },
          case s.enabled {
            True -> "Disable this MCP server"
            False -> "Enable this MCP server"
          },
          case s.enabled {
            True -> "Disable MCP server " <> s.name
            False -> "Enable MCP server " <> s.name
          },
          busy,
          toggling,
          McpEnabledToggled(s.name, !s.enabled),
          [],
        ),
        settings_control(
          "Edit",
          "Edit this MCP server",
          "Edit MCP server " <> s.name,
          saving || toggling || deleting || disconnecting,
          False,
          McpEditToggled(s.name, case s.transport {
            StdioInfo(..) -> StdioTransport
            HttpInfo(..) -> HttpTransport
          }),
          [],
        ),
        settings_danger_control(
          "Delete",
          "Delete this MCP server",
          "Delete MCP server " <> s.name,
          busy,
          deleting,
          McpDeleteArmed(s.name),
        ),
      ]),
    ),
    html.div(
      [
        attr.class("confirm-delete"),
        attr.role("status"),
        attr.aria("live", "polite"),
        attr.hidden(!is_confirm),
      ],
      [
        html.span([], [
          html.text("Delete MCP server \"" <> s.name <> "\"?"),
        ]),
        html.button(
          [
            attr.type_("button"),
            attr.class("danger"),
            attr.aria("label", "Delete MCP server " <> s.name),
            attr.disabled(busy),
            event.on_click(McpDeleteConfirmed(s.name)),
            ..busy_attrs(deleting)
          ],
          [
            html.text(case deleting {
              True -> "Deleting…"
              False -> "Delete"
            }),
          ],
        ),
        keep_button(s.name, deleting, McpDeleteCancelled),
      ],
    ),
  ])
}

fn mcp_editor_summary(
  entity: Option(String),
  transport: TransportKind,
  auth_mode: HttpAuthMode,
) -> #(String, String) {
  let #(full_mode, compact_mode) = case transport, auth_mode {
    StdioTransport, _ -> #("stdio", "stdio")
    HttpTransport, StaticHeaders -> #("http · static headers", "http · headers")
    HttpTransport, OAuth -> #("http · oauth 2.1", "http · oauth")
  }
  case entity {
    Some(name) -> #(name <> " · " <> full_mode, compact_mode)
    None -> #(full_mode <> " · new server", compact_mode)
  }
}

fn mcp_add_editor(state: State, saving: Bool) -> Element(Msg) {
  let gen = int.to_string(state.add_mcp_form_gen)
  let editor_id = "add-mcp-editor"
  let title_id = editor_id <> "-title"
  let active_transport = state.mcp_add_transport
  let active_auth_mode = state.mcp_add_auth_mode
  let invalid_field =
    mcp_rendered_invalid_field(
      state.mcp_invalid_field,
      True,
      active_transport,
      active_auth_mode,
    )
  let name_err =
    active_field_error(True, state.mcp_last_error, invalid_field, McpNameField)
  let command_err =
    active_field_error(
      True,
      state.mcp_last_error,
      invalid_field,
      McpCommandField,
    )
  let env_err =
    active_field_error(True, state.mcp_last_error, invalid_field, McpEnvField)
  let url_err =
    active_field_error(True, state.mcp_last_error, invalid_field, McpUrlField)
  let headers_err =
    active_field_error(
      True,
      state.mcp_last_error,
      invalid_field,
      McpHeadersField,
    )
  let timeout_err =
    active_field_error(
      True,
      state.mcp_last_error,
      invalid_field,
      McpTimeoutField,
    )
  let oauth_cid_err =
    active_field_error(
      True,
      state.mcp_last_error,
      invalid_field,
      McpOAuthClientIdField,
    )
  let general_err = active_form_error(True, state.mcp_last_error, invalid_field)
  let #(summary, summary_compact) =
    mcp_editor_summary(None, active_transport, active_auth_mode)
  let transport_fields = case active_transport {
    StdioTransport -> [
      #(
        "command-" <> gen,
        html.div([attr.class("form-field")], [
          html.label([attr.for("add-mcp-command")], [
            html.text("Command"),
            required_mark(),
          ]),
          html.input([
            attr.id("add-mcp-command"),
            attr.type_("text"),
            attr.name("command"),
            attr.value(""),
            attr.placeholder("e.g. npx or /usr/local/bin/mcp-server"),
            attr.aria("required", "true"),
            touched_input(),
            ..invalid_field_attrs(
              option.is_some(command_err),
              "add-mcp-command-err",
            )
          ]),
          field_error("add-mcp-command-err", command_err),
        ]),
      ),
      #(
        "args-" <> gen,
        html.div([attr.class("form-field")], [
          html.label([attr.for("add-mcp-args")], [
            html.text("Arguments (one per line)"),
          ]),
          html.textarea(
            [
              attr.id("add-mcp-args"),
              attr.name("args"),
              attr.rows(3),
              attr.placeholder("-y\n@modelcontextprotocol/server-github"),
              touched_input(),
            ],
            "",
          ),
        ]),
      ),
      #(
        "env-" <> gen,
        html.div([attr.class("form-field")], [
          html.label([attr.for("add-mcp-env")], [
            html.text("Environment variables (KEY=VALUE, one per line)"),
          ]),
          html.textarea(
            [
              attr.id("add-mcp-env"),
              attr.name("env"),
              attr.rows(3),
              attr.autocomplete("off"),
              attr.attribute("spellcheck", "false"),
              attr.placeholder("GITHUB_PERSONAL_ACCESS_TOKEN=ghp_..."),
              touched_input(),
              ..invalid_field_attrs(option.is_some(env_err), "add-mcp-env-err")
            ],
            "",
          ),
          field_error("add-mcp-env-err", env_err),
          html.small([attr.class("muted")], [
            html.text("Encrypted at rest; never shown again."),
          ]),
        ]),
      ),
    ]
    HttpTransport ->
      list.flatten([
        [
          #(
            "http-pair-" <> gen,
            html.div([attr.class("form-grid-2")], [
              html.div([attr.class("form-field")], [
                html.label([attr.for("add-mcp-url")], [
                  html.text("Endpoint URL"),
                  required_mark(),
                ]),
                html.input([
                  attr.id("add-mcp-url"),
                  attr.type_("text"),
                  attr.name("url"),
                  attr.value(""),
                  attr.autocomplete("off"),
                  attr.attribute("spellcheck", "false"),
                  attr.placeholder("https://mcp.example.com/mcp"),
                  attr.aria("required", "true"),
                  touched_input(),
                  ..invalid_field_attrs(
                    option.is_some(url_err),
                    "add-mcp-url-err",
                  )
                ]),
                field_error("add-mcp-url-err", url_err),
              ]),
              html.div([attr.class("form-field")], [
                html.label([attr.for("add-mcp-auth-mode")], [
                  html.text("Authentication"),
                ]),
                html.select(
                  [
                    attr.id("add-mcp-auth-mode"),
                    attr.name("auth_mode"),
                    mcp_add_auth_mode_change(),
                  ],
                  [
                    html.option(
                      [
                        attr.value("headers"),
                        attr.selected(active_auth_mode == StaticHeaders),
                      ],
                      "Static headers",
                    ),
                    html.option(
                      [
                        attr.value("oauth"),
                        attr.selected(active_auth_mode == OAuth),
                      ],
                      "OAuth 2.1",
                    ),
                  ],
                ),
              ]),
            ]),
          ),
        ],
        case active_auth_mode {
          StaticHeaders -> [
            #(
              "headers-" <> gen,
              html.div([attr.class("form-field")], [
                html.label([attr.for("add-mcp-headers")], [
                  html.text("HTTP headers (Name: Value, one per line)"),
                ]),
                html.textarea(
                  [
                    attr.id("add-mcp-headers"),
                    attr.name("headers"),
                    attr.rows(3),
                    attr.autocomplete("off"),
                    attr.attribute("spellcheck", "false"),
                    attr.placeholder("Authorization: Bearer ..."),
                    touched_input(),
                    ..invalid_field_attrs(
                      option.is_some(headers_err),
                      "add-mcp-headers-err",
                    )
                  ],
                  "",
                ),
                field_error("add-mcp-headers-err", headers_err),
                html.small([attr.class("muted")], [
                  html.text("Encrypted at rest; never shown again."),
                ]),
              ]),
            ),
          ]
          OAuth -> [
            #(
              "oauth-note-" <> gen,
              html.small([attr.class("muted")], [
                html.text(
                  "Save this server, then click Connect on its card to sign in. "
                  <> "Leave Advanced empty for automatic setup (recommended for "
                  <> "most servers, including Home Assistant).",
                ),
              ]),
            ),
            #(
              "oauth-advanced-" <> gen,
              html.details([attr.id("add-mcp-oauth-advanced")], [
                html.summary([], [
                  html.text("Advanced (optional manual client overrides)"),
                ]),
                html.div([attr.class("form-grid-2")], [
                  html.div([attr.class("form-field")], [
                    html.label([attr.for("add-mcp-oauth-client-id")], [
                      html.text("Client ID (optional)"),
                    ]),
                    html.input([
                      attr.id("add-mcp-oauth-client-id"),
                      attr.type_("text"),
                      attr.name("oauth_client_id"),
                      attr.value(""),
                      attr.autocomplete("off"),
                      attr.attribute("spellcheck", "false"),
                      attr.placeholder("Auto-discover (recommended)"),
                      touched_input(),
                      ..invalid_field_attrs(
                        option.is_some(oauth_cid_err),
                        "add-mcp-oauth-cid-err",
                      )
                    ]),
                    field_error("add-mcp-oauth-cid-err", oauth_cid_err),
                  ]),
                  html.div([attr.class("form-field")], [
                    html.label([attr.for("add-mcp-oauth-scopes")], [
                      html.text("Scopes (optional)"),
                    ]),
                    html.input([
                      attr.id("add-mcp-oauth-scopes"),
                      attr.type_("text"),
                      attr.name("oauth_scopes"),
                      attr.value(""),
                      attr.autocomplete("off"),
                      attr.attribute("spellcheck", "false"),
                      attr.placeholder("Space-separated scopes"),
                      touched_input(),
                    ]),
                  ]),
                ]),
                html.div([attr.class("form-field")], [
                  html.label([attr.for("add-mcp-oauth-client-secret")], [
                    html.text("Client Secret (optional)"),
                  ]),
                  html.input([
                    attr.id("add-mcp-oauth-client-secret"),
                    attr.type_("password"),
                    attr.name("oauth_client_secret"),
                    attr.value(""),
                    attr.autocomplete("new-password"),
                    attr.placeholder(
                      "Leave blank unless your provider requires one",
                    ),
                    touched_input(),
                  ]),
                  html.small([attr.class("muted")], [
                    html.text("Encrypted at rest; never shown again."),
                  ]),
                ]),
              ]),
            ),
          ]
        },
      ])
  }
  let body_fields =
    list.flatten([
      [
        #(
          "identity-pair-" <> gen,
          html.div([attr.class("form-grid-2")], [
            html.div([attr.class("form-field")], [
              html.label([attr.for("add-mcp-name")], [
                html.text("Server name"),
                required_mark(),
              ]),
              html.input([
                attr.id("add-mcp-name"),
                attr.type_("text"),
                attr.name("name"),
                attr.value(""),
                attr.placeholder("e.g. github"),
                attr.aria("required", "true"),
                attr.data("editor-autofocus", ""),
                touched_input(),
                ..invalid_field_attrs(
                  option.is_some(name_err),
                  "add-mcp-name-err",
                )
              ]),
              field_error("add-mcp-name-err", name_err),
              html.small([attr.class("muted")], [
                html.text(
                  "Prefix for qualified tool names (<name>__<tool>). "
                  <> "Letters, digits, '-' or '_' (no '__').",
                ),
              ]),
            ]),
            html.div([attr.class("form-field")], [
              html.label([attr.for("add-mcp-transport")], [
                html.text("Transport"),
              ]),
              html.select(
                [
                  attr.id("add-mcp-transport"),
                  attr.name("transport"),
                  mcp_add_transport_change(),
                ],
                [
                  html.option(
                    [
                      attr.value("stdio"),
                      attr.selected(active_transport == StdioTransport),
                    ],
                    "Stdio (local subprocess)",
                  ),
                  html.option(
                    [
                      attr.value("http"),
                      attr.selected(active_transport == HttpTransport),
                    ],
                    "HTTP (remote server)",
                  ),
                ],
              ),
            ]),
          ]),
        ),
        #(
          "enabled-" <> gen,
          html.div([attr.class("form-field")], [
            html.label(
              [attr.class("checkbox-field"), attr.for("add-mcp-enabled")],
              [
                html.input([
                  attr.id("add-mcp-enabled"),
                  attr.type_("checkbox"),
                  attr.role("switch"),
                  attr.name("enabled"),
                  attr.checked(True),
                  touched_input(),
                ]),
                html.text(" Enable immediately"),
              ],
            ),
          ]),
        ),
      ],
      transport_fields,
      [
        #(
          "timeout-" <> gen,
          html.div([attr.class("form-field")], [
            html.label([attr.for("add-mcp-timeout")], [
              html.text("Timeout override (ms, optional)"),
            ]),
            html.input([
              attr.id("add-mcp-timeout"),
              attr.type_("number"),
              attr.name("timeout_ms"),
              attr.value(""),
              attr.placeholder("Default"),
              touched_input(),
              ..invalid_field_attrs(
                option.is_some(timeout_err),
                "add-mcp-timeout-err",
              )
            ]),
            field_error("add-mcp-timeout-err", timeout_err),
          ]),
        ),
        #(
          "mcp-add-err",
          form_error_with_id(Some("add-mcp-error"), "", general_err),
        ),
      ],
    ])
  settings_editor_shell(
    EditorShellConfig(
      id: editor_id,
      extra_class: "",
      data_tab: None,
      title_id: title_id,
      back_label: "Back to MCP",
      title: "Add MCP server",
      entity: None,
      back_msg: McpAddToggled,
      cancel_msg: McpAddCancelled,
      cancel_id: None,
      form_id: "add-mcp-form",
      on_submit: mcp_add_submitted(active_transport, active_auth_mode),
      submit_id: None,
      submit_label: "Add server",
      submit_title: None,
      saving: saving,
      submit_disabled: saving,
      sub_tabs: None,
      discard_pending: state.discard_pending,
      summary: summary,
      summary_compact: summary_compact,
    ),
    body_fields,
  )
}

fn mcp_edit_editor(
  state: State,
  s: McpServerInfo,
  saving: Bool,
) -> Element(Msg) {
  let gen = int.to_string(state.edit_mcp_gen)
  let editor_id = "edit-mcp-" <> s.name <> "-editor"
  let title_id = editor_id <> "-title"
  let timeout_val = case s.timeout_ms {
    Some(ms) -> int.to_string(ms)
    None -> ""
  }
  let #(
    row_transport,
    edit_command,
    edit_args,
    edit_env_keys,
    edit_url,
    edit_header_names,
    existing_auth_mode,
    existing_oauth,
  ) = case s.transport {
    StdioInfo(command:, args:, configured_env_keys:) -> #(
      StdioTransport,
      command,
      args,
      configured_env_keys,
      "",
      [],
      StaticHeaders,
      None,
    )
    HttpInfo(url:, configured_header_names:, auth_mode:, oauth:) -> #(
      HttpTransport,
      "",
      [],
      [],
      url,
      configured_header_names,
      auth_mode,
      oauth,
    )
  }
  let stored_transport =
    option.unwrap(state.mcp_edit_stored_transport, row_transport)
  let active_transport =
    option.unwrap(state.mcp_edit_transport, stored_transport)
  let active_auth_mode =
    option.unwrap(state.mcp_edit_auth_mode, existing_auth_mode)
  let edit_oauth_has_endpoints = case existing_oauth {
    Some(OAuthInfo(authorization_endpoint: Some(_), ..)) -> True
    _ -> False
  }
  let edit_oauth_client_id = case existing_oauth {
    Some(OAuthInfo(client_id: Some(cid), authorization_endpoint: None, ..)) ->
      cid
    _ -> ""
  }
  let edit_oauth_has_secret = case existing_oauth {
    Some(OAuthInfo(has_client_secret: True, ..)) -> True
    _ -> False
  }
  let edit_oauth_scopes = case existing_oauth {
    Some(OAuthInfo(scopes:, ..)) -> scopes
    None -> ""
  }
  let oauth_connected = case existing_oauth {
    Some(OAuthInfo(connected: True, ..)) -> True
    _ -> False
  }
  let is_disconnect_confirm = state.mcp_oauth_confirm_disconnect == Some(s.name)
  let disconnecting = state.pending_op == Some(DisconnectingMcpOAuth(s.name))
  let busy = option.is_some(state.pending_op)
  let invalid_field =
    mcp_rendered_invalid_field(
      state.mcp_invalid_field,
      False,
      active_transport,
      active_auth_mode,
    )
  let command_err =
    active_field_error(
      True,
      state.mcp_last_error,
      invalid_field,
      McpCommandField,
    )
  let env_err =
    active_field_error(True, state.mcp_last_error, invalid_field, McpEnvField)
  let url_err =
    active_field_error(True, state.mcp_last_error, invalid_field, McpUrlField)
  let headers_err =
    active_field_error(
      True,
      state.mcp_last_error,
      invalid_field,
      McpHeadersField,
    )
  let timeout_err =
    active_field_error(
      True,
      state.mcp_last_error,
      invalid_field,
      McpTimeoutField,
    )
  let oauth_cid_err =
    active_field_error(
      True,
      state.mcp_last_error,
      invalid_field,
      McpOAuthClientIdField,
    )
  let general_err = active_form_error(True, state.mcp_last_error, invalid_field)
  let #(summary, summary_compact) =
    mcp_editor_summary(Some(s.name), active_transport, active_auth_mode)
  let transport_fields = case active_transport {
    StdioTransport -> [
      #(
        "command-" <> gen,
        html.div([attr.class("form-field")], [
          html.label([attr.for("edit-mcp-" <> s.name <> "-command")], [
            html.text("Command"),
            required_mark(),
          ]),
          html.input([
            attr.id("edit-mcp-" <> s.name <> "-command"),
            attr.type_("text"),
            attr.name("command"),
            attr.value(edit_command),
            attr.placeholder("e.g. npx or /usr/local/bin/mcp-server"),
            attr.aria("required", "true"),
            touched_input(),
            ..invalid_field_attrs(
              option.is_some(command_err),
              "edit-mcp-" <> s.name <> "-command-err",
            )
          ]),
          field_error("edit-mcp-" <> s.name <> "-command-err", command_err),
        ]),
      ),
      #(
        "args-" <> gen,
        html.div([attr.class("form-field")], [
          html.label([attr.for("edit-mcp-" <> s.name <> "-args")], [
            html.text("Arguments (one per line)"),
          ]),
          html.textarea(
            [
              attr.id("edit-mcp-" <> s.name <> "-args"),
              attr.name("args"),
              attr.rows(3),
              touched_input(),
            ],
            string.join(edit_args, "\n"),
          ),
        ]),
      ),
      #("env-clear-" <> gen, case edit_env_keys {
        [] -> element.none()
        keys ->
          html.div([attr.class("form-field")], [
            html.label([], [html.text("Saved environment variables")]),
            ..list.map(keys, fn(k) {
              let cid = "edit-mcp-" <> s.name <> "-clear-" <> k
              html.label([attr.for(cid)], [
                html.input([
                  attr.id(cid),
                  attr.type_("checkbox"),
                  attr.name("clear_env:" <> k),
                  touched_input(),
                ]),
                html.text(" Clear " <> k),
              ])
            })
          ])
      }),
      #(
        "env-updates-" <> gen,
        html.div([attr.class("form-field")], [
          html.label([attr.for("edit-mcp-" <> s.name <> "-env")], [
            html.text(
              "Add or update environment variables (KEY=VALUE, one per line)",
            ),
          ]),
          html.textarea(
            [
              attr.id("edit-mcp-" <> s.name <> "-env"),
              attr.name("env"),
              attr.rows(3),
              attr.autocomplete("off"),
              attr.attribute("spellcheck", "false"),
              attr.placeholder("Leave blank to keep existing values"),
              touched_input(),
              ..invalid_field_attrs(
                option.is_some(env_err),
                "edit-mcp-" <> s.name <> "-env-err",
              )
            ],
            "",
          ),
          field_error("edit-mcp-" <> s.name <> "-env-err", env_err),
        ]),
      ),
    ]
    HttpTransport ->
      list.flatten([
        [
          #(
            "http-pair-" <> gen,
            html.div([attr.class("form-grid-2")], [
              html.div([attr.class("form-field")], [
                html.label([attr.for("edit-mcp-" <> s.name <> "-url")], [
                  html.text("Endpoint URL"),
                  required_mark(),
                ]),
                html.input([
                  attr.id("edit-mcp-" <> s.name <> "-url"),
                  attr.type_("text"),
                  attr.name("url"),
                  attr.value(edit_url),
                  attr.autocomplete("off"),
                  attr.attribute("spellcheck", "false"),
                  attr.placeholder("https://mcp.example.com/mcp"),
                  attr.aria("required", "true"),
                  touched_input(),
                  ..invalid_field_attrs(
                    option.is_some(url_err),
                    "edit-mcp-" <> s.name <> "-url-err",
                  )
                ]),
                field_error("edit-mcp-" <> s.name <> "-url-err", url_err),
              ]),
              html.div([attr.class("form-field")], [
                html.label([attr.for("edit-mcp-" <> s.name <> "-auth-mode")], [
                  html.text("Authentication"),
                ]),
                html.select(
                  [
                    attr.id("edit-mcp-" <> s.name <> "-auth-mode"),
                    attr.name("auth_mode"),
                    mcp_edit_auth_mode_change(),
                  ],
                  [
                    html.option(
                      [
                        attr.value("headers"),
                        attr.selected(active_auth_mode == StaticHeaders),
                      ],
                      "Static headers",
                    ),
                    html.option(
                      [
                        attr.value("oauth"),
                        attr.selected(active_auth_mode == OAuth),
                      ],
                      "OAuth 2.1",
                    ),
                  ],
                ),
                case
                  stored_transport == HttpTransport
                  && active_auth_mode != existing_auth_mode
                {
                  True ->
                    html.small([attr.class("muted")], [
                      html.text(case active_auth_mode {
                        StaticHeaders ->
                          "Switching to static headers clears stored OAuth tokens and credentials."
                        OAuth ->
                          "Save changes, then click Connect on the server card to authorize via OAuth 2.1."
                      }),
                    ])
                  False -> element.none()
                },
              ]),
            ]),
          ),
        ],
        case active_auth_mode {
          StaticHeaders -> [
            #("headers-clear-" <> gen, case edit_header_names {
              [] -> element.none()
              names ->
                html.div([attr.class("form-field")], [
                  html.label([], [html.text("Saved HTTP headers")]),
                  ..list.map(names, fn(h) {
                    let cid = "edit-mcp-" <> s.name <> "-clear-header-" <> h
                    html.label([attr.for(cid)], [
                      html.input([
                        attr.id(cid),
                        attr.type_("checkbox"),
                        attr.name("clear_header:" <> h),
                        touched_input(),
                      ]),
                      html.text(" Clear " <> h),
                    ])
                  })
                ])
            }),
            #(
              "headers-updates-" <> gen,
              html.div([attr.class("form-field")], [
                html.label([attr.for("edit-mcp-" <> s.name <> "-headers")], [
                  html.text(
                    "Add or update HTTP headers (Name: Value, one per line)",
                  ),
                ]),
                html.textarea(
                  [
                    attr.id("edit-mcp-" <> s.name <> "-headers"),
                    attr.name("headers"),
                    attr.rows(3),
                    attr.autocomplete("off"),
                    attr.attribute("spellcheck", "false"),
                    attr.placeholder("Leave blank to keep existing values"),
                    touched_input(),
                    ..invalid_field_attrs(
                      option.is_some(headers_err),
                      "edit-mcp-" <> s.name <> "-headers-err",
                    )
                  ],
                  "",
                ),
                field_error(
                  "edit-mcp-" <> s.name <> "-headers-err",
                  headers_err,
                ),
                html.small([attr.class("muted")], [
                  html.text("Encrypted at rest; never shown again."),
                ]),
              ]),
            ),
          ]
          OAuth ->
            list.flatten([
              [
                #(
                  "oauth-note-" <> gen,
                  html.small([attr.class("muted")], [
                    html.text(
                      "OAuth endpoints are discovered automatically. Leave "
                      <> "Advanced empty for automatic setup (recommended for "
                      <> "most servers, including Home Assistant).",
                    ),
                  ]),
                ),
              ],
              case oauth_connected || disconnecting {
                True -> [
                  #(
                    "oauth-disconnect-" <> gen,
                    html.div([attr.class("mcp-oauth-connection")], [
                      html.div([attr.class("mcp-oauth-connection-row")], [
                        html.span([attr.class("provider-sub mono-meta")], {
                          let now_s = timing.wall_now_s()
                          case existing_oauth {
                            Some(OAuthInfo(
                              connected: True,
                              token_expires_at: Some(ts),
                              ..,
                            )) -> [
                              html.text("OAuth: connected · "),
                              expiry_time_el(now_s, ts),
                            ]
                            _ -> [html.text("OAuth: connected")]
                          }
                        }),
                        settings_danger_control(
                          case disconnecting {
                            True -> "Disconnecting…"
                            False -> "Disconnect"
                          },
                          "Disconnect stored OAuth tokens for this MCP server",
                          "Disconnect OAuth for MCP server " <> s.name,
                          busy,
                          disconnecting,
                          McpOAuthDisconnectArmed(s.name),
                        ),
                      ]),
                      html.div(
                        [
                          attr.class("confirm-delete"),
                          attr.role("status"),
                          attr.aria("live", "polite"),
                          attr.hidden(!is_disconnect_confirm),
                        ],
                        [
                          html.span([], [
                            html.text(
                              "Disconnect OAuth tokens for \""
                              <> s.name
                              <> "\"? You will need to re-authorize to use its tools.",
                            ),
                          ]),
                          html.button(
                            [
                              attr.type_("button"),
                              attr.class("danger"),
                              attr.aria(
                                "label",
                                "Disconnect OAuth for MCP server " <> s.name,
                              ),
                              attr.disabled(busy),
                              event.on_click(McpOAuthDisconnectRequested(s.name)),
                              ..busy_attrs(disconnecting)
                            ],
                            [
                              html.text(case disconnecting {
                                True -> "Disconnecting…"
                                False -> "Disconnect"
                              }),
                            ],
                          ),
                          keep_button(
                            s.name <> " OAuth connection",
                            disconnecting,
                            McpOAuthDisconnectCancelled,
                          ),
                        ],
                      ),
                    ]),
                  ),
                ]
                False -> []
              },
              [
                #(
                  "oauth-advanced-" <> gen,
                  html.details(
                    [attr.id("edit-mcp-" <> s.name <> "-oauth-advanced")],
                    [
                      html.summary([], [
                        html.text("Advanced (optional manual client overrides)"),
                      ]),
                      html.div([attr.class("form-grid-2")], [
                        html.div([attr.class("form-field")], [
                          html.label(
                            [
                              attr.for(
                                "edit-mcp-" <> s.name <> "-oauth-client-id",
                              ),
                            ],
                            [html.text("Client ID (optional)")],
                          ),
                          html.input([
                            attr.id("edit-mcp-" <> s.name <> "-oauth-client-id"),
                            attr.type_("text"),
                            attr.name("oauth_client_id"),
                            attr.value(edit_oauth_client_id),
                            attr.autocomplete("off"),
                            attr.attribute("spellcheck", "false"),
                            attr.placeholder(case edit_oauth_has_endpoints {
                              True -> "Leave blank to keep or auto-discover"
                              False -> "Auto-discover (recommended)"
                            }),
                            touched_input(),
                            ..invalid_field_attrs(
                              option.is_some(oauth_cid_err),
                              "edit-mcp-" <> s.name <> "-oauth-cid-err",
                            )
                          ]),
                          field_error(
                            "edit-mcp-" <> s.name <> "-oauth-cid-err",
                            oauth_cid_err,
                          ),
                        ]),
                        html.div([attr.class("form-field")], [
                          html.label(
                            [
                              attr.for("edit-mcp-" <> s.name <> "-oauth-scopes"),
                            ],
                            [html.text("Scopes (optional)")],
                          ),
                          html.input([
                            attr.id("edit-mcp-" <> s.name <> "-oauth-scopes"),
                            attr.type_("text"),
                            attr.name("oauth_scopes"),
                            attr.value(edit_oauth_scopes),
                            attr.autocomplete("off"),
                            attr.attribute("spellcheck", "false"),
                            attr.placeholder("Space-separated scopes"),
                            touched_input(),
                          ]),
                        ]),
                      ]),
                      case edit_oauth_has_secret {
                        True ->
                          html.div([attr.class("form-field")], [
                            html.label(
                              [
                                attr.for(
                                  "edit-mcp-"
                                  <> s.name
                                  <> "-clear-oauth-client-secret",
                                ),
                              ],
                              [
                                html.input([
                                  attr.id(
                                    "edit-mcp-"
                                    <> s.name
                                    <> "-clear-oauth-client-secret",
                                  ),
                                  attr.type_("checkbox"),
                                  attr.name("clear_oauth_client_secret"),
                                  touched_input(),
                                ]),
                                html.text(" Clear saved client secret"),
                              ],
                            ),
                          ])
                        False -> element.none()
                      },
                      html.div([attr.class("form-field")], [
                        html.label(
                          [
                            attr.for(
                              "edit-mcp-" <> s.name <> "-oauth-client-secret",
                            ),
                          ],
                          [html.text("Client Secret (optional)")],
                        ),
                        html.input([
                          attr.id(
                            "edit-mcp-" <> s.name <> "-oauth-client-secret",
                          ),
                          attr.type_("password"),
                          attr.name("oauth_client_secret"),
                          attr.value(""),
                          attr.autocomplete("new-password"),
                          attr.placeholder(case edit_oauth_has_secret {
                            True -> "Leave blank to keep saved client secret"
                            False ->
                              "Leave blank unless your provider requires one"
                          }),
                          touched_input(),
                        ]),
                        html.small([attr.class("muted")], [
                          html.text("Encrypted at rest; never shown again."),
                        ]),
                      ]),
                    ],
                  ),
                ),
              ],
            ])
        },
      ])
  }
  let body_fields =
    list.flatten([
      [
        #(
          "enabled-" <> gen,
          html.div([attr.class("form-field")], [
            html.label(
              [
                attr.class("checkbox-field"),
                attr.for("edit-mcp-" <> s.name <> "-enabled"),
              ],
              [
                html.input([
                  attr.id("edit-mcp-" <> s.name <> "-enabled"),
                  attr.type_("checkbox"),
                  attr.role("switch"),
                  attr.name("enabled"),
                  attr.checked(s.enabled),
                  attr.data("editor-autofocus", ""),
                  touched_input(),
                ]),
                html.text(" Enable " <> s.name),
              ],
            ),
          ]),
        ),
        #(
          "transport-timeout-pair-" <> gen,
          html.div([attr.class("form-grid-2")], [
            html.div([attr.class("form-field")], [
              html.label([attr.for("edit-mcp-" <> s.name <> "-transport")], [
                html.text("Transport"),
              ]),
              html.select(
                [
                  attr.id("edit-mcp-" <> s.name <> "-transport"),
                  attr.name("transport"),
                  mcp_edit_transport_change(),
                ],
                [
                  html.option(
                    [
                      attr.value("stdio"),
                      attr.selected(active_transport == StdioTransport),
                    ],
                    "Stdio (local subprocess)",
                  ),
                  html.option(
                    [
                      attr.value("http"),
                      attr.selected(active_transport == HttpTransport),
                    ],
                    "HTTP (remote server)",
                  ),
                ],
              ),
              case active_transport != stored_transport {
                True ->
                  html.small([attr.class("muted")], [
                    html.text(case active_transport {
                      HttpTransport ->
                        "Switching to HTTP clears any saved stdio environment variables."
                      StdioTransport ->
                        case existing_auth_mode {
                          OAuth ->
                            "Switching to Stdio clears any saved HTTP headers and OAuth credentials."
                          StaticHeaders ->
                            "Switching to Stdio clears any saved HTTP headers."
                        }
                    }),
                  ])
                False -> element.none()
              },
            ]),
            html.div([attr.class("form-field")], [
              html.label([attr.for("edit-mcp-" <> s.name <> "-timeout")], [
                html.text("Timeout override (ms, optional)"),
              ]),
              html.input([
                attr.id("edit-mcp-" <> s.name <> "-timeout"),
                attr.type_("number"),
                attr.name("timeout_ms"),
                attr.value(timeout_val),
                attr.placeholder("Default"),
                touched_input(),
                ..invalid_field_attrs(
                  option.is_some(timeout_err),
                  "edit-mcp-" <> s.name <> "-timeout-err",
                )
              ]),
              field_error("edit-mcp-" <> s.name <> "-timeout-err", timeout_err),
            ]),
          ]),
        ),
      ],
      transport_fields,
      [
        #(
          "mcp-edit-err",
          form_error_with_id(
            Some("edit-mcp-" <> s.name <> "-error"),
            "",
            general_err,
          ),
        ),
      ],
    ])
  settings_editor_shell(
    EditorShellConfig(
      id: editor_id,
      extra_class: "",
      data_tab: None,
      title_id: title_id,
      back_label: "Back to MCP",
      title: "Edit MCP server",
      entity: Some(s.name),
      back_msg: McpEditToggled(s.name, stored_transport),
      cancel_msg: McpEditCancelled(s.name),
      cancel_id: None,
      form_id: "edit-mcp-" <> s.name <> "-form",
      on_submit: mcp_edit_submitted(
        s.name,
        stored_transport,
        active_transport,
        edit_env_keys,
        edit_header_names,
        active_auth_mode,
      ),
      submit_id: None,
      submit_label: "Save",
      submit_title: None,
      saving: saving,
      submit_disabled: saving,
      sub_tabs: None,
      discard_pending: state.discard_pending,
      summary: summary,
      summary_compact: summary_compact,
    ),
    body_fields,
  )
}

fn mcp_add_transport_change() -> attr.Attribute(Msg) {
  event.on_change(fn(raw) {
    McpAddTransportChanged(parse_transport_kind(raw, StdioTransport))
  })
}

fn mcp_add_auth_mode_change() -> attr.Attribute(Msg) {
  event.on_change(fn(raw) {
    McpAddAuthModeChanged(parse_http_auth_mode(raw, StaticHeaders))
  })
}

fn mcp_edit_transport_change() -> attr.Attribute(Msg) {
  event.on_change(fn(raw) {
    McpEditTransportChanged(parse_transport_kind(raw, StdioTransport))
  })
}

fn mcp_edit_auth_mode_change() -> attr.Attribute(Msg) {
  event.on_change(fn(raw) {
    McpEditAuthModeChanged(parse_http_auth_mode(raw, StaticHeaders))
  })
}

fn parse_transport_kind(raw: String, fallback: TransportKind) -> TransportKind {
  case string.trim(raw) {
    "stdio" -> StdioTransport
    "http" -> HttpTransport
    _ -> fallback
  }
}

fn parse_http_auth_mode(raw: String, fallback: HttpAuthMode) -> HttpAuthMode {
  case string.trim(raw) {
    "headers" -> StaticHeaders
    "oauth" -> OAuth
    _ -> fallback
  }
}

fn optional_trimmed_field(
  entries: List(#(String, String)),
  key: String,
) -> Option(String) {
  case form_field(entries, key) {
    Ok(raw) ->
      case string.trim(raw) {
        "" -> None
        trimmed -> Some(trimmed)
      }
    Error(_) -> None
  }
}

fn mcp_add_submitted(
  active_transport: TransportKind,
  active_auth_mode: HttpAuthMode,
) -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    McpAddSubmitted(parse_mcp_add_form_with_auth(
      entries,
      active_transport,
      active_auth_mode,
    ))
  })
  |> server_component.include(["detail.formData"])
}

/// Pure form-data parser for the Add MCP server dialog (exported for tests).
pub fn parse_mcp_add_form(
  entries: List(#(String, String)),
  fallback_transport: TransportKind,
) -> Result(AddParams, String) {
  parse_mcp_add_form_with_auth(entries, fallback_transport, StaticHeaders)
}

fn parse_mcp_add_form_with_auth(
  entries: List(#(String, String)),
  fallback_transport: TransportKind,
  fallback_auth_mode: HttpAuthMode,
) -> Result(AddParams, String) {
  let name = form_field(entries, "name") |> result.unwrap("")
  let enabled = result.is_ok(form_field(entries, "enabled"))
  let timeout_raw = form_field(entries, "timeout_ms") |> result.unwrap("")
  let transport_kind =
    form_field(entries, "transport")
    |> result.map(parse_transport_kind(_, fallback_transport))
    |> result.unwrap(fallback_transport)
  use timeout_ms <- result.try(parse_optional_timeout(timeout_raw))
  use transport <- result.try(case transport_kind {
    StdioTransport -> {
      let command = form_field(entries, "command") |> result.unwrap("")
      let args =
        form_field(entries, "args") |> result.unwrap("") |> parse_args_lines
      let env_raw = form_field(entries, "env") |> result.unwrap("")
      use env <- result.try(parse_env_lines(env_raw))
      Ok(AddStdio(command: command, args: args, env: env))
    }
    HttpTransport -> {
      let url = form_field(entries, "url") |> result.unwrap("")
      let auth_mode =
        form_field(entries, "auth_mode")
        |> result.map(parse_http_auth_mode(_, fallback_auth_mode))
        |> result.unwrap(fallback_auth_mode)
      case auth_mode {
        StaticHeaders -> {
          let headers_raw = form_field(entries, "headers") |> result.unwrap("")
          use headers <- result.try(parse_header_lines(headers_raw))
          Ok(AddHttp(
            url: url,
            headers: headers,
            auth_mode: StaticHeaders,
            oauth: None,
          ))
        }
        OAuth -> {
          let client_id = optional_trimmed_field(entries, "oauth_client_id")
          let client_secret =
            optional_trimmed_field(entries, "oauth_client_secret")
          let scopes =
            form_field(entries, "oauth_scopes")
            |> result.unwrap("")
            |> string.trim
          Ok(AddHttp(
            url: url,
            headers: dict.new(),
            auth_mode: OAuth,
            oauth: Some(OAuthConfigAdd(
              client_id: client_id,
              client_secret: client_secret,
              scopes: scopes,
            )),
          ))
        }
      }
    }
  })
  Ok(AddParams(
    name: name,
    enabled: enabled,
    transport: transport,
    timeout_ms: timeout_ms,
  ))
}

fn mcp_edit_submitted(
  name: String,
  stored_transport: TransportKind,
  active_transport: TransportKind,
  existing_env_keys: List(String),
  existing_header_names: List(String),
  existing_auth_mode: HttpAuthMode,
) -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    McpEditSubmitted(
      name,
      parse_mcp_edit_form(
        entries,
        stored_transport,
        active_transport,
        existing_env_keys,
        existing_header_names,
        existing_auth_mode,
      ),
    )
  })
  |> server_component.include(["detail.formData"])
}

/// Pure form-data parser for the Edit MCP server dialog (exported for tests).
pub fn parse_mcp_edit_form(
  entries: List(#(String, String)),
  stored_transport: TransportKind,
  active_transport: TransportKind,
  existing_env_keys: List(String),
  existing_header_names: List(String),
  existing_auth_mode: HttpAuthMode,
) -> Result(UpdateParams, String) {
  let enabled = result.is_ok(form_field(entries, "enabled"))
  let timeout_raw = form_field(entries, "timeout_ms") |> result.unwrap("")
  let target_transport =
    form_field(entries, "transport")
    |> result.map(parse_transport_kind(_, active_transport))
    |> result.unwrap(active_transport)
  use timeout_ms <- result.try(parse_optional_timeout(timeout_raw))
  use transport <- result.try(case target_transport {
    StdioTransport -> {
      let command = form_field(entries, "command") |> result.unwrap("")
      let args =
        form_field(entries, "args") |> result.unwrap("") |> parse_args_lines
      let env_raw = form_field(entries, "env") |> result.unwrap("")
      let clear_env =
        list.filter(existing_env_keys, fn(k) {
          result.is_ok(form_field(entries, "clear_env:" <> k))
        })
      use env_updates <- result.try(parse_env_lines(env_raw))
      Ok(UpdateStdio(
        command: command,
        args: args,
        env_updates: env_updates,
        clear_env: clear_env,
      ))
    }
    HttpTransport -> {
      let url = form_field(entries, "url") |> result.unwrap("")
      let auth_mode =
        form_field(entries, "auth_mode")
        |> result.map(parse_http_auth_mode(_, existing_auth_mode))
        |> result.unwrap(existing_auth_mode)
      case auth_mode {
        StaticHeaders -> {
          let headers_raw = form_field(entries, "headers") |> result.unwrap("")
          let clear_headers =
            list.filter(existing_header_names, fn(h) {
              result.is_ok(form_field(entries, "clear_header:" <> h))
            })
          use header_updates <- result.try(parse_header_lines(headers_raw))
          Ok(UpdateHttp(
            url: url,
            header_updates: header_updates,
            clear_headers: clear_headers,
            auth_mode: StaticHeaders,
            oauth: None,
          ))
        }
        OAuth -> {
          let has_oauth_fields =
            result.is_ok(form_field(entries, "oauth_client_id"))
            || result.is_ok(form_field(entries, "oauth_client_secret"))
            || result.is_ok(form_field(entries, "clear_oauth_client_secret"))
            || result.is_ok(form_field(entries, "oauth_scopes"))
          let oauth_update = case has_oauth_fields {
            False -> None
            True -> {
              let client_id = optional_trimmed_field(entries, "oauth_client_id")
              let client_secret =
                optional_trimmed_field(entries, "oauth_client_secret")
              let clear_client_secret =
                result.is_ok(form_field(entries, "clear_oauth_client_secret"))
              let scopes =
                form_field(entries, "oauth_scopes")
                |> result.unwrap("")
                |> string.trim
              Some(OAuthConfigUpdate(
                client_id: client_id,
                client_secret: client_secret,
                clear_client_secret: clear_client_secret,
                scopes: scopes,
              ))
            }
          }
          // Switching from Static headers to OAuth hides the headers editor;
          // clear any saved `Authorization` header (which OAuth forbids) while
          // preserving unrelated custom headers.
          let clear_headers =
            list.filter(existing_header_names, fn(h) {
              string.lowercase(h) == "authorization"
            })
          Ok(UpdateHttp(
            url: url,
            header_updates: dict.new(),
            clear_headers: clear_headers,
            auth_mode: OAuth,
            oauth: oauth_update,
          ))
        }
      }
    }
  })
  Ok(UpdateParams(
    enabled: enabled,
    transport: transport,
    timeout_ms: timeout_ms,
    expected_transport: Some(stored_transport),
  ))
}

/// Parse `Name: Value` HTTP header lines for the MCP HTTP add/edit forms.
pub fn parse_header_lines(raw: String) -> Result(Dict(String, String), String) {
  raw
  |> string.split("\n")
  |> list.try_fold(dict.new(), fn(acc, line) {
    let stripped = case string.ends_with(line, "\r") {
      True -> string.drop_end(line, 1)
      False -> line
    }
    case string.trim(stripped) {
      "" -> Ok(acc)
      _ ->
        case string.split_once(stripped, ":") {
          Error(Nil) -> Error("each HTTP header line must be Name: Value")
          Ok(#(raw_name, raw_val)) -> {
            let name = string.trim(raw_name)
            let val = string.trim(raw_val)
            case name {
              "" -> Error("HTTP header name must not be empty")
              _ -> {
                let lower = string.lowercase(name)
                let duplicate =
                  list.any(dict.keys(acc), fn(k) {
                    string.lowercase(k) == lower
                  })
                case duplicate {
                  True -> Error("duplicate HTTP header name: " <> name)
                  False -> Ok(dict.insert(acc, name, val))
                }
              }
            }
          }
        }
    }
  })
}

fn parse_args_lines(raw: String) -> List(String) {
  raw
  |> string.split("\n")
  |> list.map(fn(line) { string.trim_end(line) })
  |> list.filter(fn(line) { string.trim(line) != "" })
}

fn parse_env_lines(raw: String) -> Result(Dict(String, String), String) {
  raw
  |> string.split("\n")
  |> list.try_fold(dict.new(), fn(acc, line) {
    let stripped = case string.ends_with(line, "\r") {
      True -> string.drop_end(line, 1)
      False -> line
    }
    case string.trim(stripped) {
      "" -> Ok(acc)
      _ ->
        case string.split_once(stripped, "=") {
          Error(Nil) ->
            Error("each environment variable line must be KEY=VALUE")
          Ok(#(raw_key, val)) -> {
            let key = string.trim(raw_key)
            case key {
              "" -> Error("environment variable key must not be empty")
              _ ->
                case dict.get(acc, key) {
                  Ok(_) -> Error("duplicate environment variable key: " <> key)
                  Error(Nil) -> Ok(dict.insert(acc, key, val))
                }
            }
          }
        }
    }
  })
}

fn parse_optional_timeout(raw: String) -> Result(Option(Int), String) {
  case string.trim(raw) {
    "" -> Ok(None)
    trimmed ->
      case int.parse(trimmed) {
        Ok(ms) -> Ok(Some(ms))
        Error(Nil) -> Error("timeout must be an integer in milliseconds")
      }
  }
}

fn add_mcp_effect(
  mcp: Subject(mcp_registry.Msg),
  gen: Int,
  params: AddParams,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() { mcp_registry.add_server(mcp, params) })
      {
        Ok(Ok(info)) -> Ok(info)
        Ok(Error(err)) -> Error(mcp_registry.describe(err))
        Error(_) -> Error("MCP registry is unavailable")
      }
      dispatch(Settled(gen, McpAdded(outcome)))
    })
    Nil
  })
}

fn update_mcp_effect(
  mcp: Subject(mcp_registry.Msg),
  gen: Int,
  name: String,
  params: UpdateParams,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() { mcp_registry.update_server(mcp, name, params) })
      {
        Ok(Ok(info)) -> Ok(info)
        Ok(Error(err)) -> Error(mcp_registry.describe(err))
        Error(_) -> Error("MCP registry is unavailable")
      }
      dispatch(Settled(gen, McpUpdated(name, outcome)))
    })
    Nil
  })
}

fn toggle_mcp_effect(
  mcp: Subject(mcp_registry.Msg),
  gen: Int,
  name: String,
  enabled: Bool,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() { mcp_registry.set_enabled(mcp, name, enabled) })
      {
        Ok(Ok(info)) -> Ok(info)
        Ok(Error(err)) -> Error(mcp_registry.describe(err))
        Error(_) -> Error("MCP registry is unavailable")
      }
      dispatch(Settled(gen, McpToggled(name, enabled, outcome)))
    })
    Nil
  })
}

fn delete_mcp_effect(
  mcp: Subject(mcp_registry.Msg),
  gen: Int,
  name: String,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() { mcp_registry.delete_server(mcp, name) })
      {
        Ok(Ok(Nil)) -> Ok(Nil)
        Ok(Error(err)) -> Error(mcp_registry.describe(err))
        Error(_) -> Error("MCP registry is unavailable")
      }
      dispatch(Settled(gen, McpDeleted(name, outcome)))
    })
    Nil
  })
}

fn disconnect_mcp_oauth_effect(
  mcp: Subject(mcp_registry.Msg),
  gen: Int,
  name: String,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() { mcp_registry.disconnect_oauth(mcp, name) })
      {
        Ok(Ok(info)) -> Ok(info)
        Ok(Error(err)) -> Error(mcp_registry.describe(err))
        Error(_) -> Error("MCP registry is unavailable")
      }
      dispatch(Settled(gen, McpOAuthDisconnected(name, outcome)))
    })
    Nil
  })
}

// ---------------------------------------------------------------------------
// Projects section (docs/plans/completed/projects.md, Phase 4)
// ---------------------------------------------------------------------------

fn projects_section(
  state: State,
  project_list: List(Project),
  projects_seen: LoadSeen,
) -> Element(Msg) {
  let editing_project = case state.project_edit {
    Some(slug) ->
      list.find(project_list, fn(p) { p.slug == slug }) |> option.from_result
    None -> None
  }
  html.section(
    [
      attr.id("projects-panel"),
      attr.role("tabpanel"),
      attr.aria("labelledby", "tab-projects"),
      attr.hidden(state.tab != ProjectsTab),
    ],
    case state.projects_open, editing_project {
      True, _ -> [add_project_form(state)]
      False, Some(p) -> [project_edit_form(state, p)]
      False, None -> [
        html.header([attr.class("settings-sec-head")], [
          html.div([], [
            html.h2([], [html.text("Projects")]),
            html.p([attr.class("settings-sec-sub")], [
              html.text(
                "A project gives its threads and bot DM channels a shared "
                <> "managed workspace, an optional frozen brief, and isolated "
                <> "plugin data.",
              ),
            ]),
          ]),
          html.button(
            [
              attr.id("add-project"),
              attr.type_("button"),
              attr.class("settings-add-btn"),
              attr.title("Add a new project"),
              event.on_click(ProjectAddToggled),
            ],
            [html.text("Add project")],
          ),
        ]),
        case project_list, projects_seen {
          [], Loading -> loading_line()
          [], Retrying -> loading_line()
          [], LoadFailed ->
            load_failed_row(
              "Projects could not be loaded.",
              "retry-projects-load",
              LoadRetryProjects,
            )
          [], Loaded ->
            html.p([attr.class("muted")], [
              html.text(
                "No projects yet. Add one to share a workspace and brief "
                <> "across threads.",
              ),
            ])
          projects, _ ->
            element.fragment([
              keyed.element(
                "div",
                [attr.class("provider-list project-list")],
                list.map(projects, fn(p) { #(p.slug, project_row(state, p)) }),
              ),
              ..case projects_seen {
                LoadFailed -> [
                  stale_refresh_row("retry-projects-load", LoadRetryProjects),
                ]
                _ -> []
              }
            ])
        },
      ]
    },
  )
}

fn project_row(state: State, p: Project) -> Element(Msg) {
  let slug = p.slug
  let archived = project.is_archived(p)
  let confirm_open = state.project_confirm == Some(slug)
  let archiving = state.pending_op == Some(ArchivingProject(slug))
  let restoring = state.pending_op == Some(RestoringProject(slug))
  let deleting = state.pending_op == Some(DeletingProject(slug))
  let busy = option.is_some(state.pending_op)
  let brief_preview = case string.trim(p.brief) {
    "" -> element.none()
    brief ->
      html.span([attr.class("provider-sub")], [
        html.text(case string.length(brief) > 140 {
          True -> string.slice(brief, 0, 140) <> "…"
          False -> brief
        }),
      ])
  }
  html.div(
    [attr.class("provider-row project-row"), attr.data("project-slug", slug)],
    [
      html.div([attr.class("provider-main")], [
        html.div([attr.class("provider-head")], [
          html.strong([attr.class("provider-name")], [html.text(p.name)]),
          case archived {
            True -> span_badge("off", "archived")
            False -> element.none()
          },
        ]),
        html.span([attr.class("provider-sub mono-meta")], [
          html.text("slug: " <> slug <> " · projects/" <> slug),
        ]),
        brief_preview,
      ]),
      html.div([attr.class("row-controls")], [
        settings_control(
          "Edit",
          "Edit this project",
          "Edit project " <> p.name,
          busy,
          False,
          ProjectEditToggled(slug),
          [],
        ),
        settings_control(
          case archiving, restoring, archived {
            True, _, _ -> "Archiving…"
            _, True, _ -> "Restoring…"
            _, _, True -> "Restore"
            _, _, False -> "Archive"
          },
          case archived {
            True -> "Restore this project to compose-new pickers"
            False -> "Hide this project from compose-new pickers"
          },
          case archived {
            True -> "Restore project " <> p.name
            False -> "Archive project " <> p.name
          },
          busy,
          archiving || restoring,
          ProjectArchiveToggled(slug, !archived),
          [],
        ),
        settings_danger_control(
          case deleting {
            True -> "Deleting…"
            False -> "Delete"
          },
          "Delete this project",
          "Delete project " <> p.name,
          busy,
          deleting,
          ProjectDeleteRequested(slug),
        ),
      ]),
      html.div(
        [
          attr.class("confirm-delete"),
          attr.role("status"),
          attr.aria("live", "polite"),
          attr.hidden(!confirm_open),
        ],
        [
          html.span([], [
            html.text(
              "Delete \""
              <> p.name
              <> "\"? Its threads will be archived read-only, its shared "
              <> "workspace (projects/"
              <> slug
              <> ") will be permanently deleted, and the slug cannot be reused.",
            ),
          ]),
          html.button(
            [
              attr.type_("button"),
              attr.class("danger"),
              attr.disabled(busy),
              event.on_click(ProjectDeleteConfirmed(slug, p.name)),
              ..busy_attrs(deleting)
            ],
            [
              html.text(case deleting {
                True -> "Deleting…"
                False -> "Delete project"
              }),
            ],
          ),
          keep_button(p.name, busy, ProjectDeleteCancelled),
        ],
      ),
    ],
  )
}

fn add_project_form(state: State) -> Element(Msg) {
  let gen = int.to_string(state.add_project_form_gen)
  let name_err =
    active_field_error(
      True,
      state.project_last_error,
      state.project_invalid_field,
      ProjectNameField,
    )
  let slug_err =
    active_field_error(
      True,
      state.project_last_error,
      state.project_invalid_field,
      ProjectSlugField,
    )
  let general_err =
    active_form_error(
      True,
      state.project_last_error,
      state.project_invalid_field,
    )
  let saving = state.pending_op == Some(AddingProject)
  let busy = option.is_some(state.pending_op)
  let summary = case string.trim(state.project_add_slug_draft) {
    "" -> "Workspace: projects/<slug>"
    slug -> "Workspace: projects/" <> slug
  }
  settings_editor_shell(
    EditorShellConfig(
      id: "add-project-editor",
      extra_class: "",
      data_tab: None,
      title_id: "add-project-editor-title",
      back_label: "Back to Projects",
      title: "Add project",
      entity: None,
      back_msg: ProjectAddToggled,
      cancel_msg: ProjectAddCancelled,
      cancel_id: None,
      form_id: "add-project-form",
      on_submit: project_add_submitted(),
      submit_id: None,
      submit_label: "Add project",
      submit_title: None,
      saving: saving,
      submit_disabled: busy,
      sub_tabs: None,
      discard_pending: state.discard_pending,
      summary: summary,
      summary_compact: summary,
    ),
    [
      #(
        "identity-pair",
        html.div([attr.class("form-grid-2")], [
          keyed.element("div", [attr.class("form-field")], [
            #(
              "lbl",
              html.label([attr.for("add-project-name")], [
                html.text("Name"),
                required_mark(),
              ]),
            ),
            #(
              "name-" <> gen,
              html.input([
                attr.id("add-project-name"),
                attr.type_("text"),
                attr.name("name"),
                attr.aria("required", "true"),
                attr.placeholder("e.g. Launch Q3"),
                attr.aria("label", "New project name"),
                attr.data("editor-autofocus", ""),
                event.on_input(ProjectAddNameTyped),
                ..invalid_field_attrs(
                  option.is_some(name_err),
                  "add-project-name-err",
                )
              ]),
            ),
            #("name-err", field_error("add-project-name-err", name_err)),
          ]),
          keyed.element("div", [attr.class("form-field")], [
            #(
              "lbl",
              html.label([attr.for("add-project-slug")], [
                html.text("Slug (immutable)"),
                required_mark(),
              ]),
            ),
            #(
              "slug-" <> gen,
              html.input([
                attr.id("add-project-slug"),
                attr.type_("text"),
                attr.name("slug"),
                attr.value(state.project_add_slug_draft),
                attr.aria("required", "true"),
                attr.placeholder("e.g. launch-q3"),
                attr.aria("label", "New project slug"),
                event.on_input(ProjectAddSlugTyped),
                ..invalid_field_attrs(
                  option.is_some(slug_err),
                  "add-project-slug-err",
                )
              ]),
            ),
            #(
              "slug-hint",
              html.small([attr.class("muted")], [
                html.text(
                  "Lowercase letters, digits, hyphens, or underscores. Used for "
                  <> "projects/<slug> and plugin partitioning; cannot be changed later.",
                ),
              ]),
            ),
            #("slug-err", field_error("add-project-slug-err", slug_err)),
          ]),
        ]),
      ),
      #(
        "brief-field",
        keyed.element("div", [attr.class("form-field")], [
          #(
            "lbl",
            html.label([attr.for("add-project-brief")], [
              html.text("Brief (optional)"),
            ]),
          ),
          #(
            "brief-" <> gen,
            html.textarea(
              [
                attr.id("add-project-brief"),
                attr.name("brief"),
                attr.rows(4),
                attr.placeholder(
                  "Short shared context frozen into new threads' system prompts…",
                ),
                attr.aria("label", "New project brief"),
                touched_input(),
              ],
              "",
            ),
          ),
        ]),
      ),
      #("form-err", form_error("project operation failed: ", general_err)),
    ],
  )
}

fn project_edit_form(state: State, p: Project) -> Element(Msg) {
  let slug = p.slug
  let gen = slug <> "-" <> int.to_string(state.edit_project_gen)
  let name_err =
    active_field_error(
      True,
      state.project_last_error,
      state.project_invalid_field,
      ProjectNameField,
    )
  let general_err =
    active_form_error(
      True,
      state.project_last_error,
      state.project_invalid_field,
    )
  let saving = state.pending_op == Some(EditingProject(slug))
  let busy = option.is_some(state.pending_op)
  let summary = "Slug: " <> slug <> " (immutable) · projects/" <> slug
  settings_editor_shell(
    EditorShellConfig(
      id: "edit-project-editor",
      extra_class: "",
      data_tab: None,
      title_id: "edit-project-editor-title",
      back_label: "Back to Projects",
      title: "Edit project",
      entity: Some(p.name),
      back_msg: ProjectEditToggled(slug),
      cancel_msg: ProjectEditCancelled,
      cancel_id: None,
      form_id: "edit-project-form",
      on_submit: project_edit_submitted(slug),
      submit_id: None,
      submit_label: "Save changes",
      submit_title: None,
      saving: saving,
      submit_disabled: busy,
      sub_tabs: None,
      discard_pending: state.discard_pending,
      summary: summary,
      summary_compact: "projects/" <> slug,
    ),
    [
      #(
        "name-field",
        keyed.element("div", [attr.class("form-field")], [
          #(
            "lbl",
            html.label([attr.for("edit-project-name")], [
              html.text("Name"),
              required_mark(),
            ]),
          ),
          #(
            "name-" <> gen,
            html.input([
              attr.id("edit-project-name"),
              attr.type_("text"),
              attr.name("name"),
              attr.value(p.name),
              attr.aria("required", "true"),
              attr.aria("label", "Project name"),
              attr.data("editor-autofocus", ""),
              touched_input(),
              ..invalid_field_attrs(
                option.is_some(name_err),
                "edit-project-name-err",
              )
            ]),
          ),
          #("name-err", field_error("edit-project-name-err", name_err)),
        ]),
      ),
      #(
        "brief-field",
        keyed.element("div", [attr.class("form-field")], [
          #(
            "lbl",
            html.label([attr.for("edit-project-brief")], [
              html.text("Brief (optional)"),
            ]),
          ),
          #(
            "brief-" <> gen,
            html.textarea(
              [
                attr.id("edit-project-brief"),
                attr.name("brief"),
                attr.rows(4),
                attr.placeholder(
                  "Short shared context frozen into new threads' system prompts…",
                ),
                attr.aria("label", "Project brief"),
                touched_input(),
              ],
              p.brief,
            ),
          ),
          #(
            "brief-hint",
            html.small([attr.class("muted")], [
              html.text(
                "Edits apply to new threads only; existing threads keep the "
                <> "brief frozen at creation.",
              ),
            ]),
          ),
        ]),
      ),
      #("form-err", form_error("project operation failed: ", general_err)),
    ],
  )
}

fn project_add_submitted() -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    let name = result.unwrap(form_field(entries, "name"), "")
    let slug = result.unwrap(form_field(entries, "slug"), "")
    let brief = result.unwrap(form_field(entries, "brief"), "")
    ProjectAddSubmitted(name, slug, brief)
  })
  |> server_component.include(["detail.formData"])
}

fn project_edit_submitted(slug: String) -> attr.Attribute(Msg) {
  event.on_submit(fn(entries) {
    let name = result.unwrap(form_field(entries, "name"), "")
    let brief = result.unwrap(form_field(entries, "brief"), "")
    ProjectEditSubmitted(slug, name, brief)
  })
  |> server_component.include(["detail.formData"])
}

fn project_error_field(
  err: project_registry.RegistryError,
) -> Option(ProjectField) {
  case err {
    project_registry.InvalidName -> Some(ProjectNameField)
    project_registry.InvalidSlug
    | project_registry.ReservedSlug
    | project_registry.DuplicateSlug -> Some(ProjectSlugField)
    project_registry.Unknown
    | project_registry.ReferencedBySchedules(_)
    | project_registry.StoreFailed(_) -> None
  }
}

fn create_project_effect(
  projects: Subject(project_registry.Msg),
  params: ProjectParams,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() { project_registry.create_project(projects, params) })
      {
        Ok(res) -> res
        Error(_) ->
          Error(project_registry.StoreFailed("project registry is unavailable"))
      }
      dispatch(ProjectCreated(outcome))
    })
    Nil
  })
}

fn update_project_effect(
  projects: Subject(project_registry.Msg),
  slug: String,
  patch: ProjectUpdate,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() {
          project_registry.update_project(projects, slug, patch)
        })
      {
        Ok(res) -> res
        Error(_) ->
          Error(project_registry.StoreFailed("project registry is unavailable"))
      }
      dispatch(ProjectEdited(slug, outcome))
    })
    Nil
  })
}

fn archive_project_effect(
  projects: Subject(project_registry.Msg),
  slug: String,
  archive: Bool,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() {
          case archive {
            True -> project_registry.archive_project(projects, slug)
            False -> project_registry.restore_project(projects, slug)
          }
        })
      {
        Ok(res) -> res
        Error(_) ->
          Error(project_registry.StoreFailed("project registry is unavailable"))
      }
      dispatch(ProjectArchiveUpdated(slug, archive, outcome))
    })
    Nil
  })
}

fn delete_project_effect(
  projects: Subject(project_registry.Msg),
  slug: String,
  name: String,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() { project_registry.delete_project(projects, slug) })
      {
        Ok(Ok(_)) -> ProjectDeletedOk(slug, name)
        Ok(Error(err)) -> ProjectDeleteFailed(slug, err)
        Error(_) ->
          ProjectDeleteFailed(
            slug,
            project_registry.StoreFailed("project registry is unavailable"),
          )
      }
      dispatch(outcome)
    })
    Nil
  })
}

// ---------------------------------------------------------------------------
// Skills section & bot skill picker (`docs/plans/skills.md`, Phase 1)
// ---------------------------------------------------------------------------

fn bot_skills_picker(
  state: State,
  skill_list: List(SkillView),
  skills_seen: LoadSeen,
  id_prefix: String,
  err: Option(String),
) -> Element(Msg) {
  let is_chat_only =
    state.bot_tools_custom
    && state.bot_tools_picked == []
    && state.bot_mcp_picked == []
  html.fieldset([attr.class("tool-picker skill-picker")], [
    html.legend([], [html.text("Skills")]),
    case is_chat_only {
      True ->
        html.p([attr.class("muted")], [
          html.text(
            "Chat-only bots (0 tools selected) cannot enable skills. Switch Tools back to Default or select at least one tool to attach skills.",
          ),
        ])
      False ->
        html.div([attr.class("form-field")], [
          html.label([attr.for(id_prefix <> "-mode")], [
            html.text("Skill mode"),
          ]),
          html.select(
            [
              attr.id(id_prefix <> "-mode"),
              attr.aria("label", "Bot skill mode"),
              event.on_change(fn(raw) {
                case bot.skill_mode_from_string(raw) {
                  Ok(mode) -> BotSkillModePicked(mode)
                  Error(Nil) -> Ignored
                }
              }),
            ],
            [
              html.option(
                [
                  attr.value("selected"),
                  attr.selected(state.bot_skill_mode == bot.SkillsSelected),
                ],
                "Selected skills",
              ),
              html.option(
                [
                  attr.value("all"),
                  attr.selected(state.bot_skill_mode == bot.SkillsAll),
                ],
                "All skills (snapshots all defined skills at thread creation)",
              ),
            ],
          ),
        ])
    },
    case is_chat_only, state.bot_skill_mode {
      True, _ | False, bot.SkillsAll -> element.none()
      False, bot.SkillsSelected ->
        case skill_list, skills_seen {
          [], Loading | [], Retrying ->
            html.span([attr.class("muted")], [html.text("Loading skills…")])
          [], LoadFailed ->
            html.span([attr.class("muted")], [
              html.text("Skills could not be loaded."),
            ])
          [], Loaded ->
            html.span([attr.class("muted")], [
              html.text(
                "No skills defined yet. Add skills in Settings → Skills.",
              ),
            ])
          skills, _ ->
            html.div(
              [attr.class("tool-list")],
              list.map(skills, fn(s) {
                let checked = list.contains(state.bot_skills_picked, s.id)
                html.label([attr.class("checkbox-field tool-option")], [
                  html.input([
                    attr.type_("checkbox"),
                    attr.checked(checked),
                    attr.aria("label", "Attach skill " <> s.name),
                    event.on_click(BotSkillToggled(s.id)),
                  ]),
                  html.span([attr.class("tool-option-body")], [
                    html.span([attr.class("tool-option-head")], [
                      html.span([attr.class("tool-option-name")], [
                        html.text(s.name),
                      ]),
                      case s.read_only {
                        True ->
                          html.span([attr.class("badge tool-default-badge")], [
                            html.text("built-in"),
                          ])
                        False -> element.none()
                      },
                    ]),
                    html.span([attr.class("muted tool-option-title")], [
                      html.text(s.description),
                    ]),
                  ]),
                ])
              }),
            )
        }
    },
    field_error(id_prefix <> "-err", err),
  ])
}

fn schedules_section(
  state: State,
  bots: List(Bot),
  projects: List(Project),
  active: Bool,
) -> Element(Msg) {
  html.section(
    [
      attr.id("schedules-panel"),
      attr.class("settings-panel"),
      attr.role("tabpanel"),
      attr.aria("labelledby", "tab-schedules"),
      attr.hidden(!active),
    ],
    case state.schedules.form {
      Some(form) -> [schedule_editor(state, form, bots, projects)]
      None ->
        list.map(
          settings_schedules.view_list(state.schedules, bots, projects),
          element.map(_, SchedulesMsg),
        )
    },
  )
}

fn schedule_editor(
  state: State,
  form: settings_schedules.ScheduleForm,
  bots: List(Bot),
  projects: List(Project),
) -> Element(Msg) {
  let #(editor_id, title, entity) = case form.editing_id {
    None -> #("add-schedule-editor", "New schedule", None)
    Some(id) -> {
      let existing_name =
        list.find(state.schedules.schedules, fn(s) { s.id == id })
        |> result.map(fn(s) { s.name })
        |> option.from_result
      #("edit-schedule-editor", "Edit schedule", existing_name)
    }
  }
  let saving = settings_schedules.is_saving(state.schedules)
  let #(summary, summary_compact) = settings_schedules.form_summary(form)
  let body_children =
    settings_schedules.view_form_fields(
      form,
      bots,
      projects,
      state.schedules.timezones,
    )
    |> list.map(fn(pair) { #(pair.0, element.map(pair.1, SchedulesMsg)) })
  settings_editor_shell(
    EditorShellConfig(
      id: editor_id,
      extra_class: "schedule-editor",
      data_tab: None,
      title_id: "schedule-editor-title",
      back_label: "Back to Schedules",
      title: title,
      entity: entity,
      back_msg: ScheduleFormCloseRequested,
      cancel_msg: ScheduleFormCloseRequested,
      cancel_id: Some("schedule-form-cancel"),
      form_id: "schedule-form",
      on_submit: event.on_submit(fn(_) {
        SchedulesMsg(settings_schedules.FormSubmitted)
      }),
      submit_id: Some("schedule-form-submit"),
      submit_label: "Save schedule",
      submit_title: None,
      saving: saving,
      submit_disabled: saving,
      sub_tabs: None,
      discard_pending: state.discard_pending,
      summary: summary,
      summary_compact: summary_compact,
    ),
    body_children,
  )
}

fn skills_section(
  state: State,
  skill_list: List(SkillView),
  skills_seen: LoadSeen,
) -> Element(Msg) {
  let editing_skill = case state.skill_edit {
    Some(id) ->
      list.find(skill_list, fn(s) { s.id == id })
      |> option.from_result
    None -> None
  }
  html.section(
    [
      attr.id("skills-panel"),
      attr.role("tabpanel"),
      attr.aria("labelledby", "tab-skills"),
      attr.hidden(state.tab != SkillsTab),
    ],
    case state.skills_open, editing_skill {
      True, _ -> [add_skill_form(state)]
      False, Some(s) -> [
        case s.read_only {
          True -> skill_readonly_view(state, s)
          False -> skill_edit_form(state, s)
        },
      ]
      False, None -> [
        html.header([attr.class("settings-sec-head")], [
          html.div([], [
            html.h2([], [html.text("Skills")]),
            html.p([attr.class("settings-sec-sub")], [
              html.text(
                "Reusable markdown playbooks loaded on demand via read_skill. "
                <> "Read-only built-in skills are bundled with Nexus; Postgres "
                <> "skills can be added, edited, and deleted here.",
              ),
            ]),
          ]),
          html.button(
            [
              attr.id("add-skill"),
              attr.type_("button"),
              attr.class("settings-add-btn"),
              attr.title("Add a new skill"),
              event.on_click(SkillAddToggled),
            ],
            [html.text("Add skill")],
          ),
        ]),
        case skill_list, skills_seen {
          [], Loading | [], Retrying -> loading_line()
          [], LoadFailed ->
            load_failed_row(
              "Skills could not be loaded.",
              "retry-skills-load",
              LoadRetrySkills,
            )
          [], Loaded ->
            html.p([attr.class("muted")], [
              html.text(
                "No skills yet. Add one to give bots reusable task playbooks.",
              ),
            ])
          skills, _ ->
            element.fragment([
              keyed.element(
                "div",
                [attr.class("provider-list skill-list")],
                list.map(skills, fn(s) { #(s.id, skill_row(state, s)) }),
              ),
              ..case skills_seen {
                LoadFailed -> [
                  stale_refresh_row("retry-skills-load", LoadRetrySkills),
                ]
                _ -> []
              }
            ])
        },
      ]
    },
  )
}

fn skill_row(state: State, s: SkillView) -> Element(Msg) {
  let id = s.id
  let confirm_open = state.skill_confirm == Some(id)
  let deleting = state.pending_op == Some(DeletingSkill(id))
  let busy = option.is_some(state.pending_op)
  let usage_label = case s.bot_count {
    0 -> "unused by bots"
    1 -> "1 bot"
    n -> int.to_string(n) <> " bots"
  }
  html.div([attr.class("provider-row skill-row"), attr.data("skill-id", id)], [
    html.div([attr.class("provider-main")], [
      html.div([attr.class("provider-head")], [
        html.strong([attr.class("provider-name")], [html.text(s.name)]),
        case s.read_only {
          True -> span_badge("", "read-only · built-in")
          False -> element.none()
        },
      ]),
      html.span([attr.class("provider-sub")], [html.text(s.description)]),
      html.span([attr.class("provider-sub mono-meta")], [
        html.text(id <> " · " <> usage_label),
      ]),
    ]),
    case s.read_only {
      True ->
        html.div([attr.class("row-controls")], [
          settings_control(
            "View",
            "Inspect this built-in skill and its bundled files",
            "View skill " <> s.name,
            busy,
            False,
            SkillEditToggled(id),
            [],
          ),
        ])
      False ->
        html.div([attr.class("row-controls")], [
          settings_control(
            "Edit",
            "Edit this skill",
            "Edit skill " <> s.name,
            busy,
            False,
            SkillEditToggled(id),
            [],
          ),
          settings_danger_control(
            case deleting {
              True -> "Deleting…"
              False -> "Delete"
            },
            "Delete this skill",
            "Delete skill " <> s.name,
            busy,
            deleting,
            SkillDeleteRequested(id),
          ),
        ])
    },
    case s.read_only {
      True -> element.none()
      False ->
        html.div(
          [
            attr.class("confirm-delete"),
            attr.role("status"),
            attr.aria("live", "polite"),
            attr.hidden(!confirm_open),
          ],
          [
            html.span([], [
              html.text(case s.bot_count {
                0 -> "Delete \"" <> s.name <> "\"?"
                1 ->
                  "Delete \""
                  <> s.name
                  <> "\"? It is currently assigned to 1 bot and will be detached."
                n ->
                  "Delete \""
                  <> s.name
                  <> "\"? It is currently assigned to "
                  <> int.to_string(n)
                  <> " bots and will be detached."
              }),
            ]),
            html.button(
              [
                attr.type_("button"),
                attr.class("danger"),
                attr.disabled(busy),
                event.on_click(SkillDeleteConfirmed(id, s.name)),
                ..busy_attrs(deleting)
              ],
              [
                html.text(case deleting {
                  True -> "Deleting…"
                  False -> "Delete skill"
                }),
              ],
            ),
            keep_button(s.name, busy, SkillDeleteCancelled),
          ],
        )
    },
  ])
}

fn add_skill_form(state: State) -> Element(Msg) {
  let gen = int.to_string(state.add_skill_form_gen)
  let name_err =
    active_field_error(
      True,
      state.skill_last_error,
      state.skill_invalid_field,
      SkillNameField,
    )
  let desc_err =
    active_field_error(
      True,
      state.skill_last_error,
      state.skill_invalid_field,
      SkillDescriptionField,
    )
  let body_err =
    active_field_error(
      True,
      state.skill_last_error,
      state.skill_invalid_field,
      SkillBodyField,
    )
  let general_err =
    active_form_error(True, state.skill_last_error, state.skill_invalid_field)
  let saving = state.pending_op == Some(AddingSkill)
  let busy = option.is_some(state.pending_op)
  settings_editor_shell(
    EditorShellConfig(
      id: "add-skill-editor",
      extra_class: "",
      data_tab: None,
      title_id: "add-skill-editor-title",
      back_label: "Back to Skills",
      title: "Add skill",
      entity: None,
      back_msg: SkillAddToggled,
      cancel_msg: SkillAddCancelled,
      cancel_id: None,
      form_id: "add-skill-form",
      on_submit: skill_add_submitted(),
      submit_id: None,
      submit_label: "Add skill",
      submit_title: None,
      saving: saving,
      submit_disabled: busy,
      sub_tabs: None,
      discard_pending: state.discard_pending,
      summary: "Loaded on demand via read_skill",
      summary_compact: "read_skill",
    ),
    [
      #(
        "name",
        keyed.element("div", [attr.class("form-field")], [
          #(
            "lbl",
            html.label([attr.for("add-skill-name")], [
              html.text("Slug name"),
              required_mark(),
            ]),
          ),
          #(
            "name-" <> gen,
            html.input([
              attr.id("add-skill-name"),
              attr.type_("text"),
              attr.name("name"),
              attr.aria("required", "true"),
              attr.placeholder("e.g. code-review"),
              attr.data("editor-autofocus", ""),
              event.on_input(fn(_) { DialogTouched }),
              ..invalid_field_attrs(
                option.is_some(name_err),
                "add-skill-name-err",
              )
            ]),
          ),
          #("name-err", field_error("add-skill-name-err", name_err)),
        ]),
      ),
      #(
        "description",
        keyed.element("div", [attr.class("form-field")], [
          #(
            "lbl",
            html.label([attr.for("add-skill-description")], [
              html.text("Description"),
              required_mark(),
            ]),
          ),
          #(
            "desc-" <> gen,
            html.input([
              attr.id("add-skill-description"),
              attr.type_("text"),
              attr.name("description"),
              attr.aria("required", "true"),
              attr.placeholder("One-line summary shown in <available_skills>"),
              event.on_input(fn(_) { DialogTouched }),
              ..invalid_field_attrs(
                option.is_some(desc_err),
                "add-skill-desc-err",
              )
            ]),
          ),
          #("desc-err", field_error("add-skill-desc-err", desc_err)),
        ]),
      ),
      #(
        "body",
        keyed.element("div", [attr.class("form-field")], [
          #(
            "lbl",
            html.label([attr.for("add-skill-body")], [
              html.text("Instructions (Markdown)"),
              required_mark(),
            ]),
          ),
          #(
            "body-" <> gen,
            html.textarea(
              [
                attr.id("add-skill-body"),
                attr.name("body"),
                attr.rows(12),
                attr.class("mono-input"),
                attr.aria("required", "true"),
                attr.placeholder("# Skill instructions..."),
                event.on_input(fn(_) { DialogTouched }),
                ..invalid_field_attrs(
                  option.is_some(body_err),
                  "add-skill-body-err",
                )
              ],
              "",
            ),
          ),
          #("body-err", field_error("add-skill-body-err", body_err)),
        ]),
      ),
      #("form-err", form_error("skill operation failed: ", general_err)),
    ],
  )
}

fn skill_edit_form(state: State, s: SkillView) -> Element(Msg) {
  let gen = int.to_string(state.edit_skill_gen)
  let name_err =
    active_field_error(
      True,
      state.skill_last_error,
      state.skill_invalid_field,
      SkillNameField,
    )
  let desc_err =
    active_field_error(
      True,
      state.skill_last_error,
      state.skill_invalid_field,
      SkillDescriptionField,
    )
  let body_err =
    active_field_error(
      True,
      state.skill_last_error,
      state.skill_invalid_field,
      SkillBodyField,
    )
  let general_err =
    active_form_error(True, state.skill_last_error, state.skill_invalid_field)
  let saving = state.pending_op == Some(EditingSkill(s.id))
  let busy = option.is_some(state.pending_op)
  settings_editor_shell(
    EditorShellConfig(
      id: "edit-skill-editor",
      extra_class: "",
      data_tab: None,
      title_id: "edit-skill-editor-title",
      back_label: "Back to Skills",
      title: "Edit skill",
      entity: Some(s.name),
      back_msg: SkillEditToggled(s.id),
      cancel_msg: SkillEditCancelled,
      cancel_id: None,
      form_id: "edit-skill-form",
      on_submit: skill_edit_submitted(s.id),
      submit_id: None,
      submit_label: "Save changes",
      submit_title: None,
      saving: saving,
      submit_disabled: busy,
      sub_tabs: None,
      discard_pending: state.discard_pending,
      summary: "ID: " <> s.id,
      summary_compact: s.id,
    ),
    [
      #(
        "name",
        keyed.element("div", [attr.class("form-field")], [
          #(
            "lbl",
            html.label([attr.for("edit-skill-name")], [
              html.text("Slug name"),
              required_mark(),
            ]),
          ),
          #(
            "name-" <> gen,
            html.input([
              attr.id("edit-skill-name"),
              attr.type_("text"),
              attr.name("name"),
              attr.value(s.name),
              attr.aria("required", "true"),
              attr.data("editor-autofocus", ""),
              event.on_input(fn(_) { DialogTouched }),
              ..invalid_field_attrs(
                option.is_some(name_err),
                "edit-skill-name-err",
              )
            ]),
          ),
          #("name-err", field_error("edit-skill-name-err", name_err)),
        ]),
      ),
      #(
        "description",
        keyed.element("div", [attr.class("form-field")], [
          #(
            "lbl",
            html.label([attr.for("edit-skill-description")], [
              html.text("Description"),
              required_mark(),
            ]),
          ),
          #(
            "desc-" <> gen,
            html.input([
              attr.id("edit-skill-description"),
              attr.type_("text"),
              attr.name("description"),
              attr.value(s.description),
              attr.aria("required", "true"),
              event.on_input(fn(_) { DialogTouched }),
              ..invalid_field_attrs(
                option.is_some(desc_err),
                "edit-skill-desc-err",
              )
            ]),
          ),
          #("desc-err", field_error("edit-skill-desc-err", desc_err)),
        ]),
      ),
      #(
        "body",
        keyed.element("div", [attr.class("form-field")], [
          #(
            "lbl",
            html.label([attr.for("edit-skill-body")], [
              html.text("Instructions (Markdown)"),
              required_mark(),
            ]),
          ),
          #(
            "body-" <> gen,
            html.textarea(
              [
                attr.id("edit-skill-body"),
                attr.name("body"),
                attr.rows(12),
                attr.class("mono-input"),
                attr.aria("required", "true"),
                event.on_input(fn(_) { DialogTouched }),
                ..invalid_field_attrs(
                  option.is_some(body_err),
                  "edit-skill-body-err",
                )
              ],
              s.body,
            ),
          ),
          #("body-err", field_error("edit-skill-body-err", body_err)),
        ]),
      ),
      #("bundled-files", skill_bundled_files_section(state, s)),
      #("form-err", form_error("skill operation failed: ", general_err)),
    ],
  )
}

fn skill_readonly_view(state: State, s: SkillView) -> Element(Msg) {
  html.div(
    [
      attr.id("view-skill-editor"),
      attr.class("settings-editor"),
      attr.role("region"),
      attr.attribute("data-settings-editor", "true"),
      attr.aria("labelledby", "view-skill-editor-title"),
    ],
    [
      html.header([attr.class("settings-editor-head")], [
        html.div([attr.class("settings-editor-nav")], [
          html.button(
            [
              attr.type_("button"),
              attr.class("settings-editor-back"),
              attr.attribute("data-editor-back", "true"),
              event.on_click(SkillEditToggled(s.id)),
            ],
            [
              html.span([attr.aria("hidden", "true")], [html.text("←")]),
              html.text(" Back to Skills"),
            ],
          ),
        ]),
        html.div([attr.class("settings-editor-title-row")], [
          html.h2([attr.id("view-skill-editor-title")], [html.text(s.name)]),
          span_badge("", "read-only · built-in"),
        ]),
        html.p([attr.class("settings-sec-sub")], [html.text(s.description)]),
      ]),
      html.div([attr.class("form-field")], [
        html.h3([attr.class("skill-sub-heading")], [
          html.text("Instructions (read-only)"),
        ]),
        html.pre(
          [
            attr.class("skill-file-pre"),
            attr.attribute("tabindex", "0"),
            attr.role("region"),
            attr.aria("label", "Skill instructions"),
          ],
          [html.text(s.body)],
        ),
      ]),
      skill_bundled_files_section(state, s),
    ],
  )
}

fn skill_bundled_files_section(state: State, s: SkillView) -> Element(Msg) {
  let busy = option.is_some(state.pending_op)
  let saving_file = case state.pending_op {
    Some(SavingSkillFile(sid, _)) if sid == s.id -> True
    _ -> False
  }
  let adding_new =
    state.skill_file_editor_open
    && !state.skill_file_edit_existing
    && !s.read_only
  let file_err_active = option.is_some(state.skill_file_error)
  html.div([attr.class("form-field skill-files-section")], [
    html.div([attr.class("skill-files-head")], [
      html.h3([attr.class("skill-sub-heading")], [
        html.text(
          "Bundled files"
          <> case state.skill_files_loading {
            True -> ""
            False ->
              " (" <> int.to_string(list.length(state.skill_files)) <> ")"
          },
        ),
      ]),
      case s.read_only {
        True -> element.none()
        False ->
          html.button(
            [
              attr.id("add-skill-file"),
              attr.type_("button"),
              attr.class(case adding_new {
                True -> "settings-add-btn on"
                False -> "settings-add-btn"
              }),
              attr.disabled(busy),
              event.on_click(case adding_new {
                True -> SkillFileEditorCancelled
                False -> SkillFileNewClicked
              }),
            ],
            [
              html.text(case adding_new {
                True -> "Cancel"
                False -> "Add file"
              }),
            ],
          )
      },
    ]),
    field_error("skill-file-err", state.skill_file_error),
    case adding_new {
      False -> element.none()
      True ->
        html.div(
          [attr.id("skill-file-editor"), attr.class("skill-file-new-panel")],
          [
            html.div([attr.class("form-field")], [
              html.label([attr.for("skill-file-path")], [
                html.text("Relative path"),
                required_mark(),
              ]),
              html.input([
                attr.id("skill-file-path"),
                attr.type_("text"),
                attr.value(state.skill_file_path_draft),
                attr.aria("required", "true"),
                attr.placeholder("e.g. references/api.md or scripts/check.sh"),
                event.on_input(SkillFilePathChanged),
                ..invalid_field_attrs(file_err_active, "skill-file-err")
              ]),
            ]),
            html.label([attr.class("checkbox-field")], [
              html.input([
                attr.id("skill-file-executable"),
                attr.type_("checkbox"),
                attr.checked(state.skill_file_executable_draft),
                event.on_check(SkillFileExecutableChanged),
              ]),
              html.text("Executable script (+x)"),
            ]),
            html.div([attr.class("form-field")], [
              html.label([attr.for("skill-file-content")], [
                html.text("File content (UTF-8 text)"),
              ]),
              html.textarea(
                [
                  attr.id("skill-file-content"),
                  attr.rows(8),
                  attr.class("mono-input"),
                  event.on_input(SkillFileContentChanged),
                  ..invalid_field_attrs(file_err_active, "skill-file-err")
                ],
                state.skill_file_content_draft,
              ),
            ]),
            html.div([attr.class("row-controls")], [
              html.button(
                [
                  attr.id("save-skill-file"),
                  attr.type_("button"),
                  attr.disabled(busy),
                  event.on_click(SkillFileSaveClicked(s.id)),
                  ..busy_attrs(saving_file)
                ],
                [
                  html.text(case saving_file {
                    True -> "Saving…"
                    False -> "Save file"
                  }),
                ],
              ),
              html.button(
                [
                  attr.id("cancel-skill-file"),
                  attr.type_("button"),
                  event.on_click(SkillFileEditorCancelled),
                ],
                [html.text("Cancel")],
              ),
            ]),
          ],
        )
    },
    case state.skill_files_loading, state.skill_files {
      True, _ ->
        html.p([attr.class("muted")], [html.text("Loading bundled files…")])
      False, [] ->
        html.p([attr.class("muted")], [
          html.text(
            "No bundled resource files yet (e.g. references/api.md, scripts/check.sh).",
          ),
        ])
      False, files ->
        keyed.element(
          "div",
          [attr.class("skill-file-list")],
          list.map(files, fn(f) {
            let deleting =
              state.pending_op == Some(DeletingSkillFile(s.id, f.path))
            let confirm_open = state.skill_file_confirm == Some(f.path)
            let is_open =
              state.skill_file_editor_open
              && state.skill_file_edit_existing
              && state.skill_file_path_draft == f.path
            #(
              f.path,
              html.div(
                [
                  attr.class(case is_open {
                    True -> "skill-file-item is-open"
                    False -> "skill-file-item"
                  }),
                  attr.data("skill-file-path", f.path),
                ],
                [
                  html.div([attr.class("skill-file-row")], [
                    html.button(
                      list.flatten([
                        [
                          attr.type_("button"),
                          attr.class("skill-file-toggle"),
                          attr.aria("expanded", case is_open {
                            True -> "true"
                            False -> "false"
                          }),
                          attr.title(case is_open {
                            True -> "Collapse " <> f.path
                            False -> "Open " <> f.path
                          }),
                          event.on_click(SkillFileEditClicked(f.path)),
                        ],
                        case is_open {
                          True -> [attr.aria("controls", "skill-file-editor")]
                          False -> []
                        },
                      ]),
                      [
                        html.span(
                          [
                            attr.class("skill-file-chev"),
                            attr.aria("hidden", "true"),
                          ],
                          [
                            html.text(case is_open {
                              True -> "▾"
                              False -> "▸"
                            }),
                          ],
                        ),
                        html.span([attr.class("skill-file-path-label")], [
                          html.text(f.path),
                        ]),
                        case f.executable {
                          True -> span_badge("ok", "+x")
                          False -> element.none()
                        },
                      ],
                    ),
                    case f.read_only {
                      True -> element.none()
                      False ->
                        html.div([attr.class("skill-file-actions")], [
                          settings_danger_control(
                            case deleting {
                              True -> "Deleting…"
                              False -> "Delete"
                            },
                            "Delete " <> f.path,
                            "Delete skill file " <> f.path,
                            busy,
                            deleting,
                            SkillFileDeleteRequested(f.path),
                          ),
                        ])
                    },
                  ]),
                  case f.read_only {
                    True -> element.none()
                    False ->
                      html.div(
                        [
                          attr.class("confirm-delete"),
                          attr.role("status"),
                          attr.aria("live", "polite"),
                          attr.hidden(!confirm_open),
                        ],
                        [
                          html.span([], [
                            html.text("Delete \"" <> f.path <> "\"?"),
                          ]),
                          html.button(
                            [
                              attr.type_("button"),
                              attr.class("danger"),
                              attr.disabled(busy),
                              event.on_click(SkillFileDeleteConfirmed(
                                s.id,
                                f.path,
                              )),
                              ..busy_attrs(deleting)
                            ],
                            [
                              html.text(case deleting {
                                True -> "Deleting…"
                                False -> "Delete file"
                              }),
                            ],
                          ),
                          keep_button(f.path, busy, SkillFileDeleteCancelled),
                        ],
                      )
                  },
                  case is_open {
                    False -> element.none()
                    True ->
                      case f.read_only {
                        True ->
                          html.div(
                            [
                              attr.id("skill-file-editor"),
                              attr.class("skill-file-panel"),
                            ],
                            [
                              html.pre(
                                [
                                  attr.class("skill-file-pre"),
                                  attr.attribute("tabindex", "0"),
                                  attr.role("region"),
                                  attr.aria("label", "Content of " <> f.path),
                                ],
                                [html.text(f.content)],
                              ),
                            ],
                          )
                        False ->
                          html.div(
                            [
                              attr.id("skill-file-editor"),
                              attr.class("skill-file-panel"),
                            ],
                            [
                              html.label([attr.class("checkbox-field")], [
                                html.input([
                                  attr.id("skill-file-executable"),
                                  attr.type_("checkbox"),
                                  attr.checked(
                                    state.skill_file_executable_draft,
                                  ),
                                  event.on_check(SkillFileExecutableChanged),
                                ]),
                                html.text("Executable script (+x)"),
                              ]),
                              html.textarea(
                                [
                                  attr.id("skill-file-content"),
                                  attr.rows(8),
                                  attr.class("mono-input"),
                                  attr.aria("label", "Content of " <> f.path),
                                  event.on_input(SkillFileContentChanged),
                                  ..invalid_field_attrs(
                                    file_err_active,
                                    "skill-file-err",
                                  )
                                ],
                                state.skill_file_content_draft,
                              ),
                              html.div([attr.class("row-controls")], [
                                html.button(
                                  [
                                    attr.id("save-skill-file"),
                                    attr.type_("button"),
                                    attr.disabled(busy),
                                    event.on_click(SkillFileSaveClicked(s.id)),
                                    ..busy_attrs(saving_file)
                                  ],
                                  [
                                    html.text(case saving_file {
                                      True -> "Saving…"
                                      False -> "Save file"
                                    }),
                                  ],
                                ),
                                html.button(
                                  [
                                    attr.id("cancel-skill-file"),
                                    attr.type_("button"),
                                    event.on_click(SkillFileEditorCancelled),
                                  ],
                                  [html.text("Cancel")],
                                ),
                              ]),
                            ],
                          )
                      }
                  },
                ],
              ),
            )
          }),
        )
    },
  ])
}

fn skill_add_submitted() -> attr.Attribute(Msg) {
  event.on_submit(fn(fields) {
    let name = result.unwrap(form_field(fields, "name"), "")
    let description = result.unwrap(form_field(fields, "description"), "")
    let body = result.unwrap(form_field(fields, "body"), "")
    SkillAddSubmitted(name, description, body)
  })
  |> server_component.include(["detail.formData"])
}

fn skill_edit_submitted(id: String) -> attr.Attribute(Msg) {
  event.on_submit(fn(fields) {
    let name = result.unwrap(form_field(fields, "name"), "")
    let description = result.unwrap(form_field(fields, "description"), "")
    let body = result.unwrap(form_field(fields, "body"), "")
    SkillEditSubmitted(id, name, description, body)
  })
  |> server_component.include(["detail.formData"])
}

fn skill_error_field(
  error: skill_registry.RegistryError,
) -> Option(SkillField) {
  case error {
    skill_registry.InvalidName
    | skill_registry.DuplicateName
    | skill_registry.ReservedName -> Some(SkillNameField)
    skill_registry.InvalidDescription | skill_registry.DescriptionTooLong ->
      Some(SkillDescriptionField)
    skill_registry.InvalidBody | skill_registry.BodyTooLarge(_) ->
      Some(SkillBodyField)
    skill_registry.Unknown
    | skill_registry.ReadOnly
    | skill_registry.InvalidPath
    | skill_registry.FileTooLarge(_)
    | skill_registry.TooManyFiles(_)
    | skill_registry.FilesTotalTooLarge(_)
    | skill_registry.FileNotFound
    | skill_registry.InvalidImport(_)
    | skill_registry.StoreFailed(_) -> None
  }
}

fn create_skill_effect(
  skills: Subject(skill_registry.Msg),
  params: SkillParams,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() { skill_registry.create(skills, params) })
      {
        Ok(res) -> res
        Error(_) ->
          Error(skill_registry.StoreFailed("skill registry is unavailable"))
      }
      dispatch(SkillCreated(outcome))
    })
    Nil
  })
}

fn update_skill_effect(
  skills: Subject(skill_registry.Msg),
  id: String,
  patch: SkillUpdate,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() { skill_registry.update(skills, id, patch) })
      {
        Ok(res) -> res
        Error(_) ->
          Error(skill_registry.StoreFailed("skill registry is unavailable"))
      }
      dispatch(SkillEdited(id, outcome))
    })
    Nil
  })
}

fn delete_skill_effect(
  skills: Subject(skill_registry.Msg),
  id: String,
  name: String,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() { skill_registry.delete(skills, id) })
      {
        Ok(Ok(Nil)) -> SkillDeletedOk(id, name)
        Ok(Error(err)) -> SkillDeleteFailed(id, err)
        Error(_) ->
          SkillDeleteFailed(
            id,
            skill_registry.StoreFailed("skill registry is unavailable"),
          )
      }
      dispatch(outcome)
    })
    Nil
  })
}

fn list_skill_files_effect(
  skills: Subject(skill_registry.Msg),
  skill_id: String,
  gen: Int,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() { skill_registry.list_files(skills, skill_id) })
      {
        Ok(res) -> res
        Error(_) ->
          Error(skill_registry.StoreFailed("skill registry is unavailable"))
      }
      dispatch(SkillFilesLoaded(skill_id, gen, outcome))
    })
    Nil
  })
}

fn upsert_skill_file_effect(
  skills: Subject(skill_registry.Msg),
  skill_id: String,
  input: SkillFileInput,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() {
          skill_registry.upsert_file(skills, skill_id, input)
        })
      {
        Ok(res) -> res
        Error(_) ->
          Error(skill_registry.StoreFailed("skill registry is unavailable"))
      }
      dispatch(SkillFileSaved(skill_id, outcome))
    })
    Nil
  })
}

fn delete_skill_file_effect(
  skills: Subject(skill_registry.Msg),
  skill_id: String,
  path: String,
) -> Effect(Msg) {
  effect.from(fn(dispatch) {
    process.spawn_unlinked(fn() {
      let outcome = case
        rescue.rescue(fn() {
          skill_registry.delete_file(skills, skill_id, path)
        })
      {
        Ok(res) -> res
        Error(_) ->
          Error(skill_registry.StoreFailed("skill registry is unavailable"))
      }
      dispatch(SkillFileDeleted(skill_id, path, outcome))
    })
    Nil
  })
}
