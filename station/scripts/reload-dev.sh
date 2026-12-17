#!/usr/bin/env bash
# DEV ONLY: rebar3 shell --sname radio_dev@localhost (same checkout and HOME).
set -euo pipefail
cd -P "$(dirname "$0")/.."
rebar3 compile

erl -sname "radio_reload_$$@localhost" -start_epmd false -dist_listen false -noshell -eval '
    [Name, Ebin] = init:get_plain_arguments(),
    Node = list_to_atom(Name),
    Call = fun(M, F, A) -> erpc:call(Node, M, F, A, 5000) end,
    try
        Ebin = Call(code, lib_dir, [radio, ebin]),
        {ok, [{application, radio, Props}]} = file:consult(Ebin ++ "/radio.app"),
        Modules = proplists:get_value(modules, Props),
        {ok, Modules} = Call(application, get_key, [radio, modules]),
        Status = Call(code, module_status, [Modules]),
        [] = [M || {M, removed} <- Status],
        Changed = [M || {M, modified} <- Status],
        case [M || M <- Changed, not Call(code, soft_purge, [M])] of
            [] -> ok;
            Busy -> error({old_code_in_use, Busy})
        end,
        ok = Call(code, atomic_load, [Changed]),
        io:format("Reloaded: ~p~n", [Changed]),
        halt()
    catch _:Reason ->
        io:format(standard_error, "Reload of ~s failed: ~p~n", [Name, Reason]),
        halt(1)
    end.' -extra "${RADIO_NODE:-radio_dev@localhost}" "$PWD/_build/default/lib/radio/ebin"
