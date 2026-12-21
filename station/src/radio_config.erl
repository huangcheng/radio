%%%-------------------------------------------------------------------
%% @doc Application config: library path, DNAS-compatible /?format=.
%% @end
%%%-------------------------------------------------------------------
-module(radio_config).

-export([
    validate/0,
    get/1,
    get/2,
    music_dir/0,
    webdav_url/0,
    webdav_user/0,
    webdav_password/0,
    webdav_enabled/0,
    control_token/0,
    listen_ip/0,
    listen_port/0,
    public_scheme/0,
    public_host/0,
    public_port/0,
    bitrate_kbps/0,
    icy_metaint/0,
    station_name/0,
    scan_interval_ms/0,
    public_base_url/0,
    stream_url/0,
    stream_url/1,
    icy_url_header/0,
    formats/0,
    default_format/0,
    content_type/1,
    is_lossy/1,
    bytes_per_sec/1,
    resolve_format/1,
    hub_name/1,
    encoder_name/1
]).

%% Backward-compatible aliases used during transition
-export([mounts/0, default_mount/0, resolve_mount/1]).

%% Public config inspection and compatibility helpers used from the OTP shell.
-ignore_xref([get/1, get/2, default_format/0, stream_url/1, public_scheme/0, public_host/0,
              public_port/0, public_base_url/0, bytes_per_sec/1,
              mounts/0, default_mount/0, resolve_mount/1]).

-export_type([format/0]).

-type format() :: mp3 | aac | flac | wav.
-type ip_address() :: inet:ip_address().

-define(MAX_BITRATE_KBPS, 320).
-define(MIN_BITRATE_KBPS, 32).
-define(FORMATS, [mp3, aac, flac, wav]).

%% Check settings before opening the listener or starting any workers.
-spec validate() -> ok | {error, term()}.
validate() ->
    try
        _ = music_dir(),
        _ = webdav_url(),
        _ = listen_ip(),
        _ = listen_port(),
        _ = public_base_url(),
        _ = formats(),
        _ = default_format(),
        _ = bitrate_kbps(),
        _ = icy_metaint(),
        _ = station_name(),
        _ = scan_interval_ms(),
        ok
    catch
        error:Reason -> {error, Reason}
    end.

-spec get(atom()) -> term().
get(Key) ->
    get(Key, undefined).

-spec get(atom(), term()) -> term().
get(Key, Default) ->
    application:get_env(radio, Key, Default).

%% @doc Audio library path. Prefer env RADIO_MUSIC_DIR, else `music_dir`.
-spec music_dir() -> file:filename_all().
music_dir() ->
    Dir = case os:getenv("RADIO_MUSIC_DIR") of
        D when is_list(D), D =/= "" -> D;
        _ -> get(music_dir, "/var/lib/radio/music")
    end,
    filename:absname(text(music_dir, Dir)).

%% @doc Optional WebDAV library root. Prefer env RADIO_WEBDAV_URL.
%% Credentials stay in RADIO_WEBDAV_USER / RADIO_WEBDAV_PASSWORD.
-spec webdav_url() -> string() | undefined.
webdav_url() ->
    Raw = case os:getenv("RADIO_WEBDAV_URL") of
        S when is_list(S), S =/= "" -> S;
        _ ->
            case get(webdav_url, "") of
                "" -> undefined;
                undefined -> undefined;
                U -> text(webdav_url, U)
            end
    end,
    case Raw of
        undefined -> undefined;
        Url0 -> normalize_webdav_url(Url0)
    end.

-spec webdav_user() -> string().
webdav_user() ->
    case os:getenv("RADIO_WEBDAV_USER") of
        S when is_list(S) -> S;
        _ ->
            case get(webdav_user, "") of
                undefined -> "";
                U -> text_or_empty(U)
            end
    end.

-spec webdav_password() -> string().
webdav_password() ->
    case os:getenv("RADIO_WEBDAV_PASSWORD") of
        S when is_list(S) -> S;
        _ ->
            case get(webdav_password, "") of
                undefined -> "";
                P -> text_or_empty(P)
            end
    end.

-spec webdav_enabled() -> boolean().
webdav_enabled() ->
    webdav_url() =/= undefined.

normalize_webdav_url(Url0) ->
    Url = string:trim(Url0, trailing, "/"),
    case uri_string:parse(Url) of
        #{scheme := Scheme, host := Host} = Parts
          when (Scheme =:= "http" orelse Scheme =:= "https"),
               Host =/= undefined, Host =/= "" ->
            case maps:get(userinfo, Parts, undefined) of
                undefined ->
                    Url;
                _ ->
                    error({invalid_config, webdav_url, userinfo_not_allowed})
            end;
        _ ->
            error({invalid_config, webdav_url, Url0})
    end.

