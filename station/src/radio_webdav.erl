%%%-------------------------------------------------------------------
%% @doc Read-only WebDAV library: recursive PROPFIND, GET into the
%% playback cache, and Range-based zip member listing/extract.
%%
%% Track refs:
%%   dav:relative/path.flac
%%   zip:dav:album.zip!relative/member.flac
%% @end
%%%-------------------------------------------------------------------
-module(radio_webdav).

-behaviour(radio_store_backend).

-include_lib("xmerl/include/xmerl.hrl").
-include_lib("kernel/include/file.hrl").

%% Test / ops helpers.
-ignore_xref([is_uri/1, parse_uri/1, make_uri/1, make_zip_uri/2, list_tracks/0]).

-export([
    id/0,
    enabled/0,
    scan/0,
    owns/1,
    fetch/1,
    release/1,
    display_name/1,
    keep_ref/1,
    is_uri/1,
    parse_uri/1,
    make_uri/1,
    make_zip_uri/2,
    list_tracks/0
]).

-define(MAX_FILE_BYTES, 2147483648).
-define(MAX_XML_BYTES, 8388608).
-define(MAX_CD_BYTES, 16777216).
-define(MAX_WALK, 32).
-define(PROPFIND_TIMEOUT, 30000).
-define(GET_TIMEOUT, 120000).
-define(CONNECT_TIMEOUT, 10000).

-ifdef(TEST).
-define(CAP, file_cap()).
file_cap() ->
    case os:getenv("RADIO_WEBDAV_MAX_FILE_BYTES") of
        S when is_list(S), S =/= "" -> list_to_integer(S);
        _ -> ?MAX_FILE_BYTES
    end.
-else.
-define(CAP, ?MAX_FILE_BYTES).
-endif.

-type track() :: #{
    ref := string(),
    path := string(),
    name := string(),
    size := non_neg_integer(),
    mtime := non_neg_integer(),
    source := string(),
    zip => string()
}.

-spec id() -> atom().
id() ->
    webdav.

-spec enabled() -> boolean().
enabled() ->
    radio_config:webdav_url() =/= undefined.

-spec scan() -> {ok, [radio_store_backend:entry()]} | {error, term()}.
scan() ->
    list_tracks().

-spec owns(file:filename_all()) -> boolean().
owns(Ref) ->
    is_uri(Ref).

-spec fetch(file:filename_all()) -> {ok, file:filename_all()} | {error, term()}.
fetch(Ref) ->
    ensure_local(Ref).

-spec release(file:filename_all()) -> ok.
release(Ref) ->
    cleanup(Ref).

-spec display_name(file:filename_all()) -> string().
display_name(Ref) ->
    case parse_uri(Ref) of
        {ok, zip, _Zip, Member} ->
            filename:rootname(filename:basename(Member));
        {ok, file, Rel} ->
            filename:rootname(filename:basename(Rel));
        error ->
            filename:rootname(filename:basename(to_list(Ref)))
    end.

-spec keep_ref(file:filename_all()) -> boolean().
keep_ref(Ref) ->
    is_uri(Ref).

-spec is_uri(file:filename_all()) -> boolean().
is_uri(Ref) when is_binary(Ref) ->
    is_uri(unicode:characters_to_list(Ref));
is_uri("dav:" ++ Rest) when Rest =/= "" ->
    true;
is_uri("zip:dav:" ++ Rest) when Rest =/= "" ->
    true;
is_uri(_) ->
    false.

-spec parse_uri(file:filename_all()) ->
    {ok, file, string()} | {ok, zip, string(), string()} | error.
parse_uri(Ref) when is_binary(Ref) ->
    parse_uri(unicode:characters_to_list(Ref));
parse_uri("zip:dav:" ++ Rest) ->
    case string:split(Rest, "!", leading) of
        [Zip, Member] when Zip =/= "", Member =/= "" ->
            case radio_store_backend:safe_rel(Zip) andalso
                 radio_store_backend:safe_rel(Member) of
                true -> {ok, zip, Zip, Member};
                false -> error
            end;
        _ ->
            error
    end;
