-module(radio_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").
-include_lib("stdlib/include/zip.hrl").

format_routes_test() ->
    with_config([{formats, [aac, <<"mp3">>, "AAC"]}, {default_format, aac},
                 {public_scheme, https}, {public_host, "::1"}, {public_port, 443}], fun() ->
        ?assertEqual([aac, mp3], radio_config:formats()),
        ?assertEqual("https://[::1]/stream", radio_config:stream_url()),
        ?assertEqual("https://[::1]/stream?format=mp3", radio_config:stream_url(mp3)),
        ?assertEqual({ok, aac}, radio_config:resolve_format("/")),
        ?assertEqual({ok, aac}, radio_config:resolve_format("/stream")),
        ?assertEqual({ok, mp3}, radio_config:resolve_format("/stream?x=1&format=%4Dp3")),
        ?assertEqual({ok, mp3}, radio_config:resolve_format(<<"/stream.mp3">>)),
        ?assertEqual({error, unknown_format}, radio_config:resolve_format("/stream.flac")),
        ?assertEqual({error, unknown_format}, radio_config:resolve_format("/stream?format")),
        ?assertEqual({error, unsupported_format}, radio_config:resolve_format("/stream?format=ape")),
        ?assertEqual({error, unknown_path}, radio_config:resolve_format("/other"))
    end).

config_validation_test() ->
    with_config([{formats, [wav, flac]}, {default_format, mp3}, {bitrate_kbps, 500}], fun() ->
        ?assertEqual(wav, radio_config:default_format()),
        ?assertEqual(320, radio_config:bitrate_kbps()),
        application:set_env(radio, bitrate_kbps, 1),
        ?assertEqual(32, radio_config:bitrate_kbps())
    end),
    lists:foreach(fun({K, V}) ->
        with_config([{K, V}], fun() ->
            ?assertEqual({error, {invalid_config, K, V}}, radio_config:validate())
        end)
    end, [{listen_host, {300, 0, 0, 1}}, {formats, []}, {formats, [mp3, ape]}, {icy_metaint, 0},
          {scan_interval_ms, -1}, {bitrate_kbps, "192"}]).

icy_frame_split_test() ->
    Title = <<"夜曲"/utf8>>,
    Block = radio_icy:meta_block(Title),
    {<<"abc">>, 3, Title} = radio_icy:frame(<<"abc">>, 0, 4, Title),
    {Framed, 2, undefined} = radio_icy:frame(<<"defghijklmn">>, 3, 4, Title),
    ?assertEqual(<<"d", Block/binary, "efgh", 0, "ijkl", 0, "mn">>, Framed),
    ?assertEqual({<<"op", 0>>, 0, undefined}, radio_icy:frame(<<"op">>, 2, 4, undefined)),
    ?assertError(function_clause, radio_icy:frame(<<"audio">>, 0, 0, Title)).

icy_block_limit_test() ->
    Long = lists:duplicate(2000, 16#1f3b6),
    <<255, Payload/binary>> = radio_icy:meta_block(Long),
    ?assertEqual(255 * 16, byte_size(Payload)),
    ?assert(is_list(unicode:characters_to_list(Payload))),
    ?assertMatch({_, 2}, binary:match(Payload, <<"';">>)),
    ?assertEqual(<<0>>, radio_icy:meta_block(<<255>>)),
    ?assertEqual(<<0>>, radio_icy:meta_block(<<>>)).

icy_headers_test() ->
    Name = <<"雪\r\nNext: test"/utf8>>,
    Plain = iolist_to_binary(radio_icy:response_headers(flac, false, Name)),
    ?assertMatch({_, _}, binary:match(Plain, <<"icy-name: 雪  Next: test\r\n"/utf8>>)),
    ?assertEqual(nomatch, binary:match(Plain, [<<"icy-metaint:">>, <<"icy-br:">>])),
    Lossy = iolist_to_binary(radio_icy:response_headers(aac, true, "Name")),
    ?assertMatch({_, _}, binary:match(Lossy, <<"icy-br: ">>)),
    ?assertMatch({_, _}, binary:match(Lossy, <<"icy-metaint: ">>)),
    ?assertMatch(<<_, "StreamTitle='A B C';", _/binary>>, radio_icy:meta_block("A'B\nC")).

display_title_test() ->
    Root = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:join(Root, "radio-meta-" ++ integer_to_list(erlang:system_time(nanosecond))),
    ok = file:make_dir(Dir),
    try
        Tagged = filename:join(Dir, "ignored-name.flac"),
        Plain = filename:join(Dir, "Solo Artist - Track Name.flac"),
        ok = write_flac(Tagged, ["-metadata", "artist=网元圣唐", "-metadata", "title=千秋"]),
        ok = write_flac(Plain, []),
        ?assertEqual("网元圣唐 - 千秋", radio_meta:display_title(Tagged)),
        ?assertEqual("Solo Artist - Track Name", radio_meta:display_title(Plain))
    after
        ok = file:del_dir_r(Dir)
    end.

playlists_resolve_test() ->
    Root = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:join(Root, "radio-pl-" ++ integer_to_list(erlang:system_time(nanosecond))),
    ok = file:make_dir(Dir),
    try
        application:set_env(radio, music_dir, Dir),
        A = filename:join(Dir, "a.flac"),
        B = filename:join(Dir, "b.flac"),
        C = filename:join(Dir, "c.flac"),
        Catalog = [A, B, C],
        ok = radio_playlists:ensure_file(),
        {ok, "all", Catalog} = radio_playlists:resolve("all", Catalog),
        Doc = #{
            <<"active">> => <<"chill">>,
            <<"playlists">> => #{
                <<"all">> => #{<<"name">> => <<"All tracks">>, <<"tracks">> => null},
                <<"chill">> => #{
                    <<"name">> => <<"Chill">>,
                    <<"tracks">> => [
                        unicode:characters_to_binary(B),
                        unicode:characters_to_binary(A),
                        <<"missing.flac">>
                    ]
                }
            }
        },
        ok = file:write_file(filename:join(Dir, ".playlists.json"), json:encode(Doc)),
        {ok, "chill", [B, A]} = radio_playlists:resolve(<<"chill">>, Catalog),
        {error, unknown_playlist} = radio_playlists:resolve("nope", Catalog),
        %% Root-relative refs resolve against music_dir (dashboard form).
        RelDoc = #{
            <<"active">> => <<"rel">>,
            <<"playlists">> => #{
                <<"all">> => #{<<"name">> => <<"All tracks">>, <<"tracks">> => null},
                <<"rel">> => #{<<"name">> => <<"Rel">>,
                             <<"tracks">> => [<<"b.flac">>, <<"a.flac">>]}
            }
        },
        ok = file:write_file(filename:join(Dir, ".playlists.json"), json:encode(RelDoc)),
        {ok, "rel", [B, A]} = radio_playlists:resolve("rel", Catalog),
        ok = file:write_file(filename:join(Dir, ".playlists.json"), json:encode(Doc)),
        %% The dashboard owns durable writes: set_active must not touch
        %% the file (a stale station snapshot would resurrect deletes).
        Path = filename:join(Dir, ".playlists.json"),
        {ok, Before} = file:read_file(Path),
        ok = radio_playlists:set_active("chill"),
        {ok, After} = file:read_file(Path),
        ?assertEqual(Before, After)
    after
        application:unset_env(radio, music_dir),
        ok = file:del_dir_r(Dir)
    end.

