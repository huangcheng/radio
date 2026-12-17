-module(radio_tests).

-include_lib("eunit/include/eunit.hrl").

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
