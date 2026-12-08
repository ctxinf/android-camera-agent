# camera-agent — Camera Agent CLI

A small cross-platform command line client for Android Camera Agent
devices. It talks to a device over its HTTP API: check status, grab
photos, switch lenses, and wake the camera — from a terminal or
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

Re-running the installer is cheap: it compares the published
SHA-256 with the stamp recorded at install time
(`~/.local/bin/.camera-agent.sha256`) and the installed binary's
own hash, and skips the download and install when both match.
Set `CAMERA_AGENT_FORCE=1` to reinstall anyway.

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

You can also install the CLI straight from the phone: open
`http://PHONE_IP:8080/cli` in a browser, or run the installer
against the device:

```sh
curl -fsSL http://100.101.102.158:8080/cli/install-cli.sh | CAMERA_AGENT_CLI_BASE=http://100.101.102.158:8080/cli sh
```

(Add `CAMERA_AGENT_USER` / `CAMERA_AGENT_PASS` when the device
requires Basic Auth, and include the device path prefix in the
URLs if it has one.)

## Quick start

```sh
camera-agent guide            # built-in quick-start guide
camera-agent auth login       # interactive: endpoint, username, password
# …or with parameters (the endpoint is the device base URL; include
# the device path prefix in it if it has one):
camera-agent auth login http://100.101.102.158:8080/cam --user admin
camera-agent status
camera-agent photo
camera-agent photo -o door.jpg --facing back --width 1920 --quality 90
camera-agent video --duration 30 -o clip.avi
camera-agent config set --facing front
```

## Commands

| Command | What it does |
| --- | --- |
| `camera-agent guide` | Print the quick-start guide |
| `camera-agent auth login [endpoint] [--user <name>] [--pass <pw>]` | Log in: verify against `/api/status`, then save the config (only on success). Interactive with no arguments; parameters and prompts mix |
| `camera-agent auth status` | Show saved config and test the connection |
| `camera-agent auth logout` | Forget the saved config; with `--profile`, removes only that profile, otherwise clears the default profile and keeps named ones |
| `camera-agent status` | Device status (`GET /api/status`) |
| `camera-agent photo [-o <file>] [-q] [--no-overrides] [--facing front\|back] [--width <n>] [--height <n>] [--fps <n>] [--quality <n>] [--rotation <deg>]` | Save a JPEG photo (`GET /snapshot.jpg`); default `photo-<timestamp>.jpg`. Camera options are temporary: they apply to this capture only and do not change the device configuration. Prints the effective parameters first (device configuration merged with the temporary options), then the result with the time taken; `-q`/`--quiet` silences all output |
| `camera-agent video [-o <file>] [-q] [--no-overrides] [--duration <s>] [--frames <n>] [camera options]` | Record the MJPEG stream (`GET /video.mjpeg`) to a file as AVI (MJPG) with the measured frame rate, so players pace and seek correctly; default 10s to `video-<timestamp>.avi` (local time), stops at whichever of `--duration`/`--frames` comes first. `--format mjpeg` writes bare back-to-back JPEG frames instead. Camera options are temporary, as with photo. Prints the effective parameters before recording and the result (frames, size, time, fps) after; `-q`/`--quiet` silences all output |

Before a photo or recording, the CLI fetches the device
configuration (`GET /api/camera`) and prints the effective parameters
step by step — endpoint, output file, and the merged camera settings,
with temporary options marked `(temporary)` — then reports the result
and the time taken. If the device configuration cannot be fetched, the
requested options are printed instead and the capture still
proceeds. Add `-q` (or `--quiet`) to print nothing at all; errors
still go to stderr.

### Capture defaults (`override`)

Options you use for every capture can be made persistent for this
client in `~/.config/camera-agent/config.json` under `"override"`.
There is no management command: edit the JSON directly (this is the
supported way for agents and scripts), then verify with
`camera-agent auth status`, which lists the overrides in effect.

```json
{
  "endpoint": "http://100.101.102.158:8080",
  "user": null,
  "pass": null,
  "override": {
    "rotation": 90,
    "quality": 95,
    "out": "~/pics/camera/",
    "video": { "fps": 10 },
    "photo": { "quality": 100 }
  }
}
```

Fields are `facing` (`front`/`back`), `width`, `height`, `fps`,
`quality`, `rotation` — same ranges as the flags — plus `out`,
the output location. An `out` value ending in `/` is a directory:
timestamped file names are created inside it (e.g.
`"~/pics/camera/"`). Any other value is the exact file path,
overwritten on each capture (e.g. `"~/pics/latest.jpg"`). `~`
expands to the home directory; the directory must already exist
(the CLI errors rather than creating it). Output precedence:
`-o` flag > `override.<command>.out` > `override.out` >
timestamped name in the current directory; the `Output:` line
marks override-sourced paths `(default)`. Shared fields
apply to both commands; the `photo`/`video` sub-objects refine
them per command. Precedence per field: command-line flag >
`override.<command>` > `override` > device configuration. The
pre-capture printout marks each value's source: `(temporary)` for
flags, `(default)` for overrides, unmarked for device values.
`--no-overrides` skips the override layer for one capture. An
invalid override (unknown key, out-of-range value) fails
photo/video with the field named; other commands keep working,
and `auth status` reports the problem. Overrides are client-side
only: they never change the device's stored configuration, and
re-running `auth login` preserves them.