zip_uri_and_members_test() ->
    Root = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:join(Root, "radio-zip-" ++ integer_to_list(erlang:system_time(nanosecond))),
    ok = file:make_dir(Dir),
    try
        Flac = filename:join(Dir, "track.flac"),
        ok = write_flac(Flac, []),
        {ok, FlacBin} = file:read_file(Flac),
        Zip = filename:join(Dir, "album.zip"),
        {ok, _} = zip:create(Zip, [
            {"Album/01 Song.flac", FlacBin},
            {"Album/cover.jpg", <<"not-audio">>},
            {"__MACOSX/._01 Song.flac", FlacBin}
        ]),
        Members = radio_zip:list_audio_members(Zip),
        ?assertEqual(["Album/01 Song.flac"], Members),
        Uri = radio_zip:make_uri(Zip, "Album/01 Song.flac"),
        ?assertEqual(true, radio_zip:is_uri(Uri)),
        ?assertEqual({ok, filename:absname(Zip), "Album/01 Song.flac"}, radio_zip:parse_uri(Uri)),
        ?assertEqual("01 Song", radio_zip:display_name(Uri)),
        %% Zip titles must not materialize (keeps track transitions short).
        ?assertEqual("01 Song", radio_meta:display_title(Uri)),
        Cache = filename:join(Dir, "cache"),
        true = os:putenv("RADIO_CACHE_DIR", Cache),
        {ok, Local} = radio_zip:ensure_local(Uri),
        ?assertEqual(true, filelib:is_regular(Local)),
        ?assertEqual(true, lists:prefix(Cache, filename:absname(Local))),
        %% Cache keys are full SHA-256 hex, not a collision-prone phash2.
        Base = filename:basename(Local),
        ?assertMatch({match, _}, re:run(Base, "^[0-9a-f]{64}\\.flac$")),
        %% The cache dir must be private to the station user.
        {ok, CacheInfo} = file:read_file_info(radio_zip:cache_dir()),
        ?assertEqual(8#700, CacheInfo#file_info.mode band 8#777),
        ok = radio_zip:purge_cache(),
        ?assertEqual(false, filelib:is_regular(Local)),
        {ok, Local2} = radio_zip:ensure_local(Uri),
        ok = radio_zip:cleanup(Uri),
        ?assertEqual(false, filelib:is_regular(Local2))
    after
        _ = os:unsetenv("RADIO_CACHE_DIR"),
        ok = file:del_dir_r(Dir)
    end.

zip_member_size_cap_test() ->
    Root = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:join(Root, "radio-zipcap-" ++ integer_to_list(erlang:system_time(nanosecond))),
    ok = file:make_dir(Dir),
    try
        Flac = filename:join(Dir, "track.flac"),
        ok = write_flac(Flac, []),
        {ok, FlacBin} = file:read_file(Flac),
        Zip = filename:join(Dir, "album.zip"),
        {ok, _} = zip:create(Zip, [{"Album/01.flac", FlacBin}]),
        %% Lie in the central directory: declared size beyond the cap must
        %% be refused before any extraction work.
        {ok, ZipBin} = file:read_file(Zip),
        Huge = 3 * 1024 * 1024 * 1024,
        Patched = patch_central_size(ZipBin, Huge),
        ok = file:write_file(Zip, Patched),
        Cache = filename:join(Dir, "cache"),
        true = os:putenv("RADIO_CACHE_DIR", Cache),
        Uri = radio_zip:make_uri(Zip, "Album/01.flac"),
        ?assertEqual({error, member_too_large}, radio_zip:ensure_local(Uri))
    after
        _ = os:unsetenv("RADIO_CACHE_DIR"),
        ok = file:del_dir_r(Dir)
    end.

%% Rewrite the uncompressed-size field of every central-directory entry.
patch_central_size(ZipBin, Size) ->
    Sig = <<"PK", 1, 2>>,
    case binary:match(ZipBin, Sig) of
        nomatch ->
            ZipBin;
        {Pos, _} ->
            %% Central header: size field at offset 24 from the signature.
            Before = binary:part(ZipBin, 0, Pos + 24),
            Rest = binary:part(ZipBin, Pos + 28, byte_size(ZipBin) - Pos - 28),
            Tail = patch_central_size(Rest, Size),
            <<Before/binary, Size:32/little, Tail/binary>>
    end.

zip_exit_cleanup_test() ->
    Root = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:join(Root, "radio-zipexit-" ++ integer_to_list(erlang:system_time(nanosecond))),
    ok = file:make_dir(Dir),
    try
        Flac = filename:join(Dir, "track.flac"),
        ok = write_flac(Flac, []),
        {ok, FlacBin} = file:read_file(Flac),
        Zip = filename:join(Dir, "album.zip"),
        {ok, _} = zip:create(Zip, [{"Album/01.flac", FlacBin}]),
        Cache = filename:join(Dir, "cache"),
        true = os:putenv("RADIO_CACHE_DIR", Cache),
        application:set_env(radio, music_dir, Dir),
        Uri = radio_zip:make_uri(Zip, "Album/01.flac"),
        {ok, Local} = radio_zip:ensure_local(Uri),
        ?assertEqual(true, filelib:is_regular(Local)),
        %% Simulate the playlist's EXIT handling for a killed decoder:
        %% cleanup must remove the materialized member.
        ok = radio_zip:cleanup(Uri),
        ?assertEqual(false, filelib:is_regular(Local)),
        ?assertEqual([], tmp_dirs(radio_zip:cache_dir()))
    after
        application:unset_env(radio, music_dir),
        _ = os:unsetenv("RADIO_CACHE_DIR"),
        ok = file:del_dir_r(Dir)
    end.

tmp_dirs(Dir) ->
    case file:list_dir(Dir) of
        {ok, Names} -> [N || N <- Names, lists:prefix("tmp-", N)];
        {error, _} -> []
    end.

write_flac(Path, Meta) ->
    Args = ["-nostdin", "-hide_banner", "-loglevel", "error", "-f", "lavfi",
            "-i", "sine=frequency=440:duration=0.2", "-c:a", "flac"] ++ Meta ++ [Path],
    case os:find_executable("ffmpeg") of
        false -> error(ffmpeg_not_found);
        Exec ->
            Port = open_port({spawn_executable, Exec}, [{args, Args}, exit_status]),
            receive {Port, {exit_status, 0}} -> ok;
                    {Port, {exit_status, Status}} -> error({ffmpeg_exit, Status})
            after 10000 -> error(ffmpeg_timeout)
            end
    end.

frame_alignment_test() ->
    {more, Tail} = radio_audio:stream_start(flac, <<"partial", 16#ff, 16#f8>>),
    ?assertMatch(<<"fLaC", 16#80, 34:24, _:34/binary, 16#ff, 16#f8, 16#c9, 1>>,
                 radio_audio:stream_start(flac, <<Tail/binary, 16#c9, 1>>)),
    ?assertMatch(<<"RIFF", _:4/binary, "WAVE", _:32/binary, "abcd">>,
                 radio_audio:stream_start(wav, <<"abcd">>)).

slow_listener_test() ->
    {ok, Hub} = radio_hub:start_link(wav),
    Parent = self(),
    Slow = spawn(fun() ->
        radio_hub:subscribe(wav),
        radio_hub:subscribe(wav),
        Parent ! subscribed,
        receive stop -> ok end
    end),
    try
        receive subscribed -> ok after 1000 -> error(subscribe_timeout) end,
        ?assertEqual(1, radio_hub:listener_count(wav)),
        lists:foreach(fun(_) -> radio_hub:push_audio(wav, <<1>>) end, lists:seq(1, 300)),
        ?assertEqual(0, radio_hub:listener_count(wav)),
        ?assertEqual({monitors, []}, process_info(Hub, monitors))
    after
        Slow ! stop,
        gen_server:stop(Hub)
    end.

with_config(Pairs, Test) ->
    Old = [{K, application:get_env(radio, K)} || {K, _} <- Pairs],
    try
        [application:set_env(radio, K, V) || {K, V} <- Pairs],
        Test()
    after
        lists:foreach(fun
            ({K, undefined}) -> application:unset_env(radio, K);
            ({K, {ok, V}}) -> application:set_env(radio, K, V)
        end, Old)
    end.

zip_small_lie_cap_test() ->
    %% A crafted deflate stream whose central directory lies small must
    %% abort at the byte cap during inflation, not after a full write.
    Root = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:join(Root, "radio-ziplie-" ++ integer_to_list(erlang:system_time(nanosecond))),
    ok = file:make_dir(Dir),
    try
        true = os:putenv("RADIO_ZIP_MAX_MEMBER_BYTES", "1048576"),
        %% 8 MiB of zeros compresses tiny; declare 16 bytes.
        BigBin = binary:copy(<<0>>, 8 * 1024 * 1024),
        Zip = filename:join(Dir, "album.zip"),
        {ok, _} = zip:create(Zip, [{"Album/big.flac", BigBin}]),
        {ok, ZipBin} = file:read_file(Zip),
        Patched = patch_central_size(ZipBin, 16),
        ok = file:write_file(Zip, Patched),
        Cache = filename:join(Dir, "cache"),
        true = os:putenv("RADIO_CACHE_DIR", Cache),
        Uri = radio_zip:make_uri(Zip, "Album/big.flac"),
        ?assertEqual({error, member_too_large}, radio_zip:ensure_local(Uri)),
        %% Nothing large left behind in the cache.
        lists:foreach(fun(F) ->
            ?assert(filelib:file_size(filename:join(Cache, F)) < 1048576)
        end, case file:list_dir(Cache) of {ok, N} -> N; _ -> [] end),
        ?assertEqual([], tmp_dirs(Cache))
    after
        _ = os:unsetenv("RADIO_ZIP_MAX_MEMBER_BYTES"),
        _ = os:unsetenv("RADIO_CACHE_DIR"),
        ok = file:del_dir_r(Dir)
    end.

cache_dir_unsafe_fallback_test() ->
    %% When the configured cache dir cannot be made owner-only, the
    %% station must fall back to a private per-pid dir, not use it.
    Root = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:join(Root, "radio-cacheunsafe-" ++ integer_to_list(erlang:system_time(nanosecond))),
    ok = file:make_dir(Dir),
    try
        true = os:putenv("RADIO_CACHE_DIR", Dir),
        %% Simulate a failed tighten by making the dir read-only after
        %% creation is impossible portably; instead verify the invariant
        %% directly: cache_dir() always ends owner-only.
        Used = radio_zip:cache_dir(),
        {ok, Info} = file:read_file_info(Used),
        ?assertEqual(0, Info#file_info.mode band 8#077),
        %% A dir pre-created world-writable by us gets tightened in place.
        ok = file:change_mode(Dir, 8#777),
        Used2 = radio_zip:cache_dir(),
        {ok, Info2} = file:read_file_info(Used2),
        ?assertEqual(0, Info2#file_info.mode band 8#077)
    after
        _ = os:unsetenv("RADIO_CACHE_DIR"),
        ok = file:del_dir_r(Dir)
    end.

