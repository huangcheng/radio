%%%-------------------------------------------------------------------
%% @doc Polls a music directory and keeps a sorted track list.
%% Loose audio files and audio members inside .zip albums are included.
%% @end
%%%-------------------------------------------------------------------
-module(radio_library).

-include_lib("kernel/include/file.hrl").

-behaviour(gen_server).

%% Supervisor and shell entry points.
-ignore_xref([start_link/0, tracks/0, size/0]).

-export([start_link/0, tracks/0, size/0, publish/0]).
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-define(SERVER, ?MODULE).
-define(EXTENSIONS, [
    ".mp3", ".flac", ".wav", ".m4a", ".aac", ".ogg", ".opus",
    ".wma", ".aiff", ".aif", ".alac", ".mp4"
]).

-record(state, {
    dir :: file:filename_all(),
    tracks = [] :: [file:filename_all()],
    pl_stamp :: undefined | {term(), non_neg_integer()},
    timer :: reference() | undefined
}).

start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

-spec tracks() -> [file:filename_all()].
tracks() ->
    gen_server:call(?SERVER, tracks).

-spec size() -> non_neg_integer().
size() ->
    gen_server:call(?SERVER, size).

%% Queue a fresh snapshot behind any scan already in progress. No delayed
%% copy can overwrite a more recent scan when the playlist starts or restarts.
publish() ->
    gen_server:cast(?SERVER, publish).

init([]) ->
    Dir = radio_config:music_dir(),
    self() ! scan,
    {ok, #state{dir = Dir}}.

handle_call(tracks, _From, State) ->
    {reply, State#state.tracks, State};
handle_call(size, _From, State) ->
    {reply, length(State#state.tracks), State}.

handle_cast(publish, State) ->
    radio_playlist:library_updated(State#state.tracks),
    {noreply, State};
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(scan, State) ->
    Tracks = scan_dir(State#state.dir),
    Stamp = playlist_stamp(State#state.dir),
    Changed = State#state.timer =:= undefined
        orelse Tracks =/= State#state.tracks
        orelse Stamp =/= State#state.pl_stamp,
    case Changed of
        true ->
            logger:info("library: ~B track(s) in ~ts", [length(Tracks), State#state.dir]),
            radio_playlist:library_updated(Tracks);
        false ->
            ok
    end,
    cancel_timer(State#state.timer),
    Timer = erlang:send_after(radio_config:scan_interval_ms(), self(), scan),
    {noreply, State#state{tracks = Tracks, pl_stamp = Stamp, timer = Timer}};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, State) ->
    cancel_timer(State#state.timer),
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

cancel_timer(undefined) ->
    ok;
cancel_timer(Ref) ->
    erlang:cancel_timer(Ref),
    ok.

scan_dir(Dir) ->
    case filelib:is_dir(Dir) of
        true ->
            lists:sort(filelib:fold_files(Dir, ".*", true, fun collect/2, []));
        false ->
            []
    end.

%% .playlists.json edits (reorder, delete, rename) must re-resolve the
%% active playlist even when the track catalog is unchanged.
playlist_stamp(Dir) ->
    Path = filename:join(Dir, ".playlists.json"),
    case file:read_file_info(Path) of
        {ok, #file_info{mtime = Mtime, size = Size}} ->
            {Mtime, Size};
        {error, _} ->
            undefined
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
                    case lists:member(Ext, ?EXTENSIONS) of
                        true -> [filename:absname(Path) | Acc];
                        false -> Acc
                    end
            end
    end.

is_cache_path(Path) ->
    Abs = filename:absname(Path),
    string:find(Abs, "/.cache/") =/= nomatch orelse
        filename:basename(filename:dirname(Abs)) =:= ".cache".