text_or_empty(Value) when is_list(Value); is_binary(Value); is_atom(Value) ->
    case unicode:characters_to_list(Value) of
        List when is_list(List) -> List;
        _ -> ""
    end;
text_or_empty(_) ->
    "".

%% @doc Shared secret gating control POSTs (/skip, /playlist/activate).
%% Prefer env RADIO_CONTROL_TOKEN; unset means control routes are disabled.
-spec control_token() -> string() | undefined.
control_token() ->
    case os:getenv("RADIO_CONTROL_TOKEN") of
        S when is_list(S), S =/= "" -> S;
        _ ->
            case get(control_token, "") of
                "" -> undefined;
                T -> text(control_token, T)
            end
    end.

-spec listen_ip() -> ip_address().
listen_ip() ->
    resolve_bind_host(get(listen_host, "127.0.0.1")).

-spec listen_port() -> inet:port_number().
listen_port() ->
    Port = case os:getenv("RADIO_LISTEN_PORT") of
        S when is_list(S), S =/= "" ->
            case string:to_integer(S) of
                {N, ""} -> N;
                _ -> error({invalid_config, listen_port, S})
            end;
        _ -> get(listen_port, 8000)
    end,
    integer_in(listen_port, Port, 0, 65535).

-spec public_scheme() -> string().
public_scheme() ->
    case string:lowercase(text(public_scheme, get(public_scheme, "http"))) of
        "http" -> "http";
        "https" -> "https";
        Other -> error({invalid_config, public_scheme, Other})
    end.

-spec public_host() -> string().
public_host() ->
    text(public_host, get(public_host, "localhost")).

-spec public_port() -> inet:port_number().
public_port() ->
    case get(public_port, listen_port()) of
        0 ->
            %% Port zero requests an ephemeral bind. During preflight the
            %% listener doesn't exist yet; published URLs use its real port.
            case whereis(radio_listener) of
                undefined -> 0;
                _ -> radio_listener:port()
            end;
        Port ->
            integer_in(public_port, Port, 1, 65535)
    end.

-spec bitrate_kbps() -> pos_integer().
bitrate_kbps() ->
    case get(bitrate_kbps, 192) of
        Raw when is_integer(Raw) -> max(?MIN_BITRATE_KBPS, min(?MAX_BITRATE_KBPS, Raw));
        Other -> error({invalid_config, bitrate_kbps, Other})
    end.

