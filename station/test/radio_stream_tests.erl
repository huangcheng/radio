%%% Public API and wire-level tests. All sockets and music are test-owned.
-module(radio_stream_tests).

-include_lib("eunit/include/eunit.hrl").

-define(INTERVAL, 2048).

station_test_() ->
    {foreach, fun start/0, fun stop/1, [
        fun({Dir, _}) -> {"control routes fail closed without token",
                   {timeout, 10, fun() -> control_disabled_test(Dir) end}} end,
        fun(_) -> {"HTTP negotiation and idle disconnect", fun http/0} end,
        fun(_) -> {"format isolation and listener shutdown", fun lifecycle/0} end,
        fun({Dir, _}) -> {"rescan, failed track and skip", {timeout, 10, fun() -> queue(Dir) end}} end,
        fun({Dir, _}) -> {"natural track endings and queue wrap", fun() -> wrap(Dir) end} end,
        fun({Dir, _}) -> {"activation cleans dropped zip cache",
                          {timeout, 15, fun() -> activate_cleans_cache_test(Dir) end}} end,
        fun({Dir, _}) -> {"late joins and track change in all formats",
                          {timeout, 20, fun() -> playback(Dir) end}} end,
        fun({Dir, _}) -> {"playlist file edit re-resolves without catalog change",
                          {timeout, 15, fun() -> playlist_edit(Dir) end}} end,
        fun({Dir, _}) -> {"webdav track is listed and broadcast",
                          {timeout, 20, fun() -> webdav_playback(Dir) end}} end
    ]}.

start() ->
    undefined = whereis(radio_sup),
    Root = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:join(Root, "radio-eunit-" ++ integer_to_list(erlang:system_time(nanosecond))),
    ok = file:make_dir(Dir),
    Old = [{Key, os:getenv(Key)} || Key <- ["RADIO_MUSIC_DIR", "RADIO_LISTEN_PORT", "RADIO_CONTROL_TOKEN"]],
    true = os:putenv("RADIO_MUSIC_DIR", Dir),
    true = os:putenv("RADIO_LISTEN_PORT", "0"),
    true = os:putenv("RADIO_CONTROL_TOKEN", "test-control-token"),
    try
        application:load(radio),
        application:set_env(radio, icy_metaint, ?INTERVAL),
        application:set_env(radio, scan_interval_ms, 60000),
        {ok, Started} = application:ensure_all_started(radio),
        true = lists:member(radio, Started),
        [] = radio_library:tracks(),
        {Dir, Old}
    catch
        Class:Reason:Stack ->
            stop({Dir, Old}),
            erlang:raise(Class, Reason, Stack)
    end.

stop({Dir, Old}) ->
    application:stop(radio),
    application:unload(radio),
    lists:foreach(fun
        ({Key, false}) -> os:unsetenv(Key);
        ({Key, Value}) -> os:putenv(Key, Value)
    end, Old),
    ok = file:del_dir_r(Dir).

