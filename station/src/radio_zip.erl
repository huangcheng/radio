%%%-------------------------------------------------------------------
%% @doc Zip-backed library tracks: URI helpers, member listing, and a
%% short-lived on-disk cache so ffmpeg/ffprobe can use a real path.
%%
%% URI form: zip:/abs/path/album.zip!relative/member.flac
%% @end
%%%-------------------------------------------------------------------
-module(radio_zip).

-include_lib("stdlib/include/zip.hrl").
-include_lib("kernel/include/file.hrl").

%% Public helpers used from tests / prefetch / future callers.
-ignore_xref([is_uri/1, prefetch/1, purge_cache/0, cache_dir/0]).

-export([
    is_uri/1,
    make_uri/2,
    parse_uri/1,
    display_name/1,
    list_audio_members/1,
    ensure_local/1,
    cleanup/1,
    prefetch/1,
    purge_cache/0,
    cache_dir/0
]).

-define(EXTENSIONS, [
    ".mp3", ".flac", ".wav", ".m4a", ".aac", ".ogg", ".opus",
    ".wma", ".aiff", ".aif", ".alac", ".mp4"
]).

-define(JUNK, ["__macosx", ".ds_store", "thumbs.db"]).

%% Hard cap on one extracted member (zip-bomb guard).
-define(MAX_MEMBER_BYTES, 2147483648).

-spec is_uri(file:filename_all()) -> boolean().
is_uri(Ref) when is_binary(Ref) ->
    is_uri(unicode:characters_to_list(Ref));
is_uri(Ref) when is_list(Ref) ->
    lists:prefix("zip:", Ref).

-spec make_uri(file:filename_all(), string()) -> string().
make_uri(ZipPath, Member) ->
    Abs = filename:absname(to_list(ZipPath)),
    "zip:" ++ Abs ++ "!" ++ to_list(Member).

-spec parse_uri(file:filename_all()) -> {ok, string(), string()} | error.
parse_uri(Ref) when is_binary(Ref) ->
    parse_uri(unicode:characters_to_list(Ref));
parse_uri("zip:" ++ Rest) ->
    case string:split(Rest, "!", leading) of
        [Zip, Member] when Zip =/= "", Member =/= "" ->
            {ok, Zip, Member};
        _ ->
            error
    end;
parse_uri(_) ->
    error.

-spec display_name(file:filename_all()) -> string().
display_name(Ref) ->
    case parse_uri(Ref) of
        {ok, _Zip, Member} ->
            filename:rootname(filename:basename(Member));
        error ->
            filename:rootname(filename:basename(to_list(Ref)))
    end.

-spec list_audio_members(file:filename_all()) -> [string()].
list_audio_members(ZipPath) ->
    case zip:list_dir(to_list(ZipPath)) of
        {ok, Entries} ->
            lists:sort([
                Name
             || #zip_file{name = Name} <- Entries,
                is_audio_member(Name)
            ]);
        {error, Reason} ->
            logger:warning("radio_zip: list_dir ~ts failed: ~p", [ZipPath, Reason]),
            []
    end.

-spec ensure_local(file:filename_all()) -> {ok, file:filename_all()} | {error, term()}.
ensure_local(Ref) ->
    case is_uri(Ref) of
        false ->
            {ok, Ref};
        true ->
            case parse_uri(Ref) of
                {ok, Zip, Member} ->
                    materialize(to_list(Ref), Zip, Member);
                error ->
                    {error, invalid_zip_uri}
            end
    end.

-spec cleanup(file:filename_all()) -> ok.
cleanup(Ref) ->
    case is_uri(Ref) of
        false ->
            ok;
        true ->
            case parse_uri(Ref) of
                {ok, _Zip, Member} ->
                    _ = file:delete(cache_path(to_list(Ref), Member)),
                    ok;
                error ->
                    ok
            end
    end.

%% @doc Warm the cache for the next track off the playlist process.
-spec prefetch(file:filename_all()) -> ok.
prefetch(Ref) ->
    case is_uri(Ref) of
        false ->
            ok;
        true ->
            spawn(fun() ->
                case ensure_local(Ref) of
                    {ok, _} -> ok;
                    {error, Reason} ->
                        logger:warning("radio_zip: prefetch failed: ~p", [Reason])
                end
            end),
            ok
    end.

%% @doc Drop cached members and extract temp dirs (startup / recovery).
-spec purge_cache() -> ok.
purge_cache() ->
    Dir = cache_dir(),
    case file:list_dir(Dir) of
        {ok, Names} ->
            lists:foreach(fun(Name) ->
                Path = filename:join(Dir, Name),
                case filelib:is_dir(Path) of
                    true -> _ = file:del_dir_r(Path);
                    false -> _ = file:delete(Path)
                end
            end, Names),
            ok;
        {error, enoent} ->
            ok;
        {error, Reason} ->
            logger:warning("radio_zip: purge_cache ~ts: ~p", [Dir, Reason]),
            ok
    end.