-spec icy_metaint() -> pos_integer().
icy_metaint() ->
    integer_in(icy_metaint, get(icy_metaint, 16000), 1, 16#7fffffff).

-spec station_name() -> string().
station_name() ->
    text(station_name, get(station_name, "Radio")).

-spec scan_interval_ms() -> pos_integer().
scan_interval_ms() ->
    integer_in(scan_interval_ms, get(scan_interval_ms, 5000), 1, 16#ffffffff).

%% @doc Formats that are encoded live. APE is not included (no FFmpeg encoder).
-spec formats() -> [format()].
formats() ->
    case get(formats, get(mounts, ?FORMATS)) of
        [_ | _] = Raw ->
            Formats = lists:uniq([normalize_format(F) || F <- Raw]),
            case lists:all(fun is_format/1, Formats) of
                true -> Formats;
                false -> error({invalid_config, formats, Raw})
            end;
        Other ->
            error({invalid_config, formats, Other})
    end.

-spec default_format() -> format().
default_format() ->
    Default = normalize_format(get(default_format, get(default_mount, mp3))),
    Formats = formats(),
    case lists:member(Default, Formats) of
        true -> Default;
        false -> hd(Formats)
    end.

-spec content_type(format()) -> string().
content_type(mp3) -> "audio/mpeg";
content_type(aac) -> "audio/aac";
content_type(flac) -> "audio/flac";
content_type(wav) -> "audio/wav".

-spec is_lossy(format()) -> boolean().
is_lossy(mp3) -> true;
is_lossy(aac) -> true;
is_lossy(flac) -> false;
is_lossy(wav) -> false.

%% Estimates for capacity planning only. VBR output must not be paced by bytes.
-spec bytes_per_sec(format()) -> pos_integer().
bytes_per_sec(mp3) -> bitrate_kbps() * 1000 div 8;
bytes_per_sec(aac) -> bitrate_kbps() * 1000 div 8;
bytes_per_sec(wav) -> radio_audio:pcm_bytes_per_sec();
bytes_per_sec(flac) -> 300000.

%% @doc Resolve "/stream", "/stream?format=aac", legacy "/stream.mp3", etc.
-spec resolve_format(binary() | string()) ->
    {ok, format()} | {error, unknown_path | unknown_format | unsupported_format}.
resolve_format(Path) when is_list(Path) ->
    resolve_format(unicode:characters_to_binary(Path));
resolve_format(Path0) when is_binary(Path0) ->
    {Path, Query} = split_path_query(Path0),
    case Path of
        <<"/">> ->
            format_from_query(Query);
        <<"/stream">> ->
            format_from_query(Query);
        <<"/stream.mp3">> ->
            require_format(mp3);
        <<"/stream.aac">> ->
            require_format(aac);
        <<"/stream.flac">> ->
            require_format(flac);
        <<"/stream.wav">> ->
            require_format(wav);
        _ ->
            {error, unknown_path}
    end.

-spec hub_name(format()) -> atom().
hub_name(Format) ->
    list_to_atom("radio_hub_" ++ atom_to_list(Format)).

-spec encoder_name(format()) -> atom().
encoder_name(Format) ->
    list_to_atom("radio_encoder_" ++ atom_to_list(Format)).

-spec public_base_url() -> string().
public_base_url() ->
    Scheme = public_scheme(),
    Host = case public_host() of
        [$[ | _] = Bracketed -> Bracketed;
        H ->
            case inet:parse_ipv6_address(H) of
                {ok, _} -> "[" ++ H ++ "]";
                _ -> H
            end
    end,
    Port = public_port(),
    case default_port(Scheme, Port) of
        true -> Scheme ++ "://" ++ Host;
        false -> Scheme ++ "://" ++ Host ++ ":" ++ integer_to_list(Port)
    end.

-spec stream_url() -> string().
stream_url() ->
    stream_url(default_format()).

-spec stream_url(format()) -> string().
stream_url(Format) ->
    Base = public_base_url() ++ "/stream",
    case Format =:= default_format() of
        true -> Base;
        false -> Base ++ "?format=" ++ atom_to_list(Format)
    end.

-spec icy_url_header() -> string().
icy_url_header() ->
    public_base_url().

%% Aliases -----------------------------------------------------------

mounts() -> formats().
default_mount() -> default_format().
resolve_mount(P) -> resolve_format(P).

%% ------------------------------------------------------------------

format_from_query(Query) ->
    case uri_string:dissect_query(Query) of
        Pairs when is_list(Pairs) ->
            case proplists:get_value(<<"format">>, Pairs) of
                undefined -> {ok, default_format()};
                Value -> require_format(normalize_format(Value))
            end;
        {error, _, _} ->
            {error, unknown_format}
    end.

require_format(ape) ->
    {error, unsupported_format};
require_format(Format) ->
    case lists:member(Format, formats()) of
        true -> {ok, Format};
        false -> {error, unknown_format}
    end.

is_format(mp3) -> true;
is_format(aac) -> true;
is_format(flac) -> true;
is_format(wav) -> true;
is_format(_) -> false.

normalize_format(Bin) when is_binary(Bin) ->
    normalize_format(binary_to_list(Bin));
normalize_format(Name) when is_list(Name) ->
    case string:lowercase(Name) of
        "mp3" -> mp3;
        "aac" -> aac;
        "flac" -> flac;
        "wav" -> wav;
        "ape" -> ape;
        _ -> undefined
    end;
normalize_format(Other) -> Other.

split_path_query(Path0) ->
    case binary:split(Path0, <<"?">>) of
        [Path] -> {Path, <<>>};
        [Path, Query] -> {Path, Query}
    end.

default_port("http", 80) -> true;
default_port("https", 443) -> true;
default_port(_, _) -> false.

integer_in(_Key, N, Min, Max) when is_integer(N), N >= Min, N =< Max -> N;
integer_in(Key, N, _, _) -> error({invalid_config, Key, N}).

text(Key, Value) when is_atom(Value) ->
    text(Key, atom_to_list(Value));
text(Key, Value) when is_list(Value); is_binary(Value) ->
    case unicode:characters_to_list(Value) of
        [_ | _] = Chars -> Chars;
        _ -> error({invalid_config, Key, Value})
    end;
text(Key, Value) ->
    error({invalid_config, Key, Value}).

resolve_bind_host(IP) when is_tuple(IP) ->
    case inet:is_ip_address(IP) of
        true -> IP;
        false -> error({invalid_config, listen_host, IP})
    end;
resolve_bind_host(Host) when is_atom(Host) ->
    resolve_bind_host(atom_to_list(Host));
resolve_bind_host(Host) when is_binary(Host) ->
    resolve_bind_host(binary_to_list(Host));
resolve_bind_host(Host) when is_list(Host) ->
    case inet:parse_address(Host) of
        {ok, IP} ->
            IP;
        {error, einval} ->
            case inet:getaddr(Host, inet) of
                {ok, IP} ->
                    IP;
                {error, Reason4} ->
                    case inet:getaddr(Host, inet6) of
                        {ok, IP6} ->
                            IP6;
                        {error, Reason6} ->
                            error({listen_host_resolve_failed, Host, Reason4, Reason6})
                    end
            end
    end.
