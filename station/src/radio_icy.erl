%%%-------------------------------------------------------------------
%% @doc DNAS-compatible ICY/HTTP headers and in-band metadata framing.
%% StreamTitle is UTF-8. Audio must precede each metadata block (VLC).
%% @end
%%%-------------------------------------------------------------------
-module(radio_icy).

-export([response_headers/2, response_headers/3, frame/4, meta_block/1]).

%% Standalone framing helpers; the live path also supplies the track title.
-ignore_xref([response_headers/2, meta_block/1]).

-define(MAX_META_BYTES, (255 * 16)).
-type title() :: string() | binary() | undefined.

-spec response_headers(radio_config:format(), boolean()) -> iodata().
response_headers(Format, WantMeta) ->
    response_headers(Format, WantMeta, radio_config:station_name()).

%% DisplayName is shown by VLC as the playlist item title (icy-name).
-spec response_headers(radio_config:format(), boolean(), title()) -> iodata().
response_headers(Format, WantMeta, DisplayName) ->
    Url = clean(radio_config:icy_url_header(), header),
    MetaInt = integer_to_list(radio_config:icy_metaint()),
    ContentType = radio_config:content_type(Format),
    Name = case clean(DisplayName, header) of
        <<>> -> clean(radio_config:station_name(), header);
        N -> N
    end,
    BitrateHdr = case radio_config:is_lossy(Format) of
        true -> ["icy-br: ", integer_to_list(radio_config:bitrate_kbps()), "\r\n"];
        false -> []
    end,
    Headers0 = [
        "HTTP/1.0 200 OK\r\n",
        "Content-Type: ", ContentType, "\r\n",
        "icy-name: ", Name, "\r\n",
        "icy-genre: Various\r\n",
        "icy-url: ", Url, "\r\n",
        BitrateHdr,
        "icy-pub: 0\r\n",
        "Cache-Control: no-cache\r\n",
        "Connection: close\r\n"
    ],
    Headers1 = case WantMeta of
        true ->
            Headers0 ++ ["icy-metaint: ", MetaInt, "\r\n"];
        false ->
            Headers0
    end,
    [Headers1, "\r\n"].

-spec frame(binary(), non_neg_integer(), pos_integer(), title()) ->
    {binary(), non_neg_integer(), title()}.
frame(Audio, Offset, Metaint, Title)
  when is_integer(Metaint), is_integer(Offset), Offset >= 0, Offset < Metaint ->
    frame_loop(Audio, Offset, Metaint, Title, []).

frame_loop(<<>>, Offset, _Metaint, Title, Acc) ->
    {iolist_to_binary(lists:reverse(Acc)), Offset, Title};
frame_loop(Audio, Offset, Metaint, Title, Acc) ->
    Remain = Metaint - Offset,
    Size = byte_size(Audio),
    case Size < Remain of
        true ->
            frame_loop(<<>>, Offset + Size, Metaint, Title, [Audio | Acc]);
        false ->
            <<Chunk:Remain/binary, Rest/binary>> = Audio,
            Meta = meta_block(Title),
            frame_loop(Rest, 0, Metaint, undefined, [Meta, Chunk | Acc])
    end.

-spec meta_block(title()) -> binary().
meta_block(undefined) ->
    <<0>>;
meta_block(Title) ->
    case clean(Title, title) of
        <<>> ->
            <<0>>;
        Safe ->
            %% ICY's one-byte length counts 16-byte blocks, including the
            %% field delimiters. Keep the closing quote even when truncating.
            Limit = ?MAX_META_BYTES - byte_size(<<"StreamTitle='';">>),
            Value = utf8_prefix(Safe, Limit),
            Bin = <<"StreamTitle='", Value/binary, "';">>,
            Blocks = (byte_size(Bin) + 15) div 16,
            PadLen = Blocks * 16 - byte_size(Bin),
            <<Blocks:8, Bin/binary, 0:PadLen/unit:8>>
    end.

utf8_prefix(Bin, Limit) when byte_size(Bin) =< Limit ->
    Bin;
utf8_prefix(Bin, Limit) ->
    case unicode:characters_to_binary(binary:part(Bin, 0, Limit)) of
        {incomplete, Complete, _} -> Complete;
        Complete -> Complete
    end.

clean(undefined, _) ->
    <<>>;
clean(Value, Kind) ->
    case unicode:characters_to_list(Value) of
        Chars when is_list(Chars) ->
            unicode:characters_to_binary([clean_char(C, Kind) || C <- Chars]);
        _ ->
            <<>>
    end.

clean_char(C, _) when C < 32; C =:= 127 -> $\s;
clean_char($', title) -> $\s;
clean_char(C, _) -> C.
