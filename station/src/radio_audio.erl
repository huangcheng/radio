%%% Shared PCM and wire format contract for the decoder, encoders and clients.
-module(radio_audio).

-export([pcm_bytes_per_sec/0, open_decoder/1, open_encoder/1, close/1, stream_start/2]).

-define(RATE, 44100).
-define(CHANNELS, 2).
-define(BITS, 16).
-define(BLOCK_ALIGN, (?CHANNELS * ?BITS div 8)).
-define(FLAC_SAMPLES, 4096).

pcm_bytes_per_sec() ->
    ?RATE * ?BLOCK_ALIGN.

pcm_args() ->
    ["-f", "s16le", "-ar", integer_to_list(?RATE), "-ac", integer_to_list(?CHANNELS)].

open_decoder(Path) ->
    %% Limit read-ahead in the port while the decoder clocks out PCM samples.
    open(["-re", "-i", Path, "-map", "0:a:0"] ++ pcm_args() ++ ["pipe:1"]).

open_encoder(Format) ->
    %% Raw input has no format information to probe. Avoid buffering several
    %% seconds before the first output packet on a quiet station.
    open(["-probesize", "32", "-analyzeduration", "0"] ++ pcm_args() ++
         ["-i", "pipe:0", "-map", "0:a:0", "-flush_packets", "1"] ++
         codec_args(Format) ++ ["pipe:1"]).

codec_args(mp3) ->
    %% No bit reservoir: a new listener can start at any frame.
    ["-f", "mp3", "-c:a", "libmp3lame", "-b:a", bitrate(), "-reservoir", "0",
     "-write_xing", "0", "-id3v2_version", "0"];
codec_args(aac) ->
    ["-f", "adts", "-c:a", "aac", "-b:a", bitrate()];
codec_args(flac) ->
    %% The data muxer writes only frames. STREAMINFO belongs to the client,
    %% not the encoder, as listeners can join at different times.
    ["-f", "data", "-c:a", "flac", "-frame_size", integer_to_list(?FLAC_SAMPLES)].

bitrate() ->
    integer_to_list(radio_config:bitrate_kbps()) ++ "k".

open(Args) ->
    case os:find_executable("ffmpeg") of
        false ->
            {error, ffmpeg_not_found};
        Exec ->
            %% A deliberate skip closes the pipe. Report nonzero exits through
            %% the owning worker without FFmpeg printing broken-pipe errors.
            Options = [{args, ["-nostdin", "-hide_banner", "-loglevel", "fatal" | Args]},
                       binary, exit_status, use_stdio, stream],
            try open_port({spawn_executable, Exec}, Options) of
                Port -> {ok, Port}
            catch
                error:Reason -> {error, Reason}
            end
    end.

close(undefined) -> ok;
close(Port) ->
    try port_close(Port) of
        true -> ok
    catch
        error:badarg -> ok
    end.

%% Called only until the first audio is sent to a new connection. Pipe reads
%% may start inside a compressed frame; never send that partial frame first.
-spec stream_start(radio_config:format(), binary()) -> binary() | {more, binary()}.
stream_start(wav, PCM) ->
    Rate = pcm_bytes_per_sec(),
    %% RIFF and data lengths are unknown for a non-seekable stream.
    <<"RIFF", 16#ffffffff:32/little, "WAVEfmt ", 16:32/little,
      1:16/little, ?CHANNELS:16/little, ?RATE:32/little, Rate:32/little,
      ?BLOCK_ALIGN:16/little, ?BITS:16/little, "data", 16#ffffffff:32/little,
      PCM/binary>>;
stream_start(flac, Data) ->
    %% One final STREAMINFO block. Unknown frame sizes, sample count and MD5
    %% are zero. The fixed-block frame header encodes 4096 samples / 44.1 kHz.
    Header = <<"fLaC", 16#80, 34:24, ?FLAC_SAMPLES:16, ?FLAC_SAMPLES:16,
               0:24, 0:24, ?RATE:20, (?CHANNELS - 1):3, (?BITS - 1):5,
               0:36, 0:128>>,
    start_at(<<16#ff, 16#f8, 16#c9>>, Header, Data);
stream_start(mp3, Data) ->
    start_at(<<16#ff, 16#fb>>, <<>>, Data);
stream_start(aac, Data) ->
    start_at(<<16#ff, 16#f1, 16#50>>, <<>>, Data).

start_at(Sync, Header, Data) ->
    case binary:match(Data, Sync) of
        {Pos, _} ->
            <<_:Pos/binary, Frames/binary>> = Data,
            <<Header/binary, Frames/binary>>;
        nomatch ->
            %% The sync word itself can straddle two reads.
            Keep = min(byte_size(Data), byte_size(Sync) - 1),
            {more, binary:part(Data, byte_size(Data) - Keep, Keep)}
    end.
