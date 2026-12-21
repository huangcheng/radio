%%%-------------------------------------------------------------------
%% @doc Local music_dir backend: loose audio files and zip album members.
%% @end
%%%-------------------------------------------------------------------
-module(radio_store_local).

-behaviour(radio_store_backend).

-include_lib("kernel/include/file.hrl").
-include_lib("stdlib/include/zip.hrl").

-export([
    id/0,
    enabled/0,
    scan/0,
    owns/1,
    fetch/1,
    release/1,
    display_name/1,
    keep_ref/1
]).

-spec id() -> atom().
id() ->
    local.

-spec enabled() -> boolean().
enabled() ->
    true.

-spec scan() -> {ok, [radio_store_backend:entry()]} | {error, term()}.
scan() ->
    Dir = radio_config:music_dir(),
    Refs = scan_dir(Dir),
    {ok, [entry(Dir, Ref) || Ref <- Refs]}.

-spec owns(file:filename_all()) -> boolean().
owns(Ref) ->
    not radio_store:remote_owns(Ref).

-spec fetch(file:filename_all()) -> {ok, file:filename_all()} | {error, term()}.
fetch(Ref) ->
    radio_zip:ensure_local(Ref).

-spec release(file:filename_all()) -> ok.
release(Ref) ->
    radio_zip:cleanup(Ref).

-spec display_name(file:filename_all()) -> string().
display_name(Ref) ->
    radio_zip:display_name(Ref).

-spec keep_ref(file:filename_all()) -> boolean().
keep_ref(_Ref) ->
    false.

scan_dir(Dir) ->
    case filelib:is_dir(Dir) of
        true ->
            lists:sort(filelib:fold_files(Dir, ".*", true, fun collect/2, []));
        false ->
            []
    end.

collect(Path, Acc) ->
    case is_cache_path(Path) of
        true ->
            Acc;
        false ->
            Ext = string:lowercase(filename:extension(Path)),
            case Ext of
                ".zip" ->
                    Abs = filename:absname(Path),
                    Members = radio_zip:list_audio_members(Abs),
                    [radio_zip:make_uri(Abs, Member) || Member <- Members] ++ Acc;
                _ ->
                    case radio_store_backend:is_audio_name(Path) of
                        true -> [filename:absname(Path) | Acc];
                        false -> Acc
                    end
            end
    end.

is_cache_path(Path) ->
    Abs = filename:absname(Path),
    string:find(Abs, "/.cache/") =/= nomatch orelse
        filename:basename(filename:dirname(Abs)) =:= ".cache".

entry(Dir, Ref) ->
    case radio_zip:parse_uri(Ref) of
        {ok, Zip, Member} ->
            ZipRel = rel_to(Dir, Zip),
            {Size, Mtime} = zip_member_stat(Zip, Member),
            #{
                ref => Ref,
                path => ZipRel ++ "/" ++ Member,
                name => filename:basename(Member),
                size => Size,
                mtime => Mtime,
                source => "zip",
                zip => ZipRel
            };
        error ->
            Rel = rel_to(Dir, Ref),
            {Size, Mtime} = file_stat(Ref),
            #{
                ref => Ref,
                path => Rel,
                name => filename:basename(Ref),
                size => Size,
                mtime => Mtime,
                source => "file"
            }
    end.

rel_to(Dir, Path) ->
    AbsDir = filename:absname(Dir),
    Abs = filename:absname(Path),
    Prefix = AbsDir ++ "/",
    case lists:prefix(Prefix, Abs) of
        true -> lists:nthtail(length(Prefix), Abs);
        false -> filename:basename(Abs)
    end.

file_stat(Path) ->
    case file:read_file_info(Path) of
        {ok, #file_info{size = Size, mtime = Mtime}} ->
            {Size, radio_store_backend:posix_mtime(Mtime)};
        {error, _} ->
            {0, 0}
    end.

zip_member_stat(Zip, Member) ->
    Mtime = case file:read_file_info(Zip) of
        {ok, #file_info{mtime = M}} -> radio_store_backend:posix_mtime(M);
        {error, _} -> 0
    end,
    Size = case zip:list_dir(Zip) of
        {ok, Entries} ->
            case [I || #zip_file{name = N, info = I} <- Entries, N =:= Member] of
                [#file_info{size = S}] -> S;
                _ -> 0
            end;
        {error, _} ->
            0
    end,
    {Size, Mtime}.
