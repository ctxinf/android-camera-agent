# camera-agent — Camera Agent CLI

A small cross-platform command line client for Android Camera Agent
devices. It talks to a device over its HTTP API: check status, grab
snapshots, switch lenses, and wake the camera — from a terminal or
a script.

Pure Zig (std only), zero external dependencies.

## Install

The CLI ships in the same release and version as the Android app.
One line (Linux, macOS, Windows/MSYS2; detects your platform,
downloads the latest release, verifies its SHA-256, and installs
to `~/.local/bin`):

```sh
curl -fsSL https://raw.githubusercontent.com/ctxinf/android-camera-agent/main/install-cli.sh | sh
```

Options via environment: `CAMERA_AGENT_VERSION=v1.1.1` pins a
version, `INSTALL_DIR=/usr/local/bin` changes the install directory.
Manual downloads are on the
[Releases page](https://github.com/ctxinf/android-camera-agent/releases)
(CLI assets named `camera-agent-<os>-<arch>`, in the same `v*`
release as the APKs; `camera-agent version` prints the shared
app+CLI version).

## Build

Requires Zig 0.15.2. The CLI version comes from the repository-root
`version.properties` (shared with the app); building `cli/` standalone
falls back to the version in `build.zig.zon` with a warning.

```sh
cd cli
zig build -Doptimize=ReleaseSafe
# binary: zig-out/bin/camera-agent
```

Cross-compile for another platform:

```sh
zig build -Dtarget=aarch64-linux -Doptimize=ReleaseSafe
zig build -Dtarget=x86_64-windows -Doptimize=ReleaseSafe
zig build -Dtarget=aarch64-macos -Doptimize=ReleaseSafe
zig build -Dtarget=x86_64-macos -Doptimize=ReleaseSafe
```

## Quick start

```sh
camera-agent guide                          # built-in quick-start guide
camera-agent auth discover                  # find devices on the LAN
camera-agent auth login --host 192.168.1.42 # verify + save config
camera-agent status
camera-agent snapshot
camera-agent config set --facing front
```

## Commands

| Command | What it does |
| --- | --- |
| `camera-agent guide` | Print the quick-start guide |
| `camera-agent auth discover [--subnet <cidr>] [--port <n>]` | Scan the LAN (default: this host's /24, port 8080) via `GET /health` and list devices found |
| `camera-agent auth login [--host <ip[:port]>] [--user <name>] [--pass <pw>] [--port <n>] [--prefix <path>]` | Verify against `/api/status`, then save the config. Password is prompted without echo when `--pass` is omitted |
| `camera-agent auth status` | Show saved config and test the connection |
| `camera-agent auth logout` | Delete the saved config |
| `camera-agent status` | Device status (`GET /api/status`) |
| `camera-agent snapshot [-o <file>]` | Save a JPEG (`GET /snapshot.jpg`); default `snapshot-<timestamp>.jpg` |
| `camera-agent config get` | Current camera configuration (`GET /api/camera`) |
| `camera-agent config set [--facing front\|back] [--width <n>] [--height <n>] [--fps <n>] [--quality <n>] [--rotation <deg>]` | Update configuration (`POST /api/camera`); only given fields are sent |
| `camera-agent warmup [--duration <s>]` | Wake the camera (`POST /api/v1/warmup`, default 5s) |
| `camera-agent version` | Print the CLI version (same as `--version`) |

Global options (before the command): `--host <ip[:port]>`,
`--port <n>`, `--prefix <path>`. Every command accepts `--help`.

Exit codes: `0` success, `1` device/connection error, `2` usage error.

## Configuration

`auth login` writes `~/.config/camera-agent/config.json` (mode `0600`):

```json
{
  "host": "192.168.1.42",
  "port": 8080,
  "user": "admin",
  "pass": "…",
  "prefix": ""
}
```

Resolution order: global flags > environment > config file >
defaults (port 8080, no prefix, no credentials). Environment
variables: `CAMERA_AGENT_HOST` (may include `:port`), `CAMERA_AGENT_PORT`,
`CAMERA_AGENT_USER`, `CAMERA_AGENT_PASS`, `CAMERA_AGENT_PREFIX`.

Authentication is HTTP Basic Auth, matching the app's optional
credentials. Devices without credentials work with no user/pass.

Discovery probes each host with short timeouts (300ms connect on
Linux/macOS) and at most 32 concurrent workers. Subnets are limited
to /16../32 to keep scans restrained; `--subnet 127.0.0.1/32` probes
a single host.

## Design reference

The command layout — a built-in `guide` plus an `auth` group with
`discover` / `login` / `status` / `logout` — is inspired by
[balloob/home-assistant-build-cli](https://github.com/balloob/home-assistant-build-cli)
(Apache-2.0). The implementation here is original Zig written for
this project; no code was copied.
