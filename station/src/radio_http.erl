%%%-------------------------------------------------------------------
%% @doc Tiny HTTP/1.1 client for storage backends. OTP `httpc` rejects
%% WebDAV methods such as PROPFIND, so backends share this client.
%% Redirects are not followed.
%% @end
%%%-------------------------------------------------------------------
-module(radio_http).

-include_lib("kernel/include/file.hrl").

-export([request/5, download/4]).

-define(DEFAULT_TIMEOUT, 30000).
-define(DEFAULT_CONNECT, 10000).
-define(DEFAULT_MAX_BODY, 8388608).
-define(CHUNK, 65536).

-type headers() :: [{string(), string()}].
-type opts() :: #{
    timeout => pos_integer(),
    connect_timeout => pos_integer(),
    max_body => pos_integer(),
    ssl => list()
}.

-spec request(string() | atom(), string(), headers(), iodata(), opts()) ->
    {ok, pos_integer(), headers(), binary()} | {error, term()}.
request(Method, Url, Headers, Body, Opts) ->
    Max = maps:get(max_body, Opts, ?DEFAULT_MAX_BODY),
    case open_and_send(Method, Url, Headers, Body, Opts) of
        {ok, Sock, Status, RespHeaders} ->
            try
                case read_body(Sock, RespHeaders, Max, Opts) of
                    {ok, RespBody} ->
                        {ok, Status, RespHeaders, RespBody};
                    {error, _} = Err ->
                        Err
                end
            after
                close(Sock)
            end;
        {error, _} = Err ->
            Err
    end.

%% @doc Stream a GET body to `Dest`, aborting past `max_body`.
-spec download(string(), headers(), file:filename_all(), opts()) ->
    {ok, non_neg_integer()} | {error, term()}.
download(Url, Headers, Dest, Opts) ->
    Max = maps:get(max_body, Opts, ?DEFAULT_MAX_BODY),
    case open_and_send("GET", Url, Headers, <<>>, Opts) of
        {ok, Sock, Status, RespHeaders} when Status =:= 200; Status =:= 206 ->
            try
                stream_body(Sock, RespHeaders, Dest, Max, Opts)
            after
                close(Sock)
            end;
        {ok, Sock, Status, _} ->
            close(Sock),
            {error, {http_status, Status}};
        {error, _} = Err ->
            Err
    end.

%% ------------------------------------------------------------------

open_and_send(Method0, Url, Headers, Body, Opts) ->
    Method = string:uppercase(to_list(Method0)),
    case parse_url(Url) of
        {ok, Target} ->
            case connect(Target, Opts) of
                {ok, Sock} ->
                    case send_request(Sock, Method, Target, Headers, Body) of
                        ok ->
                            case read_headers(Sock, Opts) of
                                {ok, Status, RespHeaders} ->
                                    {ok, Sock, Status, RespHeaders};
                                {error, Reason} ->
                                    close(Sock),
                                    {error, Reason}
                            end;
                        {error, Reason} ->
                            close(Sock),
                            {error, Reason}
                    end;
                {error, Reason} ->
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

parse_url(Url) ->
    case uri_string:parse(Url) of
        #{scheme := Scheme, host := Host} = Parts
          when Scheme =:= "http"; Scheme =:= "https" ->
            Port = maps:get(port, Parts, default_port(Scheme)),
            Path0 = maps:get(path, Parts, "/"),
            Path = case Path0 of
                "" -> "/";
                P -> P
            end,
            Query = case maps:get(query, Parts, undefined) of
                undefined -> "";
                "" -> "";
                Q -> "?" ++ Q
            end,
            Userinfo = maps:get(userinfo, Parts, undefined),
            {ok, #{
                scheme => Scheme,
                host => Host,
                port => Port,
                path => Path ++ Query,
                userinfo => Userinfo
            }};
        _ ->
            {error, bad_url}
    end.

default_port("https") -> 443;
default_port(_) -> 80.

