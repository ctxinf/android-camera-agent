# camera-agent — Camera Agent CLI

Command line client for Android Camera Agent devices. Pure Zig
(std only), zero external dependencies. Ships in the same release
and version as the Android app.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/ctxinf/android-camera-agent/main/install-cli.sh | sh
```

Detects your platform, downloads the latest release, verifies its
SHA-256, and installs to `~/.local/bin` (re-running skips the
download when nothing changed). `CAMERA_AGENT_VERSION=v3.0.13`
pins a version, `INSTALL_DIR=/usr/local/bin` changes the
directory, `CAMERA_AGENT_FORCE=1` reinstalls anyway.

Or install straight from the phone — open
`http://PHONE_IP:8080/cli` in a browser, or:

```sh
curl -fsSL http://100.101.102.158:8080/cli/install-cli.sh | CAMERA_AGENT_CLI_BASE=http://100.101.102.158:8080/cli sh
```

Manual downloads are on the
[Releases page](https://github.com/ctxinf/android-camera-agent/releases).
Build from source with Zig 0.15.2: `cd cli && zig build -Doptimize=ReleaseSafe`.

## Use

```sh
camera-agent guide   # copy this to your agent
```

Login, commands, capture defaults and profiles are all in the
guide.
