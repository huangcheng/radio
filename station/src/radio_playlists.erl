%%%-------------------------------------------------------------------
%% @doc Named playlist definitions in `{music_dir}/.playlists.json`.
%% The `all` playlist always means the full library scan (tracks = null).
%% @end
%%%-------------------------------------------------------------------
-module(radio_playlists).

%% file_path/0 and active/0 are for tests / ops shell.
-ignore_xref([file_path/0, active/0]).

-export([
    file_path/0,
    load/0,
    active/0,
    list/0,
    resolve/2,
    set_active/1,
    ensure_file/0
]).

-define(FILENAME, ".playlists.json").

-type slug() :: string().
-type track_ref() :: file:filename_all().

-spec file_path() -> file:filename_all().
file_path() ->
    filename:join(radio_config:music_dir(), ?FILENAME).

%% @doc Best-effort create. Station music_dir is often mounted read-only;
%% the dashboard owns durable writes.
-spec ensure_file() -> ok.
ensure_file() ->
    Path = file_path(),
    case filelib:is_regular(Path) of
        true ->
            ok;
        false ->
            case filelib:ensure_dir(Path) of
                ok ->
                    case write(default_doc()) of
                        ok -> ok;
                        {error, Reason} ->
                            logger:warning("radio_playlists: cannot create ~ts: ~p",
                                           [Path, Reason]),
                            ok
                    end;
                {error, Reason} ->
                    logger:warning("radio_playlists: cannot create ~ts: ~p",
                                   [Path, Reason]),
                    ok
            end
    end.

-spec load() -> {slug(), map()}.
load() ->
    case file:read_file(file_path()) of
        {ok, Bin} ->
            try json:decode(Bin) of
                Map when is_map(Map) ->
                    normalize_doc(Map);
                _ ->
                    default_doc()
            catch
                error:_ -> default_doc();
                throw:_ -> default_doc()
            end;
        {error, _} ->
            default_doc()
    end.

-spec active() -> slug().
active() ->
    {Active, _} = load(),
    Active.

-spec list() -> [#{binary() => term()}].
list() ->
    {Active, Playlists} = load(),
    maps:fold(fun(Slug, Def, Acc) ->
        Name = maps:get(<<"name">>, Def, unicode:characters_to_binary(Slug)),
        Tracks = maps:get(<<"tracks">>, Def, null),
        Count = case Tracks of
            null -> null;
            List when is_list(List) -> length(List);
            _ -> 0
        end,
        [#{
            <<"slug">> => unicode:characters_to_binary(Slug),
            <<"name">> => Name,
            <<"tracks">> => Tracks,
            <<"track_count">> => Count,
            <<"active">> => Slug =:= Active
         } | Acc]
    end, [], Playlists).

%% @doc Resolve a slug to an ordered track list present in Catalog.
%% Refs are root-relative (plain or zip:<zip-rel>!<member>); legacy
%% absolute refs are accepted unchanged.
-spec resolve(slug() | binary(), [track_ref()]) ->
    {ok, slug(), [track_ref()]} | {error, unknown_playlist}.
resolve(Slug0, Catalog) ->
    Slug = to_list(Slug0),
    {_, Playlists} = load(),
    case maps:get(Slug, Playlists, undefined) of
        undefined ->
            {error, unknown_playlist};
        Def ->
            case maps:get(<<"tracks">>, Def, null) of
                null ->
                    {ok, Slug, Catalog};
                Tracks when is_list(Tracks) ->
                    CatalogSet = maps:from_keys([to_list(T) || T <- Catalog], true),
                    Resolved = lists:filtermap(fun(T) ->
                        Ref = absolutize_ref(to_list(T)),
                        case maps:is_key(Ref, CatalogSet) of
                            true -> {true, Ref};
                            false -> false
                        end
                    end, Tracks),
                    {ok, Slug, Resolved};
                _ ->
                    {ok, Slug, []}
            end
    end.

%% Join root-relative refs onto music_dir; keep absolute and remote refs.
%% A relative zip ref is "<zip-rel>/<member>": split at the .zip part.
absolutize_ref(Ref) ->
    case radio_store:keep_ref(Ref) of
        true -> Ref;
        false -> absolutize_local(Ref)
    end.