parse_uri("dav:" ++ Rel) when Rel =/= "" ->
    case radio_store_backend:safe_rel(Rel) of
        true -> {ok, file, Rel};
        false -> error
    end;
parse_uri(_) ->
    error.

-spec make_uri(string()) -> string().
make_uri(Rel) ->
    "dav:" ++ to_list(Rel).

-spec make_zip_uri(string(), string()) -> string().
make_zip_uri(ZipRel, Member) ->
    "zip:dav:" ++ to_list(ZipRel) ++ "!" ++ to_list(Member).

%% @doc Recursive listing of audio files and zip members under the
%% configured WebDAV root. Disabled backends return an empty list.
-spec list_tracks() -> {ok, [track()]} | {error, term()}.
list_tracks() ->
    case radio_config:webdav_url() of
        undefined ->
            {ok, []};
        Base ->
            case ensure_http_apps() of
                ok ->
                    case walk(Base, "", 0, []) of
                        {ok, Tracks} ->
                            {ok, lists:sort(fun(A, B) ->
                                maps:get(path, A) =< maps:get(path, B)
                            end, Tracks)};
                        {error, _} = Err ->
                            Err
                    end;
                {error, _} = Err ->
                    Err
            end
    end.

-spec ensure_local(file:filename_all()) -> {ok, file:filename_all()} | {error, term()}.
ensure_local(Ref) ->
    case parse_uri(Ref) of
        {ok, file, Rel} ->
            materialize_file(to_list(Ref), Rel);
        {ok, zip, Zip, Member} ->
            ensure_zip_member(to_list(Ref), Zip, Member);
        error ->
            {error, invalid_dav_uri}
    end.

-spec ensure_zip_member(file:filename_all(), string(), string()) ->
    {ok, file:filename_all()} | {error, term()}.
ensure_zip_member(Uri, ZipRel, Member) ->
    Dest = radio_zip:cache_file(Uri, Member),
    case filelib:is_regular(Dest) of
        true ->
            {ok, Dest};
        false ->
            case filelib:ensure_dir(Dest) of
                ok -> extract_remote_member(ZipRel, Member, Dest);
                {error, Reason} -> {error, Reason}
            end
    end.

-spec cleanup(file:filename_all()) -> ok.
cleanup(Ref) ->
    case parse_uri(Ref) of
        {ok, file, Rel} ->
            _ = file:delete(radio_zip:cache_file(to_list(Ref), Rel)),
            ok;
        {ok, zip, _Zip, Member} ->
            _ = file:delete(radio_zip:cache_file(to_list(Ref), Member)),
            ok;
        error ->
            ok
    end.

%% ------------------------------------------------------------------
%% Listing
%% ------------------------------------------------------------------

walk(_Base, _Rel, Depth, _Acc) when Depth > ?MAX_WALK ->
    {error, too_deep};
walk(Base, Rel, Depth, Acc) ->
    case propfind(collection_url(Base, Rel)) of
        {ok, Entries} ->
            walk_entries(Base, Rel, Depth, Entries, Acc);
        {error, _} = Err ->
            Err
    end.

walk_entries(_Base, _Rel, _Depth, [], Acc) ->
    {ok, Acc};
walk_entries(Base, Rel, Depth, [Entry | Rest], Acc) ->
    case entry_rel(Base, Rel, Entry) of
        skip ->
            walk_entries(Base, Rel, Depth, Rest, Acc);
        {ok, ChildRel, collection} ->
            case walk(Base, ChildRel, Depth + 1, Acc) of
                {ok, Acc1} ->
                    walk_entries(Base, Rel, Depth, Rest, Acc1);
                {error, _} = Err ->
                    Err
            end;
        {ok, ChildRel, file} ->
            Acc1 = collect_file(ChildRel, Entry, Acc),
            walk_entries(Base, Rel, Depth, Rest, Acc1)
    end.

