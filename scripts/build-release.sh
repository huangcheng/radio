#!/usr/bin/env bash
# Publish a clean install archive. Never assemble into a running release.
set -euo pipefail
cd "$(dirname "$0")/.."

out="$PWD/_build/releases"
mkdir -p "$out"
stage=$(mktemp -d "$out/.build.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT

rebar3 as prod tar -o "$stage"
vsn=$(awk '{print $2}' "$stage/radio/releases/start_erl.data")
if [[ ! -f "$stage/radio/lib/radio-$vsn/ebin/radio.app" ]]; then
    echo "The radio app and release versions must match." >&2
    exit 1
fi
archive="radio-$vsn.tar.gz"
# A same-filesystem link publishes atomically and fails if the name is taken.
if ! ln "$stage/radio/$archive" "$out/"; then
    echo "Cannot publish $archive. Existing versions are never replaced; see deploy/UPGRADES.md." >&2
    exit 1
fi
echo "Fresh install: $out/$archive (see deploy/UPGRADES.md)"
