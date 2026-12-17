#!/usr/bin/env bash
# Apply a prepared patch to an explicitly selected local installation.
set -euo pipefail

die() { echo "$*" >&2; exit 1; }
if [[ $# != 1 || ! $1 =~ ^([0-9]+\.[0-9]+)\.([1-9][0-9]{0,8})$ ]]; then
    die "Usage: RELEASE_ROOT=/path/to/installation $0 <next-patch-version>"
fi
to=$1
from="${BASH_REMATCH[1]}.$((BASH_REMATCH[2] - 1))"
project=$(cd "$(dirname "$0")/.." && pwd -P)
out="$project/_build/releases"
archive="$out/radio-$to.tar.gz"
[[ -n ${RELEASE_ROOT:-} ]] || die "Set RELEASE_ROOT to the running installation."
root=$(cd "$RELEASE_ROOT" && pwd -P)
[[ "$root/" != "$project/_build/"* ]] || die "Do not run an installation inside _build."
bin="$root/bin/radio"
[[ -x "$bin" ]] || die "No release launcher at $bin"
[[ -f "$archive" ]] || die "Run scripts/prepare-upgrade.sh $to first."
tar -tzf "$archive" "releases/$to/relup" "bin/radio-$to" >/dev/null

# A different installation can share the same node name and cookie.
[[ $("$bin" rpc code root_dir) == "\"$root\"" ]] || die "No running node rooted at $root."
permanent() {
    [[ $("$bin" eval "application:get_key(radio, vsn) =:= {ok, \"$1\"} andalso
        lists:keymember(\"$1\", 2, release_handler:which_releases(permanent)).") == true ]]
}
permanent "$from" || die "Expected running permanent release $from."

# A reused version number is not evidence that the binaries match the base.
stage=$(mktemp -d "${TMPDIR:-/tmp}/radio-check.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
files=("lib/radio-$from" "releases/$from/start.boot" "releases/$from/vm.args" "releases/$from/sys.config")
tar -xzf "$out/radio-$from.tar.gz" -C "$stage" "${files[@]}"
for file in "${files[@]}"; do
    diff -qr "$stage/$file" "$root/$file" || die "Installed $from differs from the patch base."
done

dest="$root/releases/radio-$to.tar.gz"
if [[ -e "$dest" ]]; then
    cmp "$archive" "$dest" || die "A different package for $to is already staged."
else
    [[ ! -e "$root/releases/$to" ]] || die "Version $to already exists in the installation."
    cp "$archive" "$dest"
fi

"$bin" upgrade "$to"
cmp "$bin" "$root/bin/radio-$to"
permanent "$to" || die "Could not verify permanent release $to."