collect_file(Rel, Entry, Acc) ->
    case radio_store_backend:is_junk_rel(Rel) of
        true ->
            Acc;
        false ->
            Ext = string:lowercase(filename:extension(Rel)),
            Size = maps:get(size, Entry, 0),
            Mtime = maps:get(mtime, Entry, 0),
            case Ext of
                ".zip" ->
                    zip_tracks(Rel, Size, Mtime) ++ Acc;
                _ ->
                    case radio_store_backend:is_audio_name(Rel) of
                        true ->
                            [#{
                                ref => make_uri(Rel),
                                path => "webdav/" ++ Rel,
                                name => filename:basename(Rel),
                                size => Size,
                                mtime => Mtime,
                                source => "webdav"
                            } | Acc];
                        false ->
                            Acc
                    end
            end
    end.

zip_name(Name) when is_binary(Name) ->
    case unicode:characters_to_list(Name, utf8) of
        List when is_list(List) -> List;
        _ -> binary_to_list(Name)
    end.

zip_tracks(ZipRel, _ZipSize, Mtime) ->
    case list_remote_zip_members(ZipRel) of
        {ok, Members} ->
            [#{
                ref => make_zip_uri(ZipRel, Member),
                path => "webdav/" ++ ZipRel ++ "/" ++ Member,
                name => filename:basename(Member),
                size => MSize,
                mtime => Mtime,
                source => "webdav-zip",
                zip => "webdav/" ++ ZipRel
            } || {Member, MSize} <- Members];
        {error, Reason} ->
            logger:warning("radio_webdav: zip list ~ts failed: ~p", [ZipRel, Reason]),
            []
    end.

entry_rel(Base, CurrentRel, Entry) ->
    Href = maps:get(href, Entry, ""),
    case href_to_rel(Base, CurrentRel, Href) of
        {ok, Rel} ->
            case Rel =:= CurrentRel orelse Rel =:= "" of
                true ->
                    skip;
                false ->
                    Parent = parent_rel(Rel),
                    case Parent =:= CurrentRel andalso radio_store_backend:safe_rel(Rel) of
                        true ->
                            Kind = case maps:get(collection, Entry, false) of
                                true -> collection;
                                false -> file
                            end,
                            {ok, Rel, Kind};
                        false ->
                            skip
                    end
            end;
        error ->
            skip
    end.

parent_rel(Rel) ->
    case filename:dirname(Rel) of
        "." -> "";
        Dir -> Dir
    end.

href_to_rel(Base, CurrentRel, Href0) ->
    Href = string:trim(Href0),
    try
        Path = href_path(Href, CurrentRel),
        BasePath = base_path(Base),
        RelPath = strip_base(Path, BasePath),
        Decoded = decode_path(RelPath),
        Rel = trim_slashes(Decoded),
        {ok, Rel}
    catch
        _:_ -> error
    end.

href_path(Href, CurrentRel) ->
    case uri_string:parse(Href) of
        #{host := Host, path := Path} when Host =/= undefined, Host =/= "" ->
            check_href_host(Host),
            to_list(Path);
        #{path := Path} when is_list(Path); is_binary(Path) ->
            P = to_list(Path),
            case lists:prefix("/", P) of
                true -> P;
                false -> join_rel(CurrentRel, P)
            end;
        _ ->
            case lists:prefix("/", Href) of
                true -> Href;
                false -> join_rel(CurrentRel, Href)
            end
    end.

check_href_host(Host) ->
    case uri_string:parse(radio_config:webdav_url()) of
        #{host := BaseHost} ->
            case string:lowercase(to_list(Host)) =:= string:lowercase(to_list(BaseHost)) of
                true -> ok;
                false -> throw(foreign_host)
            end;
        _ ->
            throw(foreign_host)
    end.

join_rel("", Rel) ->
    Rel;
join_rel(Current, Rel) ->
    Current ++ "/" ++ Rel.

base_path(Base) ->
    case uri_string:parse(Base) of
        #{path := Path} when is_list(Path); is_binary(Path) ->
            trim_slashes(to_list(Path));
        _ ->
            ""
    end.

strip_base(Path0, "") ->
    trim_slashes(Path0);
strip_base(Path0, BasePath) ->
    Path = trim_slashes(Path0),
    Prefix = BasePath ++ "/",
    case Path =:= BasePath of
        true ->
            "";
        false ->
            case lists:prefix(Prefix, Path) of
                true -> lists:nthtail(length(Prefix), Path);
                false -> throw(outside_root)
            end
    end.

