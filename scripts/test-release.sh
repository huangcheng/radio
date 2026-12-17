#!/usr/bin/env bash
# Offline smoke test: independent build, HOME, music, loopback epmd and installation.
set -euo pipefail
cd -P "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/radio-test.XXXXXXXX")
node= epmd=
stop() {
    [[ -n "$1" ]] || return 0
    kill "$1" 2>/dev/null || true
    wait "$1" 2>/dev/null || true
}
trap 'stop "$node"; stop "$epmd"; rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM

mkdir -p "$tmp"/{home,music,install,project/config}
cp -RL src scripts rebar.config rebar.lock "$tmp/project/"
[[ ! -d include ]] || cp -R include "$tmp/project/"
sed "s/^-sname .*/-sname radio_test_$$@localhost/" config/vm.args > "$tmp/project/config/vm.args"
cd "$tmp/project"
run=(env -i PATH="$PATH" HOME="$tmp/home" TMPDIR="$tmp" REBAR_OFFLINE=1
     RADIO_MUSIC_DIR="$tmp/music" RELEASE_ROOT="$tmp/install" RELX_RPC_TIMEOUT=2
     ERL_EPMD_ADDRESS=127.0.0.1 ERL_AFLAGS="-start_epmd false -kernel inet_dist_use_interface {127,0,0,1}")
ports=$("${run[@]}" erl -noshell -eval '
    Port = fun() ->
        {ok, S} = gen_tcp:listen(0, [{ip, {127,0,0,1}}]),
        {ok, P} = inet:port(S), P
    end,
    io:format("~B ~B", [Port(), Port()]), halt().')
read -r epmd_port port <<< "$ports"
run+=(ERL_EPMD_PORT="$epmd_port")
echo "[{radio,[{listen_host,\"127.0.0.1\"},{listen_port,$port},{formats,[mp3]}]}]." > config/sys.config

# Exercise an actual code change, including a module not hardcoded in the tooling.
probe() {
    printf '%s\n' '-module(radio_probe).' '-export([revision/0]).' "revision() -> $1." > src/radio_probe.erl
}
probe baseline
"${run[@]}" ./scripts/build-release.sh
tar -xzf _build/releases/radio-0.1.0.tar.gz -C "$tmp/install"
probe patched
before=$(cksum rebar.config src/radio.app*)
"${run[@]}" ./scripts/prepare-upgrade.sh 0.1.1
[[ $(cksum rebar.config src/radio.app*) == "$before" ]]

probe collision
archives=$(cksum _build/releases/*.tar.gz)
if "${run[@]}" ./scripts/build-release.sh >/dev/null 2>&1 ||
   "${run[@]}" ./scripts/prepare-upgrade.sh 0.1.1 >/dev/null 2>&1; then
    echo "Publishing an existing version should fail." >&2
    exit 1
fi
[[ $(cksum _build/releases/*.tar.gz) == "$archives" ]]

"${run[@]}" epmd -address 127.0.0.1 -port "$epmd_port" &
epmd=$!
bin="$tmp/install/bin/radio"
query() { "${run[@]}" "$bin" eval "$1"; }
start() {
    "${run[@]}" "$bin" foreground > "$tmp/foreground.log" 2>&1 &
    node=$!
    for _ in {1..25}; do
        kill -0 "$node" "$epmd" 2>/dev/null || break
        if [[ -f "$tmp/home/.erlang.cookie" && $(query 'is_pid(whereis(radio_listener)).' 2>/dev/null) == true ]]; then
            return
        fi
        sleep 0.2
    done
    cat "$tmp/foreground.log" >&2
    exit 1
}

start
[[ $(query 'radio_probe:revision().') == baseline ]]
listener=$(query 'whereis(radio_listener).')
"${run[@]}" ./scripts/upgrade.sh 0.1.1
[[ $(query 'whereis(radio_listener).') == "$listener" ]]
[[ $(query 'radio_probe:revision().') == patched ]]
stop "$node"
start
[[ $(query 'radio_probe:revision().') == patched ]]
echo "Release test passed: 0.1.0 -> 0.1.1 (live and after restart)"
