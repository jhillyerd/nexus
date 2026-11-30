-module(nexus_egress_proxy_ffi).

-export([
    start_tcp/2,
    start_unix/2,
    stop/1,
    stop_unix/2,
    is_private_ip_string/1,
    domain_allowed/2
]).

-define(MAX_HEADER_BYTES, 65536).
-define(HEADER_TIMEOUT_MS, 10000).
-define(CONNECT_TIMEOUT_MS, 10000).
-define(MAX_CONCURRENT_CONNS, 64).

%% Start an ephemeral loopback TCP egress proxy with a random per-invocation
%% Basic auth token (`http://nexus:<token>@127.0.0.1:<port>`).
start_tcp(Domains, AllowPrivate) ->
    Caller = self(),
    Token = random_token(),
    ExpectedAuth = <<"Basic ", (base64:encode(<<"nexus:", Token/binary>>))/binary>>,
    case gen_tcp:listen(0, [
        binary,
        {ip, {127, 0, 0, 1}},
        {active, false},
        {packet, raw},
        {reuseaddr, true}
    ]) of
        {ok, LSock} ->
            case inet:port(LSock) of
                {ok, Port} ->
                    Pid = spawn(fun() ->
                        acceptor_init(Caller, LSock, undefined, Domains, AllowPrivate, ExpectedAuth)
                    end),
                    case gen_tcp:controlling_process(LSock, Pid) of
                        ok ->
                            Pid ! go,
                            {ok, {Pid, Port, Token}};
                        {error, Reason} ->
                            catch gen_tcp:close(LSock),
                            exit(Pid, kill),
                            {error, format_reason(<<"failed to hand off proxy socket">>, Reason)}
                    end;
                {error, Reason} ->
                    catch gen_tcp:close(LSock),
                    {error, format_reason(<<"failed to read proxy port">>, Reason)}
            end;
        {error, Reason} ->
            {error, format_reason(<<"failed to listen on loopback proxy">>, Reason)}
    end.

