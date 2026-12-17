# Local releases

**Install a fresh 0.1.0.** Earlier builds with that version have incompatible
process state and supervision. Stop the old station before starting the new one.
Use a new directory outside `_build`; never extract over an installation.

```bash
# From station/
./scripts/build-release.sh
export RELEASE_ROOT="$HOME/radio-local"
mkdir "$RELEASE_ROOT" && tar -xzf _build/releases/radio-0.1.0.tar.gz -C "$RELEASE_ROOT"
export RADIO_MUSIC_DIR=/absolute/path/to/music
export ERL_EPMD_ADDRESS=127.0.0.1
"$RELEASE_ROOT/bin/radio" foreground
```

The node is now `radio@localhost` (formerly `radio@<short-hostname>`) with
loopback distribution. Use the same account and private, writable `HOME` for
all commands. On first foreground boot OTP normally creates `$HOME/.erlang.cookie`
(owner only); relx may warn before it exists. The radio listener still uses
`config/sys.config` (default port 8000).

## Compatible patches only
Keep the exact `_build/releases/radio-<version>.tar.gz` for each installed
version. After editing code, **do not rebuild the baseline**. In another shell:

```bash
export RELEASE_ROOT="$HOME/radio-local"
./scripts/prepare-upgrade.sh 0.1.1
./scripts/upgrade.sh 0.1.1
"$RELEASE_ROOT/bin/radio" versions
```

Preparation compares the preceding archive, stages a versioned copy and
generates a patch with `radio.appup` and `relup`. Patches are **not standalone**.
Install them in order (`0.1.0` → `0.1.1` → `0.1.2`). The installer checks the
running root and base, then asks relx to unpack, check, install and make permanent.

Both build commands refuse to overwrite an archive. To rebuild an **unused**
version, move its archive outside `_build/releases` and rerun the command.
Keep staged or installed archives intact; use a new version for later changes.
To start a new baseline, move `_build/releases` outside `_build`
before rebuilding, then install into a new empty directory.

Only changed modules are soft-loaded. There is no `code_change/3` or state
migration. Review state, message and API compatibility yourself. Use a fresh
install for configuration, OTP, module set, startup or topology changes.
Connections and decoders can run old loops until they finish; a busy older
version can block another load. Let it drain and retry the same package or
schedule a restart. Never force-purge live code.

`./scripts/test-release.sh` tests a live patch and restart with temporary
builds, installation, HOME, music directory and loopback ports.

For development only, start `rebar3 shell --sname radio_dev@localhost` and run
`./scripts/reload-dev.sh` from the same checkout and account in another terminal.
Restart the shell for state changes or added/removed modules.
