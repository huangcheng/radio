%%%-------------------------------------------------------------------
%% @doc Playlist queue: play head-to-tail; newly scanned files append.
%% @end
%%%-------------------------------------------------------------------
-module(radio_playlist).

-behaviour(gen_server).

%% Supervisor and shell entry points.
-ignore_xref([start_link/0, skip/0, queue/0]).

-export([start_link/0, library_updated/1, skip/0, now_playing/0, queue/0]).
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
    %% Last known library snapshot (for append / drop diffs)
    library = [] :: [file:filename_all()],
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

init([]) ->
    process_flag(trap_exit, true),
    radio_library:publish(),
    {ok, #state{}}.

handle_call(now_playing, _From, #state{current = undefined} = State) ->
    {reply, idle, State};
handle_call(now_playing, _From, State) ->
    {reply, {ok, State#state.current, State#state.current_title}, State};
handle_call(queue, _From, State) ->
    {reply, State#state.queue, State}.

handle_cast({library_updated, Library}, #state{library = Library} = State) ->
    {noreply, State};
handle_cast({library_updated, Library}, State) ->
    Updated = apply_library(cancel_retry(State), Library),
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
%% Library diff: drop missing from queue, append brand-new paths at end.
%% ------------------------------------------------------------------

apply_library(State, Library) ->
    Old = maps:from_keys(State#state.library, true),
    New = maps:from_keys(Library, true),
    Current = State#state.current,
    Kept = [P || P <- State#state.queue, maps:is_key(P, New)],
    Added = [P || P <- Library, P =/= Current, not maps:is_key(P, Old)],
    State#state{queue = Kept ++ Added, library = Library}.

maybe_start(#state{decoder = Pid} = State) when is_pid(Pid) ->
    State;
maybe_start(#state{library = []} = State) ->
    radio_hub:set_title(radio_config:station_name()),
    State;
maybe_start(#state{queue = [], library = Library} = State) ->
    maybe_start(State#state{queue = Library});
maybe_start(#state{queue = [Path | Rest]} = State) ->
    Title = filename:rootname(filename:basename(Path)),
    Decoder = radio_decoder:start_link(Path, Title),
    logger:info("playlist: playing ~ts (queue_len=~B)", [Title, length(Rest)]),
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