%% Start an ephemeral Unix domain socket egress proxy inside a private 0700
%% directory under `/tmp` (short path for Linux's 108-byte `sun_path` limit).
%% No HTTP auth token is required because Unix filesystem permissions confine
%% the socket to this UID and `bwrap` bind-mounts only the socket file.
start_unix(Domains, AllowPrivate) ->
    Caller = self(),
    Suffix = integer_to_binary(erlang:unique_integer([positive, monotonic])),
    Rand = binary:encode_hex(crypto:strong_rand_bytes(4), lowercase),
    Dir = <<"/tmp/nxp-", Suffix/binary, "-", Rand/binary>>,
    SockPath = <<Dir/binary, "/p.sock">>,
    DirList = binary_to_list(Dir),
    SockList = binary_to_list(SockPath),
    case file:make_dir(DirList) of
        ok ->
            _ = file:change_mode(DirList, 8#700),
            case gen_tcp:listen(0, [
                binary,
                {ifaddr, {local, SockList}},
                {active, false},
                {packet, raw}
            ]) of
                {ok, LSock} ->
                    _ = file:change_mode(SockList, 8#600),
                    Pid = spawn(fun() ->
                        acceptor_init(Caller, LSock, {DirList, SockList}, Domains, AllowPrivate, none)
                    end),
                    case gen_tcp:controlling_process(LSock, Pid) of
                        ok ->
                            Pid ! go,
                            {ok, {Pid, SockPath}};
                        {error, Reason} ->
                            catch gen_tcp:close(LSock),
                            cleanup_unix({DirList, SockList}),
                            exit(Pid, kill),
                            {error, format_reason(<<"failed to hand off unix proxy socket">>, Reason)}
                    end;
                {error, Reason} ->
                    cleanup_unix({DirList, SockList}),
                    {error, format_reason(<<"failed to listen on unix proxy socket">>, Reason)}
            end;
        {error, Reason} ->
            {error, format_reason(<<"failed to create unix proxy directory">>, Reason)}
    end.

%% Synchronously stop a running proxy, closing its listener, terminating active
%% handlers, and removing any Unix socket file/directory.
stop(Pid) ->
    stop_unix(Pid, <<>>).

stop_unix(Pid, SockPath) when is_pid(Pid) ->
    Mon = erlang:monitor(process, Pid),
    Ref = make_ref(),
    Pid ! {stop, Ref, self()},
    receive
        {stopped, Ref} ->
            erlang:demonitor(Mon, [flush]),
            nil;
        {'DOWN', Mon, process, Pid, _} ->
            nil
    after 2000 ->
        exit(Pid, kill),
        receive
            {'DOWN', Mon, process, Pid, _} -> ok
        after 500 ->
            erlang:demonitor(Mon, [flush]),
            ok
        end,
        cleanup_unix_path(SockPath),
        nil
    end;
stop_unix(_, SockPath) ->
    cleanup_unix_path(SockPath),
    nil.

cleanup_unix_path(<<>>) ->
    ok;
cleanup_unix_path(SockPath) when is_binary(SockPath) ->
    SockList = binary_to_list(SockPath),
    DirList = filename:dirname(SockList),
    cleanup_unix({DirList, SockList});
cleanup_unix_path(_) ->
    ok.

%% Pure helper exported for Gleam unit tests to verify the FFI's exact IP
%% classification logic (IPv4, IPv6, IPv4-mapped, NAT64, multicast, CGNAT).
is_private_ip_string(Bin) when is_binary(Bin) ->
    Str = binary_to_list(strip_brackets(Bin)),
    case inet:parse_address(Str) of
        {ok, Ip} -> is_private_ip(Ip);
        {error, _} -> true
    end.

%% ---------------------------------------------------------------------------
%% Acceptor & supervisor loop (monitors caller PID for zero-leak cleanup)
%% ---------------------------------------------------------------------------

acceptor_init(Caller, LSock, UnixPaths, Domains, AllowPrivate, ExpectedAuth) ->
    CallerMon = erlang:monitor(process, Caller),
    receive
        go ->
            Self = self(),
            AcceptPid = spawn_link(fun() -> accept_loop(Self, LSock) end),
            process_flag(trap_exit, true),
            manager_loop(
                CallerMon,
                LSock,
                AcceptPid,
                UnixPaths,
                Domains,
                AllowPrivate,
                ExpectedAuth,
                #{}
            );
        {'DOWN', CallerMon, process, _, _} ->
            catch gen_tcp:close(LSock),
            cleanup_unix(UnixPaths);
        {stop, Ref, From} ->
            catch gen_tcp:close(LSock),
            cleanup_unix(UnixPaths),
            From ! {stopped, Ref}
    end.

accept_loop(Manager, LSock) ->
    case gen_tcp:accept(LSock) of
        {ok, CSock} ->
            case gen_tcp:controlling_process(CSock, Manager) of
                ok ->
                    Ref = make_ref(),
                    Manager ! {accepted, Ref, CSock},
                    receive
                        {ack, Ref} ->
                            accept_loop(Manager, LSock)
                    end;
                {error, _} ->
                    catch gen_tcp:close(CSock),
                    accept_loop(Manager, LSock)
            end;
        {error, closed} ->
            ok;
        {error, _} ->
            ok
    end.

manager_loop(CallerMon, LSock, AcceptPid, UnixPaths, Domains, AllowPrivate, ExpectedAuth, Handlers) ->
    receive
        {accepted, Ref, CSock} ->
            case maps:size(Handlers) >= ?MAX_CONCURRENT_CONNS of
                true ->
                    send_error(CSock, 503, <<"Service Unavailable">>, <<"proxy connection limit reached\n">>),
                    catch gen_tcp:close(CSock),
                    AcceptPid ! {ack, Ref},
                    manager_loop(
                        CallerMon, LSock, AcceptPid, UnixPaths, Domains, AllowPrivate, ExpectedAuth, Handlers
                    );
                false ->
                    Handler = spawn(fun() ->
                        receive
                            go ->
                                handle_client(CSock, Domains, AllowPrivate, ExpectedAuth)
                        end
                    end),
                    case gen_tcp:controlling_process(CSock, Handler) of
                        ok ->
                            Mon = erlang:monitor(process, Handler),
                            Handler ! go,
                            AcceptPid ! {ack, Ref},
                            manager_loop(
                                CallerMon,
                                LSock,
                                AcceptPid,
                                UnixPaths,
                                Domains,
                                AllowPrivate,
                                ExpectedAuth,
                                Handlers#{Handler => Mon}
                            );
                        {error, _} ->
                            catch gen_tcp:close(CSock),
                            exit(Handler, kill),
                            AcceptPid ! {ack, Ref},
                            manager_loop(
                                CallerMon, LSock, AcceptPid, UnixPaths, Domains, AllowPrivate, ExpectedAuth, Handlers
                            )
                    end
            end;
        {'DOWN', CallerMon, process, _, _} ->
            teardown(LSock, AcceptPid, UnixPaths, Handlers);
        {'DOWN', _Mon, process, HandlerPid, _} ->
            manager_loop(
                CallerMon,
                LSock,
                AcceptPid,
                UnixPaths,
                Domains,
                AllowPrivate,
                ExpectedAuth,
                maps:remove(HandlerPid, Handlers)
            );
        {stop, Ref, From} ->
            teardown(LSock, AcceptPid, UnixPaths, Handlers),
            From ! {stopped, Ref};
        {'EXIT', AcceptPid, _} ->
            %% Acceptor gone: close the listener so new connects fail fast
            %% instead of black-holing in the kernel backlog.
            catch gen_tcp:close(LSock),
            manager_loop(
                CallerMon, LSock, undefined, UnixPaths, Domains, AllowPrivate, ExpectedAuth, Handlers
            );
        _Other ->
            manager_loop(
                CallerMon, LSock, AcceptPid, UnixPaths, Domains, AllowPrivate, ExpectedAuth, Handlers
            )
    end.

teardown(LSock, AcceptPid, UnixPaths, Handlers) ->
    catch gen_tcp:close(LSock),
    case is_pid(AcceptPid) of
        true -> exit(AcceptPid, kill);
        false -> ok
    end,
    maps:foreach(
        fun(Pid, Mon) ->
            erlang:demonitor(Mon, [flush]),
            exit(Pid, kill)
        end,
        Handlers
    ),
    cleanup_unix(UnixPaths).

cleanup_unix(undefined) ->
    ok;
cleanup_unix({DirList, SockList}) ->
    _ = file:delete(SockList),
    _ = file:del_dir(DirList),
    ok.

%% ---------------------------------------------------------------------------
%% Per-connection HTTP / CONNECT proxy handler
%% ---------------------------------------------------------------------------

handle_client(CSock, Domains, AllowPrivate, ExpectedAuth) ->
    try
        %% Bound per-recv chunk size while reading proxy headers so a client
        %% sending header-less data cannot buffer an unbounded chunk in BEAM
        %% memory before read_head enforces ?MAX_HEADER_BYTES.
        _ = inet:setopts(CSock, [{buffer, 4096}]),
        case read_head(CSock, <<>>) of
            {ok, HeadBin, Rest} ->
                _ = inet:setopts(CSock, [{buffer, 16384}]),
                handle_head(CSock, HeadBin, Rest, Domains, AllowPrivate, ExpectedAuth);
            {error, header_too_large} ->
                send_error(CSock, 431, <<"Request Header Fields Too Large">>, <<"proxy headers too large\n">>);
            {error, _} ->
                ok
        end
    catch
        _:_ ->
            ok
    after
        catch gen_tcp:close(CSock)
    end.

read_head(Sock, Acc) ->
    case binary:match(Acc, <<"\r\n\r\n">>) of
        {Pos, 4} when Pos > ?MAX_HEADER_BYTES ->
            {error, header_too_large};
        {Pos, 4} ->
            Head = binary:part(Acc, 0, Pos),
            Rest = binary:part(Acc, Pos + 4, byte_size(Acc) - Pos - 4),
            {ok, Head, Rest};
        nomatch when byte_size(Acc) >= ?MAX_HEADER_BYTES ->
            {error, header_too_large};
        nomatch ->
            case gen_tcp:recv(Sock, 0, ?HEADER_TIMEOUT_MS) of
                {ok, Chunk} ->
                    read_head(Sock, <<Acc/binary, Chunk/binary>>);
                {error, Reason} ->
                    {error, Reason}
            end
    end.

handle_head(CSock, HeadBin, Rest, Domains, AllowPrivate, ExpectedAuth) ->
    Lines = binary:split(HeadBin, <<"\r\n">>, [global]),
    case Lines of
        [RequestLine | HeaderLines] ->
            Headers = parse_headers(HeaderLines),
            case check_auth(Headers, ExpectedAuth) of
                false ->
                    send_auth_required(CSock);
                true ->
                    case parse_request_line(RequestLine) of
                        {ok, <<"CONNECT">>, Target, _Version} ->
                            handle_connect(CSock, Target, Rest, Domains, AllowPrivate);
                        {ok, Method, Target, _Version} ->
                            case is_allowed_http_method(Method) of
                                true ->
                                    handle_http(CSock, Method, Target, Headers, Rest, Domains, AllowPrivate);
                                false ->
                                    send_error(CSock, 405, <<"Method Not Allowed">>, <<"unsupported proxy method\n">>)
                            end;
                        error ->
                            send_error(CSock, 400, <<"Bad Request">>, <<"malformed proxy request line\n">>)
                    end
            end;
        _ ->
            send_error(CSock, 400, <<"Bad Request">>, <<"empty proxy request\n">>)
    end.

handle_connect(CSock, Target, Rest, Domains, AllowPrivate) ->
    case parse_authority(Target, none) of
        {ok, Host, Port} ->
            case domain_allowed(Host, Domains) of
                false ->
                    send_error(CSock, 403, <<"Forbidden">>, <<"domain not in allowlist\n">>);
                true ->
                    case connect_validated(Host, Port, AllowPrivate) of
                        {ok, UpSock} ->
                            try
                                ok = gen_tcp:send(CSock, <<"HTTP/1.1 200 Connection Established\r\n\r\n">>),
                                case Rest of
                                    <<>> -> ok;
                                    _ -> ok = gen_tcp:send(UpSock, Rest)
                                end,
                                relay(CSock, UpSock)
                            after
                                catch gen_tcp:close(UpSock)
                            end;
                        {error, private_address} ->
                            send_error(CSock, 403, <<"Forbidden">>, <<"blocked private or loopback address\n">>);
                        {error, resolve_failed} ->
                            send_error(CSock, 502, <<"Bad Gateway">>, <<"could not resolve target host\n">>);
                        {error, connect_failed} ->
                            send_error(CSock, 502, <<"Bad Gateway">>, <<"could not connect to target host\n">>)
                    end
            end;
        error ->
            send_error(CSock, 400, <<"Bad Request">>, <<"invalid CONNECT authority\n">>)
    end.

handle_http(CSock, Method, Target, Headers, Rest, Domains, AllowPrivate) ->
    case parse_http_proxy_url(Target) of
        {ok, Host, Port, OriginTarget} ->
            case domain_allowed(Host, Domains) of
                false ->
                    send_error(CSock, 403, <<"Forbidden">>, <<"domain not in allowlist\n">>);
                true ->
                    case parse_body_framing(Headers) of
                        {error, ReasonMsg} ->
                            send_error(CSock, 400, <<"Bad Request">>, ReasonMsg);
                        {ok, Framing} ->
                            case connect_validated(Host, Port, AllowPrivate) of
                                {ok, UpSock} ->
                                    try
                                        ForwardHeaders = build_forward_headers(Headers, Host, Port),
                                        Req = [
                                            Method, <<" ">>, OriginTarget, <<" HTTP/1.1\r\n">>,
                                            ForwardHeaders,
                                            <<"Connection: close\r\n\r\n">>
                                        ],
                                        ok = gen_tcp:send(UpSock, Req),
                                        case forward_request_body(CSock, UpSock, Framing, Rest) of
                                            ok ->
                                                relay_response(UpSock, CSock);
                                            {error, bad_framing} ->
                                                send_error(CSock, 400, <<"Bad Request">>, <<"malformed chunked request body\n">>);
                                            {error, _} ->
                                                ok
                                        end
                                    after
                                        catch gen_tcp:close(UpSock)
                                    end;
                                {error, private_address} ->
                                    send_error(CSock, 403, <<"Forbidden">>, <<"blocked private or loopback address\n">>);
                                {error, resolve_failed} ->
                                    send_error(CSock, 502, <<"Bad Gateway">>, <<"could not resolve target host\n">>);
                                {error, connect_failed} ->
                                    send_error(CSock, 502, <<"Bad Gateway">>, <<"could not connect to target host\n">>)
                            end
                    end
            end;
        error ->
            send_error(CSock, 400, <<"Bad Request">>, <<"proxy requires an http:// absolute URL without userinfo\n">>)
    end.

%% Parse HTTP/1.1 request framing (RFC 9112 §6.3) so only the single authorized
%% request body is forwarded to upstream; reject ambiguous TE+CL or malformed
%% Content-Length / unsupported Transfer-Encoding up front.
parse_body_framing(Headers) ->
    TEs = [
        string:lowercase(string:trim(Val))
        || {Name, Val} <- Headers, string:lowercase(Name) =:= <<"transfer-encoding">>
    ],
    CLs = [
        string:trim(Val)
        || {Name, Val} <- Headers, string:lowercase(Name) =:= <<"content-length">>
    ],
    case {TEs, CLs} of
        {[_ | _], [_ | _]} ->
            {error, <<"ambiguous Transfer-Encoding and Content-Length headers\n">>};
        {[_ | _], []} ->
            case TEs of
                [<<"chunked">>] -> {ok, chunked};
                _ -> {error, <<"unsupported Transfer-Encoding (only chunked is supported)\n">>}
            end;
        {[], [_ | _]} ->
            parse_content_lengths(CLs, undefined);
        {[], []} ->
            {ok, {fixed, 0}}
    end.

parse_content_lengths([], undefined) ->
    {ok, {fixed, 0}};
parse_content_lengths([], N) ->
    {ok, {fixed, N}};
parse_content_lengths([Raw | Rest], Acc) ->
    case parse_non_neg_int(Raw) of
        {ok, N} when Acc =:= undefined; Acc =:= N ->
            parse_content_lengths(Rest, N);
        {ok, _} ->
            {error, <<"conflicting Content-Length headers\n">>};
        error ->
            {error, <<"invalid Content-Length header\n">>}
    end.

parse_non_neg_int(<<>>) ->
    error;
parse_non_neg_int(Bin) ->
    case all_ascii_digits(Bin) of
        true ->
            try binary_to_integer(Bin) of
                N when N >= 0 -> {ok, N};
                _ -> error
            catch
                _:_ -> error
            end;
        false ->
            error
    end.

all_ascii_digits(<<>>) ->
    true;
all_ascii_digits(<<C, Rest/binary>>) when C >= $0, C =< $9 ->
    all_ascii_digits(Rest);
all_ascii_digits(_) ->
    false.

forward_request_body(_CSock, _UpSock, {fixed, 0}, _Rest) ->
    ok;
forward_request_body(CSock, UpSock, {fixed, Remaining}, Rest) when byte_size(Rest) > 0 ->
    Take = min(Remaining, byte_size(Rest)),
    Slice = binary:part(Rest, 0, Take),
    case gen_tcp:send(UpSock, Slice) of
        ok ->
            forward_request_body(CSock, UpSock, {fixed, Remaining - Take}, <<>>);
        {error, Reason} ->
            {error, Reason}
    end;
forward_request_body(CSock, UpSock, {fixed, Remaining}, <<>>) ->
    case gen_tcp:recv(CSock, 0, ?HEADER_TIMEOUT_MS) of
        {ok, Chunk} ->
            forward_request_body(CSock, UpSock, {fixed, Remaining}, Chunk);
        {error, Reason} ->
            {error, Reason}
    end;
forward_request_body(CSock, UpSock, chunked, Rest) ->
    forward_chunks(CSock, UpSock, Rest).

forward_chunks(CSock, UpSock, Buf) ->
    case read_crlf_line(CSock, Buf) of
        {ok, SizeLine, AfterLine} ->
            case parse_chunk_size(SizeLine) of
                {ok, 0} ->
                    case gen_tcp:send(UpSock, <<"0\r\n">>) of
                        ok -> forward_chunk_trailers(CSock, UpSock, AfterLine);
                        {error, Reason} -> {error, Reason}
                    end;
                {ok, Size} ->
                    SizeOut = [integer_to_binary(Size, 16), <<"\r\n">>],
                    case gen_tcp:send(UpSock, SizeOut) of
                        ok ->
                            case forward_exact_bytes(CSock, UpSock, Size, AfterLine) of
                                {ok, AfterData} ->
                                    case consume_crlf(CSock, AfterData) of
                                        {ok, NextBuf} ->
                                            case gen_tcp:send(UpSock, <<"\r\n">>) of
                                                ok -> forward_chunks(CSock, UpSock, NextBuf);
                                                {error, Reason} -> {error, Reason}
                                            end;
                                        {error, Reason} ->
                                            {error, Reason}
                                    end;
                                {error, Reason} ->
                                    {error, Reason}
                            end;
                        {error, Reason} ->
                            {error, Reason}
                    end;
                error ->
                    {error, bad_framing}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

forward_chunk_trailers(CSock, UpSock, Buf) ->
    case read_crlf_line(CSock, Buf) of
        {ok, <<>>, _After} ->
            gen_tcp:send(UpSock, <<"\r\n">>);
        {ok, Line, After} ->
            case gen_tcp:send(UpSock, [Line, <<"\r\n">>]) of
                ok -> forward_chunk_trailers(CSock, UpSock, After);
                {error, Reason} -> {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

read_crlf_line(Sock, Buf) ->
    case binary:match(Buf, <<"\r\n">>) of
        {Pos, 2} when Pos > ?MAX_HEADER_BYTES ->
            {error, bad_framing};
        {Pos, 2} ->
            Line = binary:part(Buf, 0, Pos),
            case binary:match(Line, [<<"\r">>, <<"\n">>]) of
                nomatch ->
                    Rest = binary:part(Buf, Pos + 2, byte_size(Buf) - Pos - 2),
                    {ok, Line, Rest};
                _ ->
                    {error, bad_framing}
            end;
        nomatch when byte_size(Buf) >= ?MAX_HEADER_BYTES ->
            {error, bad_framing};
        nomatch ->
            case gen_tcp:recv(Sock, 0, ?HEADER_TIMEOUT_MS) of
                {ok, Chunk} -> read_crlf_line(Sock, <<Buf/binary, Chunk/binary>>);
                {error, Reason} -> {error, Reason}
            end
    end.

parse_chunk_size(Line) ->
    SizePart = case binary:split(Line, <<";">>) of
        [Hex | _] -> string:trim(Hex);
        _ -> <<>>
    end,
    case SizePart of
        <<>> ->
            error;
        _ ->
            try binary_to_integer(SizePart, 16) of
                N when N >= 0 -> {ok, N};
                _ -> error
            catch
                _:_ -> error
            end
    end.

forward_exact_bytes(_CSock, _UpSock, 0, Buf) ->
    {ok, Buf};
forward_exact_bytes(CSock, UpSock, Remaining, Buf) when byte_size(Buf) > 0 ->
    Take = min(Remaining, byte_size(Buf)),
    Slice = binary:part(Buf, 0, Take),
    Tail = binary:part(Buf, Take, byte_size(Buf) - Take),
    case gen_tcp:send(UpSock, Slice) of
        ok -> forward_exact_bytes(CSock, UpSock, Remaining - Take, Tail);
        {error, Reason} -> {error, Reason}
    end;
forward_exact_bytes(CSock, UpSock, Remaining, <<>>) ->
    case gen_tcp:recv(CSock, 0, ?HEADER_TIMEOUT_MS) of
        {ok, Chunk} -> forward_exact_bytes(CSock, UpSock, Remaining, Chunk);
        {error, Reason} -> {error, Reason}
    end.

consume_crlf(_CSock, <<"\r\n", Rest/binary>>) ->
    {ok, Rest};
consume_crlf(_CSock, Buf) when byte_size(Buf) >= 2 ->
    {error, bad_framing};
consume_crlf(CSock, Buf) ->
    case gen_tcp:recv(CSock, 0, ?HEADER_TIMEOUT_MS) of
        {ok, Chunk} -> consume_crlf(CSock, <<Buf/binary, Chunk/binary>>);
        {error, Reason} -> {error, Reason}
    end.

%% One-way upstream -> client response relay for plain HTTP requests once the
%% authorized request body has been forwarded (no further client bytes reach
%% upstream).
relay_response(UpSock, CSock) ->
    case gen_tcp:recv(UpSock, 0) of
        {ok, Data} ->
            case gen_tcp:send(CSock, Data) of
                ok -> relay_response(UpSock, CSock);
                {error, _} -> ok
            end;
        {error, _} ->
            ok
    end.

%% Single-process bidirectional relay using `{active, once}` on both sockets
%% with clean half-close propagation.
relay(CSock, UpSock) ->
    ok = inet:setopts(CSock, [{active, once}]),
    ok = inet:setopts(UpSock, [{active, once}]),
    relay_loop(CSock, UpSock, open, open).

relay_loop(_CSock, _UpSock, closed, closed) ->
    ok;
relay_loop(CSock, UpSock, CState, UState) ->
    receive
        {tcp, CSock, Data} ->
            case gen_tcp:send(UpSock, Data) of
                ok ->
                    case inet:setopts(CSock, [{active, once}]) of
                        ok -> relay_loop(CSock, UpSock, CState, UState);
                        {error, _} -> ok
                    end;
                {error, _} ->
                    ok
            end;
        {tcp, UpSock, Data} ->
            case gen_tcp:send(CSock, Data) of
                ok ->
                    case inet:setopts(UpSock, [{active, once}]) of
                        ok -> relay_loop(CSock, UpSock, CState, UState);
                        {error, _} -> ok
                    end;
                {error, _} ->
                    ok
            end;
        {tcp_closed, CSock} ->
            _ = catch gen_tcp:shutdown(UpSock, write),
            relay_loop(CSock, UpSock, closed, UState);
        {tcp_closed, UpSock} ->
            _ = catch gen_tcp:shutdown(CSock, write),
            relay_loop(CSock, UpSock, CState, closed);
        {tcp_error, _, _} ->
            ok
    end.

%% ---------------------------------------------------------------------------
%% SSRF guard & DNS-rebinding-safe connect
%% ---------------------------------------------------------------------------

connect_validated(Host, Port, AllowPrivate) ->
    case resolve_validated_ips(Host, AllowPrivate) of
        {ok, Ips} ->
            connect_any(Ips, Port);
        {error, Reason} ->
            {error, Reason}
    end.

resolve_validated_ips(Host, AllowPrivate) ->
    CleanHost = strip_brackets(Host),
    HostStr = binary_to_list(CleanHost),
    case inet:parse_address(HostStr) of
        {ok, Ip} ->
            case AllowPrivate orelse (not is_private_ip(Ip)) of
                true -> {ok, [Ip]};
                false -> {error, private_address}
            end;
        {error, _} ->
            V4 = case inet:getaddrs(HostStr, inet, ?CONNECT_TIMEOUT_MS) of
                {ok, Addrs4} -> Addrs4;
                {error, _} -> []
            end,
            V6 = case inet:getaddrs(HostStr, inet6, ?CONNECT_TIMEOUT_MS) of
                {ok, Addrs6} -> Addrs6;
                {error, _} -> []
            end,
            All = V4 ++ V6,
            case All of
                [] ->
                    {error, resolve_failed};
                _ ->
                    HasPrivate = lists:any(fun is_private_ip/1, All),
                    case (not AllowPrivate) andalso HasPrivate of
                        true -> {error, private_address};
                        false -> {ok, All}
                    end
            end
    end.

connect_any([], _Port) ->
    {error, connect_failed};
connect_any([Ip | Rest], Port) ->
    Family = case tuple_size(Ip) of
        4 -> inet;
        8 -> inet6
    end,
    case gen_tcp:connect(Ip, Port, [binary, Family, {active, false}, {packet, raw}], ?CONNECT_TIMEOUT_MS) of
        {ok, Sock} -> {ok, Sock};
        {error, _} -> connect_any(Rest, Port)
    end.

is_private_ip({A, B, C, _D}) ->
    A =:= 0 orelse
    A =:= 10 orelse
    A =:= 127 orelse
    (A =:= 169 andalso B =:= 254) orelse
    (A =:= 172 andalso B >= 16 andalso B =< 31) orelse
    (A =:= 192 andalso B =:= 0 andalso (C =:= 0 orelse C =:= 2)) orelse
    (A =:= 192 andalso B =:= 168) orelse
    (A =:= 198 andalso B >= 18 andalso B =< 19) orelse
    (A =:= 198 andalso B =:= 51 andalso C =:= 100) orelse
    (A =:= 203 andalso B =:= 0 andalso C =:= 113) orelse
    (A =:= 100 andalso B >= 64 andalso B =< 127) orelse
    A >= 224;
is_private_ip({0, 0, 0, 0, 0, 0, 0, 0}) ->
    true;
is_private_ip({0, 0, 0, 0, 0, 0, 0, 1}) ->
    true;
is_private_ip({0, 0, 0, 0, 0, 16#ffff, Hi, Lo}) ->
    is_private_ip({Hi bsr 8, Hi band 255, Lo bsr 8, Lo band 255});
is_private_ip({0, 0, 0, 0, 0, 0, Hi, Lo}) ->
    is_private_ip({Hi bsr 8, Hi band 255, Lo bsr 8, Lo band 255});
is_private_ip({16#0064, 16#ff9b, 0, 0, 0, 0, Hi, Lo}) ->
    is_private_ip({Hi bsr 8, Hi band 255, Lo bsr 8, Lo band 255});
is_private_ip({16#2001, 16#0db8, _, _, _, _, _, _}) ->
    true;
is_private_ip({W1, _W2, _W3, _W4, _W5, _W6, _W7, _W8}) ->
    ((W1 band 16#ffc0) =:= 16#fe80) orelse
    ((W1 band 16#fe00) =:= 16#fc00) orelse
    ((W1 band 16#ff00) =:= 16#ff00);
is_private_ip(_) ->
    true.

%% ---------------------------------------------------------------------------
%% Domain allowlist & HTTP parsing helpers
%% ---------------------------------------------------------------------------

domain_allowed(_Host, []) ->
    true;
domain_allowed(Host, Patterns) ->
    Norm = normalize_host(Host),
    lists:any(fun(Pat) -> match_domain(Norm, Pat) end, Patterns).

normalize_host(Host) ->
    Lower = string:lowercase(strip_brackets(string:trim(Host))),
    case Lower of
        <<>> -> <<>>;
        _ ->
            Size = byte_size(Lower),
            case binary:at(Lower, Size - 1) of
                $. -> binary:part(Lower, 0, Size - 1);
                _ -> Lower
            end
    end.

match_domain(Host, <<"*.", Base/binary>>) ->
    Suffix = <<".", Base/binary>>,
    HSize = byte_size(Host),
    SSize = byte_size(Suffix),
    HSize > SSize andalso binary:part(Host, HSize - SSize, SSize) =:= Suffix;
match_domain(Host, Exact) ->
    Host =:= Exact.

check_auth(_Headers, none) ->
    true;
check_auth(Headers, Expected) ->
    case find_header(Headers, <<"proxy-authorization">>) of
        {ok, Val} ->
            Trimmed = string:trim(Val),
            byte_size(Trimmed) =:= byte_size(Expected)
                andalso crypto:hash_equals(Trimmed, Expected);
        error ->
            false
    end.

find_header([], _LowerName) ->
    error;
find_header([{Name, Val} | Rest], LowerName) ->
    case string:lowercase(Name) =:= LowerName of
        true -> {ok, Val};
        false -> find_header(Rest, LowerName)
    end.

parse_headers(Lines) ->
    lists:filtermap(
        fun(Line) ->
            case binary:split(Line, <<":">>) of
                [Name, Val] ->
                    TName = string:trim(Name),
                    case TName of
                        <<>> -> false;
                        _ -> {true, {TName, string:trim(Val)}}
                    end;
                _ ->
                    false
            end
        end,
        Lines
    ).

parse_request_line(Line) ->
    case binary:split(Line, <<" ">>, [global]) of
        [Method, Target, Version] when Method =/= <<>>, Target =/= <<>>, Version =/= <<>> ->
            {ok, Method, Target, Version};
        _ ->
            error
    end.

is_allowed_http_method(<<"GET">>) -> true;
is_allowed_http_method(<<"HEAD">>) -> true;
is_allowed_http_method(<<"POST">>) -> true;
is_allowed_http_method(<<"PUT">>) -> true;
is_allowed_http_method(<<"PATCH">>) -> true;
is_allowed_http_method(<<"DELETE">>) -> true;
is_allowed_http_method(<<"OPTIONS">>) -> true;
is_allowed_http_method(_) -> false.

parse_http_proxy_url(Target) ->
    case Target of
        <<H, T1, T2, P, $:, $/, $/, Rest/binary>>
            when (H =:= $h orelse H =:= $H),
                 (T1 =:= $t orelse T1 =:= $T),
                 (T2 =:= $t orelse T2 =:= $T),
                 (P =:= $p orelse P =:= $P) ->
            {Authority, OriginTarget} = split_authority_and_path(Rest),
            case binary:match(Authority, <<"@">>) of
                nomatch ->
                    case parse_authority(Authority, 80) of
                        {ok, Host, Port} -> {ok, Host, Port, OriginTarget};
                        error -> error
                    end;
                _ ->
                    error
            end;
        _ ->
            error
    end.

split_authority_and_path(Bin) ->
    case find_first_delim(Bin, 0) of
        none ->
            {Bin, <<"/">>};
        {slash, Pos} ->
            {binary:part(Bin, 0, Pos), binary:part(Bin, Pos, byte_size(Bin) - Pos)};
        {query, Pos} ->
            {binary:part(Bin, 0, Pos), <<"/", (binary:part(Bin, Pos, byte_size(Bin) - Pos))/binary>>}
    end.

find_first_delim(Bin, Pos) when Pos >= byte_size(Bin) ->
    none;
find_first_delim(Bin, Pos) ->
    case binary:at(Bin, Pos) of
        $/ -> {slash, Pos};
        $? -> {query, Pos};
        $# -> {slash, Pos};
        _ -> find_first_delim(Bin, Pos + 1)
    end.

parse_authority(<<$[, Rest/binary>>, DefaultPort) ->
    case binary:split(Rest, <<"]">>) of
        [Ipv6, <<>>] when Ipv6 =/= <<>>, DefaultPort =/= none ->
            {ok, <<$[, Ipv6/binary, $]>>, DefaultPort};
        [Ipv6, <<":", PortBin/binary>>] when Ipv6 =/= <<>> ->
            case parse_port(PortBin) of
                {ok, Port} -> {ok, <<$[, Ipv6/binary, $]>>, Port};
                error -> error
            end;
        _ ->
            error
    end;
parse_authority(Authority, DefaultPort) ->
    case binary:split(Authority, <<":">>, [global]) of
        [Host] when Host =/= <<>>, DefaultPort =/= none ->
            {ok, Host, DefaultPort};
        [Host, PortBin] when Host =/= <<>> ->
            case parse_port(PortBin) of
                {ok, Port} -> {ok, Host, Port};
                error -> error
            end;
        _ ->
            error
    end.

parse_port(Bin) ->
    try binary_to_integer(Bin) of
        Port when Port >= 1, Port =< 65535 -> {ok, Port};
        _ -> error
    catch
        _:_ -> error
    end.

build_forward_headers(Headers, Host, Port) ->
    Filtered = lists:filter(
        fun({Name, _Val}) ->
            case string:lowercase(Name) of
                <<"proxy-authorization">> -> false;
                <<"proxy-connection">> -> false;
                <<"connection">> -> false;
                <<"keep-alive">> -> false;
                <<"host">> -> false;
                _ -> true
            end
        end,
        Headers
    ),
    BareHost = strip_brackets(Host),
    FormattedHost = case binary:match(BareHost, <<":">>) of
        nomatch -> BareHost;
        _ -> <<"[", BareHost/binary, "]">>
    end,
    HostHeader = case Port of
        80 -> FormattedHost;
        _ -> <<FormattedHost/binary, ":", (integer_to_binary(Port))/binary>>
    end,
    WithHost = [{<<"Host">>, HostHeader} | Filtered],
    [[Name, <<": ">>, Val, <<"\r\n">>] || {Name, Val} <- WithHost].

strip_brackets(Bin) ->
    Size = byte_size(Bin),
    case Size >= 2 andalso binary:at(Bin, 0) =:= $[ andalso binary:at(Bin, Size - 1) =:= $] of
        true -> binary:part(Bin, 1, Size - 2);
        false -> Bin
    end.

send_auth_required(Sock) ->
    Body = <<"proxy authentication required\n">>,
    Resp = [
        <<"HTTP/1.1 407 Proxy Authentication Required\r\n">>,
        <<"Proxy-Authenticate: Basic realm=\"nexus\"\r\n">>,
        <<"Content-Type: text/plain\r\n">>,
        <<"Content-Length: ">>, integer_to_binary(byte_size(Body)), <<"\r\n">>,
        <<"Connection: close\r\n\r\n">>,
        Body
    ],
    _ = catch gen_tcp:send(Sock, Resp),
    ok.

send_error(Sock, Status, Reason, Body) ->
    Resp = [
        <<"HTTP/1.1 ">>, integer_to_binary(Status), <<" ">>, Reason, <<"\r\n">>,
        <<"Content-Type: text/plain\r\n">>,
        <<"Content-Length: ">>, integer_to_binary(byte_size(Body)), <<"\r\n">>,
        <<"Connection: close\r\n\r\n">>,
        Body
    ],
    _ = catch gen_tcp:send(Sock, Resp),
    ok.

random_token() ->
    binary:encode_hex(crypto:strong_rand_bytes(16), lowercase).

format_reason(Prefix, Reason) ->
    Msg = iolist_to_binary(io_lib:format("~s: ~p", [Prefix, Reason])),
    Msg.
