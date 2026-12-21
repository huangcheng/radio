%%%-------------------------------------------------------------------
%% @doc Display titles from container tags, with filename fallback.
%% Prefers `Artist - Title` when both tags exist (ICY StreamTitle / status).
%% @end
%%%-------------------------------------------------------------------
-module(radio_meta).

-export([display_title/1, title_from_file/2]).

-define(PROBE_MS, 5000).

-spec display_title(file:filename_all()) -> string().
display_title(Ref) ->
    Fallback = fallback_title(Ref),
    case radio_store:is_remote(Ref) of
        true ->
            %% Do not materialize here — that stalls the playlist between
            %% tracks. Decoder/prefetch owns the cache file; basename is a
            %% good ICY title until the decoder probes a loose cached file.
            Fallback;
        false ->
            title_from_file(Ref, Fallback)
    end.

%% @doc Probe tags from an already-local path (loose file or cache hit).
-spec title_from_file(file:filename_all(), string()) -> string().
title_from_file(Path, Fallback) ->
    case probe_tags(Path) of
        {ok, Artist, Title} ->
            format_title(Artist, Title, Fallback);
        _ ->
            Fallback
    end.

fallback_title(Ref) ->
    radio_store:display_name(Ref).

format_title(Artist, Title, Fallback) ->
    case {trim(Artist), trim(Title)} of
        {<<>>, <<>>} -> Fallback;
        {<<>>, T} -> to_string(T);
        {A, <<>>} -> to_string(A);
        {A, T} -> to_string(<<A/binary, " - ", T/binary>>)
    end.

probe_tags(Path) ->
    case os:find_executable("ffprobe") of
        false ->
            {error, ffprobe_not_found};
        Exec ->
            %% ffprobe (esp. 9.x) may not accept -nostdin; keep the argv minimal.
            Args = [
                "-v", "quiet", "-print_format", "json",
                "-show_entries", "format_tags:stream_tags",
                Path
            ],
            collect_json(Exec, Args)
    end.

collect_json(Exec, Args) ->
    Options = [{args, Args}, binary, exit_status, use_stdio, stderr_to_stdout, eof],
    try open_port({spawn_executable, Exec}, Options) of
        Port ->
            try read_port(Port, <<>>, ?PROBE_MS) of
                {ok, Json} -> tags_from_json(Json);
                Error -> Error
            after
                close_port(Port)
            end
    catch
        error:Reason -> {error, Reason}
    end.

read_port(Port, _Acc, Budget) when Budget =< 0 ->
    close_port(Port),
    {error, timeout};
read_port(Port, Acc, Budget) ->
    Start = erlang:monotonic_time(millisecond),
    receive
        {Port, {data, Data}} ->
            Elapsed = erlang:monotonic_time(millisecond) - Start,
            read_port(Port, <<Acc/binary, Data/binary>>, Budget - Elapsed);
        {Port, eof} ->
            receive
                {Port, {exit_status, 0}} -> {ok, Acc};
                {Port, {exit_status, Status}} -> {error, {ffprobe_exit, Status}}
            after 1000 ->
                {error, timeout}
            end;
        {Port, {exit_status, 0}} ->
            {ok, Acc};
        {Port, {exit_status, Status}} ->
            {error, {ffprobe_exit, Status}}
    after Budget ->
        close_port(Port),
        {error, timeout}
    end.

close_port(Port) ->
    try port_close(Port) of
        true -> ok
    catch
        error:badarg -> ok
    end.

tags_from_json(Json) ->
    try json:decode(Json) of
        Map when is_map(Map) ->
            Tags = collect_tag_maps(Map),
            {ok, tag_value(Tags, [<<"artist">>, <<"ARTIST">>, <<"album_artist">>,
                                 <<"ALBUM_ARTIST">>, <<"albumartist">>]),
                 tag_value(Tags, [<<"title">>, <<"TITLE">>])};
        _ ->
            {error, bad_json}
    catch
        error:Reason -> {error, Reason};
        throw:Reason -> {error, Reason}
    end.

collect_tag_maps(Map) ->
    Format = maps:get(<<"format">>, Map, #{}),
    Streams = maps:get(<<"streams">>, Map, []),
    FormatTags = maps:get(<<"tags">>, Format, #{}),
    StreamTags = lists:foldl(fun(Stream, Acc) when is_map(Stream) ->
            maps:merge(Acc, maps:get(<<"tags">>, Stream, #{}));
        (_, Acc) ->
            Acc
    end, #{}, Streams),
    maps:merge(StreamTags, FormatTags).

tag_value(Tags, Keys) ->
    lists:foldl(fun(Key, <<>>) ->
            case maps:get(Key, Tags, undefined) of
                Value when is_binary(Value) -> Value;
                Value when is_list(Value) -> unicode:characters_to_binary(Value);
                _ -> <<>>
            end;
        (_, Acc) -> Acc
    end, <<>>, Keys).

trim(Bin) when is_binary(Bin) ->
    string:trim(Bin);
trim(_) ->
    <<>>.

to_string(Bin) when is_binary(Bin) ->
    case unicode:characters_to_list(Bin) of
        List when is_list(List) -> List;
        _ -> binary_to_list(Bin)
    end;
to_string(List) when is_list(List) ->
    List.
