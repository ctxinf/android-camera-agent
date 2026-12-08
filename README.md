# <img src="assets/branding/camera-agent-round.svg" width="40" height="40" align="absmiddle" alt="App icon"> Android Camera Agent

[中文](README.zh.md) · [User guide](DETAIL.md) · [Download APK](https://github.com/ctxinf/android-camera-agent/releases)

Turn a spare Android phone into an on-demand camera. View and control it yourself, let an AI agent use it through MCP, or connect it to Home Assistant.

![Android Camera Agent — an on-demand camera for you, AI agents, and Home Assistant](assets/branding/readme-hero.png)

<details>
<summary>Screenshots</summary>

<p>
  <img src="assets/screenshots/01-main-dark.png" width="240" alt="Full app screen with service status, camera controls, and connection URLs">
  <img src="assets/screenshots/03-interfaces-light.png" width="240" alt="HTTP and MCP endpoints with an expanded description in light mode">
  <img src="assets/screenshots/04-camera-settings.png" width="240" alt="Native camera settings">
</p>

[All screenshots](assets/screenshots/README.md)

</details>

## What it does

- **HTTP:** remote photos, MJPEG video, status, and camera controls.
- **Web panel:** browser preview with temporary camera controls (facing, resolution, fps, quality, rotation) at `/panel.html`; it loads without sign-in and asks for the device credentials when the device requires them.
- **MCP server:** give AI agents camera access and control.
- **Home Assistant & MQTT:** video via **MJPEG IP Camera**, entities and controls via **MQTT discovery**.
- **CLI:** [`camera-agent`](cli/README.md) terminal client for status, photos, video and camera config, with per-client capture defaults and multi-device profiles; embedded in the app at `/cli`.
- **On-demand camera:** releases the camera when idle to reduce battery use, heat, and unnecessary capture.

Native Android. Runs in the background with the screen off. Supports old phones, down to **Android 4.0**.

## Install

Get an APK from [GitHub Releases](https://github.com/ctxinf/android-camera-agent/releases): **Android 8.0+** for newer phones, **Legacy (Android 4.0+)** for older ones.

Install, grant camera permission, and use the connection URLs shown in the app. [Setup and integrations →](DETAIL.md)

## CLI

[`camera-agent`](cli/README.md) is a small cross-platform command line client (Zig, in [`cli/`](cli/)) for the device HTTP API: log in to a device by its endpoint URL, check status, grab photos, record MJPEG video, and switch lenses from a terminal or script. Camera options on `photo`/`video` are temporary — they apply to that capture only. Both commands print the effective parameters (device configuration merged with the temporary options) before capturing and the result with the time taken afterwards; `-q`/`--quiet` silences all output. Persistent per-client defaults can live in the CLI config file's `override` object (shared plus per-command fields, including the output location `out`), and named `profiles` in the same file hold several devices (select with `--profile`); see [`cli/README.md`](cli/README.md). `--no-overrides` skips the defaults for one capture. It ships in the same release and version as the app, and is also embedded in the app itself: open `http://PHONE_IP:8080/cli` to download it straight from the phone. Install it with one line, then start with `camera-agent guide`:

```sh
curl -fsSL https://raw.githubusercontent.com/ctxinf/android-camera-agent/main/install-cli.sh | sh
```

## Compared with

| | Camera Agent | DroidCam (Classic) | Android IP Camera |
| --- | --- | --- | --- |
| Main use | Remote control & automation | PC webcam, audio + video | Network camera & recording |
| Access | HTTP · MCP · MQTT | PC client + webcam drivers; HTTP video | HTTP controls; H.264 / MJPEG |
| Camera use | Opens on demand, releases when idle | Webcam sessions | Streaming & recording |

References: [DroidCam](https://www.dev47apps.com/), [HTTP video](https://www.dev47apps.com/droidcam/connect/), [Android IP Camera](https://github.com/DigitallyRefined/android-ip-camera). [More comparison notes](DETAIL.md#comparison).

Project code and original assets: [Apache-2.0](LICENSE). See [notices](NOTICE.md) and [source build / F-Droid release instructions](RELEASING.md).
