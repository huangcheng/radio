%%%-------------------------------------------------------------------
%% @doc Storage backend behaviour. Each backend lists tracks and
%% materializes a ref to a local path for ffmpeg/ffprobe.
%%
%% Add a backend by implementing this behaviour and registering the
%% module in the `radio_store` backend list. Remote refs must be stable URI
%% strings (`dav:…`, later `s3:…`) so playlists can store them.
%% @end
%%%-------------------------------------------------------------------
-module(radio_store_backend).

-export([
    is_audio_name/1,
    is_junk_rel/1,
    safe_rel/1,
    json_entry/1,
    posix_mtime/1
]).

-type ref() :: file:filename_all().
-type entry() :: #{
    ref := string(),
    path := string(),
    name := string(),
    size := non_neg_integer(),
    mtime := non_neg_integer(),
    source := string(),
    zip => string()
}.

-export_type([ref/0, entry/0]).

-callback id() -> atom().
-callback enabled() -> boolean().
-callback scan() -> {ok, [entry()]} | {error, term()}.
-callback owns(ref()) -> boolean().
-callback fetch(ref()) -> {ok, file:filename_all()} | {error, term()}.
-callback release(ref()) -> ok.
-callback display_name(ref()) -> string().
%% Remote refs are stored as-is; local refs are joined onto music_dir.
-callback keep_ref(ref()) -> boolean().

-define(EXTENSIONS, [
    ".mp3", ".flac", ".wav", ".m4a", ".aac", ".ogg", ".opus",
    ".wma", ".aiff", ".aif", ".alac", ".mp4"
]).
-define(JUNK, ["__macosx", ".ds_store", "thumbs.db"]).

-spec is_audio_name(file:filename_all()) -> boolean().
is_audio_name(Name) ->
    lists:member(string:lowercase(filename:extension(Name)), ?EXTENSIONS).

-spec is_junk_rel(string()) -> boolean().
is_junk_rel(Rel) ->
    Parts = string:split(Rel, "/", all),
    lists:any(fun(P) ->
        lists:prefix(".", P) orelse lists:member(string:lowercase(P), ?JUNK)
    end, Parts).

-spec safe_rel(string()) -> boolean().
safe_rel(Rel) ->
    Parts = string:split(Rel, "/", all),
    Rel =/= "" andalso
        not lists:member("..", Parts) andalso
        not lists:member(".", Parts) andalso
        not lists:any(fun(P) -> P =:= "" end, Parts) andalso
        not lists:prefix("/", Rel).

%% @doc Dashboard /library JSON object. Internal `ref` stays off the wire.
-spec json_entry(entry()) -> map().
json_entry(Entry) ->
    Base = #{
        <<"path">> => unicode:characters_to_binary(maps:get(path, Entry)),
        <<"name">> => unicode:characters_to_binary(maps:get(name, Entry)),
        <<"size">> => maps:get(size, Entry, 0),
        <<"mtime">> => maps:get(mtime, Entry, 0),
        <<"source">> => unicode:characters_to_binary(maps:get(source, Entry))
    },
    case maps:get(zip, Entry, undefined) of
        undefined -> Base;
        Zip -> Base#{<<"zip">> => unicode:characters_to_binary(Zip)}
    end.

-spec posix_mtime(term()) -> non_neg_integer().
posix_mtime({{Y, Mo, D}, {H, Mi, S}}) ->
    calendar:datetime_to_gregorian_seconds({{Y, Mo, D}, {H, Mi, S}}) - 62167219200;
posix_mtime(N) when is_integer(N), N >= 0 ->
    N;
posix_mtime(_) ->
    0.
