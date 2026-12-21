%%% HTTP client checks against a test-owned listener. No real music library.
-module(radio_http_tests).

-include_lib("eunit/include/eunit.hrl").

%% A peer that replies and closes must not lose a short body.
close_after_short_body_test() ->
    Body = <<"ok">>,
    {Listen, Port} = start_once(fun(Sock) ->
        {ok, _} = gen_tcp:recv(Sock, 0, 2000),
        gen_tcp:send(Sock, [
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n",
            Body
        ])
    end),
    try
        Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/a.flac",
        ?assertEqual({ok, 200, [{"content-length", "2"}, {"connection", "close"}], Body},
                     strip_date(radio_http:request("GET", Url, [], <<>>, #{timeout => 2000})))
    after
        gen_tcp:close(Listen)
    end.

propfind_method_test() ->
    Xml = <<"<d:multistatus xmlns:d=\"DAV:\"/>">>,
    {Listen, Port} = start_once(fun(Sock) ->
        {ok, Req} = recv_all(Sock, <<>>),
        ?assertMatch(<<"PROPFIND ", _/binary>>, Req),
        gen_tcp:send(Sock, [
            "HTTP/1.1 207 Multi-Status\r\nContent-Type: application/xml\r\n",
            io_lib:format("Content-Length: ~B\r\nConnection: close\r\n\r\n", [byte_size(Xml)]),
            Xml
        ])
    end),
    try
        Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/",
        {ok, 207, _, Got} = radio_http:request("PROPFIND", Url, [{"Depth", "1"}], <<"<x/>">>,
                                              #{timeout => 2000}),
        ?assertEqual(Xml, Got)
    after
        gen_tcp:close(Listen)
    end.

download_short_file_test() ->
    Body = <<"flac-bytes">>,
    Root = os:getenv("TMPDIR", "/tmp"),
    Dest = filename:join(Root, "radio-http-" ++ integer_to_list(erlang:system_time(nanosecond))),
    {Listen, Port} = start_once(fun(Sock) ->
        {ok, _} = gen_tcp:recv(Sock, 0, 2000),
        gen_tcp:send(Sock, [
            "HTTP/1.1 200 OK\r\n",
            io_lib:format("Content-Length: ~B\r\nConnection: close\r\n\r\n", [byte_size(Body)]),
            Body
        ])
    end),
    try
        Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/t.flac",
        ?assertEqual({ok, byte_size(Body)},
                     radio_http:download(Url, [], Dest, #{timeout => 2000})),
        ?assertEqual({ok, Body}, file:read_file(Dest))
    after
        gen_tcp:close(Listen),
        _ = file:delete(Dest)
    end.

%% ------------------------------------------------------------------

start_once(Handler) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true},
                                     {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Listen),
    spawn(fun() ->
        case gen_tcp:accept(Listen, 2000) of
            {ok, Sock} ->
                try Handler(Sock) after gen_tcp:close(Sock) end;
            {error, _} ->
                ok
        end
    end),
    {Listen, Port}.

recv_all(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, Data} ->
            Buf = <<Acc/binary, Data/binary>>,
            case binary:match(Buf, <<"\r\n\r\n">>) of
                {_, _} -> {ok, Buf};
                nomatch -> recv_all(Sock, Buf)
            end;
        {error, Reason} ->
            {error, Reason}
    end.

strip_date({ok, Status, Headers, Body}) ->
    {ok, Status, [{K, V} || {K, V} <- Headers, K =/= "date"], Body};
strip_date(Other) ->
    Other.
