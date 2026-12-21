%%%-------------------------------------------------------------------
%% @doc TCP accept + DNAS-compatible ICY streaming.
%% Each acceptor becomes the owner of exactly one client connection.
%% @end
%%%-------------------------------------------------------------------
-module(radio_listener).

-behaviour(gen_server).

%% Invoked by the supervisor child spec.
-ignore_xref([start_link/0]).

-export([start_link/0, port/0]).
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-define(SERVER, ?MODULE).
-define(HEADER_LIMIT, 65536).
-define(REQUEST_TIMEOUT, 10000).

-record(state, {
    listen :: inet:socket(),
    acceptor :: pid() | undefined,
    clients = #{} :: map()
}).

-record(client, {
    socket :: inet:socket(),
    format :: radio_config:format(),
    metaint :: pos_integer() | undefined,
    offset = 0 :: non_neg_integer(),
    pending_title :: string() | undefined,
    joining = <<>> :: binary() | done
}).

start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

%% Includes the OS-assigned port when listen_port is 0.
port() ->
    gen_server:call(?SERVER, port).

init([]) ->
    process_flag(trap_exit, true),
    Ip = radio_config:listen_ip(),
    Port = radio_config:listen_port(),
    Family = case tuple_size(Ip) of 8 -> inet6; 4 -> inet end,
    Opts = [
        Family,
        binary,
        {packet, raw},
        {active, false},
        {reuseaddr, true},
        {ip, Ip},
        {backlog, 1024},
        %% VLC and mobile players often pause reads briefly; 5s was closing
        %% live streams on short stalls. 15s still sheds dead clients.
        {send_timeout, 15000},
        {send_timeout_close, true}
    ],
    case gen_tcp:listen(Port, Opts) of
        {ok, Listen} ->
            {ok, BoundPort} = inet:port(Listen),
            logger:info("listener: bound ~s:~B, formats ~p",
                        [inet:ntoa(Ip), BoundPort, radio_config:formats()]),
            {ok, #state{listen = Listen, acceptor = acceptor(Listen)}};
        {error, Reason} ->
            {stop, {listen_failed, Reason}}
    end.

handle_call(port, _From, #state{listen = Listen} = State) ->
    {ok, Port} = inet:port(Listen),
    {reply, Port, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({accepted, Pid}, #state{acceptor = Pid, listen = Listen, clients = Clients} = State) ->
    {noreply, State#state{acceptor = acceptor(Listen), clients = Clients#{Pid => true}}};
handle_info({'EXIT', Pid, closed}, #state{acceptor = Pid} = State) ->
    {stop, listen_socket_closed, State};
handle_info({'EXIT', Pid, Reason}, #state{acceptor = Pid} = State) ->
    logger:warning("listener: accept error ~p; retrying", [Reason]),
    erlang:send_after(100, self(), accept),
    {noreply, State#state{acceptor = undefined}};
handle_info(accept, #state{acceptor = undefined, listen = Listen} = State) ->
    {noreply, State#state{acceptor = acceptor(Listen)}};
handle_info({'EXIT', Pid, _}, #state{clients = Clients} = State) ->
    {noreply, State#state{clients = maps:remove(Pid, Clients)}};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, #state{listen = Listen, clients = Clients, acceptor = Acc}) ->
    gen_tcp:close(Listen),
    is_pid(Acc) andalso exit(Acc, shutdown),
    maps:foreach(fun(Pid, _) -> exit(Pid, shutdown) end, Clients).

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

acceptor(Listen) ->
    Parent = self(),
    spawn_link(fun() -> accept(Listen, Parent) end).

accept(Listen, Parent) ->
    case gen_tcp:accept(Listen) of
        {ok, Sock} ->
            %% Never transfer the socket or leave it owned by a shared acceptor.
            Parent ! {accepted, self()},
            try serve(Sock) after gen_tcp:close(Sock) end;
        {error, Reason} ->
            exit(Reason)
    end.

serve(Sock) ->
    Deadline = erlang:monotonic_time(millisecond) + ?REQUEST_TIMEOUT,
    case recv_request(Sock, <<>>, Deadline) of
        {ok, Method, Path, WantMeta, Control} when Method =:= 'GET'; Method =:= 'HEAD' ->
            case control_route(Path) of
                skip ->
                    send_error(Sock, Method, method_not_allowed_post);
                activate ->
                    send_error(Sock, Method, method_not_allowed_post);
                false ->
                    case json_route(Path) of
                        status ->
                            serve_json(Sock, Method, status_body());
                        config ->
                            serve_json(Sock, Method, config_body());
                        playlists ->
                            serve_json(Sock, Method, playlists_body());
                        library ->
                            serve_json(Sock, Method, library_body());
                        false ->
                            case radio_config:resolve_format(Path) of
                                {ok, Format} ->
                                    serve_format(Sock, Method, Format, WantMeta);
                                {error, Reason} ->
                                    send_error(Sock, Method, Reason)
                            end
                    end
            end;
        {ok, 'POST', Path, _, Control} ->
            case control_route(Path) of
                skip ->
                    case control_auth(Control) of
                        ok ->
                            ok = radio_playlist:skip(),
                            serve_json(Sock, 'POST', json:encode(#{<<"ok">> => true}));
                        Denied ->
                            send_error(Sock, 'POST', Denied)
                    end;
                activate ->
                    case control_auth(Control) of
                        ok -> serve_activate(Sock, Path);
                        Denied -> send_error(Sock, 'POST', Denied)
                    end;
                false ->
                    send_error(Sock, 'POST', method_not_allowed)
            end;
        {ok, Method, _, _, _} ->
            send_error(Sock, Method, method_not_allowed);
        {error, closed} ->
            ok;
        {error, Reason} ->
            send_error(Sock, undefined, Reason)
    end.

%% Control POSTs need the shared token; a custom header also blocks
%% cross-site browser requests (no CORS on this listener).
control_auth(Presented) ->
    case radio_config:control_token() of
        undefined ->
            control_disabled;
        Expected when is_list(Presented), Presented =:= Expected ->
            ok;
        _ ->
            forbidden
    end.

json_route(Path0) ->
    {Path, _} = split_path_query(Path0),
    case Path of
        <<"/status">> -> status;
        <<"/config">> -> config;
        <<"/playlists">> -> playlists;
        <<"/library">> -> library;
        _ -> false
    end.

control_route(Path0) ->
    {Path, _} = split_path_query(Path0),
    case Path of
        <<"/skip">> -> skip;
        <<"/playlist/activate">> -> activate;
        _ -> false
    end.

serve_activate(Sock, Path) ->
    case query_param(Path, <<"playlist">>) of
        undefined ->
            send_error(Sock, 'POST', missing_playlist);
        Slug ->
            case radio_playlist:activate(Slug) of
                ok ->
                    serve_json(Sock, 'POST', json:encode(#{
                        <<"ok">> => true,
                        <<"active_playlist">> => unicode:characters_to_binary(
                            radio_playlist:active())
                    }));
                {error, unknown_playlist} ->
                    send_error(Sock, 'POST', unknown_playlist);
                {error, Reason} ->
                    send_error(Sock, 'POST', Reason)
            end
    end.

query_param(Path0, Key) ->
    {_, Query} = split_path_query(Path0),
    case uri_string:dissect_query(Query) of
        Pairs when is_list(Pairs) ->
            case proplists:get_value(Key, Pairs) of
                undefined -> undefined;
                <<>> -> undefined;
                Value -> Value
            end;
        {error, _, _} ->
            undefined
    end.

split_path_query(Path) ->
    case binary:split(Path, <<"?">>) of
        [P, Q] -> {P, Q};
        [P] -> {P, <<>>}
    end.

serve_json(Sock, Method, Body) ->
    Headers = [
        "HTTP/1.0 200 OK\r\n",
        "Content-Type: application/json; charset=utf-8\r\n",
        "Cache-Control: no-cache\r\n",
        "Content-Length: ", integer_to_list(iolist_size(Body)), "\r\n",
        "Connection: close\r\n\r\n"
    ],
    gen_tcp:send(Sock, [Headers, case Method of 'HEAD' -> []; _ -> Body end]).

config_body() ->
    Formats = [atom_to_binary(F) || F <- radio_config:formats()],
    json:encode(#{
        <<"music_dir">> => unicode:characters_to_binary(radio_config:music_dir()),
        <<"webdav_enabled">> => radio_config:webdav_enabled(),
        <<"webdav_url">> => webdav_url_json(),
        <<"formats">> => Formats,
        <<"default_format">> => atom_to_binary(radio_config:default_format()),
        <<"bitrate_kbps">> => radio_config:bitrate_kbps(),
        <<"scan_interval_ms">> => radio_config:scan_interval_ms(),
        <<"stream_url">> => unicode:characters_to_binary(radio_config:stream_url()),
        <<"station_name">> => unicode:characters_to_binary(radio_config:station_name())
    }).

status_body() ->
    Library = radio_playlist:tracks(),
    {Now, CurrentPath} = case radio_playlist:now_playing() of
        {ok, Path, Title} -> {track_object(Path, Title), Path};
        idle -> {null, undefined}
    end,
    Upcoming = radio_playlist:queue(),
    Queue = [track_object(Path, filename_title(Path)) || Path <- Upcoming],
    Playlist = [track_object(Path, filename_title(Path)) || Path <- Library],
    CurrentIndex = case CurrentPath of
        undefined -> null;
        _ -> index_of(CurrentPath, Library)
    end,
    Listeners = maps:from_list([
        begin
            Count = try radio_hub:listener_count(F) catch exit:_ -> 0 end,
            {atom_to_binary(F), Count}
        end
     || F <- radio_config:formats()
    ]),
    json:encode(#{
        <<"station">> => unicode:characters_to_binary(radio_config:station_name()),
        <<"stream_url">> => unicode:characters_to_binary(radio_config:stream_url()),
        <<"now_playing">> => Now,
        <<"current_index">> => CurrentIndex,
        <<"active_playlist">> => unicode:characters_to_binary(radio_playlist:active()),
        <<"playlist">> => Playlist,
        <<"queue">> => Queue,
        <<"listeners">> => Listeners
    }).

playlists_body() ->
    json:encode(#{
        <<"active">> => unicode:characters_to_binary(radio_playlist:active()),
        <<"playlists">> => radio_playlists:list()
    }).

library_body() ->
    Tracks = radio_library:catalog(),
    json:encode(#{
        <<"tracks">> => Tracks,
        <<"count">> => length(Tracks)
    }).

webdav_url_json() ->
    case radio_config:webdav_url() of
        undefined -> null;
        Url -> unicode:characters_to_binary(Url)
    end.

filename_title(Path) ->
    radio_store:display_name(Path).

index_of(Path, Library) ->
    index_of(Path, Library, 0).

index_of(_Path, [], _) ->
    null;
index_of(Path, [Path | _], Index) ->
    Index;
index_of(Path, [_ | Rest], Index) ->
    index_of(Path, Rest, Index + 1).

track_object(Path, Title) ->
    File = radio_store:basename(Path),
    #{
        <<"file">> => unicode:characters_to_binary(File),
        <<"title">> => unicode:characters_to_binary(Title)
    }.

serve_format(Sock, Method, Format, WantMeta) ->
    try initial_title(Method, Format) of
        Title ->
            Headers = radio_icy:response_headers(Format, WantMeta, Title),
            case gen_tcp:send(Sock, Headers) of
                ok when Method =:= 'GET' ->
                    stream(Sock, Format, WantMeta, Title);
                _ -> ok
            end
    catch
        exit:_ -> send_error(Sock, Method, unavailable)
    after
        case Method of
            'GET' -> radio_hub:unsubscribe(Format);
            'HEAD' -> ok
        end
    end.

initial_title('HEAD', Format) ->
    radio_hub:title(Format);
initial_title('GET', Format) ->
    monitor(process, radio_config:hub_name(Format)),
    {ok, Title} = radio_hub:subscribe(Format),
    Title.

stream(Sock, Format, WantMeta, Title) ->
    %% Detect a disconnect even when the library is empty.
    case inet:setopts(Sock, [{active, once}]) of
        ok ->
            Interval = case WantMeta of
                true -> radio_config:icy_metaint();
                false -> undefined
            end,
            client_loop(#client{socket = Sock, format = Format, metaint = Interval,
                                pending_title = Title});
        {error, _} -> ok
    end.

client_loop(#client{socket = Sock} = Client) ->
    receive
        {radio_audio, Chunk} ->
            send_audio(Chunk, Client);
        {radio_title, NewTitle} ->
            client_loop(Client#client{pending_title = NewTitle});
        {tcp_closed, Sock} -> ok;
        {tcp_error, Sock, _} -> ok;
        {tcp, Sock, _} -> ok;
        {radio_closed, _} -> ok;
        {'DOWN', _, process, _, _} -> ok
    end.

send_audio(Chunk, #client{joining = Tail, format = Format} = Client) when is_binary(Tail) ->
    %% A stream header is audio from ICY's perspective: account for it in
    %% the first interval, including when the listener joined mid-track.
    case radio_audio:stream_start(Format, <<Tail/binary, Chunk/binary>>) of
        {more, NextTail} -> client_loop(Client#client{joining = NextTail});
        Start -> send_audio(Start, Client#client{joining = done})
    end;
send_audio(Chunk, #client{metaint = undefined} = Client) ->
    write(Chunk, Client);
send_audio(Chunk, #client{metaint = Interval, offset = Offset, pending_title = Title} = Client) ->
    {Framed, Offset1, Pending} = radio_icy:frame(Chunk, Offset, Interval, Title),
    write(Framed, Client#client{offset = Offset1, pending_title = Pending}).

write(Data, #client{socket = Sock} = Client) ->
    case gen_tcp:send(Sock, Data) of
        ok -> client_loop(Client);
        {error, _} -> ok
    end.

send_error(Sock, Method, Reason) ->
    {Status, Body} = error_response(Reason),
    Allow = case Reason of
        method_not_allowed -> "Allow: GET, HEAD\r\n";
        method_not_allowed_post -> "Allow: POST\r\n";
        _ -> []
    end,
    gen_tcp:send(Sock, [
        "HTTP/1.0 ", Status, "\r\n", Allow,
        "Content-Type: text/plain; charset=utf-8\r\n",
        "Content-Length: ", integer_to_list(iolist_size(Body)), "\r\n",
        "Connection: close\r\n\r\n",
        case Method of 'HEAD' -> []; _ -> Body end
    ]).

error_response(control_disabled) ->
    {"503 Service Unavailable", "Control routes disabled: set RADIO_CONTROL_TOKEN.\n"};
error_response(forbidden) ->
    {"403 Forbidden", "Missing or invalid X-Radio-Control token.\n"};
error_response(unsupported_format) ->
    {"501 Not Implemented", "FFmpeg has no APE encoder. Try FLAC for lossless audio.\n"};
error_response(unknown_format) ->
    Names = [atom_to_list(F) || F <- radio_config:formats()],
    {"400 Bad Request", ["Unknown or disabled format. Use ?format=", lists:join("|", Names), "\n"]};
error_response(unknown_path) ->
    {"404 Not Found", "Try /stream, /status, /config, /playlists, /library, or POST /skip\n"};
error_response(unknown_playlist) ->
    {"400 Bad Request", "Unknown playlist. Use GET /playlists for slugs.\n"};
error_response(missing_playlist) ->
    {"400 Bad Request", "Missing playlist query parameter.\n"};
error_response(method_not_allowed) ->
    {"405 Method Not Allowed", "Use GET or HEAD.\n"};
error_response(method_not_allowed_post) ->
    {"405 Method Not Allowed", "Use POST.\n"};
error_response(request_too_large) ->
    {"431 Request Header Fields Too Large", "Request headers too large.\n"};
error_response(timeout) ->
    {"408 Request Timeout", "Request timed out.\n"};
error_response(unavailable) ->
    {"503 Service Unavailable", "Stream temporarily unavailable.\n"};
error_response(_) ->
    {"400 Bad Request", "Bad request.\n"}.

recv_request(Sock, Acc, Deadline) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    case gen_tcp:recv(Sock, 0, Timeout) of
        {ok, Data} ->
            Buf = <<Acc/binary, Data/binary>>,
            case binary:match(Buf, <<"\r\n\r\n">>) of
                {Pos, 4} when Pos + 4 =< ?HEADER_LIMIT ->
                    parse_request(binary:part(Buf, 0, Pos + 4));
                _ when byte_size(Buf) >= ?HEADER_LIMIT ->
                    {error, request_too_large};
                nomatch ->
                    recv_request(Sock, Buf, Deadline)
            end;
        {error, Reason} ->
            {error, Reason}
    end.

parse_request(HeaderBin) ->
    case erlang:decode_packet(http_bin, HeaderBin, []) of
        {ok, {http_request, Method, {abs_path, Path}, {1, Minor}}, Rest} when Minor =< 1 ->
            parse_headers(Rest, Method, Path, false, undefined);
        _ ->
            {error, bad_request}
    end.

parse_headers(Bin, Method, Path, WantMeta, Control) ->
    case erlang:decode_packet(httph_bin, Bin, []) of
        {ok, http_eoh, _} ->
            {ok, Method, Path, WantMeta, Control};
        {ok, {http_header, _, <<"Icy-Metadata">>, _, Value}, Rest} ->
            parse_headers(Rest, Method, Path,
                          string:trim(binary_to_list(Value)) =:= "1", Control);
        {ok, {http_header, _, <<"X-Radio-Control">>, _, Value}, Rest} ->
            parse_headers(Rest, Method, Path, WantMeta,
                          string:trim(binary_to_list(Value)));
        {ok, {http_header, _, _, _, _}, Rest} ->
            parse_headers(Rest, Method, Path, WantMeta, Control);
        _ ->
            {error, bad_request}
    end.