http() ->
    {Head, Headers} = request("HEAD /stream?format=flac", true),
    ?assertMatch(<<"HTTP/1.0 200 OK\r\nContent-Type: audio/flac", _/binary>>, Headers),
    ?assertNotEqual(nomatch, binary:match(Headers, <<"icy-metaint: 2048\r\n">>)),
    URL = "icy-url: http://localhost:" ++ integer_to_list(radio_listener:port()) ++ "\r\n",
    ?assertNotEqual(nomatch, binary:match(Headers, list_to_binary(URL))),
    ?assertEqual({error, closed}, gen_tcp:recv(Head, 0, 1000)),
    ?assertEqual(0, radio_hub:listener_count(flac)),
    lists:foreach(fun({Line, Code}) ->
        {Sock, Response} = request(Line, false),
        ?assertEqual(Code, binary:part(Response, 9, 3)),
        gen_tcp:close(Sock)
    end, [{"GET /missing", <<"404">>}, {"POST /stream", <<"405">>},
          {"GET /stream?format=ape", <<"501">>}, {"GET /stream?format=invalid", <<"400">>},
          {"GET /skip", <<"405">>}]),
    {SkipSock, SkipHeaders} = request("POST /skip", false, control_headers()),
    ?assertMatch(<<"HTTP/1.0 200 OK\r\nContent-Type: application/json", _/binary>>, SkipHeaders),
    {ok, SkipBody} = gen_tcp:recv(SkipSock, 0, 1000),
    gen_tcp:close(SkipSock),
    ?assertEqual(#{<<"ok">> => true}, json:decode(SkipBody)),
    %% Control routes are token-gated: no header or a wrong token is 403.
    lists:foreach(fun(Extra) ->
        {NoAuth, NoAuthHdr} = request("POST /skip", false, Extra),
        ?assertEqual(<<"403">>, binary:part(NoAuthHdr, 9, 3)),
        gen_tcp:close(NoAuth),
        {NoAuthAct, NoAuthActHdr} = request("POST /playlist/activate?playlist=all", false, Extra),
        ?assertEqual(<<"403">>, binary:part(NoAuthActHdr, 9, 3)),
        gen_tcp:close(NoAuthAct)
    end, [[], ["X-Radio-Control: wrong-token\r\n"]]),
    %% The public stream URL must not switch playlists for everyone.
    {StreamSock, StreamHdr} = request("GET /stream?playlist=nope", false),
    ?assertMatch(<<"HTTP/1.0 200 OK\r\n", _/binary>>, StreamHdr),
    gen_tcp:close(StreamSock),
    {PlSock, PlHeaders} = request("GET /playlists", false),
    ?assertMatch(<<"HTTP/1.0 200 OK\r\nContent-Type: application/json", _/binary>>, PlHeaders),
    {ok, PlBody} = gen_tcp:recv(PlSock, 0, 1000),
    gen_tcp:close(PlSock),
    #{<<"active">> := <<"all">>, <<"playlists">> := _} = json:decode(PlBody),
    {BadAct, BadActHdr} = request("POST /playlist/activate?playlist=missing", false, control_headers()),
    ?assertEqual(<<"400">>, binary:part(BadActHdr, 9, 3)),
    gen_tcp:close(BadAct),
    {ActSock, ActHdr} = request("POST /playlist/activate?playlist=all", false, control_headers()),
    ?assertMatch(<<"HTTP/1.0 200 OK\r\nContent-Type: application/json", _/binary>>, ActHdr),
    {ok, ActBody} = gen_tcp:recv(ActSock, 0, 1000),
    gen_tcp:close(ActSock),
    #{<<"ok">> := true, <<"active_playlist">> := <<"all">>} = json:decode(ActBody),
    {StatusSock, StatusHeaders} = request("GET /status", false),
    ?assertMatch(<<"HTTP/1.0 200 OK\r\nContent-Type: application/json", _/binary>>, StatusHeaders),
    {ok, StatusBody} = gen_tcp:recv(StatusSock, 0, 1000),
    gen_tcp:close(StatusSock),
    #{<<"station">> := _, <<"stream_url">> := _, <<"now_playing">> := null,
      <<"current_index">> := null, <<"active_playlist">> := <<"all">>,
      <<"playlist">> := [], <<"queue">> := [],
      <<"listeners">> := Listeners} = json:decode(StatusBody),
    ?assertEqual(0, maps:get(<<"mp3">>, Listeners)),
    {ConfigSock, ConfigHeaders} = request("GET /config", false),
    ?assertMatch(<<"HTTP/1.0 200 OK\r\nContent-Type: application/json", _/binary>>, ConfigHeaders),
    {ok, ConfigBody} = gen_tcp:recv(ConfigSock, 0, 1000),
    gen_tcp:close(ConfigSock),
    #{<<"music_dir">> := _, <<"formats">> := ConfigFormats,
      <<"default_format">> := _, <<"bitrate_kbps">> := _,
      <<"scan_interval_ms">> := _, <<"stream_url">> := _,
      <<"station_name">> := _, <<"webdav_enabled">> := false,
      <<"webdav_url">> := null} = json:decode(ConfigBody),
    {LibSock, LibHeaders} = request("GET /library", false),
    ?assertMatch(<<"HTTP/1.0 200 OK\r\nContent-Type: application/json", _/binary>>, LibHeaders),
    {ok, LibBody} = gen_tcp:recv(LibSock, 0, 1000),
    gen_tcp:close(LibSock),
    #{<<"tracks">> := _, <<"count">> := _} = json:decode(LibBody),
    ?assert(is_list(ConfigFormats), ConfigFormats),
    {Client, Plain} = request("GET /stream", false),
    ?assertEqual(nomatch, binary:match(Plain, <<"icy-metaint:">>)),
    ?assertEqual(1, radio_hub:listener_count(mp3)),
    gen_tcp:close(Client),
    await(fun() -> radio_hub:listener_count(mp3) end, 0).

