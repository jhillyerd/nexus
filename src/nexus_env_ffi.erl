%% The environment workspace FFI (environments plan Phase 1).
%%
%% Leaves over erlang's port and file machinery, kept out of Gleam
%% because ports have no Gleam-side API in the pinned packages
%% (nexus/mcp set the pattern; this FFI adds cwd and kill-tree):
%%
%% - resolve/1: PATH resolution for a bare command name (spawn_executable
%%   does NOT search PATH). First regular-file execute-bit hit wins.
%% - is_executable/1: true when a path resolves (following symlinks) to a
%%   regular file with at least one execute bit set.
%% - inherited_path/0: the BEAM's inherited PATH (or ?DEFAULT_PATH), so
%%   Gleam-side spawn planning stays pure and testable.
%% - open_port/5: spawn a child with its stdio wired to the port
%%   (use_stdio, binary, exit_status, hide, stderr_to_stdout) with a
%%   working directory ({cd, Dir}) and a SCRUBBED environment
%%   ({env, sandbox_env/2}; see below).
%% - port_os_pid/1: query the spawned child's host OS PID while the port
%%   is open (used for PID-namespace backends like `bwrap --unshare-pid`
%%   where the first-line stdout marker is an in-namespace PID and killing
%%   the host `bwrap` process lets `--die-with-parent` reap the namespace).
%% - cgroup_create/2, cgroup_cleanup/1: best-effort Linux cgroup v2
%%   transient sub-cgroup (`memory.max`, `memory.swap.max`, `pids.max`)
%%   under a systemd-delegated subtree (`Delegate=cpu memory pids`), with
%%   `cgroup.kill` + `rmdir` cleanup; returns `{error, nil}` on any host
%%   without writable delegation so the caller falls back to `prlimit`.
%% - kill_tree/2: best-effort kill of the child AND its process group.
%%   The workspace bash prints its own pid (== its process-group id when
%%   launched under setsid) as the first stdout line; the caller parses
%%   it and hands it back here. A group kill with no pgid degrades to
%%   port_close (kills the direct child only — grandchildren orphan;
%%   the documented non-setsid fallback).
%% - to_text_lossy/1: command output is ARBITRARY BYTES; a tool result
%%   is a String. Try strict UTF-8 first; on invalid sequences decode
%%   latin-1 (every byte becomes a codepoint) so no byte is silently
%%   dropped and the model still sees the shape of the output.
%% - read_confined/3, write_confined/3, list_dir_confined/3: symlink-safe
%%   local workspace file I/O (#126). Every path is resolved component-by-
%%   component against the canonical workspace directory using lstat
%%   (`file:read_link_info`) and `file:read_link` without ever stat-ing a
%%   target outside the workspace root. `read_confined` caps bytes WHILE
%%   READING and verifies the opened fd via `file:read_file_info(Fd)`
%%   (`fstat`) against the lstat `(major_device, inode)` to defeat TOCTOU
%%   swaps; `write_confined` creates missing parent directories one segment
%%   at a time and writes via an `exclusive` temp file + `file:rename`;
%%   `list_dir_confined` uses lstat and never follows escaping symlinks
%%   when deciding `/` directory suffixes.
%%
%% Every entry point is exception-guarded: a dead port or an unreadable
%% path degrades to a result the caller turns into an honest tool
%% error, never a crash of the per-turn worker.
-module(nexus_env_ffi).

-define(DEFAULT_PATH, "/usr/local/bin:/usr/bin:/bin").
-define(MAX_SYMLINK_HOPS, 40).

-export([resolve/1, is_executable/1, inherited_path/0, unique_id/0,
         with_skill_stage_lock/2, open_port/5,
         port_os_pid/1, cgroup_create/2, cgroup_cleanup/1, kill_tree/2,
         to_text_lossy/1, read_confined/3, write_confined/3,
         list_dir_confined/3, split_line/1, kill_group_marker/1,
         kill_pid_marker/1]).

-include_lib("kernel/include/file.hrl").

%% PATH resolution (the nexus_mcp_ffi rule): a slash-free name is
%% resolved against the inherited PATH; a slash-ful name passes
%% through. A hit must be a REGULAR FILE with an execute bit.
resolve(Name) ->
    Cmd = unicode:characters_to_list(Name),
    try
        case lists:member($/, Cmd) of
            true ->
                {ok, Name};
            false ->
                Path = os:getenv("PATH", ?DEFAULT_PATH),
                Dirs = string:split(Path, ":", all),
                Hit =
                    lists:search(
                        fun(D) -> executable(filename:join(D, Cmd)) end,
                        Dirs
                    ),
                case Hit of
                    {value, D} -> {ok, unicode:characters_to_binary(filename:join(D, Cmd))};
                    false -> {error, nil}
                end
        end
    catch
        _:_ -> {error, nil}
    end.

is_executable(Path) ->
    try
        executable(unicode:characters_to_list(Path))
    catch
        _:_ -> false
    end.

inherited_path() ->
    unicode:characters_to_binary(os:getenv("PATH", ?DEFAULT_PATH)).

unique_id() ->
    integer_to_binary(erlang:unique_integer([positive, monotonic])).

with_skill_stage_lock(ThreadId, Fun) ->
    global:trans({nexus_skill_stage, ThreadId}, Fun).

executable(F) ->
    case file:read_file_info(F) of
        {ok, Info} ->
            Info#file_info.type =:= regular
            andalso (Info#file_info.mode band 8#111) =/= 0;
        _ ->
            false
    end.

%% Spawn a child with cwd confinement and an ALLOWLIST environment.
%% {cd, Dir} fails the spawn when the directory does not exist — the
%% caller creates the workspace lazily first, so a failure here is an
%% honest spawn error. {env, …} is the scrub (jhillyerd/nexus#126): a
%% plain port would inherit the BEAM's whole environment, and one
%% `env` inside a workspace bash would print DATABASE_URL, NEXUS_PG_*,
%% API keys — every secret the server holds — straight into the
%% transcript. Note {env, …} MERGES into the inherited environment
%% (verified against OTP 27: a canary planted via os:putenv rides
%% straight through the tuple form; the old replace-all string-list
%% form is removed), so sandbox_env/2 must explicitly UNSET everything
%% not allowed, not just set the allowed.
open_port(Command, Args, Cwd, AllowEnv, PassthroughNames) ->
    try
        Port =
            erlang:open_port({spawn_executable,
                              unicode:characters_to_list(Command)},
                             [use_stdio,
                              binary,
                              exit_status,
                              hide,
                              stderr_to_stdout,
                              {args,
                               [unicode:characters_to_list(A) || A <- Args]},
                              {cd, unicode:characters_to_list(Cwd)},
                              {env, sandbox_env(AllowEnv, PassthroughNames)}]),
        {ok, Port}
    catch
        _:_ -> {error, <<"spawn failed">>}
    end.

%% Query the spawned child's host OS PID while the port is still live.
port_os_pid(Port) ->
    try
        case erlang:port_info(Port, os_pid) of
            {os_pid, Pid} when is_integer(Pid) -> {ok, Pid};
            _ -> {error, nil}
        end
    catch
        _:_ -> {error, nil}
    end.

%% The workspace-child allowlist — the child's environment is EXACTLY
%% PassthroughNames (when set in the host env) overridden by AllowEnv,
%% with every other inherited variable explicitly unset via {Name, false}.
sandbox_env(AllowEnv, PassthroughNames) ->
    Pass =
        pass_through([unicode:characters_to_list(N) || N <- PassthroughNames]),
    Explicit =
        [{unicode:characters_to_list(K), unicode:characters_to_list(V)}
         || {K, V} <- AllowEnv],
    Allow = maps:from_list(Pass ++ Explicit),
    Unset =
        [{Name, false}
         || Name <- inherited_env_names(),
            not maps:is_key(Name, Allow)],
    maps:to_list(Allow) ++ Unset.

%% Create a transient Linux cgroup v2 sub-cgroup enforcing `memory.max`
%% (plus best-effort `memory.swap.max = 0`) and `pids.max` beneath a
%% systemd-delegated subtree (`Delegate=cpu memory pids`).
%%
%% Under cgroup v2's "no internal processes" rule, a cgroup with live
%% processes cannot enable controllers in `cgroup.subtree_control`. When
%% the BEAM starts directly in a delegated cgroup (e.g.
%% `/sys/fs/cgroup/system.slice/nexus.service`), this lazily creates a
%% sibling `beam/` leaf, moves the BEAM PID into `beam/cgroup.procs`, and
%% enables `+memory +pids` in `cgroup.subtree_control`. One-time preparation
%% (and a once-per-boot sweep of any stale `ws-*` children left by a prior
%% crashed BEAM) is serialized via `global:trans/2` and cached in
%% `persistent_term` so steady-state calls take no lock. Any failure
%% (non-Linux, missing delegation, read-only cgroupfs, sibling processes
%% preventing subtree_control) rolls back cleanly and returns `{error, nil}`
%% so the caller falls back to `prlimit --as`.
cgroup_create(MaxMemoryMb, MaxPids) ->
    try
        case find_cgroup_parent() of
            {ok, Parent} ->
                Id = integer_to_list(erlang:unique_integer([positive, monotonic])),
                CgDir = filename:join(Parent, "ws-" ++ os:getpid() ++ "-" ++ Id),
                case file:make_dir(CgDir) of
                    ok ->
                        MemBytes = integer_to_list(MaxMemoryMb * 1024 * 1024) ++ "\n",
                        PidsVal = integer_to_list(MaxPids) ++ "\n",
                        MemRes = file:write_file(filename:join(CgDir, "memory.max"), MemBytes),
                        _ = file:write_file(filename:join(CgDir, "memory.swap.max"), "0\n"),
                        PidRes = file:write_file(filename:join(CgDir, "pids.max"), PidsVal),
                        case {MemRes, PidRes} of
                            {ok, ok} ->
                                {ok, unicode:characters_to_binary(CgDir)};
                            _ ->
                                %% cgroupfs control files are kernel-virtual and
                                %% never unlinked; rmdir removes an empty cgroup.
                                _ = file:del_dir(CgDir),
                                {error, nil}
                        end;
                    _ ->
                        {error, nil}
                end;
            {error, nil} ->
                {error, nil}
        end
    catch
        _:_ -> {error, nil}
    end.

find_cgroup_parent() ->
    case persistent_term:get(nexus_env_cgroup_parent, undefined) of
        {ok, Parent} ->
            case filelib:is_dir(Parent) of
                true -> {ok, Parent};
                false -> prepare_cgroup_parent_serialized()
            end;
        unavailable ->
            {error, nil};
        undefined ->
            prepare_cgroup_parent_serialized()
    end.

prepare_cgroup_parent_serialized() ->
    %% Requester id MUST be per-process (`self()`), not `node()`, so concurrent
    %% first-time callers on the same BEAM node are mutually excluded.
    global:trans(
      {nexus_env_cgroup_prepare, self()},
      fun() ->
          case persistent_term:get(nexus_env_cgroup_parent, undefined) of
              {ok, Cached} ->
                  case filelib:is_dir(Cached) of
                      true -> {ok, Cached};
                      false -> prepare_and_cache_parent()
                  end;
              unavailable ->
                  {error, nil};
              undefined ->
                  prepare_and_cache_parent()
          end
      end).

prepare_and_cache_parent() ->
    case find_cgroup_parent_uncached() of
        {ok, Parent} ->
            sweep_empty_ws_cgroups(Parent),
            persistent_term:put(nexus_env_cgroup_parent, {ok, Parent}),
            {ok, Parent};
        {error, nil} ->
            %% Cgroup delegation is fixed at service start; cache unavailability
            %% so non-delegated hosts take no lock or filesystem probes on
            %% subsequent bash calls.
            persistent_term:put(nexus_env_cgroup_parent, unavailable),
            {error, nil}
    end.

find_cgroup_parent_uncached() ->
    case read_self_cgroup_v2() of
        {ok, SelfDir} ->
            case filename:basename(SelfDir) of
                "beam" ->
                    Parent = filename:dirname(SelfDir),
                    case Parent =/= "/sys/fs/cgroup"
                         andalso has_mem_and_pids(filename:join(Parent, "cgroup.subtree_control")) of
                        true -> {ok, Parent};
                        false -> {error, nil}
                    end;
                _ ->
                    case has_mem_and_pids(filename:join(SelfDir, "cgroup.controllers")) of
                        true -> prepare_delegated_parent(SelfDir);
                        false -> {error, nil}
                    end
            end;
        {error, nil} ->
            {error, nil}
    end.

%% Best-effort once-per-boot cleanup of empty stale `ws-<pid>-<id>` cgroup
%% directories left by a prior crashed BEAM. Deliberately verifies the owning
%% BEAM OS PID is dead (`/proc/<pid>` absent) AND uses `file:del_dir/1` ONLY
%% (never `cgroup.kill`), so a pending empty cgroup created by another live
%% Nexus instance sharing the delegated parent is never touched.
sweep_empty_ws_cgroups(Parent) ->
    case file:list_dir(Parent) of
        {ok, Entries} ->
            lists:foreach(
              fun(Entry) ->
                  case ws_owner_dead(Entry) of
                      true ->
                          CgDir = filename:join(Parent, Entry),
                          case filelib:is_dir(CgDir) of
                              true -> _ = file:del_dir(CgDir);
                              false -> ok
                          end;
                      false -> ok
                  end
              end,
              Entries);
        _ ->
            ok
    end.

ws_owner_dead(Entry) ->
    case string:split(Entry, "-", all) of
        ["ws", PidStr, _Id] when PidStr =/= "" ->
            is_digits(PidStr) andalso not filelib:is_dir("/proc/" ++ PidStr);
        _ ->
            false
    end.

is_digits([]) ->
    false;
is_digits(Str) ->
    lists:all(fun(C) -> C >= $0 andalso C =< $9 end, Str).

read_self_cgroup_v2() ->
    case file:read_file("/proc/self/cgroup") of
        {ok, Bin} ->
            Lines = binary:split(Bin, <<"\n">>, [global]),
            case find_v2_line(Lines) of
                {ok, Rel} when Rel =/= "", Rel =/= "/" ->
                    {ok, "/sys/fs/cgroup" ++ Rel};
                _ ->
                    {error, nil}
            end;
        _ ->
            {error, nil}
    end.

find_v2_line([]) ->
    {error, nil};
find_v2_line([<<"0::", Rest/binary>> | _]) ->
    Trimmed = string:trim(unicode:characters_to_list(Rest)),
    {ok, Trimmed};
find_v2_line([_ | T]) ->
    find_v2_line(T).

has_mem_and_pids(Path) ->
    case file:read_file(Path) of
        {ok, Bin} ->
            Tokens = string:lexemes(unicode:characters_to_list(Bin), " \t\r\n"),
            lists:member("memory", Tokens) andalso lists:member("pids", Tokens);
        _ ->
            false
    end.

%% Rehome the BEAM AND its direct child helper processes (specifically OTP 27's
%% `erl_child_setup`, which starts inside the service cgroup as a separate OS
%% process) into `SelfDir/beam/` so `SelfDir/cgroup.procs` is empty and Linux
%% allows enabling `+memory +pids` in `SelfDir/cgroup.subtree_control`.
prepare_delegated_parent(SelfDir) ->
    BeamDir = filename:join(SelfDir, "beam"),
    Created =
        case file:make_dir(BeamDir) of
            ok -> created;
            {error, eexist} -> existed;
            _ -> failed
        end,
    case Created of
        failed ->
            {error, nil};
        _ ->
            SelfPid = os:getpid(),
            PidsToMove = beam_tree_pids_in_cgroup(SelfDir, SelfPid),
            BeamProcs = filename:join(BeamDir, "cgroup.procs"),
            Moved = move_pids(PidsToMove, BeamProcs),
            case lists:member(SelfPid, Moved) of
                true ->
                    SubtreePath = filename:join(SelfDir, "cgroup.subtree_control"),
                    _ = file:write_file(SubtreePath, "+memory +pids\n"),
                    case has_mem_and_pids(SubtreePath) of
                        true ->
                            {ok, SelfDir};
                        false ->
                            %% Roll back every moved PID if enabling controllers
                            %% failed (e.g. an unrelated process shares SelfDir),
                            %% deleting `beam/` only when rollback succeeded.
                            SelfProcs = filename:join(SelfDir, "cgroup.procs"),
                            Restored = move_pids(Moved, SelfProcs),
                            case length(Restored) =:= length(Moved)
                                 andalso Created =:= created of
                                true -> _ = file:del_dir(BeamDir);
                                false -> ok
                            end,
                            {error, nil}
                    end;
                false ->
                    SelfProcs = filename:join(SelfDir, "cgroup.procs"),
                    _ = move_pids(Moved, SelfProcs),
                    case Created of
                        created -> _ = file:del_dir(BeamDir);
                        existed -> ok
                    end,
                    {error, nil}
            end
    end.

beam_tree_pids_in_cgroup(SelfDir, SelfPid) ->
    Procs =
        case file:read_file(filename:join(SelfDir, "cgroup.procs")) of
            {ok, Bin} ->
                string:lexemes(unicode:characters_to_list(Bin), " \t\r\n");
            _ ->
                [SelfPid]
        end,
    Owned =
        [P || P <- Procs, P =:= SelfPid orelse proc_ppid(P) =:= SelfPid],
    case lists:member(SelfPid, Owned) of
        true -> Owned;
        false -> [SelfPid | Owned]
    end.

proc_ppid(PidStr) ->
    case file:read_file("/proc/" ++ PidStr ++ "/status") of
        {ok, Bin} ->
            Lines = binary:split(Bin, <<"\n">>, [global]),
            find_ppid_line(Lines);
        _ ->
            ""
    end.

find_ppid_line([]) ->
    "";
find_ppid_line([<<"PPid:", Rest/binary>> | _]) ->
    string:trim(unicode:characters_to_list(Rest));
find_ppid_line([_ | T]) ->
    find_ppid_line(T).

move_pids(Pids, TargetProcsFile) ->
    lists:filter(
      fun(PidStr) ->
          file:write_file(TargetProcsFile, PidStr ++ "\n") =:= ok
      end,
      Pids).

%% Best-effort kill + removal of a transient sandbox cgroup. Writing "1"
%% to `cgroup.kill` (Linux 5.14+) atomically SIGKILLs every task still in
%% the cgroup before removing the directory.
cgroup_cleanup(CgDirBin) ->
    try
        CgDir = unicode:characters_to_list(CgDirBin),
        _ = file:write_file(filename:join(CgDir, "cgroup.kill"), "1\n"),
        remove_cgroup_dir(CgDir, 10)
    catch
        _:_ -> nil
    end.

remove_cgroup_dir(_CgDir, 0) ->
    nil;
remove_cgroup_dir(CgDir, Attempts) ->
    case file:del_dir(CgDir) of
        ok -> nil;
        {error, enoent} -> nil;
        {error, ebusy} ->
            timer:sleep(10),
            remove_cgroup_dir(CgDir, Attempts - 1);
        _ -> nil
    end.

%% The inherited environment's variable names (os:getenv/0 answers
%% "NAME=VALUE" strings; a leading-= split is the whole parse).
inherited_env_names() ->
    [case string:split(Entry, "=", leading) of
         [Name, _Value] -> Name;
         [Name] -> Name
     end
     || Entry <- os:getenv()].

%% {Name, Value} pairs for each listed variable that is actually set —
%% passthrough helpers, unset names contribute nothing.
pass_through(Names) ->
    lists:filtermap(
      fun(Name) ->
          case os:getenv(Name) of
              false -> false;
              Value -> {true, {Name, Value}}
          end
      end,
      Names).

%% Kill the child's whole process group when the pgid is known (the
%% first-line marker under setsid: the child IS the group leader), then
%% close the port (reaps the direct child regardless). The group kill
%% spawns the PATH-RESOLVED kill BINARY (never a shell builtin —
%% dash's builtin rejects `-- -N`-style negative operands, which is
%% how the first cut of this function silently killed nothing) in a
%% detached helper process: os:cmd blocks until the kill returns, and
%% the per-turn worker must answer a cancel promptly. Exceptions are
%% swallowed: a group already gone is a successful kill.
kill_tree(Port, Pgid) ->
    _ = case Pgid of
            {ok, N} ->
                erlang:spawn(fun() ->
                    try
                        case resolve("kill") of
                            {ok, Kill} ->
                                %% `--` is REQUIRED: procps-ng 4.x
                                %% parses a bare "-<pgid>" as another
                                %% signal spec and exits 0 having killed
                                %% nothing (verified against 4.0.4); the
                                %% binary — unlike dash's builtin —
                                %% accepts the end-of-options guard.
                                K =
                                    erlang:open_port(
                                      {spawn_executable,
                                       unicode:characters_to_list(Kill)},
                                      [{args, kill_args(N)},
                                       hide, exit_status, use_stdio]),
                                %% WAIT for the kill to act: the helper is
                                %% this port's connected process, and a
                                %% dying connected process closes (and so
                                %% kills) its ports — returning early
                                %% raced /usr/bin/kill to its own death,
                                %% silently killing nothing.
                                receive
                                    {K, {exit_status, _}} -> nil
                                after 5000 -> nil
                                end;
                            {error, nil} -> nil
                        end
                    catch
                        _:_ -> nil
                    end
                end);
            {error, nil} -> nil
        end,
    try erlang:port_close(Port) catch _:_ -> nil end,
    nil.

%% {pid, N} signals ONE process (the wrapperless fallback's direct
%% child); {pgid, N} signals the whole group (the setsid path). Both
%% carry the `--` guard (procps-ng 4.x parses a bare "-N" as another
%% signal spec and silently kills nothing).
kill_args({pid, N}) -> ["-9", "--", integer_to_list(N)];
kill_args({pgid, N}) -> ["-9", "--", "-" ++ integer_to_list(N)].

%% Gleam-side marker constructors for the two kill shapes.
kill_pid_marker(N) -> {pid, N}.
kill_group_marker(N) -> {pgid, N}.

%% Arbitrary command bytes -> String. Strict UTF-8 first; anything
%% invalid falls back to latin-1 decoding (no byte dropped, mojibake
%% visible — the model can still read the shape of the output).
to_text_lossy(Bin) ->
    case unicode:characters_to_binary(Bin, utf8) of
        Text when is_binary(Text) -> Text;
        _ ->
            unicode:characters_to_binary(unicode:characters_to_list(Bin, latin1), utf8)
    end.

%% Symlink-safe capped file read confined to WsDir.
%%
%% Resolves every component on disk against the canonical workspace root
%% (rejecting escaping symlinks and loops without ever touching host paths),
%% refuses non-regular files (directories, FIFOs, devices), opens in `raw`
%% mode, and fstat-verifies `(major_device, inode)` + `type = regular` on
%% the open fd before reading a single byte. Chunked reads bound memory at
%% MaxBytes + one chunk.
read_confined(WsDirBin, LexPathBin, MaxBytes) ->
    try
        case resolve_confined(WsDirBin, LexPathBin) of
            {error, escape} -> {error, escape};
            {error, symlink_loop} -> {error, {io, <<"too many symbolic links">>}};
            {error, not_directory} -> {error, {io, <<"not a directory">>}};
            {error, Reason} -> {error, {io, reason_text(Reason)}};
            {ok, {missing, _Parent, _Segs, _RealWs, _LexWs}} ->
                {error, {io, <<"file not found">>}};
            {ok, {existing, ResolvedPath,
                  #file_info{type = Type, major_device = Dev, inode = Inode},
                  _RealWs, _LexWs}} ->
                case Type of
                    regular ->
                        open_and_read_verified(ResolvedPath, Dev, Inode, MaxBytes);
                    _ ->
                        {error, not_regular}
                end
        end
    catch
        _:_ -> {error, {io, <<"read failed">>}}
    end.

open_and_read_verified(ResolvedPath, Dev, Inode, MaxBytes) ->
    case file:open(ResolvedPath, [read, raw, binary, read_ahead]) of
        {error, Reason} ->
            {error, {io, reason_text(Reason)}};
        {ok, Device} ->
            try
                case file:read_file_info(Device) of
                    {ok, #file_info{type = regular,
                                    major_device = Dev,
                                    inode = Inode}} ->
                        case read_loop(Device, MaxBytes, <<>>, 65536) of
                            {ok, Res} -> {ok, Res};
                            {error, ReasonText} -> {error, {io, ReasonText}}
                        end;
                    {ok, _Changed} ->
                        {error, {io, <<"file changed while opening">>}};
                    {error, Reason} ->
                        {error, {io, reason_text(Reason)}}
                end
            after
                file:close(Device)
            end
    end.

