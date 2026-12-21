%%%-------------------------------------------------------------------
%% @doc Playlist queue: play head-to-tail; newly scanned files append.
%% Active named playlist (from `.playlists.json`) filters/orders the catalog.
%% @end
%%%-------------------------------------------------------------------
-module(radio_playlist).

-behaviour(gen_server).

%% Supervisor and shell entry points.
-ignore_xref([start_link/0, skip/0, queue/0, activate/1, active/0, tracks/0]).

-export([
    start_link/0,
    library_updated/1,
    skip/0,
    now_playing/0,
    queue/0,
    tracks/0,
    activate/1,
    active/0
]).
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-define(SERVER, ?MODULE).

-record(state, {
    %% Upcoming tracks (head plays next)
    queue = [] :: [file:filename_all()],
    %% Full library scan from radio_library
    catalog = [] :: [file:filename_all()],
    %% Resolved active playlist tracks (rotation source)
    library = [] :: [file:filename_all()],
    active = "all" :: string(),
    current :: undefined | file:filename_all(),
    current_title :: undefined | string(),
    decoder :: pid() | undefined,
    failures = 0 :: non_neg_integer(),
    retry :: reference() | undefined
}).

start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

-spec library_updated([file:filename_all()]) -> ok.
library_updated(Tracks) ->
    gen_server:cast(?SERVER, {library_updated, Tracks}).

-spec skip() -> ok.
skip() ->
    gen_server:cast(?SERVER, skip).

-spec now_playing() -> {ok, file:filename_all(), string()} | idle.
now_playing() ->
    gen_server:call(?SERVER, now_playing).

-spec queue() -> [file:filename_all()].
queue() ->
    gen_server:call(?SERVER, queue).

%% @doc Resolved tracks for the active playlist (rotation source).
-spec tracks() -> [file:filename_all()].
tracks() ->
    gen_server:call(?SERVER, tracks).

-spec active() -> string().
active() ->
    gen_server:call(?SERVER, active).

%% @doc Switch active playlist immediately (skips current track).
-spec activate(string() | binary()) -> ok | {error, unknown_playlist}.
activate(Slug) ->
    gen_server:call(?SERVER, {activate, Slug}).