absolutize_local("zip:" ++ Rest) ->
    case string:split(Rest, "!", leading) of
        [Zip, Member] when Zip =/= "", Member =/= "" ->
            radio_zip:make_uri(absolutize_path(Zip), Member);
        _ ->
            "zip:" ++ Rest
    end;
absolutize_local("/" ++ _ = Abs) ->
    Abs;
absolutize_local(Rel) ->
    case split_zip_rel(Rel) of
        {ZipRel, Member} ->
            radio_zip:make_uri(absolutize_path(ZipRel), Member);
        error ->
            absolutize_path(Rel)
    end.

split_zip_rel(Rel) ->
    Parts = string:split(Rel, "/", all),
    split_zip_parts(Parts, []).

split_zip_parts([Part | Rest], Acc) ->
    case string:lowercase(filename:extension(Part)) of
        ".zip" when Rest =/= [] ->
            ZipRel = filename:join(lists:reverse([Part | Acc])),
            {ZipRel, filename:join(Rest)};
        _ ->
            split_zip_parts(Rest, [Part | Acc])
    end;
split_zip_parts([], _Acc) ->
    error.

absolutize_path("/" ++ _ = Abs) ->
    Abs;
absolutize_path(Rel) ->
    filename:join(radio_config:music_dir(), Rel).

%% @doc Record the active slug in memory only. The dashboard owns the
%% durable `.playlists.json`; a station write-back of a stale snapshot
%% would resurrect deleted playlists and clobber concurrent edits.
-spec set_active(slug() | binary()) -> ok | {error, unknown_playlist}.
set_active(Slug0) ->
    Slug = to_list(Slug0),
    {_, Playlists} = load(),
    case maps:is_key(Slug, Playlists) of
        false -> {error, unknown_playlist};
        true -> ok
    end.

%% ------------------------------------------------------------------

default_doc() ->
    {"all", #{
        "all" => #{
            <<"name">> => <<"All tracks">>,
            <<"tracks">> => null
        }
    }}.

normalize_doc(Map) ->
    Active0 = maps:get(<<"active">>, Map, <<"all">>),
    Active = to_list(Active0),
    Raw = maps:get(<<"playlists">>, Map, #{}),
    Playlists0 = case is_map(Raw) of
        true ->
            maps:fold(fun(K, V, Acc) ->
                Acc#{to_list(K) => normalize_def(V)}
            end, #{}, Raw);
        false ->
            #{}
    end,
    Playlists = case maps:is_key("all", Playlists0) of
        true -> Playlists0;
        false ->
            Playlists0#{"all" => #{
                <<"name">> => <<"All tracks">>,
                <<"tracks">> => null
            }}
    end,
    Active1 = case maps:is_key(Active, Playlists) of
        true -> Active;
        false -> "all"
    end,
    {Active1, Playlists}.

normalize_def(Def) when is_map(Def) ->
    Name = maps:get(<<"name">>, Def, <<"Playlist">>),
    Tracks = case maps:get(<<"tracks">>, Def, null) of
        null -> null;
        List when is_list(List) ->
            [unicode:characters_to_binary(to_list(T)) || T <- List];
        _ -> null
    end,
    #{<<"name">> => Name, <<"tracks">> => Tracks};
normalize_def(_) ->
    #{<<"name">> => <<"Playlist">>, <<"tracks">> => null}.

write({Active, Playlists}) ->
    Body = json:encode(#{
        <<"active">> => unicode:characters_to_binary(Active),
        <<"playlists">> => maps:fold(fun(Slug, Def, Acc) ->
            Acc#{unicode:characters_to_binary(Slug) => Def}
        end, #{}, Playlists)
    }),
    Path = file_path(),
    case filelib:ensure_dir(Path) of
        ok ->
            Tmp = Path ++ ".tmp",
            case file:write_file(Tmp, Body) of
                ok ->
                    case file:rename(Tmp, Path) of
                        ok -> ok;
                        {error, _} = Err ->
                            _ = file:delete(Tmp),
                            Err
                    end;
                {error, _} = Err ->
                    Err
            end;
        {error, _} = Err ->
            Err
    end.

to_list(Bin) when is_binary(Bin) ->
    unicode:characters_to_list(Bin);
to_list(List) when is_list(List) ->
    List.
