%% The MCP stdio transport FFI (plugin-api plan Phase 2).
%%
%% Three tiny leaves over erlang's port machinery, kept out of Gleam
%% because ports have no Gleam-side API in the pinned packages:
%%
%% - open_port/3: spawn the MCP server child (`{spawn_executable, Cmd}`
%%   — a relative name is resolved through PATH) with its stdio wired
%%   to the port (use_stdio), binary mode (frames arrive as
%%   `{Port, {data, Bytes}}`), and exit_status so the external
%%   process's death arrives as `{Port, {exit_status, Code}}` instead
%%   of an exit signal (the adapter actor then degrades honestly; it
%%   is never crash-linked to an external process). The child's
%%   environment is SCRUBBED through child_env/1: its configured pairs
%%   over a small passthrough allowlist, with every other variable the
%%   BEAM holds explicitly unset (jhillyerd/nexus#126).
%% - send_line/2: one newline-terminated JSON-RPC frame to the child's
%%   stdin. Newline-delimited framing per the MCP stdio transport
%%   spec; a frame MUST NOT contain embedded newlines (our encoder
%%   guarantees that — gleam_json never emits raw newlines).
%% - take_lines/1: split accumulated stdin bytes into complete lines,
%%   returning {Lines, Rest} so the adapter can bound accumulation
%%   WHILE READING (the hostile-text read cap — truncation after
%%   receipt would not bound allocation).
%% - child_env/1: the server child's environment (not a port leaf; exported
%%   so the scrub is inspectable without a spawn). OTP 27's `{env, …}`
%%   port option MERGES into the inherited BEAM environment — the old
%%   replace-all string-list form was removed — so a plain
%%   `{env, ConfiguredPairs}` handed every stdio server the whole emulator
%%   environment: DATABASE_URL, NEXUS_PG_*, NEXUS_ENCRYPTION_KEY, every
%%   API key (verified live on OTP 27.3: a canary planted via os:putenv
%%   rode straight through). The child therefore gets EXACTLY the
%%   passthrough allowlist (when set on the host) overridden by its
%%   configured pairs, with every other inherited name explicitly
%%   UNSET via `{Name, false}` — the nexus_env_ffi sandbox_env/2 rule.
%%
%% open_port/3 and send_line/2 are exception-guarded: a dead port (child
%% exited) must degrade to a result the adapter can turn into an honest
%% tool error, never crash its caller. take_lines/1 and child_env/1 have
%% no runtime failure modes — they crash only on a malformed argument, a
%% caller bug — and child_env/1 runs inside open_port/3's guard in
%% production anyway. child_env/1 is NOT pure: it snapshots the inherited
%% environment (os:getenv/0, os:getenv/1) at call time, so the same Env
%% yields a different list as the BEAM's environment changes. Never give
%% child_env/1 an empty-list "fallback": {env, []} MERGES, i.e. inherits
%% everything, and would reintroduce the very leak it exists to close.
-module(nexus_mcp_ffi).

-define(DEFAULT_PATH, "/usr/local/bin:/usr/bin:/bin").

%% The MCP-child passthrough allowlist — each name earns its place:
%%   PATH            servers spawn subprocesses (npx -> node, uvx -> python)
%%                   that resolve through it, exactly as the FFI resolved the
%%                   server itself; defaulted to ?DEFAULT_PATH when the host
%%                   has none, for the same reason resolve_command does.
%%   HOME            package managers (npm, uv, pipx, cargo) resolve caches and
%%                   config under $HOME and fail to start without it. Not a
%%                   secret, and scrubbing it buys no filesystem isolation:
%%                   the child runs as the BEAM's own UID regardless.
%%   TMPDIR          staging scratch for downloads; honoring a host-set
%%                   TMPDIR (nix, containers) is operator intent, not a leak.
%%   TZ, SSL_CERT_FILE, SSL_CERT_DIR
%%                   the nexus_env_ffi passthrough: non-secret, and the CA
%%                   paths are load-bearing for the registry TLS that npx
%%                   and uvx perform on env-configured systems (NixOS,
%%                   distroless). Anything else a server needs is the
%%                   operator's to name in its configured `env`.
-define(PASSTHROUGH_NAMES, ["PATH", "HOME", "TMPDIR", "TZ",
                            "SSL_CERT_FILE", "SSL_CERT_DIR"]).

-export([open_port/3, send_line/2, take_lines/1, child_env/1]).

-include_lib("kernel/include/file.hrl").