lifecycle() ->
    {MP3, _} = request("GET /stream", false),
    {AAC, _} = request("GET /stream.aac", false),
    ok = supervisor:terminate_child(radio_sup, {radio_hub, mp3}),
    ?assertEqual({error, closed}, gen_tcp:recv(MP3, 0, 1000)),
    {Offline, Headers} = request("GET /stream", false),
    ?assertMatch(<<"HTTP/1.0 503", _/binary>>, Headers),
    gen_tcp:close(Offline),
    {ok, _} = supervisor:restart_child(radio_sup, {radio_hub, mp3}),
    ?assertEqual(1, radio_hub:listener_count(aac)),
    ok = supervisor:terminate_child(radio_sup, radio_listener),
    ?assertEqual({error, closed}, gen_tcp:recv(AAC, 0, 1000)),
    await(fun() -> radio_hub:listener_count(aac) end, 0),
    ok.

queue(Dir) ->
    Bad = filename:join(Dir, "bad.mp3"),
    ok = file:write_file(Bad, <<"not audio">>),
    scan(),
    await(fun radio_playlist:now_playing/0, idle),
    ?assertEqual("Radio", radio_hub:title(wav)),
    ok = file:delete(Bad),
    B = tone(Dir, "B", 440),
    D = tone(Dir, "D", 660),
    scan(),
    await(fun() -> radio_hub:title(wav) end, "B"),
    ?assertEqual([D], radio_playlist:queue()),
    A = tone(Dir, "A", 880),
    scan(),
    await(fun radio_playlist:queue/0, [D, A]),
    ok = file:delete(B),
    ok = file:delete(D),
    scan(),
    await(fun radio_playlist:queue/0, [A]),
    ?assertEqual({ok, B, "B"}, radio_playlist:now_playing()),
    radio_playlist:skip(),
    await(fun() -> radio_hub:title(wav) end, "A"),
    ok = file:delete(A),
    scan(),
    radio_playlist:skip(),
    await(fun radio_playlist:now_playing/0, idle),
    await(fun() -> radio_hub:title(wav) end, "Radio").

wrap(Dir) ->
    {Sock, _} = request("GET /stream.wav", true),
    %% Deliberately end between 50 ms decoder ticks. No lost tail, second
    %% RIFF header, or old audio may shift the next title to a later block.
    tone(Dir, "A", 440, "0.31"),
    tone(Dir, "B", 880, "0.31"),
    scan(),
    Bytes = 13671 * 4,
    B = (44 + Bytes) div ?INTERVAL + 1,
    A = (44 + 2 * Bytes) div ?INTERVAL + 1,
    {Audio, Metadata} = lists:unzip([block(Sock) || _ <- lists:seq(1, A + 1)]),
    gen_tcp:close(Sock),
    ?assertEqual([{0, 4}], binary:matches(iolist_to_binary(Audio), <<"RIFF">>)),
    ?assertEqual([{1, <<"StreamTitle='A';">>}, {B, <<"StreamTitle='B';">>},
                  {A, <<"StreamTitle='A';">>}],
                 [{N, M} || {N, M} <- lists:enumerate(Metadata), M =/= <<>>]).

playback(Dir) ->
    tone(Dir, "01 - 雪", 440),
    tone(Dir, "02 - Sun", 880),
    scan(),
    %% Join well after the initial encoder output, then change tracks while
    %% every client is connected. A raw WAV reader gives us a sample clock.
    read_wav(88200),
    Clients = [{F, request("GET /stream?format=" ++ atom_to_list(F), true)}
               || F <- [wav, mp3, aac, flac]],
    read_wav(60000),
    radio_playlist:skip(),
    lists:foreach(fun({F, {Sock, Headers}}) ->
        ?assertNotEqual(nomatch, binary:match(Headers, <<"icy-name: 01 - 雪\r\n"/utf8>>)),
        Blocks = case F of wav -> 130; flac -> 16; _ -> 20 end,
        {Audio, Metadata} = lists:unzip([block(Sock) || _ <- lists:seq(1, Blocks)]),
        gen_tcp:close(Sock),
        Titles = [binary:replace(M, <<0>>, <<>>, [global]) || M <- Metadata, M =/= <<>>],
        ?assertEqual([<<"StreamTitle='01 - 雪';"/utf8>>, <<"StreamTitle='02 - Sun';">>], Titles),
        verify_audio(Dir, F, iolist_to_binary(Audio))
    end, Clients).

