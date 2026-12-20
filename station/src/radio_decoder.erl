%%% One short-lived, linked decoder per track. The playlist owns its lifetime.
-module(radio_decoder).

-export([start_link/2]).

-define(TICK_MS, 50).
-define(INPUT_TIMEOUT, 15000).

start_link(Path, Title) ->
    spawn_link(fun() -> play(Path, Title) end).

play(Ref, Title0) ->
    case radio_zip:ensure_local(Ref) of
        {ok, Path} ->
            try
                %% Loose files: refine tags from the path. Zip titles stay as
                %% the member basename chosen by the playlist (fast, no probe).
                Title = case radio_zip:is_uri(Ref) of
                    true -> Title0;
                    false -> radio_meta:title_from_file(Path, Title0)
                end,
                case radio_audio:open_decoder(Path) of
                    {ok, Port} ->
                        Bytes = radio_audio:pcm_bytes_per_sec() * ?TICK_MS div 1000,
                        try
                            pump(Port, radio_config:formats(), Bytes, <<>>, {first, Title})
                        after
                            radio_audio:close(Port)
                        end;
                    {error, Reason} ->
                        exit({decoder_failed, Reason})
                end
            after
                radio_zip:cleanup(Ref)
            end;
        {error, Reason} ->
            exit({decoder_failed, Reason})
    end.

%% FFmpeg -re limits read-ahead but can emit an initial burst on every file.
%% Clock the shared PCM here, never by estimating the bitrate of AAC or FLAC.
pump(Port, Formats, Bytes, Buffer, Clock) when byte_size(Buffer) >= Bytes ->
    <<PCM:Bytes/binary, Rest/binary>> = Buffer,
    Next = emit(Formats, PCM, Clock),
    pump(Port, Formats, Bytes, Rest, Next);
pump(Port, Formats, Bytes, Buffer, Clock) ->
    receive
        {Port, {data, Data}} ->
            pump(Port, Formats, Bytes, <<Buffer/binary, Data/binary>>, Clock);
        {Port, {exit_status, 0}} ->
            finish(Formats, Buffer, Clock);
        {Port, {exit_status, Status}} ->
            exit({ffmpeg_exit, Status})
    after ?INPUT_TIMEOUT ->
        exit(decoder_timeout)
    end.

finish(_, <<>>, {first, _}) ->
    exit(no_audio);
finish(_, <<>>, Next) ->
    wait_until(Next);
finish(Formats, Tail, Clock) ->
    wait_until(emit(Formats, Tail, Clock)).

emit(Formats, PCM, {first, Title}) ->
    %% Don't advertise a corrupt file that never produced a single sample.
    radio_hub:set_title(Title),
    emit(Formats, PCM, erlang:monotonic_time(millisecond));
emit(Formats, PCM, Due) ->
    wait_until(Due),
    lists:foreach(fun(F) -> radio_encoder:push(F, PCM) end, Formats),
    Duration = byte_size(PCM) * 1000 div radio_audio:pcm_bytes_per_sec(),
    %% If a source stalls, do not catch up by flooding subscribers.
    max(Due + Duration, erlang:monotonic_time(millisecond)).

wait_until(Due) ->
    Delay = max(0, Due - erlang:monotonic_time(millisecond)),
    receive after Delay -> ok end.