%% Symlink-safe atomic file write confined to WsDir.
%%
%% Resolves existing components strictly inside the canonical workspace root
%% (catching dangling symlinks that point outside too), creates missing
%% parent directories one segment at a time without following symlinks, and
%% writes via an `exclusive` (O_CREAT | O_EXCL) temp file + `file:rename`
%% while re-verifying the parent directory's canonical path and inode.
write_confined(WsDirBin, LexPathBin, ContentBin) ->
    try
        case resolve_confined(WsDirBin, LexPathBin) of
            {error, escape} -> {error, escape};
            {error, symlink_loop} -> {error, {io, <<"too many symbolic links">>}};
            {error, not_directory} -> {error, {io, <<"not a directory">>}};
            {error, Reason} -> {error, {io, reason_text(Reason)}};
            {ok, {existing, ResolvedPath,
                  #file_info{type = Type, mode = Mode}, RealWs, _LexWs}} ->
                case Type of
                    regular ->
                        Parent = filename:dirname(ResolvedPath),
                        FileName = filename:basename(ResolvedPath),
                        atomic_write_in_dir(RealWs, Parent, FileName, ContentBin, {mode, Mode});
                    _ ->
                        {error, not_regular}
                end;
            {ok, {missing, ExistingParent, MissingSegs, RealWs, _LexWs}} ->
                case split_parent_and_leaf(MissingSegs) of
                    error ->
                        {error, not_regular};
                    {ok, MissingDirs, FileName} ->
                        case verify_confined_dir(RealWs, ExistingParent) of
                            {ok, {_Dev, _Inode}} ->
                                case make_dirs_confined(ExistingParent, MissingDirs) of
                                    {ok, FinalParent} ->
                                        atomic_write_in_dir(RealWs, FinalParent, FileName,
                                                            ContentBin, default_mode);
                                    {error, escape} ->
                                        {error, escape};
                                    {error, not_directory} ->
                                        {error, {io, <<"not a directory">>}};
                                    {error, Reason} ->
                                        {error, {io, reason_text(Reason)}}
                                end;
                            {error, escape} ->
                                {error, escape};
                            {error, not_directory} ->
                                {error, {io, <<"not a directory">>}};
                            {error, {io, Msg}} ->
                                {error, {io, Msg}}
                        end
                end
        end
    catch
        _:_ -> {error, {io, <<"write failed">>}}
    end.

%% Symlink-safe directory listing confined to WsDir.
%%
%% Resolves the target directory strictly inside the canonical workspace
%% root, re-verifies its canonical path and (major_device, inode) immediately
%% before and after `file:list_dir_all`, sorts entries, caps at Cap, and
%% decides each child's `/` directory suffix via lstat — following a child
%% symlink ONLY when its target stays inside the canonical workspace root
%% (zero host-existence oracle).
list_dir_confined(WsDirBin, LexPathBin, Cap) ->
    try
        case resolve_confined(WsDirBin, LexPathBin) of
            {error, escape} -> {error, escape};
            {error, symlink_loop} -> {error, {io, <<"too many symbolic links">>}};
            {error, not_directory} -> {error, not_directory};
            {error, enoent} -> {error, not_directory};
            {error, Reason} -> {error, {io, reason_text(Reason)}};
            {ok, {missing, _Parent, _Segs, _RealWs, _LexWs}} ->
                {error, not_directory};
            {ok, {existing, ResolvedPath,
                  #file_info{type = directory, major_device = Dev, inode = Inode},
                  RealWs, LexWs}} ->
                list_dir_verified(RealWs, LexWs, ResolvedPath, Dev, Inode, Cap);
            {ok, {existing, _ResolvedPath, _OtherInfo, _RealWs, _LexWs}} ->
                {error, not_directory}
        end
    catch
        _:_ -> {error, {io, <<"list_dir failed">>}}
    end.

list_dir_verified(RealWs, LexWs, ResolvedPath, Dev, Inode, Cap) ->
    case verify_confined_dir(RealWs, ResolvedPath) of
        {ok, {Dev, Inode}} ->
            case file:list_dir_all(ResolvedPath) of
                {error, Reason} ->
                    {error, {io, reason_text(Reason)}};
                {ok, RawEntries} ->
                    case verify_confined_dir(RealWs, ResolvedPath) of
                        {ok, {Dev, Inode}} ->
                            Pairs =
                                lists:sort(
                                  fun({A, _}, {B, _}) -> A =< B end,
                                  [{raw_entry_to_utf8(E), E} || E <- RawEntries]),
                            Total = length(Pairs),
                            Shown = lists:sublist(Pairs, Cap),
                            Tagged =
                                [{Display,
                                  is_confined_child_dir(RealWs, LexWs, ResolvedPath, Raw)}
                                 || {Display, Raw} <- Shown],
                            {ok, {Tagged, Total}};
                        {ok, _Changed} ->
                            {error, {io, <<"directory changed while listing">>}};
                        {error, escape} ->
                            {error, escape};
                        {error, not_directory} ->
                            {error, not_directory};
                        {error, {io, Msg}} ->
                            {error, {io, Msg}}
                    end
            end;
        {ok, _Changed} ->
            {error, {io, <<"directory changed while listing">>}};
        {error, escape} ->
            {error, escape};
        {error, not_directory} ->
            {error, not_directory};
        {error, {io, Msg}} ->
            {error, {io, Msg}}
    end.

raw_entry_to_utf8(Raw) when is_binary(Raw) ->
    <<(to_text_lossy(Raw))/binary, " [non-utf8]">>;
raw_entry_to_utf8(Raw) when is_list(Raw) ->
    case unicode:characters_to_binary(Raw, utf8) of
        Bin when is_binary(Bin) -> Bin;
        _ -> <<(to_text_lossy(list_to_binary(Raw)))/binary, " [non-utf8]">>
    end.

is_confined_child_dir(_RealWs, _LexWs, _DirPath, RawEntry) when is_binary(RawEntry) ->
    %% Non-UTF-8 raw-binary entries are labeled `[non-utf8]` and not suffixed `/`.
    false;
is_confined_child_dir(RealWs, LexWs, DirPath, RawEntry) ->
    Child = filename:join(DirPath, RawEntry),
    case file:read_link_info(Child) of
        {ok, #file_info{type = directory}} ->
            true;
        {ok, #file_info{type = symlink}} ->
            case walk_confined(RealWs, LexWs, DirPath, [RawEntry], ?MAX_SYMLINK_HOPS) of
                {ok, {existing, _Path, #file_info{type = directory}, _R, _L}} -> true;
                _ -> false
            end;
        _ ->
            false
    end.

%% Resolve LexPath strictly inside WsDir on disk:
%% 1. Lexically verify LexPath is under WsDir and extract its relative tail.
%% 2. Canonicalize WsDir itself (so symlinked ancestors like macOS /tmp ->
%%    /private/tmp or operator-symlinked NEXUS_WORKSPACE_ROOT work cleanly).
%% 3. Walk the relative segments from RealWs using lstat + read_link,
%%    refusing any symlink target or `..` that leaves RealWs without ever
%%    calling lstat on a path outside RealWs.
resolve_confined(WsDirBin, LexPathBin) ->
    WsDirStr = normalize_abs(unicode:characters_to_list(WsDirBin)),
    LexPathStr = normalize_abs(unicode:characters_to_list(LexPathBin)),
    case has_nul(WsDirStr) orelse has_nul(LexPathStr) of
        true ->
            {error, escape};
        false ->
            case strip_prefix(LexPathStr, WsDirStr) of
                error ->
                    {error, escape};
                {ok, RelSegs} ->
                    case canonicalize_dir(WsDirStr) of
                        {ok, RealWs} ->
                            walk_confined(RealWs, WsDirStr, RealWs, RelSegs, ?MAX_SYMLINK_HOPS);
                        {error, Reason} ->
                            {error, Reason}
                    end
            end
    end.

%% Canonicalize an existing directory (the trusted workspace directory itself)
%% by resolving any symlinks along its ancestor chain.
canonicalize_dir(Dir) ->
    case Dir of
        [$/ | Rest] ->
            Segs = case Rest of
                       "" -> [];
                       _ -> string:split(Rest, "/", all)
                   end,
            canonicalize_walk("/", Segs, ?MAX_SYMLINK_HOPS);
        _ ->
            {error, not_directory}
    end.

canonicalize_walk(Cur, [], _Hops) ->
    case file:read_link_info(Cur) of
        {ok, #file_info{type = directory}} -> {ok, Cur};
        {ok, _} -> {error, not_directory};
        {error, Reason} -> {error, Reason}
    end;
canonicalize_walk(Cur, ["" | Rest], Hops) ->
    canonicalize_walk(Cur, Rest, Hops);
canonicalize_walk(Cur, ["." | Rest], Hops) ->
    canonicalize_walk(Cur, Rest, Hops);
canonicalize_walk(Cur, [".." | Rest], Hops) ->
    canonicalize_walk(parent_of(Cur), Rest, Hops);
canonicalize_walk(Cur, [Seg | Rest], Hops) ->
    Next = join_path(Cur, Seg),
    case file:read_link_info(Next) of
        {ok, #file_info{type = symlink}} ->
            case Hops =< 0 of
                true -> {error, symlink_loop};
                false ->
                    case file:read_link(Next) of
                        {ok, [$/ | AbsTail]} ->
                            TargetSegs = string:split(AbsTail, "/", all),
                            canonicalize_walk("/", TargetSegs ++ Rest, Hops - 1);
                        {ok, RelTarget} ->
                            TargetSegs = string:split(RelTarget, "/", all),
                            canonicalize_walk(Cur, TargetSegs ++ Rest, Hops - 1);
                        {error, Reason} ->
                            {error, Reason}
                    end
            end;
        {ok, #file_info{type = directory}} ->
            canonicalize_walk(Next, Rest, Hops);
        {ok, _Other} ->
            {error, not_directory};
        {error, Reason} ->
            {error, Reason}
    end.

walk_confined(RealWs, LexWs, Cur, [], _Hops) ->
    case file:read_link_info(Cur) of
        {ok, Info} -> {ok, {existing, Cur, Info, RealWs, LexWs}};
        {error, Reason} -> {error, Reason}
    end;
walk_confined(RealWs, LexWs, Cur, ["" | Rest], Hops) ->
    walk_confined(RealWs, LexWs, Cur, Rest, Hops);
walk_confined(RealWs, LexWs, Cur, ["." | Rest], Hops) ->
    walk_confined(RealWs, LexWs, Cur, Rest, Hops);
walk_confined(RealWs, LexWs, Cur, [".." | Rest], Hops) ->
    case Cur =:= RealWs of
        true -> {error, escape};
        false ->
            Parent = parent_of(Cur),
            case is_within(Parent, RealWs) of
                true -> walk_confined(RealWs, LexWs, Parent, Rest, Hops);
                false -> {error, escape}
            end
    end;
walk_confined(RealWs, LexWs, Cur, [Seg | Rest], Hops) ->
    Next = join_path(Cur, Seg),
    case file:read_link_info(Next) of
        {ok, #file_info{type = symlink}} ->
            case Hops =< 0 of
                true -> {error, symlink_loop};
                false ->
                    case file:read_link(Next) of
                        {ok, Target} ->
                            expand_symlink(RealWs, LexWs, Cur, Target, Rest, Hops - 1);
                        {error, _Reason} ->
                            %% Never follow an unreadable or non-UTF-8 symlink target.
                            {error, escape}
                    end
            end;
        {ok, #file_info{type = directory} = Info} ->
            case Rest of
                [] -> {ok, {existing, Next, Info, RealWs, LexWs}};
                _ -> walk_confined(RealWs, LexWs, Next, Rest, Hops)
            end;
        {ok, Info} ->
            case Rest of
                [] -> {ok, {existing, Next, Info, RealWs, LexWs}};
                _ -> {error, not_directory}
            end;
        {error, enoent} ->
            resolve_missing_tail(RealWs, LexWs, Cur, Seg, Rest);
        {error, Reason} ->
            {error, Reason}
    end.

expand_symlink(RealWs, LexWs, Cur, Target, Rest, Hops) ->
    case Target of
        [$/ | _] ->
            case strip_prefix_with_dots(Target, RealWs) of
                {ok, TargetSegs} ->
                    walk_confined(RealWs, LexWs, RealWs, TargetSegs ++ Rest, Hops);
                error ->
                    case strip_prefix_with_dots(Target, LexWs) of
                        {ok, TargetSegs} ->
                            walk_confined(RealWs, LexWs, RealWs, TargetSegs ++ Rest, Hops);
                        error ->
                            {error, escape}
                    end
            end;
        _ ->
            TargetSegs = string:split(Target, "/", all),
            walk_confined(RealWs, LexWs, Cur, TargetSegs ++ Rest, Hops)
    end.

%% Match a trusted workspace root prefix against an absolute symlink target,
%% skipping harmless repeated slashes and `.` segments inside the prefix while
%% leaving every trailing segment (including `..`, trailing `/`, and trailing `.`)
%% intact for `walk_confined`.
strip_prefix_with_dots([$/ | Tail], Prefix) ->
    TargetSegs = string:split(Tail, "/", all),
    PrefixSegs = case Prefix of
                     "/" -> [];
                     [$/ | P] -> [S || S <- string:split(P, "/", all), S =/= "", S =/= "."]
                 end,
    match_prefix_segs(TargetSegs, PrefixSegs);
strip_prefix_with_dots(_, _) ->
    error.

match_prefix_segs(Rest, []) ->
    {ok, Rest};
match_prefix_segs(["" | Rest], PrefixSegs) ->
    match_prefix_segs(Rest, PrefixSegs);
match_prefix_segs(["." | Rest], PrefixSegs) ->
    match_prefix_segs(Rest, PrefixSegs);
match_prefix_segs([Seg | Rest], [Seg | MorePrefix]) ->
    match_prefix_segs(Rest, MorePrefix);
match_prefix_segs(_, _) ->
    error.

%% Handle a non-existent segment during traversal (either a normal missing
%% path for `write_file` or the target of a dangling symlink). If `Rest`
%% contains `..` (which can only come from a symlink target), verify whether
%% it would climb out of `RealWs` (escape) vs stay inside (POSIX enoent).
resolve_missing_tail(RealWs, LexWs, Cur, Seg, Rest) ->
    case lists:member("..", Rest) of
        true ->
            case fold_stays_within(RealWs, Cur, [Seg | Rest]) of
                true -> {error, enoent};
                false -> {error, escape}
            end;
        false ->
            All = [Seg | Rest],
            case lists:last(All) of
                "" ->
                    %% Trailing slash on a missing path (e.g. symlink to `missing_dir/`)
                    %% requires a directory, not a regular file.
                    {error, not_directory};
                "." ->
                    %% Terminal `/.` likewise requires a directory, not a regular file.
                    {error, not_directory};
                _ ->
                    Clean = [S || S <- All, S =/= "", S =/= "."],
                    {ok, {missing, Cur, Clean, RealWs, LexWs}}
            end
    end.

fold_stays_within(_RealWs, _Cur, []) ->
    true;
fold_stays_within(RealWs, Cur, ["" | Rest]) ->
    fold_stays_within(RealWs, Cur, Rest);
fold_stays_within(RealWs, Cur, ["." | Rest]) ->
    fold_stays_within(RealWs, Cur, Rest);
fold_stays_within(RealWs, Cur, [".." | Rest]) ->
    case Cur =:= RealWs of
        true -> false;
        false ->
            Parent = parent_of(Cur),
            case is_within(Parent, RealWs) of
                true -> fold_stays_within(RealWs, Parent, Rest);
                false -> false
            end
    end;
fold_stays_within(RealWs, Cur, [Seg | Rest]) ->
    fold_stays_within(RealWs, join_path(Cur, Seg), Rest).

split_parent_and_leaf([]) ->
    error;
split_parent_and_leaf(Segs) ->
    [Leaf | RevDirs] = lists:reverse(Segs),
    {ok, lists:reverse(RevDirs), Leaf}.

%% Create missing directories one segment at a time beneath an already-verified
%% real directory, refusing if a concurrent process swapped any segment into a
%% symlink or non-directory.
make_dirs_confined(Cur, []) ->
    {ok, Cur};
make_dirs_confined(Cur, [Seg | Rest]) ->
    Next = join_path(Cur, Seg),
    case file:make_dir(Next) of
        ok ->
            case file:read_link_info(Next) of
                {ok, #file_info{type = directory}} -> make_dirs_confined(Next, Rest);
                {ok, #file_info{type = symlink}} -> {error, escape};
                {ok, _} -> {error, not_directory};
                {error, Reason} -> {error, Reason}
            end;
        {error, eexist} ->
            case file:read_link_info(Next) of
                {ok, #file_info{type = directory}} -> make_dirs_confined(Next, Rest);
                {ok, #file_info{type = symlink}} -> {error, escape};
                {ok, _} -> {error, not_directory};
                {error, Reason} -> {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

%% Re-verify every segment of a canonical directory path beneath RealWs is
%% still a real directory (zero symlinks) and return its `{major_device, inode}`.
verify_confined_dir(RealWs, DirPath) ->
    case strip_prefix(DirPath, RealWs) of
        error ->
            {error, escape};
        {ok, Segs} ->
            verify_dir_walk(RealWs, Segs)
    end.

verify_dir_walk(Cur, []) ->
    case file:read_link_info(Cur) of
        {ok, #file_info{type = directory, major_device = Dev, inode = Inode}} ->
            {ok, {Dev, Inode}};
        {ok, #file_info{type = symlink}} ->
            {error, escape};
        {ok, _} ->
            {error, not_directory};
        {error, Reason} ->
            {error, {io, reason_text(Reason)}}
    end;
verify_dir_walk(Cur, [Seg | Rest]) ->
    Next = join_path(Cur, Seg),
    case file:read_link_info(Next) of
        {ok, #file_info{type = directory}} ->
            verify_dir_walk(Next, Rest);
        {ok, #file_info{type = symlink}} ->
            {error, escape};
        {ok, _} ->
            {error, not_directory};
        {error, Reason} ->
            {error, {io, reason_text(Reason)}}
    end.

atomic_write_in_dir(RealWs, Parent, FileName, ContentBin, ModeOpt) ->
    case verify_confined_dir(RealWs, Parent) of
        {error, not_directory} ->
            {error, {io, <<"not a directory">>}};
        {error, Err} ->
            {error, Err};
        {ok, {Dev, Inode}} ->
            RandHex = binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12), lowercase)),
            TmpName = ".nexus-write-" ++ RandHex ++ ".tmp",
            TmpPath = join_path(Parent, TmpName),
            FinalPath = join_path(Parent, FileName),
            case file:open(TmpPath, [write, raw, binary, exclusive]) of
                {error, Reason} ->
                    {error, {io, reason_text(Reason)}};
                {ok, Fd} ->
                    case write_and_close_tmp_fd(Fd, RealWs, Parent, Dev, Inode,
                                                TmpPath, ContentBin, ModeOpt) of
                        {ok, {TmpDev, TmpInode}} ->
                            finalize_rename(RealWs, Parent, Dev, Inode,
                                            TmpPath, TmpDev, TmpInode, FinalPath);
                        {error, {cleanup, TmpDev, TmpInode, Err}} ->
                            cleanup_tmp_in_dir(RealWs, Parent, Dev, Inode,
                                               TmpPath, TmpDev, TmpInode),
                            {error, Err};
                        {error, dir_changed} ->
                            {error, {io, <<"directory changed while writing">>}};
                        {error, tmp_changed} ->
                            {error, {io, <<"temp file changed while writing">>}};
                        {error, escape} ->
                            {error, escape};
                        {error, not_directory} ->
                            {error, {io, <<"not a directory">>}};
                        {error, {io, Msg}} ->
                            {error, {io, Msg}};
                        {error, WriteReason} ->
                            {error, {io, reason_text(WriteReason)}}
                    end
            end
    end.

%% Verify Parent + open fd identity, tighten preserved permissions BEFORE
%% writing any bytes (so replacement content for e.g. a 0600 file is never
%% written to a 0644 temp file), write ContentBin, and require file:close/1
%% to succeed before allowing publication.
write_and_close_tmp_fd(Fd, RealWs, Parent, Dev, Inode, TmpPath, ContentBin, ModeOpt) ->
    try
        case {verify_confined_dir(RealWs, Parent), file:read_file_info(Fd)} of
            {{ok, {Dev, Inode}},
             {ok, #file_info{type = regular,
                             major_device = TmpDev,
                             inode = TmpInode}}} ->
                case verify_tmp_identity(TmpPath, TmpDev, TmpInode) of
                    ok ->
                        case apply_preserved_mode(RealWs, Parent, Dev, Inode,
                                                  TmpPath, TmpDev, TmpInode, ModeOpt) of
                            ok ->
                                case file:write(Fd, ContentBin) of
                                    ok ->
                                        case file:close(Fd) of
                                            ok ->
                                                {ok, {TmpDev, TmpInode}};
                                            {error, CloseReason} ->
                                                {error, {cleanup, TmpDev, TmpInode,
                                                         {io, reason_text(CloseReason)}}}
                                        end;
                                    {error, WriteReason} ->
                                        _ = file:close(Fd),
                                        {error, {cleanup, TmpDev, TmpInode,
                                                 {io, reason_text(WriteReason)}}}
                                end;
                            {error, ModeErr} ->
                                _ = file:close(Fd),
                                {error, {cleanup, TmpDev, TmpInode, ModeErr}}
                        end;
                    {error, _} ->
                        _ = file:close(Fd),
                        {error, tmp_changed}
                end;
            {{ok, {Dev, Inode}}, {ok, _}} ->
                _ = file:close(Fd),
                {error, tmp_changed};
            {{ok, {Dev, Inode}}, {error, Reason}} ->
                _ = file:close(Fd),
                {error, Reason};
            {{ok, _Changed}, _} ->
                _ = file:close(Fd),
                {error, dir_changed};
            {{error, Err}, _} ->
                _ = file:close(Fd),
                {error, Err}
        end
    catch
        Class:CatchReason:Stack ->
            _ = file:close(Fd),
            erlang:raise(Class, CatchReason, Stack)
    end.

apply_preserved_mode(_RealWs, _Parent, _Dev, _Inode,
                     _TmpPath, _TmpDev, _TmpInode, default_mode) ->
    ok;
apply_preserved_mode(RealWs, Parent, Dev, Inode,
                     TmpPath, TmpDev, TmpInode, {mode, Mode}) ->
    case {verify_confined_dir(RealWs, Parent),
          verify_tmp_identity(TmpPath, TmpDev, TmpInode)} of
        {{ok, {Dev, Inode}}, ok} ->
            case file:change_mode(TmpPath, Mode band 8#7777) of
                ok -> ok;
                {error, Reason} -> {error, {io, reason_text(Reason)}}
            end;
        {{ok, {Dev, Inode}}, {error, Err}} ->
            {error, Err};
        {{ok, _Changed}, _} ->
            {error, {io, <<"directory changed while writing">>}};
        {{error, not_directory}, _} ->
            {error, {io, <<"not a directory">>}};
        {{error, Err}, _} ->
            {error, Err}
    end.

verify_tmp_identity(TmpPath, TmpDev, TmpInode) ->
    case file:read_link_info(TmpPath) of
        {ok, #file_info{type = regular, major_device = TmpDev, inode = TmpInode}} ->
            ok;
        {ok, _Other} ->
            {error, {io, <<"temp file changed while writing">>}};
        {error, Reason} ->
            {error, {io, reason_text(Reason)}}
    end.

cleanup_tmp_in_dir(RealWs, Parent, Dev, Inode, TmpPath, TmpDev, TmpInode) ->
    case {verify_confined_dir(RealWs, Parent),
          verify_tmp_identity(TmpPath, TmpDev, TmpInode)} of
        {{ok, {Dev, Inode}}, ok} -> _ = file:delete(TmpPath), ok;
        _ -> ok
    end.

finalize_rename(RealWs, Parent, Dev, Inode, TmpPath, TmpDev, TmpInode, FinalPath) ->
    case {verify_confined_dir(RealWs, Parent),
          verify_tmp_identity(TmpPath, TmpDev, TmpInode)} of
        {{ok, {Dev, Inode}}, ok} ->
            case file:read_link_info(FinalPath) of
                {error, enoent} ->
                    do_rename(RealWs, Parent, Dev, Inode, TmpPath, TmpDev, TmpInode, FinalPath);
                {ok, #file_info{type = regular}} ->
                    do_rename(RealWs, Parent, Dev, Inode, TmpPath, TmpDev, TmpInode, FinalPath);
                {ok, #file_info{type = symlink}} ->
                    cleanup_tmp_in_dir(RealWs, Parent, Dev, Inode, TmpPath, TmpDev, TmpInode),
                    {error, escape};
                {ok, _Other} ->
                    cleanup_tmp_in_dir(RealWs, Parent, Dev, Inode, TmpPath, TmpDev, TmpInode),
                    {error, not_regular};
                {error, Reason} ->
                    cleanup_tmp_in_dir(RealWs, Parent, Dev, Inode, TmpPath, TmpDev, TmpInode),
                    {error, {io, reason_text(Reason)}}
            end;
        {{ok, {Dev, Inode}}, {error, Err}} ->
            {error, Err};
        {{ok, _Changed}, _} ->
            {error, {io, <<"directory changed while writing">>}};
        {{error, not_directory}, _} ->
            {error, {io, <<"not a directory">>}};
        {{error, Err}, _} ->
            {error, Err}
    end.

do_rename(RealWs, Parent, Dev, Inode, TmpPath, TmpDev, TmpInode, FinalPath) ->
    case file:rename(TmpPath, FinalPath) of
        ok ->
            {ok, nil};
        {error, Reason} ->
            cleanup_tmp_in_dir(RealWs, Parent, Dev, Inode, TmpPath, TmpDev, TmpInode),
            {error, {io, reason_text(Reason)}}
    end.

%% Path string utilities (pure charlist helpers for resolve_confined).
has_nul(Str) ->
    lists:member(0, Str).

collapse_slashes([]) -> [];
collapse_slashes([$/, $/ | Rest]) -> collapse_slashes([$/ | Rest]);
collapse_slashes([C | Rest]) -> [C | collapse_slashes(Rest)].

normalize_abs(Path) ->
    Collapsed = collapse_slashes(Path),
    case Collapsed of
        "/" -> "/";
        [$/ | Rest] ->
            Segs = fold_lex(string:split(Rest, "/", all), []),
            case Segs of
                [] -> "/";
                _ -> "/" ++ string:join(Segs, "/")
            end;
        _ ->
            Segs = fold_lex(string:split(Collapsed, "/", all), []),
            string:join(Segs, "/")
    end.

fold_lex([], Acc) ->
    lists:reverse(Acc);
fold_lex(["" | Rest], Acc) ->
    fold_lex(Rest, Acc);
fold_lex(["." | Rest], Acc) ->
    fold_lex(Rest, Acc);
fold_lex([".." | Rest], []) ->
    fold_lex(Rest, []);
fold_lex([".." | Rest], [_ | Tail]) ->
    fold_lex(Rest, Tail);
fold_lex([Seg | Rest], Acc) ->
    fold_lex(Rest, [Seg | Acc]).

strip_prefix(Path, Prefix) when Path =:= Prefix ->
    {ok, []};
strip_prefix([$/ | Tail], "/") ->
    {ok, string:split(Tail, "/", all)};
strip_prefix(Path, Prefix) ->
    PrefixSlash = Prefix ++ "/",
    case lists:prefix(PrefixSlash, Path) of
        true ->
            Tail = lists:nthtail(length(PrefixSlash), Path),
            {ok, string:split(Tail, "/", all)};
        false ->
            error
    end.

is_within(Path, Root) ->
    case strip_prefix(Path, Root) of
        {ok, _} -> true;
        error -> false
    end.

parent_of("/") ->
    "/";
parent_of(Path) ->
    case filename:dirname(Path) of
        "." -> "/";
        Dir -> Dir
    end.

join_path("/", Seg) ->
    "/" ++ Seg;
join_path(Base, Seg) ->
    Base ++ "/" ++ Seg.

read_loop(Device, Max, Acc, Chunk) ->
    %% Read up to one byte PAST Max: truncation is claimed only when a
    %% byte was actually cut, so a file of exactly Max bytes reports
    %% truncated=false (the eager >= Max head clause this replaces
    %% claimed truncation it never observed).
    case file:read(Device, min(Chunk, Max - byte_size(Acc) + 1)) of
        {ok, Data} ->
            New = <<Acc/binary, Data/binary>>,
            case byte_size(New) > Max of
                true -> {ok, {cut(New, Max), true}};
                false -> read_loop(Device, Max, New, Chunk)
            end;
        eof ->
            {ok, {Acc, false}};
        {error, Reason} -> {error, reason_text(Reason)}
    end.

%% Keep at most Max bytes of the accumulator.
cut(Bin, Max) when byte_size(Bin) > Max ->
    binary:part(Bin, 0, Max);
cut(Bin, _Max) ->
    Bin.

reason_text(enoent) -> <<"file not found">>;
reason_text(eacces) -> <<"permission denied">>;
reason_text(eisdir) -> <<"is a directory">>;
reason_text(enotdir) -> <<"not a directory">>;
reason_text(eloop) -> <<"too many symbolic links">>;
reason_text(eexist) -> <<"file exists">>;
reason_text(enospc) -> <<"no space left on device">>;
reason_text(erofs) -> <<"read-only file system">>;
reason_text(Reason) -> unicode:characters_to_binary(io_lib:format("~p", [Reason])).
%% Split a byte buffer at the first newline: {ok, {Line, Rest}} or
%% {error, nil} when no newline has arrived yet (the marker-line parse
%% for the bash kill-tree pgid).
split_line(Bin) ->
    case binary:split(Bin, <<"\n">>) of
        [Line, Rest] -> {ok, {Line, Rest}};
        [_] -> {error, nil}
    end.
