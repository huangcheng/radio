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
    cache_dir/0,
    cache_file/2
]).

-define(EXTENSIONS, [
    ".mp3", ".flac", ".wav", ".m4a", ".aac", ".ogg", ".opus",
    ".wma", ".aiff", ".aif", ".alac", ".mp4"
]).

-define(JUNK, ["__macosx", ".ds_store", "thumbs.db"]).

%% Hard cap on one extracted member (zip-bomb guard).
-define(MAX_MEMBER_BYTES, 2147483648).
%% Test hook: lower the cap without building multi-GB fixtures.
-ifdef(TEST).
-define(CAP, member_cap()).
member_cap() ->
    case os:getenv("RADIO_ZIP_MAX_MEMBER_BYTES") of
        S when is_list(S), S =/= "" -> list_to_integer(S);
        _ -> ?MAX_MEMBER_BYTES
    end.
-else.
-define(CAP, ?MAX_MEMBER_BYTES).
-endif.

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
    Cap = ?CAP,
    case zip:list_dir(Zip) of
        {ok, Entries} ->
            case [I || #zip_file{name = N, info = I} <- Entries, N =:= Member] of
                [#file_info{size = Size}] when Size > Cap ->
                    {error, member_too_large};
                _ ->
                    ok
            end;
        {error, Reason} ->
            {error, Reason}
    end.

%% Extract one member with a hard byte cap. stdlib zip has no streaming
%% cap, so a crafted archive whose size fields lie small could fill the
%% disk during zip:extract; instead read the local header ourselves and
%% inflate in bounded chunks, aborting at ?MAX_MEMBER_BYTES.
extract_member(Zip, Member, Dest) ->
    TmpDir = filename:join(cache_dir(), "tmp-" ++ integer_to_list(erlang:unique_integer([positive]))),
    case file:make_dir(TmpDir) of
        ok ->
            Tmp = filename:join(TmpDir, "member"),
            try
                case extract_capped(Zip, Member, Tmp) of
                    ok -> move_to_cache(Tmp, Dest);
                    {error, _} = Err -> Err
                end
            after
                _ = file:del_dir_r(TmpDir)
            end;
        {error, Reason} ->
            {error, Reason}
    end.

extract_capped(Zip, Member, Tmp) ->
    case locate_member(Zip, Member) of
        {ok, DataStart, CompMethod, CompSize} ->
            case file:open(Zip, [read, binary, raw]) of
                {ok, F} ->
                    try
                        {ok, _} = file:position(F, DataStart),
                        case file:open(Tmp, [write, binary, raw]) of
                            {ok, Out} ->
                                try
                                    copy_capped(F, Out, CompMethod, CompSize)
                                after
                                    _ = file:close(Out)
                                end;
                            {error, Reason} ->
                                {error, Reason}
                        end
                    after
                        _ = file:close(F)
                    end;
                {error, Reason} ->
                    {error, Reason}
            end;
        {error, _} = Err ->
            Err
    end.

%% Find the member via the central directory (trusted entry list), then
%% parse its local header for the data offset and compression method.
locate_member(Zip, Member) ->
    case zip:list_dir(Zip) of
        {ok, Entries} ->
            case [E || #zip_file{name = N} = E <- Entries, N =:= Member] of
                [#zip_file{offset = Offset, comp_size = CompSize}] ->
                    local_header(Zip, Offset, CompSize);
                [] ->
                    {error, member_not_found}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

local_header(Zip, Offset, CompSize) ->
    case file:open(Zip, [read, binary, raw]) of
        {ok, F} ->
            try
                {ok, _} = file:position(F, Offset),
                case file:read(F, 30) of
                    {ok, <<16#04034b50:32/little, _Ver:16, _Flag:16,
                           Method:16/little, _Time:16, _Date:16, _CRC:32,
                           _CSize:32, _USize:32, NameLen:16/little,
                           ExtraLen:16/little>>} ->
                        {ok, _} = file:position(F, Offset + 30 + NameLen + ExtraLen),
                        {ok, DataStart} = file:position(F, cur),
                        case Method of
                            0 -> {ok, DataStart, stored, CompSize};
                            8 -> {ok, DataStart, deflated, CompSize};
                            _ -> {error, unsupported_compression}
                        end;
                    _ ->
                        {error, bad_local_header}
                end
            after
                _ = file:close(F)
            end;
        {error, Reason} ->
            {error, Reason}
    end.

copy_capped(F, Out, stored, CompSize) ->
    copy_stored(F, Out, CompSize, 0);
copy_capped(F, Out, deflated, CompSize) ->
    Z = zlib:open(),
    try
        ok = zlib:inflateInit(Z, -15),
        inflate_loop(F, Out, Z, CompSize, 0)
    after
        _ = zlib:close(Z)
    end.

copy_stored(_F, _Out, Left, Written) when Left =< 0 ->
    case Written > ?CAP of
        true -> {error, member_too_large};
        false -> ok
    end;
copy_stored(F, Out, Left, Written) ->
    N = min(Left, 65536),
    case file:read(F, N) of
        {ok, Data} ->
            case Written + byte_size(Data) > ?CAP of
                true -> {error, member_too_large};
                false ->
                    ok = file:write(Out, Data),
                    copy_stored(F, Out, Left - byte_size(Data), Written + byte_size(Data))
            end;
        eof ->
            ok;
        {error, Reason} ->
            {error, Reason}
    end.

inflate_loop(F, Out, Z, CompLeft, Written) ->
    case CompLeft =< 0 of
        true ->
            finish_inflate(Out, Z, Written);
        false ->
            N = min(CompLeft, 65536),
            case file:read(F, N) of
                {ok, Comp} ->
                    try zlib:inflate(Z, Comp) of
                        Data ->
                            Size = iolist_size(Data),
                            case Written + Size > ?CAP of
                                true -> {error, member_too_large};
                                false ->
                                    ok = file:write(Out, Data),
                                    inflate_loop(F, Out, Z, CompLeft - byte_size(Comp), Written + Size)
                            end
                    catch
                        error:{need_dictionary, _} -> {error, bad_zip};
                        error:need_more ->
                            inflate_loop(F, Out, Z, CompLeft - byte_size(Comp), Written);
                        error:data_error -> {error, bad_zip}
                    end;
                eof ->
                    finish_inflate(Out, Z, Written);
                {error, Reason} ->
                    {error, Reason}
            end
    end.

finish_inflate(Out, Z, Written) ->
    try zlib:inflate(Z, <<>>) of
        Data ->
            Size = iolist_size(Data),
            case Written + Size > ?CAP of
                true -> {error, member_too_large};
                false ->
                    ok = file:write(Out, Data),
                    ok
            end
    catch
        error:finished -> ok;
        error:data_error -> {error, bad_zip}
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

%% @doc Hashed cache path for a track URI. `Name` supplies the extension.
-spec cache_file(file:filename_all(), string()) -> file:filename_all().
cache_file(Uri, Name) ->
    cache_path(to_list(Uri), to_list(Name)).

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
    case ensure_private_dir(Dir) of
        ok ->
            Dir;
        {error, _} ->
            %% Cannot tighten a dir we do not own (shared /tmp squat):
            %% fall back to a private per-uid dir.
            Fallback = Dir ++ "-" ++ os:getpid(),
            ok = ensure_private_dir(Fallback),
            Fallback
    end.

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
            tighten(Dir);
        {error, enoent} ->
            case filelib:ensure_dir(filename:join(Dir, "x")) of
                ok ->
                    case file:make_dir(Dir) of
                        ok -> tighten(Dir);
                        {error, eexist} -> tighten(Dir);
                        {error, Reason} -> {error, Reason}
                    end;
                {error, Reason} ->
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

%% chmod then verify: a foreign-owned dir cannot be tightened, and using
%% it anyway would re-open the shared-cache substitution attack.
tighten(Dir) ->
    _ = file:change_mode(Dir, 8#700),
    case file:read_file_info(Dir) of
        {ok, #file_info{mode = Mode}} when Mode band 8#077 =:= 0 -> ok;
        _ -> {error, cache_dir_unsafe}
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
