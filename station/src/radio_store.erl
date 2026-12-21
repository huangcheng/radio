%%%-------------------------------------------------------------------
%% @doc Storage subsystem. Dispatches list/fetch/release across
%% registered backends (local music_dir, WebDAV, later S3).
%% @end
%%%-------------------------------------------------------------------
-module(radio_store).

-export([
    remote_owns/1,
    keep_ref/1,
    scan/1,
    is_remote/1,
    ensure_local/1,
    cleanup/1,
    prefetch/1,
    display_name/1,
    basename/1
]).

%% @doc Backend modules in scan order. Local is last so remote refs win
%% `owns/1` checks; catalogs are merged and sorted afterwards.
-spec backends() -> [module()].
backends() ->
    [radio_webdav, radio_store_local].

-spec remote_owns(file:filename_all()) -> boolean().
remote_owns(Ref) ->
    lists:any(fun(Mod) ->
        Mod:id() =/= local andalso Mod:owns(Ref)
    end, backends()).

-spec keep_ref(file:filename_all()) -> boolean().
keep_ref(Ref0) ->
    Ref = to_list(Ref0),
    case backend_for(Ref) of
        {ok, Mod} -> Mod:keep_ref(Ref);
        error -> false
    end.

%% @doc Scan every enabled backend. `Prev` keeps the last good remote
%% snapshot when a backend scan fails.
-spec scan(map()) -> {[string()], [map()], map()}.
scan(Prev) when is_map(Prev) ->
    {Entries, NextPrev} = lists:foldl(fun scan_backend/2, {[], Prev}, backends()),
    Sorted = lists:sort(fun(A, B) -> maps:get(ref, A) =< maps:get(ref, B) end, Entries),
    Tracks = [maps:get(ref, E) || E <- Sorted],
    Catalog = lists:sort(fun(A, B) ->
        maps:get(<<"path">>, A) =< maps:get(<<"path">>, B)
    end, [radio_store_backend:json_entry(E) || E <- Sorted]),
    {Tracks, Catalog, NextPrev}.

-spec is_remote(file:filename_all()) -> boolean().
is_remote(Ref) ->
    radio_zip:is_uri(Ref) orelse remote_owns(Ref).

-spec ensure_local(file:filename_all()) -> {ok, file:filename_all()} | {error, term()}.
ensure_local(Ref0) ->
    Ref = to_list(Ref0),
    case backend_for(Ref) of
        {ok, Mod} -> Mod:fetch(Ref);
        error -> {error, unknown_store_ref}
    end.

-spec cleanup(file:filename_all()) -> ok.
cleanup(Ref0) ->
    Ref = to_list(Ref0),
    case backend_for(Ref) of
        {ok, Mod} -> Mod:release(Ref);
        error -> ok
    end.

-spec prefetch(file:filename_all()) -> ok.
prefetch(Ref) ->
    case is_remote(Ref) of
        false ->
            ok;
        true ->
            spawn(fun() ->
                case ensure_local(Ref) of
                    {ok, _} -> ok;
                    {error, Reason} ->
                        logger:warning("radio_store: prefetch failed: ~p", [Reason])
                end
            end),
            ok
    end.

-spec display_name(file:filename_all()) -> string().
display_name(Ref0) ->
    Ref = to_list(Ref0),
    case backend_for(Ref) of
        {ok, Mod} -> Mod:display_name(Ref);
        error -> filename:rootname(filename:basename(Ref))
    end.

-spec basename(file:filename_all()) -> string().
basename(Ref0) ->
    Ref = to_list(Ref0),
    Name = case string:split(Ref, "!", trailing) of
        [_, Member] -> Member;
        _ -> strip_scheme(Ref)
    end,
    filename:basename(Name).

strip_scheme(Ref) ->
    case string:split(Ref, ":", leading) of
        [Scheme, Rest] when Rest =/= "" ->
            case lists:all(fun(C) ->
                (C >= $a andalso C =< $z) orelse (C >= $0 andalso C =< $9)
            end, Scheme) of
                true -> Rest;
                false -> Ref
            end;
        _ ->
            Ref
    end.

%% ------------------------------------------------------------------

scan_backend(Mod, {Acc, Prev}) ->
    case Mod:enabled() of
        false ->
            {Acc, maps:remove(Mod:id(), Prev)};
        true ->
            case Mod:scan() of
                {ok, Entries} ->
                    Next = case Mod:id() of
                        local -> Prev;
                        Id -> Prev#{Id => Entries}
                    end,
                    {Acc ++ Entries, Next};
                {error, Reason} ->
                    logger:warning("radio_store: ~p scan failed: ~p", [Mod:id(), Reason]),
                    Kept = maps:get(Mod:id(), Prev, []),
                    {Acc ++ Kept, Prev}
            end
    end.

backend_for(Ref) ->
    backend_for(Ref, backends()).

backend_for(_Ref, []) ->
    error;
backend_for(Ref, [Mod | Rest]) ->
    case Mod:owns(Ref) of
        true -> {ok, Mod};
        false -> backend_for(Ref, Rest)
    end.

to_list(Bin) when is_binary(Bin) ->
    unicode:characters_to_list(Bin);
to_list(List) when is_list(List) ->
    List.
