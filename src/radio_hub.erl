%%%-------------------------------------------------------------------
%% @doc Per-format fan-out. Shared PCM is already paced by the decoder.
%% @end
%%%-------------------------------------------------------------------
-module(radio_hub).

-behaviour(gen_server).

%% Supervisor and shell entry points.
-ignore_xref([start_link/1, listener_count/1, set_title/2]).

-export([start_link/1, subscribe/1, unsubscribe/1, listener_count/1,
         push_audio/2, set_title/1, set_title/2, title/1]).
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

%% A slow client must reconnect at the live edge instead of queuing old songs.
-define(MAX_QUEUED_MESSAGES, 256).

-record(state, {
    title = "Radio" :: string(),
    subscribers = #{} :: #{pid() => reference()}
}).

-spec start_link(radio_config:format()) -> {ok, pid()} | {error, term()}.
start_link(Format) ->
    gen_server:start_link({local, radio_config:hub_name(Format)}, ?MODULE, [Format], []).

-spec subscribe(radio_config:format()) -> {ok, string()}.
subscribe(Format) ->
    gen_server:call(radio_config:hub_name(Format), {subscribe, self()}).

-spec unsubscribe(radio_config:format()) -> ok.
unsubscribe(Format) ->
    gen_server:cast(radio_config:hub_name(Format), {unsubscribe, self()}).

-spec listener_count(radio_config:format()) -> non_neg_integer().
listener_count(Format) ->
    gen_server:call(radio_config:hub_name(Format), listener_count).

-spec push_audio(radio_config:format(), binary()) -> ok.
push_audio(Format, Data) when is_binary(Data) ->
    gen_server:cast(radio_config:hub_name(Format), {audio, Data}).

-spec set_title(string()) -> ok.
set_title(Title) ->
    lists:foreach(fun(F) -> set_title(F, Title) end, radio_config:formats()).

-spec set_title(radio_config:format(), string()) -> ok.
set_title(Format, Title) ->
    gen_server:cast(radio_config:hub_name(Format), {set_title, Title}).

-spec title(radio_config:format()) -> string().
title(Format) ->
    gen_server:call(radio_config:hub_name(Format), title).

init([_Format]) ->
    Title = try radio_playlist:now_playing() of
        {ok, _, Current} -> Current;
        idle -> radio_config:station_name()
    catch
        exit:_ -> radio_config:station_name()
    end,
    {ok, #state{title = Title}}.

handle_call({subscribe, Pid}, _From, #state{subscribers = Subs} = State) ->
    Updated = case maps:is_key(Pid, Subs) of
        true -> Subs;
        false -> Subs#{Pid => monitor(process, Pid)}
    end,
    {reply, {ok, State#state.title}, State#state{subscribers = Updated}};
handle_call(listener_count, _From, State) ->
    {reply, map_size(State#state.subscribers), State};
handle_call(title, _From, State) ->
    {reply, State#state.title, State}.

handle_cast({unsubscribe, Pid}, #state{subscribers = Subs} = State) ->
    case maps:take(Pid, Subs) of
        {Ref, Rest} ->
            demonitor(Ref, [flush]),
            {noreply, State#state{subscribers = Rest}};
        error ->
            {noreply, State}
    end;
handle_cast({set_title, Title}, #state{title = Title} = State) ->
    {noreply, State};
handle_cast({set_title, Title}, State) ->
    {noreply, broadcast({radio_title, Title}, State#state{title = Title})};
handle_cast({audio, Data}, State) ->
    {noreply, broadcast({radio_audio, Data}, State)};
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({'DOWN', Ref, process, Pid, _}, #state{subscribers = Subs} = State)
  when map_get(Pid, Subs) =:= Ref ->
    {noreply, State#state{subscribers = maps:remove(Pid, Subs)}};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

broadcast(Msg, #state{subscribers = Subs} = State) ->
    Keep = fun(Pid, Ref) ->
        case process_info(Pid, message_queue_len) of
            {message_queue_len, N} when N < ?MAX_QUEUED_MESSAGES ->
                Pid ! Msg,
                true;
            _ ->
                demonitor(Ref, [flush]),
                Pid ! {radio_closed, slow_listener},
                false
        end
    end,
    State#state{subscribers = maps:filter(Keep, Subs)}.