### Profiles (multiple devices)

One config file can hold several devices. The top-level
`endpoint`/`user`/`pass`/`override` are the default profile;
named profiles live under `"profiles"`, each with its own
endpoint, credentials and override:

```json
{
  "endpoint": "http://100.101.102.158:8080",
  "user": null,
  "pass": null,
  "profiles": {
    "porch": {
      "endpoint": "http://100.101.102.159:8080",
      "user": "cam",
      "pass": "secret",
      "override": { "rotation": 180, "out": "~/pics/porch/" }
    }
  }
}
```

Select one with the global `--profile` flag (before the command)
or `CAMERA_AGENT_PROFILE`; `--endpoint` still overrides the
endpoint for one run. Create or update a profile by logging in
with it (`camera-agent --profile porch auth login <endpoint>`);
`auth status` lists the profiles and marks the active one;
`auth logout` removes the selected profile, or clears the
default profile while keeping named ones. Profile names are
letters, digits, `.`, `_` and `-`, starting with a letter or
digit. There are no profile management commands: edit the JSON
directly (the supported way for agents), or create profiles via
login. Rewriting the config (login/logout) preserves profiles
and any other keys it does not own.
| `camera-agent config get` | Current camera configuration (`GET /api/camera`) |
| `camera-agent config set [--facing front\|back] [--width <n>] [--height <n>] [--fps <n>] [--quality <n>] [--rotation <deg>]` | Update configuration (`POST /api/camera`); only given fields are sent |
| `camera-agent warmup [--duration <s>]` | Wake the camera (`POST /api/v1/warmup`, default 5s) |
| `camera-agent version` | Print the CLI version (same as `--version`) |

Global options (before the command): `--endpoint <url>`,
`--profile <name>`. Every command accepts `--help`.

Exit codes: `0` success, `1` device/connection error, `2` usage error.

## Endpoints

The endpoint is the device's base URL. Requests go to
`endpoint + path` (e.g. `…/api/status`), so a device path prefix
belongs in the endpoint itself:

| Form | Meaning |
| --- | --- |
| `http://100.101.102.158:8080` | plain device |
| `http://100.101.102.158:8080/cam` | device with path prefix `/cam` |
| `https://100.101.102.158:8443/cam` | behind a TLS proxy |
| `100.101.102.158:8080/cam` | scheme defaults to `http` |
| `100.101.102.158` | port defaults to `8080` |
| `http://admin:secret@100.101.102.158:8080` | credentials in the URL |

Trailing slashes are dropped; query strings and fragments are
rejected (an endpoint is a base URL, not a full request URL).

`auth login` accepts parameters and interactive prompts in any mix:

```sh
camera-agent auth login                                     # prompts: Endpoint, Username, Password
camera-agent auth login http://100.101.102.158:8080 --user admin --pass secret   # no prompts
camera-agent auth login http://100.101.102.158:8080 --user admin                 # prompts for the password
camera-agent auth login http://100.101.102.158:8080                             # no-auth device: direct
```

The password prompt never echoes. A `401` with credentials missing
prompts once in a terminal; in scripts it fails with a hint to pass
`--user`/`--pass`. The config is written only after a successful
`/api/status` check.

## Configuration

`auth login` writes `~/.config/camera-agent/config.json` (mode `0600`):

```json
{
  "endpoint": "http://100.101.102.158:8080/cam",
  "user": "admin",
  "pass": "…"
}
```

Resolution order: global flags > environment > config file.
Environment variables: `CAMERA_AGENT_ENDPOINT`, `CAMERA_AGENT_USER`,
`CAMERA_AGENT_PASS`.

Configs written by older versions (`host`/`port`/`prefix` fields)
are migrated on read: they are composed into an endpoint and keep
working; the next `auth login` rewrites the file in the new format.

Authentication is HTTP Basic Auth, matching the app's optional
credentials. Devices without credentials work with no user/pass
(leave the username empty at the prompt, or pass `--user ""`).

## Design reference

The command layout — a built-in `guide` plus an `auth` group with
`login` / `status` / `logout` — is inspired by
[balloob/home-assistant-build-cli](https://github.com/balloob/home-assistant-build-cli)
(Apache-2.0). The implementation here is original Zig written for
this project; no code was copied.
