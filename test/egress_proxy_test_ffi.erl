-module(egress_proxy_test_ffi).

-export([
    start_http_target/0,
    start_inspect_http_target/0,
    start_echo_target/0,
    stop_target/1,
    tcp_exchange/3,
    unix_exchange/2,
    connect_exchange/4,
    unix_connect_exchange/3
]).

%% Start a local loopback HTTP server that replies 200 OK with body `pong`
%% (or `leaked_proxy_auth` if the upstream saw a Proxy-Authorization header).
%% Monitors the calling test process so mid-test assertion aborts never leak
%% the listen socket or acceptor.
start_http_target() ->
    Caller = self(),
    {ok, LSock} = gen_tcp:listen(0, [
        binary, {ip, {127, 0, 0, 1}}, {active, false}, {packet, raw}, {reuseaddr, true}
    ]),
    {ok, Port} = inet:port(LSock),
    Pid = spawn(fun() ->
        target_guard(Caller, LSock, fun http_handle/1)
    end),
    ok = gen_tcp:controlling_process(LSock, Pid),
    Pid ! go,
    {ok, {Pid, Port}}.

%% Start a local loopback HTTP server that echoes back every byte it received
%% from the proxy (draining with a brief 100ms idle window after headers so any
%% smuggled/pipelined trailing bytes would show up in the response body).
start_inspect_http_target() ->
    Caller = self(),
    {ok, LSock} = gen_tcp:listen(0, [
        binary, {ip, {127, 0, 0, 1}}, {active, false}, {packet, raw}, {reuseaddr, true}
    ]),
    {ok, Port} = inet:port(LSock),
    Pid = spawn(fun() ->
        target_guard(Caller, LSock, fun inspect_http_handle/1)
    end),
    ok = gen_tcp:controlling_process(LSock, Pid),
    Pid ! go,
    {ok, {Pid, Port}}.

%% Start a local loopback TCP echo server for testing CONNECT tunnels.
%% Monitors the calling test process so mid-test assertion aborts never leak
%% the listen socket or acceptor.
start_echo_target() ->
    Caller = self(),
    {ok, LSock} = gen_tcp:listen(0, [
        binary, {ip, {127, 0, 0, 1}}, {active, false}, {packet, raw}, {reuseaddr, true}
    ]),
    {ok, Port} = inet:port(LSock),
    Pid = spawn(fun() ->
        target_guard(Caller, LSock, fun echo_handle/1)
    end),
    ok = gen_tcp:controlling_process(LSock, Pid),
    Pid ! go,
    {ok, {Pid, Port}}.

target_guard(Caller, LSock, HandleFun) ->
    Mon = erlang:monitor(process, Caller),
    receive
        go ->
            AcceptPid = spawn_link(fun() -> target_accept(LSock, HandleFun) end),
            receive
                {'DOWN', Mon, process, _, _} ->
                    catch gen_tcp:close(LSock),
                    exit(AcceptPid, kill);
                {stop, From, Ref} ->
                    erlang:demonitor(Mon, [flush]),
                    catch gen_tcp:close(LSock),
                    exit(AcceptPid, kill),
                    From ! {stopped, Ref}
            end;
        {'DOWN', Mon, process, _, _} ->
            catch gen_tcp:close(LSock);
        {stop, From, Ref} ->
            erlang:demonitor(Mon, [flush]),
            catch gen_tcp:close(LSock),
            From ! {stopped, Ref}
    end.

target_accept(LSock, HandleFun) ->
    case gen_tcp:accept(LSock) of
        {ok, Sock} ->
            spawn(fun() -> HandleFun(Sock) end),
            target_accept(LSock, HandleFun);
        {error, _} ->
            ok
    end.

http_handle(Sock) ->
    case recv_until_head(Sock, <<>>) of
        {ok, Data} ->
            Lower = string:lowercase(Data),
            Body = case binary:match(Lower, <<"proxy-authorization">>) of
                nomatch -> <<"pong">>;
                _ -> <<"leaked_proxy_auth">>
            end,
            Resp = [
                <<"HTTP/1.1 200 OK\r\nContent-Length: ">>,
                integer_to_binary(byte_size(Body)),
                <<"\r\nConnection: close\r\n\r\n">>,
                Body
            ],
            _ = gen_tcp:send(Sock, Resp),
            gen_tcp:close(Sock);
        {error, _} ->
            gen_tcp:close(Sock)
    end.

inspect_http_handle(Sock) ->
    Data = recv_until_idle(Sock, <<>>),
    Resp = [
        <<"HTTP/1.1 200 OK\r\nContent-Length: ">>,
        integer_to_binary(byte_size(Data)),
        <<"\r\nConnection: close\r\n\r\n">>,
        Data
    ],
    _ = gen_tcp:send(Sock, Resp),
    gen_tcp:close(Sock).