read_wav(Bytes) ->
    {Sock, _} = request("GET /stream.wav", false),
    ?assertMatch({ok, <<"RIFF", _/binary>>}, gen_tcp:recv(Sock, Bytes, 3000)),
    gen_tcp:close(Sock).

block(Sock) ->
    {ok, Audio} = gen_tcp:recv(Sock, ?INTERVAL, 4000),
    {ok, <<Length>>} = gen_tcp:recv(Sock, 1, 1000),
    case Length of
        0 -> {Audio, <<>>};
        _ ->
            {ok, Meta} = gen_tcp:recv(Sock, Length * 16, 1000),
            {Audio, Meta}
    end.

verify_audio(Dir, Format, Audio) ->
    %% Decode through the transition, stopping before the final partial packet.
    Path = filename:join(Dir, "capture.bin"),
    Capture = case Format of
        %% End the recorded live WAV on a complete demuxer packet, after RIFF.
        wav -> binary:part(Audio, 0, 44 + 128 * ?INTERVAL);
        _ -> Audio
    end,
    ok = file:write_file(Path, Capture),
    PCM = ffmpeg(["-xerror", "-i", Path, "-t", "1", "-ac", "1", "-ar", "8000",
                  "-f", "s16le", "pipe:1"]),
    %% Verify both tones actually reached the decoder, independently of ICY.
    First = crossings(binary:part(PCM, 800, 1600)),
    Last = crossings(binary:part(PCM, 12800, 1600)),
    ?assertEqual({Format, true, true}, {Format, abs(First - 44) < 5, abs(Last - 88) < 5}).

crossings(PCM) ->
    Samples = [S || <<S:16/little-signed>> <= PCM],
    length([ok || {A, B} <- lists:zip(lists:droplast(Samples), tl(Samples)), A < 0, B >= 0]).

tone(Dir, Title, Hz) ->
    tone(Dir, Title, Hz, "5").

%% A .playlists.json edit with an unchanged catalog must still re-resolve
%% the active playlist (deleted/reordered tracks stop broadcasting).
playlist_edit(Dir) ->
    A = tone(Dir, "PA", 440),
    B = tone(Dir, "PB", 660),
    scan(),
    %% Fast scans from the start: with the default 60s interval no rescan
    %% runs during the test and the edit would never be observed.
    application:set_env(radio, scan_interval_ms, 200),
    radio_library ! scan,
    await(fun radio_library:tracks/0, [A, B], 200),
    Doc = #{
        <<"active">> => <<"pick">>,
        <<"playlists">> => #{
            <<"all">> => #{<<"name">> => <<"All tracks">>, <<"tracks">> => null},
            <<"pick">> => #{<<"name">> => <<"Pick">>,
                          <<"tracks">> => [ub(A), ub(B)]}
        }
    },
    PlPath = filename:join(Dir, ".playlists.json"),
    ok = file:write_file(PlPath, json:encode(Doc)),
    ok = radio_playlist:activate("pick"),
    await(fun radio_playlist:tracks/0, [A, B], 200),
    %% Let a scan record the file stamp before editing it.
    receive after 400 -> ok end,
    %% Reorder without touching the catalog; fast scans must pick it up.
    Doc2 = Doc#{<<"playlists">> => #{
        <<"all">> => #{<<"name">> => <<"All tracks">>, <<"tracks">> => null},
        <<"pick">> => #{<<"name">> => <<"Pick">>,
                      <<"tracks">> => [ub(B)]}
    }},
    ok = file:write_file(PlPath, json:encode(Doc2)),
    await(fun radio_playlist:tracks/0, [B], 200),
    application:set_env(radio, scan_interval_ms, 60000),
    ok = file:delete(A),
    ok = file:delete(B),
    scan(),
    radio_playlist:skip(),
    await(fun radio_playlist:now_playing/0, idle, 200).

ub(S) -> unicode:characters_to_binary(S).

tone(Dir, Title, Hz, Duration) ->
    Path = filename:join(Dir, Title ++ ".wav"),
    Source = "sine=frequency=" ++ integer_to_list(Hz) ++ ":duration=" ++ Duration,
    ffmpeg(["-f", "lavfi", "-i", Source, Path]),
    Path.

