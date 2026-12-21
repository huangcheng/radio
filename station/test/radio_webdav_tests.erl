%%% Test-owned WebDAV server and client checks. No real music library.
-module(radio_webdav_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

-export([start_server/1, start_server/2, stop_server/1]).

webdav_list_get_and_zip_test() ->
    Root = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:join(Root, "radio-dav-" ++ integer_to_list(erlang:system_time(nanosecond))),
    Cache = filename:join(Dir, "cache"),
    Dav = filename:join(Dir, "dav"),
    ok = filelib:ensure_dir(filename:join(Dav, "x")),
    try
        Flac = filename:join(Dav, "Album"),
        ok = file:make_dir(Flac),
        Track = filename:join(Flac, "01 Song.flac"),
        ok = write_flac(Track),
        {ok, Bin} = file:read_file(Track),
        Zip = filename:join(Dav, "pack.zip"),
        {ok, _} = zip:create(Zip, [
            {"Album/02 Other.flac", Bin},
            {"Album/cover.jpg", <<"nope">>}
        ]),
        {Pid, Port} = start_server(Dav),
        true = os:putenv("RADIO_WEBDAV_URL", "http://127.0.0.1:" ++ integer_to_list(Port)),
        true = os:putenv("RADIO_CACHE_DIR", Cache),
        {ok, _} = application:ensure_all_started(inets),
        {ok, Tracks} = radio_webdav:list_tracks(),
        Paths = [maps:get(path, T) || T <- Tracks],
        ?assert(lists:member("webdav/Album/01 Song.flac", Paths)),
        ?assert(lists:member("webdav/pack.zip/Album/02 Other.flac", Paths)),
        ?assertNot(lists:member("webdav/pack.zip/Album/cover.jpg", Paths)),
        Uri = radio_webdav:make_uri("Album/01 Song.flac"),
        ?assertEqual("01 Song", radio_store:display_name(Uri)),
        ?assertEqual("01 Song", radio_meta:display_title(Uri)),
        {ok, Local} = radio_store:ensure_local(Uri),
        ?assertEqual(true, filelib:is_regular(Local)),
        {ok, Got} = file:read_file(Local),
        ?assertEqual(Bin, Got),
        ZipUri = radio_webdav:make_zip_uri("pack.zip", "Album/02 Other.flac"),
        {ok, ZipLocal} = radio_store:ensure_local(ZipUri),
        {ok, ZipGot} = file:read_file(ZipLocal),
        ?assertEqual(Bin, ZipGot),
        ok = radio_store:cleanup(Uri),
        ?assertEqual(false, filelib:is_regular(Local)),
        stop_server(Pid)
    after
        _ = os:unsetenv("RADIO_WEBDAV_URL"),
        _ = os:unsetenv("RADIO_CACHE_DIR"),
        _ = file:del_dir_r(Dir)
    end.

webdav_auth_and_traversal_test() ->
    Root = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:join(Root, "radio-davauth-" ++ integer_to_list(erlang:system_time(nanosecond))),
    Dav = filename:join(Dir, "dav"),
    ok = filelib:ensure_dir(filename:join(Dav, "x")),
    try
        Track = filename:join(Dav, "secret.flac"),
        ok = write_flac(Track),
        {Pid, Port} = start_server(Dav, #{user => "radio", password => "s3cret"}),
        true = os:putenv("RADIO_WEBDAV_URL", "http://127.0.0.1:" ++ integer_to_list(Port)),
        true = os:putenv("RADIO_WEBDAV_USER", "radio"),
        true = os:putenv("RADIO_WEBDAV_PASSWORD", "wrong"),
        {ok, _} = application:ensure_all_started(inets),
        ?assertMatch({error, _}, radio_webdav:list_tracks()),
        true = os:putenv("RADIO_WEBDAV_PASSWORD", "s3cret"),
        {ok, Tracks} = radio_webdav:list_tracks(),
        ?assertEqual(["webdav/secret.flac"], [maps:get(path, T) || T <- Tracks]),
        ?assertEqual(error, radio_webdav:parse_uri("dav:../etc/passwd")),
        ?assertEqual({error, invalid_dav_uri}, radio_store:ensure_local("dav:../x.flac")),
        stop_server(Pid)
    after
        _ = os:unsetenv("RADIO_WEBDAV_URL"),
        _ = os:unsetenv("RADIO_WEBDAV_USER"),
        _ = os:unsetenv("RADIO_WEBDAV_PASSWORD"),
        _ = file:del_dir_r(Dir)
    end.

webdav_file_cap_test() ->
    Root = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:join(Root, "radio-davcap-" ++ integer_to_list(erlang:system_time(nanosecond))),
    Cache = filename:join(Dir, "cache"),
    Dav = filename:join(Dir, "dav"),
    ok = filelib:ensure_dir(filename:join(Dav, "x")),
    try
        Track = filename:join(Dav, "big.flac"),
        ok = file:write_file(Track, binary:copy(<<1>>, 4096)),
        {Pid, Port} = start_server(Dav),
        true = os:putenv("RADIO_WEBDAV_URL", "http://127.0.0.1:" ++ integer_to_list(Port)),
        true = os:putenv("RADIO_CACHE_DIR", Cache),
        true = os:putenv("RADIO_WEBDAV_MAX_FILE_BYTES", "100"),
        {ok, _} = application:ensure_all_started(inets),
        Uri = radio_webdav:make_uri("big.flac"),
        ?assertEqual({error, file_too_large}, radio_store:ensure_local(Uri)),
        stop_server(Pid)
    after
        _ = os:unsetenv("RADIO_WEBDAV_URL"),
        _ = os:unsetenv("RADIO_CACHE_DIR"),
        _ = os:unsetenv("RADIO_WEBDAV_MAX_FILE_BYTES"),
        _ = file:del_dir_r(Dir)
    end.

playlists_dav_ref_test() ->
    Root = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:join(Root, "radio-davpl-" ++ integer_to_list(erlang:system_time(nanosecond))),
    ok = file:make_dir(Dir),
    try
        application:set_env(radio, music_dir, Dir),
        Catalog = ["dav:Album/01.flac", "zip:dav:pack.zip!a.flac"],
        Doc = #{
            <<"active">> => <<"dav">>,
            <<"playlists">> => #{
                <<"all">> => #{<<"name">> => <<"All tracks">>, <<"tracks">> => null},
                <<"dav">> => #{
                    <<"name">> => <<"Dav">>,
                    <<"tracks">> => [<<"dav:Album/01.flac">>, <<"zip:dav:pack.zip!a.flac">>]
                }
            }
        },
        ok = file:write_file(filename:join(Dir, ".playlists.json"), json:encode(Doc)),
        {ok, "dav", Catalog} = radio_playlists:resolve("dav", Catalog)
    after
        application:unset_env(radio, music_dir),
        ok = file:del_dir_r(Dir)
    end.