materialize(Uri, Zip, Member) ->
    Dest = cache_path(Uri, Member),
    case filelib:is_regular(Dest) of
        true ->
            {ok, Dest};
        false ->
            case declared_size_ok(Zip, Member) of
                ok ->
                    case filelib:ensure_dir(Dest) of
                        ok ->
                            extract_member(Zip, Member, Dest);
                        {error, Reason} ->
                            {error, Reason}
                    end;
                {error, _} = Err ->
                    Err
            end
    end.

%% Refuse members whose central directory declares more than the cap
%% before doing any extraction work.
declared_size_ok(Zip, Member) ->
    case zip:list_dir(Zip) of
        {ok, Entries} ->
            case [I || #zip_file{name = N, info = I} <- Entries, N =:= Member] of
                [#file_info{size = Size}] when Size > ?MAX_MEMBER_BYTES ->
                    {error, member_too_large};
                _ ->
                    ok
            end;
        {error, Reason} ->
            {error, Reason}
    end.

extract_member(Zip, Member, Dest) ->
    TmpDir = filename:join(cache_dir(), "tmp-" ++ integer_to_list(erlang:unique_integer([positive]))),
    case file:make_dir(TmpDir) of
        ok ->
            try
                case zip:extract(Zip, [{cwd, TmpDir}, {file_list, [Member]}]) of
                    {ok, [Extracted]} ->
                        case filelib:file_size(Extracted) > ?MAX_MEMBER_BYTES of
                            true ->
                                _ = file:delete(Extracted),
                                {error, member_too_large};
                            false ->
                                move_to_cache(Extracted, Dest)
                        end;
                    {ok, []} ->
                        {error, member_not_found};
                    {error, Reason} ->
                        {error, Reason}
                end
            after
                _ = file:del_dir_r(TmpDir)
            end;
        {error, Reason} ->
            {error, Reason}
    end.

move_to_cache(Extracted, Dest) ->
    case file:rename(Extracted, Dest) of
        ok ->
            {ok, Dest};
        {error, _} ->
            case file:copy(Extracted, Dest) of
                {ok, _} ->
                    _ = file:delete(Extracted),
                    {ok, Dest};
                {error, Reason} ->
                    {error, Reason}
            end
    end.

cache_path(Uri, Member) ->
    Ext = filename:extension(Member),
    Hash = binary_to_list(binary:encode_hex(crypto:hash(sha256, Uri), lowercase)),
    filename:join(cache_dir(), Hash ++ Ext).

%% Prefer RADIO_CACHE_DIR; otherwise /tmp (writable under read-only station
%% containers). Never use music_dir — production mounts it :ro.
%% The dir is private (0700): a shared world-writable cache would let
%% another local principal substitute audio or purge entries.
-spec cache_dir() -> file:filename_all().
cache_dir() ->
    Dir = preferred_cache_dir(),
    ok = ensure_private_dir(Dir),
    Dir.

preferred_cache_dir() ->
    case os:getenv("RADIO_CACHE_DIR") of
        D when is_list(D), D =/= "" ->
            filename:absname(D);
        _ ->
            filename:join(os:getenv("TMPDIR", "/tmp"), "radio-cache")
    end.

ensure_private_dir(Dir) ->
    case file:read_file_info(Dir) of
        {ok, #file_info{type = directory}} ->
            %% Always tighten: a pre-existing dir (tests, prior runs, other
            %% principals) must end up owner-only.
            _ = file:change_mode(Dir, 8#700),
            ok;
        {error, enoent} ->
            case filelib:ensure_dir(filename:join(Dir, "x")) of
                ok ->
                    case file:make_dir(Dir) of
                        ok -> _ = file:change_mode(Dir, 8#700), ok;
                        {error, eexist} -> ok;
                        {error, Reason} -> {error, Reason}
                    end;
                {error, Reason} ->
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

is_audio_member(Name) ->
    %% ZIP stores forward slashes; reject traversal and junk folders.
    Parts = string:split(Name, "/", all),
    Parts =/= [] andalso
        not lists:member("..", Parts) andalso
        not lists:any(fun is_junk_part/1, Parts) andalso
        lists:member(string:lowercase(filename:extension(Name)), ?EXTENSIONS).

is_junk_part(Part) ->
    lists:member(string:lowercase(Part), ?JUNK).

to_list(Bin) when is_binary(Bin) ->
    unicode:characters_to_list(Bin);
to_list(List) when is_list(List) ->
    List.