ffmpeg(Args) ->
    Port = open_port({spawn_executable, os:find_executable("ffmpeg")},
                     [{args, ["-nostdin", "-v", "error" | Args]}, binary, exit_status]),
    try output(Port, []) after radio_audio:close(Port) end.

output(Port, Acc) ->
    receive
        {Port, {data, Data}} -> output(Port, [Data | Acc]);
        {Port, {exit_status, 0}} -> iolist_to_binary(lists:reverse(Acc));
        {Port, {exit_status, Status}} -> error({ffmpeg_exit, Status})
    after 5000 -> error(ffmpeg_timeout)
    end.

request(Line, Metadata) ->
    request(Line, Metadata, []).

request(Line, Metadata, ExtraHeaders) ->
    {ok, Sock} = gen_tcp:connect({127,0,0,1}, radio_listener:port(),
                                 [binary, {packet, line}, {active, false}], 1000),
    ok = gen_tcp:send(Sock, [Line, " HTTP/1.1\r\nHost: localhost\r\n"]),
    Meta = case Metadata of true -> "iCy-MetaData: 1\r\n"; false -> [] end,
    ok = gen_tcp:send(Sock, [Meta, ExtraHeaders, "\r\n"]),
    headers(Sock, <<>>).

control_headers() ->
    ["X-Radio-Control: test-control-token\r\n"].

headers(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 2000) of
        {ok, <<"\r\n">>} ->
            ok = inet:setopts(Sock, [{packet, raw}]),
            {Sock, Acc};
        {ok, Line} -> headers(Sock, <<Acc/binary, Line/binary>>)
    end.

scan() ->
    radio_library ! scan,
    radio_library:tracks().

await(F, Expected) -> await(F, Expected, 100).

await(F, Expected, 0) -> ?assertEqual(Expected, F());
await(F, Expected, Left) ->
    case F() of
        Expected -> ok;
        _ -> receive after 20 -> await(F, Expected, Left - 1) end
    end.

control_disabled_test(_Dir) ->
    %% Fail-closed: without RADIO_CONTROL_TOKEN control POSTs answer 503.
    Old = os:getenv("RADIO_CONTROL_TOKEN"),
    true = os:unsetenv("RADIO_CONTROL_TOKEN"),
    try
        {Sock, Hdr} = request("POST /skip", false, []),
        ?assertEqual(<<"503">>, binary:part(Hdr, 9, 3)),
        gen_tcp:close(Sock),
        {Sock2, Hdr2} = request("POST /playlist/activate?playlist=all", false,
                               ["X-Radio-Control: anything\r\n"]),
        ?assertEqual(<<"503">>, binary:part(Hdr2, 9, 3)),
        gen_tcp:close(Sock2)
    after
        case Old of
            false -> ok;
            V -> true = os:putenv("RADIO_CONTROL_TOKEN", V)
        end
    end.

activate_cleans_cache_test(Dir) ->
    %% Switching playlists must clean zip cache refs of the dropped queue
    %% (finding 27: prefetched files nobody will play).
    Flac = filename:join(Dir, "tone-z.wav"),
    ffmpeg(["-f", "lavfi", "-i", "sine=frequency=550:duration=30", Flac]),
    {ok, FlacBin} = file:read_file(Flac),
    Zip = filename:join(Dir, "album-z.zip"),
    {ok, _} = zip:create(Zip, [{"z.wav", FlacBin}, {"z2.wav", FlacBin}]),
    Cache = filename:join(Dir, "cache-z"),
    true = os:putenv("RADIO_CACHE_DIR", Cache),
    try
        Uri = radio_zip:make_uri(Zip, "z.wav"),
        Uri2 = radio_zip:make_uri(Zip, "z2.wav"),
        Doc = #{
            <<"active">> => <<"zpick">>,
            <<"playlists">> => #{
                <<"all">> => #{<<"name">> => <<"All tracks">>, <<"tracks">> => null},
                <<"zpick">> => #{<<"name">> => <<"Z">>,
                               <<"tracks">> => [<<"album-z.zip/z.wav">>,
                                                <<"album-z.zip/z2.wav">>]},
                <<"zother">> => #{<<"name">> => <<"Other">>,
                                <<"tracks">> => [<<"tone-z.wav">>]}
            }
        },
        ok = file:write_file(filename:join(Dir, ".playlists.json"), json:encode(Doc)),
        scan(),
        await(fun() -> length(radio_library:tracks()) > 0 end, true, 200),

        ok = radio_playlist:activate("zpick"),
        %% Head plays; materialize the tail member into the cache.
        await(fun() -> radio_playlist:now_playing() =/= idle end, true, 200),
        await(fun() -> length(radio_playlist:queue()) > 0 end, true, 200),
        {ok, Local2} = radio_zip:ensure_local(Uri2),
        ?assert(filelib:is_regular(Local2)),
        %% Switch away: the dropped tail's cached member must be cleaned
        %% (decoder EXIT may re-materialize the head briefly; the tail
        %% must stay gone).
        ok = radio_playlist:activate("zother"),
        await(fun() -> filelib:is_regular(Local2) end, false, 200),
        _ = Uri
    after
        _ = os:unsetenv("RADIO_CACHE_DIR"),
        _ = file:del_dir_r(Cache),
        _ = file:delete(Flac),
        _ = file:delete(Zip),
        _ = file:delete(filename:join(Dir, ".playlists.json")),
        scan()
    end.