connect(#{scheme := Scheme, host := Host, port := Port}, Opts) ->
    Timeout = maps:get(connect_timeout, Opts, ?DEFAULT_CONNECT),
    TcpOpts = [binary, {active, false}, {packet, raw}],
    case Scheme of
        "http" ->
            case gen_tcp:connect(Host, Port, TcpOpts, Timeout) of
                {ok, Sock} -> {ok, {tcp, Sock}};
                {error, Reason} -> {error, Reason}
            end;
        "https" ->
            SslOpts = maps:get(ssl, Opts, default_ssl_opts()) ++ TcpOpts,
            case ssl:connect(Host, Port, SslOpts, Timeout) of
                {ok, Sock} -> {ok, {ssl, Sock}};
                {error, Reason} -> {error, Reason}
            end
    end.

default_ssl_opts() ->
    [
        {verify, verify_peer},
        {cacerts, public_key:cacerts_get()},
        {customize_hostname_check, [
            {match_fun, public_key:pkix_verify_hostname_match_fun(https)}
        ]}
    ].

send_request(Sock, Method, Target, Headers, Body) ->
    BodyBin = iolist_to_binary(Body),
    Host = host_header(Target),
    HasHost = lists:any(fun({K, _}) -> string:lowercase(K) =:= "host" end, Headers),
    HasLen = lists:any(fun({K, _}) -> string:lowercase(K) =:= "content-length" end, Headers),
    Headers1 = case HasHost of
        true -> Headers;
        false -> [{"Host", Host} | Headers]
    end,
    Headers2 = case HasLen orelse byte_size(BodyBin) =:= 0 of
        true -> Headers1;
        false -> [{"Content-Length", integer_to_list(byte_size(BodyBin))} | Headers1]
    end,
    Headers3 = [{"Connection", "close"} | Headers2],
    Req = [
        Method, " ", maps:get(path, Target), " HTTP/1.1\r\n",
        [[K, ": ", V, "\r\n"] || {K, V} <- Headers3],
        "\r\n",
        BodyBin
    ],
    send(Sock, Req).

host_header(#{host := Host, port := Port, scheme := Scheme}) ->
    case {Scheme, Port} of
        {"http", 80} -> Host;
        {"https", 443} -> Host;
        {_, Port} -> Host ++ ":" ++ integer_to_list(Port)
    end.

read_headers(Sock, Opts) ->
    Timeout = maps:get(timeout, Opts, ?DEFAULT_TIMEOUT),
    case recv_until(Sock, <<"\r\n\r\n">>, <<>>, 65536, Timeout) of
        {ok, Head, Rest} ->
            put_buffer(Sock, Rest),
            parse_head(Head);
        {error, _} = Err ->
            Err
    end.

parse_head(Head) ->
    case binary:split(Head, <<"\r\n">>, [global]) of
        [StatusLine | HeaderLines] ->
            case parse_status(StatusLine) of
                {ok, Status} ->
                    {ok, Status, parse_header_lines(HeaderLines)};
                error ->
                    {error, bad_status}
            end;
        _ ->
            {error, bad_status}
    end.

parse_status(Line) ->
    case binary:split(Line, <<" ">>, [global]) of
        [_Ver, Code | _] ->
            case string:to_integer(binary_to_list(Code)) of
                {N, ""} when N >= 100, N =< 599 -> {ok, N};
                _ -> error
            end;
        _ ->
            error
    end.

parse_header_lines(Lines) ->
    lists:filtermap(fun(Line) ->
        case binary:split(Line, <<":">>) of
            [K, V] ->
                {true, {string:lowercase(binary_to_list(K)),
                        string:trim(binary_to_list(V))}};
            _ ->
                false
        end
    end, Lines).

read_body(Sock, Headers, Max, Opts) ->
    Timeout = maps:get(timeout, Opts, ?DEFAULT_TIMEOUT),
    case transfer(Headers) of
        chunked ->
            read_chunked(Sock, Max, Timeout, <<>>);
        {length, 0} ->
            {ok, <<>>};
        {length, N} when N > Max ->
            {error, body_too_large};
        {length, N} ->
            recv_exact(Sock, N, Timeout, take_buffer(Sock));
        close ->
            recv_until_close(Sock, Max, Timeout, take_buffer(Sock))
    end.

stream_body(Sock, Headers, Dest, Max, Opts) ->
    Timeout = maps:get(timeout, Opts, ?DEFAULT_TIMEOUT),
    case file:open(Dest, [write, binary, raw]) of
        {ok, Fd} ->
            try
                case transfer(Headers) of
                    chunked ->
                        stream_chunked(Sock, Fd, Max, Timeout, 0);
                    {length, N} when N > Max ->
                        {error, body_too_large};
                    {length, N} ->
                        stream_exact(Sock, Fd, N, Timeout, take_buffer(Sock), 0);
                    close ->
                        stream_until_close(Sock, Fd, Max, Timeout, take_buffer(Sock), 0)
                end
            after
                _ = file:close(Fd)
            end;
        {error, Reason} ->
            {error, Reason}
    end.

transfer(Headers) ->
    case header("transfer-encoding", Headers) of
        undefined ->
            case header("content-length", Headers) of
                undefined ->
                    close;
                Len ->
                    case string:to_integer(Len) of
                        {N, ""} when N >= 0 -> {length, N};
                        _ -> close
                    end
            end;
        Enc ->
            case string:lowercase(Enc) of
                "chunked" -> chunked;
                _ -> close
            end
    end.

header(Name, Headers) ->
    case lists:keyfind(Name, 1, Headers) of
        {_, V} -> V;
        false -> undefined
    end.

read_chunked(Sock, Max, Timeout, Acc) ->
    case read_chunk_size(Sock, Timeout) of
        {ok, 0} ->
            {ok, Acc};
        {ok, Size} when byte_size(Acc) + Size > Max ->
            {error, body_too_large};
        {ok, Size} ->
            case recv_exact(Sock, Size + 2, Timeout, take_buffer(Sock)) of
                {ok, <<Chunk:Size/binary, "\r\n">>} ->
                    read_chunked(Sock, Max, Timeout, <<Acc/binary, Chunk/binary>>);
                {ok, _} ->
                    {error, bad_chunk};
                {error, _} = Err ->
                    Err
            end;
        {error, _} = Err ->
            Err
    end.

stream_chunked(Sock, Fd, Max, Timeout, Written) ->
    case read_chunk_size(Sock, Timeout) of
        {ok, 0} ->
            {ok, Written};
        {ok, Size} when Written + Size > Max ->
            {error, body_too_large};
        {ok, Size} ->
            case recv_exact(Sock, Size + 2, Timeout, take_buffer(Sock)) of
                {ok, <<Chunk:Size/binary, "\r\n">>} ->
                    case file:write(Fd, Chunk) of
                        ok -> stream_chunked(Sock, Fd, Max, Timeout, Written + Size);
                        {error, Reason} -> {error, Reason}
                    end;
                {ok, _} ->
                    {error, bad_chunk};
                {error, _} = Err ->
                    Err
            end;
        {error, _} = Err ->
            Err
    end.

read_chunk_size(Sock, Timeout) ->
    case recv_until(Sock, <<"\r\n">>, take_buffer(Sock), 64, Timeout) of
        {ok, Line, Rest} ->
            put_buffer(Sock, Rest),
            Hex = hd(binary:split(Line, <<";">>)),
            try binary_to_integer(string:trim(Hex), 16) of
                N when N >= 0 -> {ok, N};
                _ -> {error, bad_chunk}
            catch
                _:_ -> {error, bad_chunk}
            end;
        {error, _} = Err ->
            Err
    end.

stream_exact(_Sock, _Fd, 0, _Timeout, Rest, Written) ->
    put_buffer(_Sock, Rest),
    {ok, Written};
stream_exact(Sock, Fd, Left, Timeout, Buf, Written) ->
    case Buf of
        <<>> ->
            case recv(Sock, min(Left, ?CHUNK), Timeout) of
                {ok, Data} ->
                    write_more(Sock, Fd, Left, Timeout, Data, Written);
                {error, _} = Err ->
                    Err
            end;
        _ ->
            write_more(Sock, Fd, Left, Timeout, Buf, Written)
    end.

write_more(Sock, Fd, Left, Timeout, Data, Written) ->
    Take = min(Left, byte_size(Data)),
    <<Chunk:Take/binary, Rest/binary>> = Data,
    case file:write(Fd, Chunk) of
        ok ->
            stream_exact(Sock, Fd, Left - Take, Timeout, Rest, Written + Take);
        {error, Reason} ->
            {error, Reason}
    end.

stream_until_close(Sock, Fd, Max, Timeout, Buf, Written) ->
    case Buf of
        <<>> ->
            case recv(Sock, ?CHUNK, Timeout) of
                {ok, Data} ->
                    write_close(Sock, Fd, Max, Timeout, Data, Written);
                {error, closed} ->
                    {ok, Written};
                {error, Reason} ->
                    {error, Reason}
            end;
        _ ->
            write_close(Sock, Fd, Max, Timeout, Buf, Written)
    end.

write_close(Sock, Fd, Max, Timeout, Data, Written) ->
    case Written + byte_size(Data) > Max of
        true ->
            {error, body_too_large};
        false ->
            case file:write(Fd, Data) of
                ok ->
                    stream_until_close(Sock, Fd, Max, Timeout, <<>>, Written + byte_size(Data));
                {error, Reason} ->
                    {error, Reason}
            end
    end.

recv_exact(_Sock, 0, _Timeout, Buf) ->
    {ok, Buf};
recv_exact(Sock, N, _Timeout, Buf) when byte_size(Buf) >= N ->
    <<Data:N/binary, Rest/binary>> = Buf,
    put_buffer(Sock, Rest),
    {ok, Data};
recv_exact(Sock, N, Timeout, Buf) ->
    Need = N - byte_size(Buf),
    case recv(Sock, min(Need, ?CHUNK), Timeout) of
        {ok, Data} ->
            recv_exact(Sock, N, Timeout, <<Buf/binary, Data/binary>>);
        {error, closed} when Buf =/= <<>> ->
            {error, truncated};
        {error, _} = Err ->
            Err
    end.

recv_until_close(Sock, Max, Timeout, Acc) ->
    case recv(Sock, ?CHUNK, Timeout) of
        {ok, Data} ->
            Next = <<Acc/binary, Data/binary>>,
            case byte_size(Next) > Max of
                true -> {error, body_too_large};
                false -> recv_until_close(Sock, Max, Timeout, Next)
            end;
        {error, closed} ->
            {ok, Acc};
        {error, Reason} ->
            {error, Reason}
    end.

recv_until(Sock, Sep, Acc, Limit, Timeout) ->
    case binary:match(Acc, Sep) of
        {Pos, Len} ->
            Head = binary:part(Acc, 0, Pos),
            Rest = binary:part(Acc, Pos + Len, byte_size(Acc) - Pos - Len),
            {ok, Head, Rest};
        nomatch when byte_size(Acc) >= Limit ->
            {error, headers_too_large};
        nomatch ->
            case recv(Sock, ?CHUNK, Timeout) of
                {ok, Data} ->
                    recv_until(Sock, Sep, <<Acc/binary, Data/binary>>, Limit, Timeout);
                {error, _} = Err ->
                    Err
            end
    end.

send({tcp, Sock}, Data) ->
    gen_tcp:send(Sock, Data);
send({ssl, Sock}, Data) ->
    ssl:send(Sock, Data).

%% Length must be 0: a positive length discards already-received bytes
%% when the peer closes first (typical HTTP/1.1 Connection: close).
recv({tcp, Sock}, _N, Timeout) ->
    gen_tcp:recv(Sock, 0, Timeout);
recv({ssl, Sock}, _N, Timeout) ->
    ssl:recv(Sock, 0, Timeout).

close(Sock) ->
    _ = erase({?MODULE, Sock}),
    close_sock(Sock).

close_sock({tcp, Sock}) ->
    gen_tcp:close(Sock);
close_sock({ssl, Sock}) ->
    ssl:close(Sock).

put_buffer(Sock, Buf) ->
    put({?MODULE, Sock}, Buf).

take_buffer(Sock) ->
    case erase({?MODULE, Sock}) of
        undefined -> <<>>;
        Buf -> Buf
    end.

to_list(Atom) when is_atom(Atom) ->
    atom_to_list(Atom);
to_list(List) when is_list(List) ->
    List;
to_list(Bin) when is_binary(Bin) ->
    binary_to_list(Bin).
