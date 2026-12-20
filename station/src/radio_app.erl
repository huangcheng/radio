%%%-------------------------------------------------------------------
%% @doc radio application entry.
%% @end
%%%-------------------------------------------------------------------
-module(radio_app).

-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    case radio_config:validate() of
        ok ->
            case os:find_executable("ffmpeg") of
                false -> {error, ffmpeg_not_found};
                _ -> start_station(radio_config:music_dir())
            end;
        {error, Reason} ->
            {error, Reason}
    end.

stop(_State) ->
    ok.

start_station(Dir) ->
    case filelib:ensure_path(Dir) of
        ok ->
            ok = radio_zip:purge_cache(),
            ok = radio_playlists:ensure_file(),
            case radio_sup:start_link() of
                {ok, _} = Started ->
                    logger:info("radio music_dir=~ts stream=~ts", [Dir, radio_config:stream_url()]),
                    Started;
                Error -> Error
            end;
        {error, Reason} ->
            {error, {music_dir_unavailable, Dir, Reason}}
    end.