init([]) ->
    process_flag(trap_exit, true),
    {Active, _} = radio_playlists:load(),
    radio_library:publish(),
    {ok, #state{active = Active}}.

handle_call(now_playing, _From, #state{current = undefined} = State) ->
    {reply, idle, State};
handle_call(now_playing, _From, State) ->
    {reply, {ok, State#state.current, State#state.current_title}, State};
handle_call(queue, _From, State) ->
    {reply, State#state.queue, State};
handle_call(tracks, _From, State) ->
    {reply, State#state.library, State};
handle_call(active, _From, State) ->
    {reply, State#state.active, State};
handle_call({activate, Slug0}, _From, State) ->
    Slug = to_list(Slug0),
    %% Re-read the catalog: a scan may have landed since the last cast,
    %% and resolving against a stale catalog drops brand-new tracks.
    Catalog = radio_library:tracks(),
    case radio_playlists:resolve(Slug, Catalog) of
        {error, unknown_playlist} = Err ->
            {reply, Err, State};
        {ok, Slug, Library} ->
            %% Durable active flag is owned by the dashboard.
            _ = radio_playlists:set_active(Slug),
            %% Clean zip cache refs of the queue we are dropping.
            lists:foreach(fun radio_store:cleanup/1, State#state.queue),
            Next = cancel_retry(State#state{
                catalog = Catalog,
                active = Slug,
                library = Library,
                queue = Library,
                failures = 0
            }),
            case Next#state.decoder of
                Pid when is_pid(Pid) ->
                    exit(Pid, shutdown),
                    {reply, ok, Next};
                undefined ->
                    {reply, ok, maybe_start(Next)}
            end
    end.

handle_cast({library_updated, Catalog}, #state{catalog = Catalog, library = Library} = State) ->
    %% Catalog unchanged; still re-resolve in case .playlists.json changed.
    case resolve_active(State#state.active, Catalog) of
        {ok, Active, Library} ->
            {noreply, State#state{active = Active}};
        {ok, Active, NewLibrary} ->
            Updated = apply_library(cancel_retry(State#state{
                catalog = Catalog,
                active = Active
            }), NewLibrary),
            {noreply, maybe_start(Updated#state{failures = 0})};
        {error, _} ->
            {ok, Active, NewLibrary} = resolve_active("all", Catalog),
            Updated = apply_library(cancel_retry(State#state{
                catalog = Catalog,
                active = Active
            }), NewLibrary),
            {noreply, maybe_start(Updated#state{failures = 0})}
    end;
handle_cast({library_updated, Catalog}, State) ->
    {Active, Library} = case resolve_active(State#state.active, Catalog) of
        {ok, A, L} -> {A, L};
        {error, _} ->
            {ok, A, L} = resolve_active("all", Catalog),
            {A, L}
    end,
    Updated = apply_library(cancel_retry(State#state{
        catalog = Catalog,
        active = Active
    }), Library),
    {noreply, maybe_start(Updated#state{failures = 0})};
handle_cast(skip, #state{decoder = undefined} = State) ->
    {noreply, maybe_start(cancel_retry(State))};
handle_cast(skip, #state{decoder = Decoder} = State) ->
    %% The linked decoder's EXIT is the single source of track completion.
    exit(Decoder, shutdown),
    {noreply, State};
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({'EXIT', Pid, Reason}, #state{decoder = Pid, current = Path} = State) ->
    %% Cleanup here, not in the decoder: an externally killed decoder
    %% (kill/skip/activate) never runs its own after-block.
    radio_store:cleanup(Path),
    Idle = State#state{current = undefined, current_title = undefined, decoder = undefined},
    case Reason of
        normal -> {noreply, maybe_start(Idle#state{failures = 0})};
        shutdown -> {noreply, maybe_start(Idle#state{failures = 0})};
        _ ->
            logger:warning("playlist: cannot play ~ts: ~p", [Path, Reason]),
            {noreply, retry(Idle)}
    end;
handle_info({timeout, Ref, retry}, #state{retry = Ref} = State) ->
    {noreply, maybe_start(State#state{retry = undefined})};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, #state{decoder = Pid}) when is_pid(Pid) ->
    exit(Pid, shutdown),
    ok;
terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% ------------------------------------------------------------------

resolve_active(Slug, Catalog) ->
    radio_playlists:resolve(Slug, Catalog).

%% Library diff: drop missing from queue, append brand-new paths at end.
apply_library(State, Library) ->
    Old = maps:from_keys(State#state.library, true),
    New = maps:from_keys(Library, true),
    Current = State#state.current,
    Kept = [P || P <- State#state.queue, maps:is_key(P, New)],
    Added = [P || P <- Library, P =/= Current, not maps:is_key(P, Old)],
    %% Dropped zip members: remove prefetched cache files nobody will play.
    lists:foreach(fun(P) ->
        case maps:is_key(P, New) of
            false -> radio_store:cleanup(P);
            true -> ok
        end
    end, State#state.queue),
    State#state{queue = Kept ++ Added, library = Library}.

maybe_start(#state{decoder = Pid} = State) when is_pid(Pid) ->
    State;
maybe_start(#state{library = []} = State) ->
    radio_hub:set_title(radio_config:station_name()),
    State;
maybe_start(#state{queue = [], library = Library} = State) ->
    maybe_start(State#state{queue = Library});
maybe_start(#state{queue = [Path | Rest]} = State) ->
    Title = radio_meta:display_title(Path),
    Decoder = radio_decoder:start_link(Path, Title),
    case Rest of
        [Next | _] -> radio_store:prefetch(Next);
        [] -> ok
    end,
    logger:info("playlist: playing ~ts (queue_len=~B active=~ts)",
                [Title, length(Rest), State#state.active]),
    State#state{queue = Rest, current = Path, current_title = Title, decoder = Decoder}.

retry(#state{library = []} = State) ->
    maybe_start(State);
retry(#state{failures = N, library = Library} = State) ->
    %% Move past a single broken track promptly. Back off after a whole
    %% unsuccessful pass, while remaining responsive to rescans and skip.
    Delay = case N + 1 >= length(Library) of
        true ->
            radio_hub:set_title(radio_config:station_name()),
            5000;
        false -> 100
    end,
    Ref = erlang:start_timer(Delay, self(), retry),
    State#state{failures = N + 1, retry = Ref}.

cancel_retry(#state{retry = undefined} = State) ->
    State;
cancel_retry(#state{retry = Ref} = State) ->
    erlang:cancel_timer(Ref),
    State#state{retry = undefined}.

to_list(Bin) when is_binary(Bin) ->
    unicode:characters_to_list(Bin);
to_list(List) when is_list(List) ->
    List.