recv_until_idle(Sock, Acc) ->
    Timeout = case byte_size(Acc) of
        0 -> 5000;
        _ -> 80
    end,
    case gen_tcp:recv(Sock, 0, Timeout) of
        {ok, Chunk} -> recv_until_idle(Sock, <<Acc/binary, Chunk/binary>>);
        {error, _} -> Acc
    end.

echo_handle(Sock) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} ->
            _ = gen_tcp:send(Sock, <<"echo:", Data/binary>>),
            gen_tcp:close(Sock);
        {error, _} ->
            gen_tcp:close(Sock)
    end.

stop_target(Pid) when is_pid(Pid) ->
    Mon = erlang:monitor(process, Pid),
    Ref = make_ref(),
    Pid ! {stop, self(), Ref},
    receive
        {stopped, Ref} ->
            erlang:demonitor(Mon, [flush]);
        {'DOWN', Mon, process, Pid, _} ->
            ok
    after 2000 ->
        erlang:demonitor(Mon, [flush]),
        exit(Pid, kill)
    end,
    nil.

tcp_exchange(Host, Port, Payload) ->
    case gen_tcp:connect(binary_to_list(Host), Port, [binary, {active, false}, {packet, raw}], 5000) of
        {ok, Sock} ->
            ok = gen_tcp:send(Sock, Payload),
            Res = recv_all(Sock, <<>>),
            gen_tcp:close(Sock),
            format_recv(Res);
        {error, Reason} ->
            {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
    end.

unix_exchange(SockPath, Payload) ->
    case gen_tcp:connect({local, binary_to_list(SockPath)}, 0, [binary, {active, false}, {packet, raw}], 5000) of
        {ok, Sock} ->
            ok = gen_tcp:send(Sock, Payload),
            Res = recv_all(Sock, <<>>),
            gen_tcp:close(Sock),
            format_recv(Res);
        {error, Reason} ->
            {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
    end.

connect_exchange(Host, Port, ConnectReq, TunnelPayload) ->
    case gen_tcp:connect(binary_to_list(Host), Port, [binary, {active, false}, {packet, raw}], 5000) of
        {ok, Sock} ->
            ok = gen_tcp:send(Sock, ConnectReq),
            case recv_until_head(Sock, <<>>) of
                {ok, Head} ->
                    case binary:match(Head, <<"200">>) of
                        nomatch ->
                            gen_tcp:close(Sock),
                            {ok, {Head, <<>>}};
                        _ ->
                            ok = gen_tcp:send(Sock, TunnelPayload),
                            Res = recv_all(Sock, <<>>),
                            gen_tcp:close(Sock),
                            case Res of
                                {ok, Body} ->
                                    {ok, {Head, Body}};
                                {error, Reason} ->
                                    {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
                            end
                    end;
                {error, Reason} ->
                    gen_tcp:close(Sock),
                    {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
            end;
        {error, Reason} ->
            {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
    end.

unix_connect_exchange(SockPath, ConnectReq, TunnelPayload) ->
    case gen_tcp:connect({local, binary_to_list(SockPath)}, 0, [binary, {active, false}, {packet, raw}], 5000) of
        {ok, Sock} ->
            ok = gen_tcp:send(Sock, ConnectReq),
            case recv_until_head(Sock, <<>>) of
                {ok, Head} ->
                    case binary:match(Head, <<"200">>) of
                        nomatch ->
                            gen_tcp:close(Sock),
                            {ok, {Head, <<>>}};
                        _ ->
                            ok = gen_tcp:send(Sock, TunnelPayload),
                            Res = recv_all(Sock, <<>>),
                            gen_tcp:close(Sock),
                            case Res of
                                {ok, Body} ->
                                    {ok, {Head, Body}};
                                {error, Reason} ->
                                    {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
                            end
                    end;
                {error, Reason} ->
                    gen_tcp:close(Sock),
                    {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
            end;
        {error, Reason} ->
            {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
    end.

recv_until_head(Sock, Acc) ->
    case binary:match(Acc, <<"\r\n\r\n">>) of
        {Pos, 4} ->
            {ok, binary:part(Acc, 0, Pos + 4)};
        nomatch ->
            case gen_tcp:recv(Sock, 0, 5000) of
                {ok, Chunk} -> recv_until_head(Sock, <<Acc/binary, Chunk/binary>>);
                {error, Reason} -> {error, Reason}
            end
    end.

recv_all(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Chunk} -> recv_all(Sock, <<Acc/binary, Chunk/binary>>);
        {error, closed} -> {ok, Acc};
        {error, Reason} -> {error, Reason}
    end.

format_recv({ok, Bin}) ->
    {ok, Bin};
format_recv({error, Reason}) ->
    {error, iolist_to_binary(io_lib:format("~p", [Reason]))}.