%% ------------------------------------------------------------------
%% Tiny WebDAV server
%% ------------------------------------------------------------------

start_server(Dir) ->
    start_server(Dir, #{}).

start_server(Dir, Opts) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true},
                                     {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Listen),
    Parent = self(),
    Pid = spawn(fun() ->
        Parent ! {dav_ready, self()},
        accept_loop(Listen, Dir, Opts)
    end),
    receive {dav_ready, Pid} -> ok after 1000 -> error(dav_start_timeout) end,
    {Pid, Port}.

stop_server(Pid) ->
    Pid ! stop,
    ok.

accept_loop(Listen, Dir, Opts) ->
    receive
        stop ->
            gen_tcp:close(Listen)
    after 0 ->
        case gen_tcp:accept(Listen, 50) of
            {ok, Sock} ->
                spawn(fun() -> serve(Sock, Dir, Opts) end),
                accept_loop(Listen, Dir, Opts);
            {error, timeout} ->
                accept_loop(Listen, Dir, Opts);
            {error, _} ->
                gen_tcp:close(Listen)
        end
    end.

serve(Sock, Dir, Opts) ->
    try
        case recv_headers(Sock, <<>>) of
            {ok, Method, Path, Headers} ->
                case authorized(Headers, Opts) of
                    false ->
                        reply(Sock, 401, "Unauthorized", [{"WWW-Authenticate", "Basic realm=\"dav\""}], <<>>);
                    true ->
                        handle(Sock, Dir, Method, Path, Headers)
                end;
            {error, _} ->
                ok
        end
    after
        gen_tcp:close(Sock)
    end.

