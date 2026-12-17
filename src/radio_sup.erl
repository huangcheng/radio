%%%-------------------------------------------------------------------
%% @doc radio top-level supervisor (per-format hub + encoder children).
%% @end
%%%-------------------------------------------------------------------
-module(radio_sup).

-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

-define(SERVER, ?MODULE).

start_link() ->
    supervisor:start_link({local, ?SERVER}, ?MODULE, []).

init([]) ->
    SupFlags = #{
        %% A restarted format should not reset the playlist or other clients.
        strategy => one_for_one,
        intensity => 5,
        period => 10
    },
    Formats = radio_config:formats(),
    Hubs = [worker(radio_hub, [F]) || F <- Formats],
    %% WAV uses the decoder's PCM directly.
    Encoders = [worker(radio_encoder, [F]) || F <- Formats, F =/= wav],
    Children = [worker(radio_library, [])] ++ Hubs ++ Encoders ++
               [worker(radio_playlist, []), worker(radio_listener, [])],
    {ok, {SupFlags, Children}}.

worker(Mod, Args) ->
    Id = case Args of [] -> Mod; [Format] -> {Mod, Format} end,
    #{id => Id, start => {Mod, start_link, Args}}.