webdav_playback(Dir) ->
    %% Keep the DAV fixture outside music_dir so the local backend cannot
    %% pick the same file up as a filesystem track.
    Dav = Dir ++ "-dav-remote",
    ok = file:make_dir(Dav),
    Cache = filename:join(Dir, "cache-dav"),
    Wav = filename:join(Dav, "remote.wav"),
    ffmpeg(["-f", "lavfi", "-i", "sine=frequency=480:duration=2", Wav]),
    {Pid, Port} = radio_webdav_tests:start_server(Dav),
    true = os:putenv("RADIO_WEBDAV_URL", "http://127.0.0.1:" ++ integer_to_list(Port)),
    true = os:putenv("RADIO_CACHE_DIR", Cache),
    try
        Doc = #{
            <<"active">> => <<"davonly">>,
            <<"playlists">> => #{
                <<"all">> => #{<<"name">> => <<"All tracks">>, <<"tracks">> => null},
                <<"davonly">> => #{<<"name">> => <<"Dav">>,
                                 <<"tracks">> => [<<"dav:remote.wav">>]}
            }
        },
        ok = file:write_file(filename:join(Dir, ".playlists.json"), json:encode(Doc)),
        scan(),
        Uri = "dav:remote.wav",
        await(fun() -> lists:member(Uri, radio_library:tracks()) end, true, 200),
        ok = radio_playlist:activate("davonly"),
        %% now_playing is set before the decoder finishes the download.
        {ok, Local} = await_ok(fun() -> radio_store:ensure_local(Uri) end, 200),
        ?assert(filelib:is_regular(Local)),
        await(fun() ->
            case radio_playlist:now_playing() of
                {ok, Uri, _} -> true;
                _ -> false
            end
        end, true, 200),
        {StreamSock, StreamHdr} = request("GET /stream.wav", false),
        ?assertMatch(<<"HTTP/1.0 200 OK\r\n", _/binary>>, StreamHdr),
        {ok, Audio} = gen_tcp:recv(StreamSock, 0, 2000),
        ?assert(byte_size(Audio) > 0),
        gen_tcp:close(StreamSock),
        {LibSock, _} = request("GET /library", false),
        {ok, LibBody} = gen_tcp:recv(LibSock, 0, 1000),
        gen_tcp:close(LibSock),
        #{<<"tracks">> := Tracks} = json:decode(LibBody),
        ?assert(lists:any(fun(T) -> maps:get(<<"path">>, T) =:= <<"webdav/remote.wav">> end, Tracks))
    after
        radio_webdav_tests:stop_server(Pid),
        _ = os:unsetenv("RADIO_WEBDAV_URL"),
        _ = os:unsetenv("RADIO_CACHE_DIR"),
        _ = file:del_dir_r(Dav),
        _ = file:del_dir_r(Cache),
        _ = file:delete(filename:join(Dir, ".playlists.json")),
        ok = radio_playlist:activate("all"),
        scan(),
        radio_playlist:skip()
    end.

await_ok(F, 0) -> F();
await_ok(F, Left) ->
    case F() of
        {ok, V} -> {ok, V};
        _ -> receive after 20 -> await_ok(F, Left - 1) end
    end.