authorized(_Headers, Opts) when map_size(Opts) =:= 0 ->
    true;
authorized(Headers, Opts) ->
    User = maps:get(user, Opts, ""),
    Pass = maps:get(password, Opts, ""),
    Expect = "Basic " ++ binary_to_list(base64:encode(User ++ ":" ++ Pass)),
    case header("authorization", Headers) of
        Expect -> true;
        _ -> false
    end.

handle(Sock, Dir, "PROPFIND", Path, _Headers) ->
    Rel = url_to_rel(Path),
    Target = case Rel of
        "" -> Dir;
        _ -> filename:join(Dir, Rel)
    end,
    Entries = prop_entries(Dir, Rel, Target),
    Body = multistatus(Entries),
    reply(Sock, 207, "Multi-Status", [{"Content-Type", "application/xml"}], Body);
handle(Sock, Dir, "GET", Path, Headers) ->
    Rel = url_to_rel(Path),
    File = filename:join(Dir, Rel),
    case file:read_file(File) of
        {ok, Bin} ->
            case header("range", Headers) of
                undefined ->
                    reply(Sock, 200, "OK", [{"Accept-Ranges", "bytes"}], Bin);
                Range ->
                    send_range(Sock, Bin, Range)
            end;
        {error, _} ->
            reply(Sock, 404, "Not Found", [], <<"missing">>)
    end;
handle(Sock, _Dir, _Method, _Path, _Headers) ->
    reply(Sock, 405, "Method Not Allowed", [], <<"no">>).

send_range(Sock, Bin, Range) ->
    Size = byte_size(Bin),
    case parse_range(Range, Size) of
        {ok, Start, End} ->
            Len = End - Start + 1,
            Part = binary:part(Bin, Start, Len),
            CR = lists:flatten(io_lib:format("bytes ~B-~B/~B", [Start, End, Size])),
            reply(Sock, 206, "Partial Content",
                  [{"Content-Range", CR}, {"Accept-Ranges", "bytes"}], Part);
        error ->
            reply(Sock, 416, "Range Not Satisfiable", [], <<>>)
    end.

parse_range("bytes=-" ++ N, Size) ->
    case string:to_integer(N) of
        {Len, ""} when Len > 0 ->
            Start = max(0, Size - Len),
            {ok, Start, Size - 1};
        _ ->
            error
    end;
parse_range("bytes=" ++ Rest, Size) ->
    case string:split(Rest, "-", leading) of
        [A, B] ->
            case {string:to_integer(A), string:to_integer(B)} of
                {{Start, ""}, {End, ""}} when Start >= 0, End >= Start, Start < Size ->
                    {ok, Start, min(End, Size - 1)};
                {{Start, ""}, {error, _}} when Start >= 0, Start < Size ->
                    {ok, Start, Size - 1};
                _ ->
                    error
            end;
        _ ->
            error
    end;
parse_range(_, _) ->
    error.

prop_entries(Dir, Rel, Target) ->
    SelfHref = href_for(Rel, filelib:is_dir(Target)),
    Self = {SelfHref, filelib:is_dir(Target), file_size(Target)},
    Children = case file:list_dir(Target) of
        {ok, Names} ->
            [child_entry(Dir, Rel, Name) || Name <- lists:sort(Names)];
        {error, _} ->
            []
    end,
    [Self | Children].

child_entry(Dir, Rel, Name) ->
    ChildRel = case Rel of
        "" -> Name;
        _ -> Rel ++ "/" ++ Name
    end,
    Path = filename:join(Dir, ChildRel),
    IsDir = filelib:is_dir(Path),
    {href_for(ChildRel, IsDir), IsDir, file_size(Path)}.

