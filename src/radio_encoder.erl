%%%-------------------------------------------------------------------
%% @doc A continuous encoder per compressed format, shared across tracks.
%% @end
%%%-------------------------------------------------------------------
-module(radio_encoder).

-behaviour(gen_server).

%% Invoked by the supervisor child spec.
-ignore_xref([start_link/1]).

-export([start_link/1, push/2]).
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-record(state, {
    format :: radio_config:format(),
    port :: port() | undefined,
    retry :: reference() | undefined
}).

-spec start_link(radio_config:format()) -> {ok, pid()} | {error, term()}.
start_link(Format) ->
    gen_server:start_link({local, radio_config:encoder_name(Format)}, ?MODULE, [Format], []).

-spec push(radio_config:format(), binary()) -> ok.
push(wav, PCM) ->
    %% The decoder already supplies whole stereo PCM samples.
    radio_hub:push_audio(wav, PCM);
push(Format, PCM) ->
    gen_server:cast(radio_config:encoder_name(Format), {pcm, PCM}).

init([Format]) ->
    process_flag(trap_exit, true),
    {ok, #state{format = Format}}.

handle_call(_Request, _From, State) ->
    {reply, {error, unsupported}, State}.

handle_cast({pcm, _}, #state{retry = Ref} = State) when is_reference(Ref) ->
    %% A failed format must not hold up the station or build a backlog.
    {noreply, State};
handle_cast({pcm, PCM}, #state{port = undefined, format = Format} = State) ->
    case radio_audio:open_encoder(Format) of
        {ok, Port} -> handle_cast({pcm, PCM}, State#state{port = Port});
        {error, Reason} -> retry(Reason, State)
    end;
handle_cast({pcm, PCM}, #state{port = Port} = State) ->
    try port_command(Port, PCM, [nosuspend]) of
        true -> {noreply, State};
        false -> retry(encoder_stalled, State)
    catch
        error:badarg -> retry(port_closed, State)
    end;
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({Port, {data, Data}}, #state{port = Port, format = Format} = State) ->
    radio_hub:push_audio(Format, Data),
    {noreply, State};
handle_info({Port, {exit_status, Status}}, #state{port = Port} = State) ->
    retry({ffmpeg_exit, Status}, State);
handle_info({'EXIT', Port, Reason}, #state{port = Port} = State) ->
    retry(Reason, State);
handle_info({timeout, Ref, retry}, #state{retry = Ref} = State) ->
    {noreply, State#state{retry = undefined}};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, State) ->
    radio_audio:close(State#state.port).

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

retry(Reason, #state{format = Format, port = Port} = State) ->
    logger:warning("encoder(~p): ~p; retrying in 2s", [Format, Reason]),
    radio_audio:close(Port),
    Ref = erlang:start_timer(2000, self(), retry),
    {noreply, State#state{port = undefined, retry = Ref}}.
