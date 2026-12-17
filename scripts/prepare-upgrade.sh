#!/usr/bin/env bash
# Only adjacent, state-compatible patches. See deploy/UPGRADES.md.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# != 1 || ! $1 =~ ^([0-9]+\.[0-9]+)\.([1-9][0-9]{0,8})$ ]]; then
    echo "Usage: $0 <next-patch-version> (e.g. 0.1.1)" >&2
    exit 1
fi
to=$1
from="${BASH_REMATCH[1]}.$((BASH_REMATCH[2] - 1))"
out="$PWD/_build/releases"
base="$out/radio-$from.tar.gz"
if [[ ! -f "$base" ]]; then
    echo "Missing the exact preceding release archive: $base" >&2
    exit 1
fi

stage=$(mktemp -d "$out/.patch.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/base" "$stage/config"
tar -xzf "$base" -C "$stage/base" "releases/$from" "lib/radio-$from"
for file in vm.args sys.config; do
    cmp "config/$file" "$stage/base/releases/$from/$file" || {
        echo "Configuration changed; use a fresh install." >&2
        exit 1
    }
    cp "config/$file" "$stage/config/"
done

# Version only a private copy; neither source nor an installation is a build tree.
cp -RL src rebar.lock "$stage/"
[[ ! -d include ]] || cp -R include "$stage/"
sed "s/{vsn, \"[0-9.]*\"}/{vsn, \"$to\"}/" src/radio.app.src > "$stage/src/radio.app.src"
sed "s/{release, {radio, \"[0-9.]*\"}/{release, {radio, \"$to\"}/" rebar.config > "$stage/rebar.config"
cd "$stage"
rebar3 as prod release
cd _build/prod/rel/radio

# Compare executable code, not build timestamps. Never force out a busy module.
archive="radio-$to.tar.gz"
erl -noshell -eval '
    [Base, From, To, Archive] = init:get_plain_arguments(),
    Read = fun(Root, V) ->
        Rel = filename:join([Root, "releases", V, "radio"]),
        Bin = filename:join([Root, "lib", "radio-" ++ V, "ebin"]),
        {ok, [{release, {"radio", V}, Erts, Apps}]} = file:consult(Rel ++ ".rel"),
        {ok, [{application, radio, Props}]} = file:consult(Bin ++ "/radio.app"),
        V = proplists:get_value(vsn, Props),
        {Rel, Bin, {Erts, proplists:delete(radio, Apps)}, proplists:delete(vsn, Props)}
    end,
    {OldRel, OldBin, OldOTP, OldApp} = Read(Base, From),
    {Rel, Bin, OTP, App} = Read(".", To),
    Require = fun
        (true, _) -> ok;
        (false, Why) ->
            io:format(standard_error, "~s; use a fresh install.~n", [Why]),
            halt(1)
    end,
    Require(OldOTP =:= OTP andalso OldApp =:= App, "OTP or application layout changed"),
    Digest = fun(Dir, M) ->
        {ok, {M, Hash}} = beam_lib:md5(filename:join(Dir, atom_to_list(M) ++ ".beam")),
        Hash
    end,
    Changed = [M || M <- proplists:get_value(modules, App), Digest(OldBin, M) =/= Digest(Bin, M)],
    io:format("Changed modules: ~p~n", [Changed]),
    Require(not lists:member(radio_app, Changed) andalso not lists:member(radio_sup, Changed),
            "Startup or supervision changed"),
    Steps = [{load_module, M, soft_purge, soft_purge, []} || M <- Changed],
    Appup = {To, [{From, Steps}], [{From, Steps}]},
    ok = file:write_file(Bin ++ "/radio.appup", io_lib:format("~p.~n", [Appup])),
    Path = [OldBin | filelib:wildcard("lib/*/ebin")],
    ok = systools:make_relup(Rel, [OldRel], [OldRel],
                            [{path, Path}, {outdir, filename:dirname(Rel)}, warnings_as_errors]),
    %% Only versioned files. relx promotes the launcher after installation.
    Files = ["bin/radio-" ++ To, "releases/" ++ To, "lib/radio-" ++ To],
    ok = erl_tar:create(Archive, Files, [compressed]),
    halt().' -extra "$stage/base" "$from" "$to" "$stage/$archive"

# Keep the exact archive required by the next patch, even with concurrent builds.
if ! ln "$stage/$archive" "$out/"; then
    echo "Cannot publish $archive. Existing versions are never replaced; see deploy/UPGRADES.md." >&2
    exit 1
fi
echo "Patch $from -> $to: $out/$archive"