href_for("", true) ->
    "/";
href_for(Rel, true) ->
    "/" ++ Rel ++ "/";
href_for(Rel, false) ->
    "/" ++ Rel.

file_size(Path) ->
    case file:read_file_info(Path) of
        {ok, #file_info{size = Size, type = regular}} -> Size;
        _ -> 0
    end.

multistatus(Entries) ->
    Body = [entry_xml(E) || E <- Entries],
    iolist_to_binary([
        "<?xml version=\"1.0\"?>"
        "<d:multistatus xmlns:d=\"DAV:\">",
        Body,
        "</d:multistatus>"
    ]).

entry_xml({Href, true, _Size}) ->
    ["<d:response><d:href>", Href, "</d:href><d:propstat><d:prop>"
     "<d:resourcetype><d:collection/></d:resourcetype>"
     "</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"];
entry_xml({Href, false, Size}) ->
    ["<d:response><d:href>", Href, "</d:href><d:propstat><d:prop>"
     "<d:resourcetype/>"
     "<d:getcontentlength>", integer_to_list(Size), "</d:getcontentlength>"
     "</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"].

url_to_rel(Path0) ->
    Path = case string:split(Path0, "?", leading) of
        [P | _] -> P
    end,
    Decoded = uri_string:percent_decode(Path),
    List = case Decoded of
        Bin when is_binary(Bin) -> unicode:characters_to_list(Bin);
        L when is_list(L) -> L
    end,
    string:trim(List, both, "/").

recv_headers(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, Data} ->
            Buf = <<Acc/binary, Data/binary>>,
            case binary:match(Buf, <<"\r\n\r\n">>) of
                {Pos, 4} ->
                    parse_req(binary:part(Buf, 0, Pos));
                nomatch when byte_size(Buf) > 65536 ->
                    {error, too_large};
                nomatch ->
                    recv_headers(Sock, Buf)
            end;
        {error, Reason} ->
            {error, Reason}
    end.

parse_req(Head) ->
    [Req | HeaderLines] = binary:split(Head, <<"\r\n">>, [global]),
    case binary:split(Req, <<" ">>, [global]) of
        [Method, Path | _] ->
            Headers = [parse_header(L) || L <- HeaderLines, L =/= <<>>],
            {ok, binary_to_list(Method), binary_to_list(Path), Headers};
        _ ->
            {error, bad_request}
    end.

parse_header(Line) ->
    case binary:split(Line, <<":">>) of
        [K, V] -> {string:lowercase(binary_to_list(K)), string:trim(binary_to_list(V))};
        _ -> {"", ""}
    end.

header(Name, Headers) ->
    case lists:keyfind(Name, 1, Headers) of
        {_, V} -> V;
        false -> undefined
    end.

reply(Sock, Code, Reason, Headers, Body) ->
    Bin = iolist_to_binary(Body),
    Extra = [[K, ": ", V, "\r\n"] || {K, V} <- Headers],
    gen_tcp:send(Sock, [
        io_lib:format("HTTP/1.1 ~B ~s\r\n", [Code, Reason]),
        Extra,
        io_lib:format("Content-Length: ~B\r\nConnection: close\r\n\r\n", [byte_size(Bin)]),
        Bin
    ]).

write_flac(Path) ->
    Args = ["-nostdin", "-hide_banner", "-loglevel", "error", "-f", "lavfi",
            "-i", "sine=frequency=440:duration=0.2", "-c:a", "flac", Path],
    case os:find_executable("ffmpeg") of
        false -> error(ffmpeg_not_found);
        Exec ->
            Port = open_port({spawn_executable, Exec}, [{args, Args}, exit_status]),
            receive {Port, {exit_status, 0}} -> ok;
                    {Port, {exit_status, Status}} -> error({ffmpeg_exit, Status})
            after 10000 -> error(ffmpeg_timeout)
            end
    end.