decode_path(Path) ->
    Parts = string:split(Path, "/", all),
    string:join([decode_seg(P) || P <- Parts], "/").

decode_seg("") ->
    "";
decode_seg(Seg) ->
    case uri_string:percent_decode(Seg) of
        Bin when is_binary(Bin) -> unicode:characters_to_list(Bin);
        List when is_list(List) -> List
    end.

%% ------------------------------------------------------------------
%% Download / zip Range
%% ------------------------------------------------------------------

materialize_file(Uri, Rel) ->
    Dest = radio_zip:cache_file(Uri, Rel),
    case filelib:is_regular(Dest) of
        true ->
            {ok, Dest};
        false ->
            case {filelib:ensure_dir(Dest), radio_config:webdav_url()} of
                {ok, Base} when is_list(Base) ->
                    download_file(file_url(Base, Rel), Dest);
                {{error, Reason}, _} ->
                    {error, Reason};
                {_, undefined} ->
                    {error, webdav_disabled}
            end
    end.

download_file(Url, Dest) ->
    %% Prefetch and the decoder can materialize the same URI together.
    Tmp = part_path(Dest),
    case radio_http:download(Url, auth_headers(), Tmp, http_opts(?GET_TIMEOUT, ?CAP)) of
        {ok, _} ->
            finish_download(Tmp, Dest);
        {error, body_too_large} ->
            _ = file:delete(Tmp),
            cached_or(Dest, file_too_large);
        {error, Reason} ->
            _ = file:delete(Tmp),
            cached_or(Dest, Reason)
    end.