open_port(Command, Args, Env) ->
    try
        Port =
            erlang:open_port({spawn_executable,
                              resolve_command(unicode:characters_to_list(Command))},
                             [use_stdio,
                              binary,
                              exit_status,
                              hide,
                              {args,
                               [unicode:characters_to_list(A) || A <- Args]},
                              {env, child_env(Env)}]),
        {ok, Port}
    catch
        _:_ -> {error, <<"spawn failed">>}
    end.

%% The server child's environment: EXACTLY the passthrough allowlist
%% (when set on the host) overridden by the configured pairs, with every
%% other inherited variable explicitly unset. Precedence is
%% default < host passthrough < configured pair (maps:from_list keeps
%% the LAST duplicate), so a server config may legitimately put its own
%% PATH first — a node version manager's bin, say — while nothing the
%% BEAM merely holds ever reaches the child.
child_env(Env) ->
    Explicit =
        [{unicode:characters_to_list(K), unicode:characters_to_list(V)}
         || {K, V} <- Env],
    Allow =
        maps:from_list([{"PATH", ?DEFAULT_PATH}]
                       ++ pass_through(?PASSTHROUGH_NAMES)
                       ++ Explicit),
    Unset =
        [{Name, false}
         || Name <- inherited_env_names(),
            not maps:is_key(Name, Allow)],
    maps:to_list(Allow) ++ Unset.

%% The inherited environment's variable names (os:getenv/0 answers
%% "NAME=VALUE" strings; a leading-= split is the whole parse) and the
%% {Name, Value} pairs for each listed variable that is actually set.
%% The nexus_env_ffi rule, repeated here so each FFI stays a
%% self-contained leaf (that module re-implements resolve_command the
%% same way); both copies are pinned by their live canary tests.
inherited_env_names() ->
    [case string:split(Entry, "=", leading) of
         [Name, _Value] -> Name;
         [Name] -> Name
     end
     || Entry <- os:getenv()].

pass_through(Names) ->
    lists:filtermap(
      fun(Name) ->
              case os:getenv(Name) of
                  false -> false;
                  Value -> {true, {Name, Value}}
              end
      end,
      Names).

%% spawn_executable does NOT search PATH for a bare name, and real-world
%% MCP configs say `npx`, `uvx`, `mcp-server-...` — resolve a slash-free
%% command against the inherited PATH like a shell would (first hit wins;
%% no hit passes the bare name through, letting open_port fail as
%% loudly as before).
resolve_command(Cmd) ->
    case lists:member($/, Cmd) of
        true ->
            Cmd;
        false ->
            Path = os:getenv("PATH", ?DEFAULT_PATH),
            Dirs = string:split(Path, ":", all),
            Hit =
                lists:search(
                    fun(D) -> executable(filename:join(D, Cmd)) end,
                    Dirs
                ),
            case Hit of
                {value, D} -> filename:join(D, Cmd);
                false -> Cmd
            end
    end.

%% A PATH hit must be a REGULAR FILE with at least one execute bit set —
%% filelib:is_file/1 also matches directories and non-executable files,
%% and either would shadow a valid command later in the PATH.
executable(F) ->
    case file:read_file_info(F) of
        {ok, Info} ->
            Info#file_info.type =:= regular
            andalso (Info#file_info.mode band 8#111) =/= 0;
        _ ->
            false
    end.

%% port_command/2 with no options SUSPENDS the caller while the port
%% is busy — a server that stopped reading stdin would freeze the whole
%% adapter actor (no ListTools answers, no sibling calls, forever).
%% The nosuspend variant returns `false` instead of suspending, so a
%% wedged child degrades this one send into an honest error.
send_line(Port, Line) ->
    try
        case erlang:port_command(Port, [Line, $\n], [nosuspend]) of
            true -> {ok, nil};
            false -> {error, <<"server stdin is busy">>}
        end
    catch
        _:_ -> {error, <<"port dead">>}
    end.

%% Split complete newline-terminated frames off the head of the
%% buffer; the tail (no trailing newline yet) is the new buffer.
take_lines(Bin) ->
    Parts = binary:split(Bin, <<"\n">>, [global]),
    split_last(Parts, []).

split_last([Rest], Acc) ->
    {lists:reverse(Acc), Rest};
split_last([Line | More], Acc) ->
    split_last(More, [Line | Acc]);
split_last([], Acc) ->
    {lists:reverse(Acc), <<>>}.