finish_download(Tmp, Dest) ->
    Cap = ?CAP,
    case file:read_file_info(Tmp) of
        {ok, #file_info{size = Size}} when Size > Cap ->
            _ = file:delete(Tmp),
            cached_or(Dest, file_too_large);
        {ok, #file_info{size = 0}} ->
            _ = file:delete(Tmp),
            cached_or(Dest, empty_file);
        {ok, _} ->
            case file:rename(Tmp, Dest) of
                ok ->
                    {ok, Dest};
                {error, _} ->
                    case filelib:is_regular(Dest) of
                        true ->
                            _ = file:delete(Tmp),
                            {ok, Dest};
                        false ->
                            case file:copy(Tmp, Dest) of
                                {ok, _} ->
                                    _ = file:delete(Tmp),
                                    {ok, Dest};
                                {error, Reason} ->
                                    _ = file:delete(Tmp),
                                    cached_or(Dest, Reason)
                            end
                    end
            end;
        {error, Reason} ->
            _ = file:delete(Tmp),
            cached_or(Dest, Reason)
    end.

part_path(Dest) ->
    Dest ++ "." ++ integer_to_list(erlang:unique_integer([positive])) ++ ".part".

cached_or(Dest, Reason) ->
    case filelib:is_regular(Dest) of
        true -> {ok, Dest};
        false -> {error, Reason}
    end.

list_remote_zip_members(ZipRel) ->
    case radio_config:webdav_url() of
        undefined ->
            {error, webdav_disabled};
        Base ->
            list_remote_zip_url(file_url(Base, ZipRel))
    end.

list_remote_zip_url(Url) ->
    case tail_and_size(Url) of
        {ok, Tail, Size} ->
            case find_eocd(Tail, Size) of
                {ok, CdOff, CdSize, Count} when CdSize =< ?MAX_CD_BYTES, Count >= 0 ->
                    case get_range(Url, CdOff, CdOff + CdSize - 1, ?MAX_CD_BYTES) of
                        {ok, Cd, _} ->
                            parse_central_dir(Cd, Count);
                        {error, _} = Err ->
                            Err
                    end;
                {ok, _, _, _} ->
                    {error, zip_cd_too_large};
                {error, _} = Err ->
                    Err
            end;
        {error, _} = Err ->
            Err
    end.

extract_remote_member(ZipRel, Member, Dest) ->
    case radio_config:webdav_url() of
        undefined ->
            {error, webdav_disabled};
        Base ->
            extract_remote_member_url(file_url(Base, ZipRel), Member, Dest)
    end.

extract_remote_member_url(Url, Member, Dest) ->
    case find_remote_member(Url, Member) of
        {ok, Offset, Method, CompSize, UncompSize} ->
            case UncompSize > ?CAP orelse CompSize > ?CAP of
                true ->
                    {error, member_too_large};
                false ->
                    extract_remote_data(Url, Offset, Method, CompSize, Dest)
            end;
        {error, _} = Err ->
            Err
    end.

find_remote_member(Url, Member) ->
    case tail_and_size(Url) of
        {ok, Tail, Size} ->
            case find_eocd(Tail, Size) of
                {ok, CdOff, CdSize, Count} when CdSize =< ?MAX_CD_BYTES ->
                    case get_range(Url, CdOff, CdOff + CdSize - 1, ?MAX_CD_BYTES) of
                        {ok, Cd, _} ->
                            lookup_member(Cd, Count, Member);
                        {error, _} = Err ->
                            Err
                    end;
                {ok, _, _, _} ->
                    {error, zip_cd_too_large};
                {error, _} = Err ->
                    Err
            end;
        {error, _} = Err ->
            Err
    end.

extract_remote_data(Url, Offset, Method, CompSize, Dest) ->
    case get_range(Url, Offset, Offset + 29, 30) of
        {ok, Header, _} when byte_size(Header) >= 30 ->
            case Header of
                <<16#04034b50:32/little, _Ver:16, _Flag:16,
                  _Method:16/little, _Time:16, _Date:16, _CRC:32,
                  _CSize:32, _USize:32, NameLen:16/little,
                  ExtraLen:16/little>> ->
                    DataStart = Offset + 30 + NameLen + ExtraLen,
                    case CompSize of
                        0 ->
                            write_member(Dest, Method, <<>>);
                        _ ->
                            case get_range(Url, DataStart, DataStart + CompSize - 1, ?CAP) of
                                {ok, Comp, _} ->
                                    write_member(Dest, Method, Comp);
                                {error, _} = Err ->
                                    Err
                            end
                    end;
                _ ->
                    {error, bad_local_header}
            end;
        {ok, _, _} ->
            {error, bad_local_header};
        {error, _} = Err ->
            Err
    end.

write_member(Dest, stored, Data) ->
    case byte_size(Data) > ?CAP of
        true -> {error, member_too_large};
        false -> write_cache(Dest, Data)
    end;
write_member(Dest, deflated, Comp) ->
    Z = zlib:open(),
    try
        ok = zlib:inflateInit(Z, -15),
        Data = iolist_to_binary(zlib:inflate(Z, Comp)),
        ok = zlib:inflateEnd(Z),
        case byte_size(Data) > ?CAP of
            true -> {error, member_too_large};
            false -> write_cache(Dest, Data)
        end
    catch
        error:_ -> {error, bad_zip}
    after
        _ = zlib:close(Z)
    end;
write_member(_Dest, _, _) ->
    {error, unsupported_compression}.

write_cache(Dest, Data) ->
    Tmp = part_path(Dest),
    case file:write_file(Tmp, Data) of
        ok ->
            finish_download(Tmp, Dest);
        {error, Reason} ->
            cached_or(Dest, Reason)
    end.

tail_and_size(Url) ->
    %% bytes=-N asks for a suffix; Content-Range carries the full size.
    case get_range_suffix(Url, 65557) of
        {ok, Tail, Size} when Size >= 22 ->
            {ok, Tail, Size};
        {ok, _, _} ->
            {error, not_a_zip};
        {error, _} = Err ->
            Err
    end.

find_eocd(Tail, Size) ->
    find_eocd_at(Tail, Size, byte_size(Tail) - 22).

find_eocd_at(_Tail, _Size, Pos) when Pos < 0 ->
    {error, eocd_not_found};
find_eocd_at(Tail, Size, Pos) ->
    case Tail of
        <<_:Pos/binary, 16#06054b50:32/little, _Disk:16, _CdDisk:16,
          _DiskEntries:16, Count:16/little, CdSize:32/little,
          CdOff:32/little, CommentLen:16/little, _/binary>>
          when Pos + 22 + CommentLen =:= byte_size(Tail) ->
            case CdOff =:= 16#ffffffff orelse CdSize =:= 16#ffffffff
                orelse Count =:= 16#ffff of
                true ->
                    {error, zip64_unsupported};
                false ->
                    case CdOff + CdSize =< Size of
                        true -> {ok, CdOff, CdSize, Count};
                        false -> {error, bad_zip}
                    end
            end;
        _ ->
            find_eocd_at(Tail, Size, Pos - 1)
    end.

parse_central_dir(Cd, Count) ->
    parse_cd_entries(Cd, Count, []).

parse_cd_entries(_Cd, 0, Acc) ->
    {ok, lists:sort(Acc)};
parse_cd_entries(Cd, Left, Acc) ->
    case read_cd_entry(Cd) of
        {ok, Name, Uncomp, Rest} ->
            Acc1 = case is_audio_member(Name) of
                true -> [{Name, Uncomp} | Acc];
                false -> Acc
            end,
            parse_cd_entries(Rest, Left - 1, Acc1);
        {error, _} = Err ->
            Err
    end.

lookup_member(Cd, Count, Member) ->
    lookup_member(Cd, Count, Member, error).

lookup_member(_Cd, 0, _Member, Acc) ->
    case Acc of
        error -> {error, member_not_found};
        Found -> Found
    end;
lookup_member(Cd, Left, Member, Acc) ->
    case read_cd_entry_full(Cd) of
        {ok, Name, Method, CompSize, Uncomp, Offset, Rest} ->
            Acc1 = case Name =:= Member of
                true -> {ok, Offset, method_atom(Method), CompSize, Uncomp};
                false -> Acc
            end,
            lookup_member(Rest, Left - 1, Member, Acc1);
        {error, _} = Err ->
            Err
    end.

read_cd_entry(Cd) ->
    case read_cd_entry_full(Cd) of
        {ok, Name, _Method, _Comp, Uncomp, _Off, Rest} ->
            {ok, Name, Uncomp, Rest};
        {error, _} = Err ->
            Err
    end.

read_cd_entry_full(<<16#02014b50:32/little, _Made:16, _Need:16, _Flag:16,
                     Method:16/little, _Time:16, _Date:16, _CRC:32,
                     CompSize:32/little, Uncomp:32/little, NameLen:16/little,
                     ExtraLen:16/little, CommentLen:16/little, _Disk:16,
                     _Int:16, _Ext:32, Offset:32/little, Rest/binary>>) ->
    Need = NameLen + ExtraLen + CommentLen,
    case Rest of
        <<Name:NameLen/binary, _Extra:ExtraLen/binary, _Comment:CommentLen/binary,
          Tail/binary>> when byte_size(Rest) >= Need ->
            case CompSize =:= 16#ffffffff orelse Uncomp =:= 16#ffffffff
                orelse Offset =:= 16#ffffffff of
                true ->
                    {error, zip64_unsupported};
                false ->
                    {ok, zip_name(Name), Method, CompSize, Uncomp, Offset, Tail}
            end;
        _ ->
            {error, bad_zip}
    end;
read_cd_entry_full(_) ->
    {error, bad_zip}.

method_atom(0) -> stored;
method_atom(8) -> deflated;
method_atom(_) -> unsupported.

%% ------------------------------------------------------------------
%% HTTP
%% ------------------------------------------------------------------

propfind(Url) ->
    Body = "<?xml version=\"1.0\" encoding=\"utf-8\"?>"
        "<d:propfind xmlns:d=\"DAV:\"><d:prop>"
        "<d:resourcetype/><d:getcontentlength/><d:getlastmodified/>"
        "</d:prop></d:propfind>",
    Headers = [{"Depth", "1"}, {"Content-Type", "application/xml"} | auth_headers()],
    case radio_http:request("PROPFIND", Url, Headers, Body,
                            http_opts(?PROPFIND_TIMEOUT, ?MAX_XML_BYTES)) of
        {ok, 207, _, Xml} ->
            parse_multistatus(Xml);
        {ok, Code, _, _} ->
            {error, {http_status, Code}};
        {error, body_too_large} ->
            {error, xml_too_large};
        {error, Reason} ->
            {error, Reason}
    end.

get_range(Url, Start, End, Cap) when End >= Start, Start >= 0 ->
    Len = End - Start + 1,
    case Len > Cap of
        true ->
            {error, file_too_large};
        false ->
            Range = "bytes=" ++ integer_to_list(Start) ++ "-" ++ integer_to_list(End),
            Headers = [{"Range", Range} | auth_headers()],
            case radio_http:request("GET", Url, Headers, <<>>, http_opts(?GET_TIMEOUT, Cap)) of
                {ok, 206, RespHeaders, Body} when byte_size(Body) =< Cap ->
                    {ok, Body, total_from_headers(RespHeaders, undefined)};
                {ok, 200, _, Body} when byte_size(Body) =< Len ->
                    %% Server ignored Range but the object is tiny.
                    {ok, Body, byte_size(Body)};
                {ok, Code, _, _} ->
                    {error, {http_status, Code}};
                {error, body_too_large} ->
                    {error, file_too_large};
                {error, Reason} ->
                    {error, Reason}
            end
    end;
get_range(_, _, _, _) ->
    {error, bad_range}.

get_range_suffix(Url, N) ->
    Range = "bytes=-" ++ integer_to_list(N),
    Headers = [{"Range", Range} | auth_headers()],
    case radio_http:request("GET", Url, Headers, <<>>, http_opts(?GET_TIMEOUT, N)) of
        {ok, 206, RespHeaders, Body} ->
            case total_from_headers(RespHeaders, undefined) of
                Size when is_integer(Size) -> {ok, Body, Size};
                _ -> {error, missing_content_range}
            end;
        {ok, 200, _, Body} when byte_size(Body) =< N ->
            {ok, Body, byte_size(Body)};
        {ok, Code, _, _} ->
            {error, {http_status, Code}};
        {error, Reason} ->
            {error, Reason}
    end.

total_from_headers(Headers, Default) ->
    case header_value("content-range", Headers) of
        undefined ->
            Default;
        Value ->
            case string:split(Value, "/", trailing) of
                [_, Total] ->
                    case string:to_integer(string:trim(Total)) of
                        {N, ""} -> N;
                        _ -> Default
                    end;
                _ ->
                    Default
            end
    end.

header_value(Name, Headers) ->
    Lower = string:lowercase(Name),
    Found = [V || {K, V} <- Headers, string:lowercase(to_list(K)) =:= Lower],
    case Found of
        [V | _] -> to_list(V);
        [] -> undefined
    end.

http_opts(Timeout, MaxBody) ->
    #{
        timeout => Timeout,
        connect_timeout => ?CONNECT_TIMEOUT,
        max_body => MaxBody
    }.

auth_headers() ->
    case {radio_config:webdav_user(), radio_config:webdav_password()} of
        {User, Pass} when is_list(User), User =/= "" ->
            Token = binary_to_list(base64:encode(User ++ ":" ++ Pass)),
            [{"Authorization", "Basic " ++ Token}];
        _ ->
            []
    end.

ensure_http_apps() ->
    case {application:ensure_all_started(inets), application:ensure_all_started(ssl)} of
        {{ok, _}, {ok, _}} -> ok;
        {{error, Reason}, _} -> {error, Reason};
        {_, {error, Reason}} -> {error, Reason}
    end.

collection_url(Base, "") ->
    Base ++ "/";
collection_url(Base, Rel) ->
    Base ++ "/" ++ encode_path(Rel) ++ "/".

file_url(Base, Rel) ->
    Base ++ "/" ++ encode_path(Rel).

encode_path(Rel) ->
    string:join([encode_seg(S) || S <- string:split(Rel, "/", all), S =/= ""], "/").

encode_seg(Seg) ->
    uri_string:quote(Seg).

%% ------------------------------------------------------------------
%% XML
%% ------------------------------------------------------------------

parse_multistatus(Xml) when is_binary(Xml) ->
    parse_multistatus(binary_to_list(Xml));
parse_multistatus(Xml) when is_list(Xml) ->
    try
        {Doc, _} = xmerl_scan:string(Xml, [{quiet, true}]),
        {ok, collect_responses(Doc, [])}
    catch
        _:_ -> {error, bad_xml}
    end.

collect_responses(#xmlElement{content = Content} = Elem, Acc) ->
    Acc1 = case is_xml_name(Elem, "response") of
        true ->
            case parse_response(Elem) of
                {ok, Entry} -> [Entry | Acc];
                skip -> Acc
            end;
        false ->
            Acc
    end,
    lists:foldl(fun collect_responses/2, Acc1, Content);
collect_responses(_, Acc) ->
    Acc.

parse_response(Elem) ->
    Href = first_text(Elem, "href"),
    case Href of
        "" ->
            skip;
        _ ->
            Prop = response_prop(Elem),
            Collection = has_collection(Prop),
            Size = parse_int(first_text(Prop, "getcontentlength"), 0),
            Mtime = parse_http_date(first_text(Prop, "getlastmodified")),
            {ok, #{href => Href, collection => Collection, size => Size, mtime => Mtime}}
    end.

response_prop(Elem) ->
    case ok_propstat(Elem) of
        undefined ->
            case first_elem(Elem, "prop") of
                undefined -> Elem;
                Prop -> Prop
            end;
        Prop ->
            Prop
    end.

ok_propstat(#xmlElement{content = Content} = Elem) ->
    case is_xml_name(Elem, "propstat") of
        true ->
            Status = first_text(Elem, "status"),
            case string:find(Status, "200") of
                nomatch -> undefined;
                _ -> first_elem(Elem, "prop")
            end;
        false ->
            ok_propstat_list(Content)
    end;
ok_propstat(_) ->
    undefined.

ok_propstat_list([]) ->
    undefined;
ok_propstat_list([Child | Rest]) ->
    case ok_propstat(Child) of
        undefined -> ok_propstat_list(Rest);
        Prop -> Prop
    end.

has_collection(Elem) ->
    case first_elem(Elem, "resourcetype") of
        undefined -> false;
        RT -> first_elem(RT, "collection") =/= undefined
    end.

first_elem(#xmlElement{content = Content} = Elem, Name) ->
    case is_xml_name(Elem, Name) of
        true ->
            Elem;
        false ->
            first_elem_list(Content, Name)
    end;
first_elem(_, _) ->
    undefined.

first_elem_list([], _Name) ->
    undefined;
first_elem_list([Child | Rest], Name) ->
    case first_elem(Child, Name) of
        undefined -> first_elem_list(Rest, Name);
        Found -> Found
    end.

first_text(Elem, Name) ->
    case first_elem(Elem, Name) of
        undefined -> "";
        Found -> string:trim(xml_text(Found))
    end.

xml_text(#xmlElement{content = Content}) ->
    lists:flatten([xml_text(C) || C <- Content]);
xml_text(#xmlText{value = Value}) ->
    Value;
xml_text(_) ->
    "".

is_xml_name(#xmlElement{name = Name}, Want) ->
    Local = case string:split(atom_to_list(Name), ":", trailing) of
        [_, L] -> L;
        [L] -> L
    end,
    string:lowercase(Local) =:= Want;
is_xml_name(_, _) ->
    false.

parse_int("", Default) ->
    Default;
parse_int(S, Default) ->
    case string:to_integer(S) of
        {N, ""} when N >= 0 -> N;
        _ -> Default
    end.

parse_http_date("") ->
    0;
parse_http_date(S) ->
    try
        case httpd_util:convert_request_date(S) of
            {{Y, Mo, D}, {H, Mi, Sec}} ->
                calendar:datetime_to_gregorian_seconds({{Y, Mo, D}, {H, Mi, Sec}})
                    - 62167219200;
            _ ->
                0
        end
    catch
        _:_ -> 0
    end.

%% ------------------------------------------------------------------

is_audio_member(Name) ->
    radio_store_backend:safe_rel(Name) andalso
        not radio_store_backend:is_junk_rel(Name) andalso
        radio_store_backend:is_audio_name(Name).

trim_slashes(S) ->
    string:trim(S, both, "/").

to_list(Bin) when is_binary(Bin) ->
    unicode:characters_to_list(Bin);
to_list(Atom) when is_atom(Atom) ->
    atom_to_list(Atom);
to_list(List) when is_list(List) ->
    List.
