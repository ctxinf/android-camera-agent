// camera-agent — command line client for Android Camera Agent devices.
//
// Talks to a device over its HTTP API.
// Pure Zig std, zero external dependencies.
//
// Command layout (a `guide` command plus an `auth` group with
// discover/login/status/logout) is inspired by
// balloob/home-assistant-build-cli (Apache-2.0). This implementation
// is original; no code was copied.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

const default_port: u16 = 8080;
const max_body_bytes: usize = 32 * 1024 * 1024;

// ---------------------------------------------------------------------------
// Small output helpers
// ---------------------------------------------------------------------------

fn out(alloc: Allocator, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(alloc, fmt, args) catch return;
    defer alloc.free(text);
    std.fs.File.stdout().writeAll(text) catch {};
}

fn errOut(alloc: Allocator, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(alloc, fmt, args) catch return;
    defer alloc.free(text);
    std.fs.File.stderr().writeAll(text) catch {};
}

const usage_exit: u8 = 2;
const fail_exit: u8 = 1;

fn usageError(alloc: Allocator, comptime fmt: []const u8, args: anytype) u8 {
    errOut(alloc, "camera-agent: " ++ fmt ++ "\n", args);
    errOut(alloc, "Run `camera-agent --help` for usage.\n", .{});
    return usage_exit;
}

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

const Config = struct {
    host: ?[]u8 = null,
    port: u16 = default_port,
    user: ?[]u8 = null,
    pass: ?[]u8 = null,
    prefix: []u8 = @constCast(""),

    fn deinit(self: *Config, alloc: Allocator) void {
        if (self.host) |v| alloc.free(v);
        if (self.user) |v| alloc.free(v);
        if (self.pass) |v| alloc.free(v);
        if (self.prefix.len > 0) alloc.free(self.prefix);
    }
};

fn configDirPath(alloc: Allocator) ![]u8 {
    const home = std.process.getEnvVarOwned(alloc, "HOME") catch
        std.process.getEnvVarOwned(alloc, "USERPROFILE") catch
        return error.NoHomeDir;
    defer alloc.free(home);
    return std.fs.path.join(alloc, &.{ home, ".config", "camera-agent" });
}

fn configFilePath(alloc: Allocator) ![]u8 {
    const dir = try configDirPath(alloc);
    defer alloc.free(dir);
    return std.fs.path.join(alloc, &.{ dir, "config.json" });
}

/// Normalize a path prefix: "" stays "", "/cam/" becomes "/cam".
fn normalizePrefix(alloc: Allocator, raw: []const u8) ![]u8 {
    var p = std.mem.trim(u8, raw, " \t\r\n");
    if (p.len == 0) return alloc.dupe(u8, "");
    while (p.len > 0 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    if (p.len == 0) return alloc.dupe(u8, "");
    if (p[0] == '/') return alloc.dupe(u8, p);
    return std.fmt.allocPrint(alloc, "/{s}", .{p});
}

/// Split "host" or "host:port" (also "[v6]:port" minimally) into parts.
fn splitHostPort(alloc: Allocator, raw: []const u8, port_out: *u16) ![]u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return error.EmptyHost;
    if (s[0] == '[') {
        if (std.mem.indexOfScalar(u8, s, ']')) |end| {
            const host = s[1..end];
            if (end + 1 < s.len and s[end + 1] == ':') {
                port_out.* = try std.fmt.parseInt(u16, s[end + 2 ..], 10);
            }
            return alloc.dupe(u8, host);
        }
        return error.InvalidHost;
    }
    if (std.mem.lastIndexOfScalar(u8, s, ':')) |idx| {
        // Only treat the tail as a port when there is a single colon
        // (bare IPv6 without brackets keeps the whole string as host).
        if (std.mem.count(u8, s, ":") == 1) {
            port_out.* = std.fmt.parseInt(u16, s[idx + 1 ..], 10) catch return error.InvalidPort;
            return alloc.dupe(u8, s[0..idx]);
        }
    }
    return alloc.dupe(u8, s);
}

fn loadConfigFile(alloc: Allocator, cfg: *Config) void {
    const path = configFilePath(alloc) catch return;
    defer alloc.free(path);
    const data = std.fs.cwd().readFileAlloc(alloc, path, 64 * 1024) catch return;
    defer alloc.free(data);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const obj = parsed.value.object;
    if (obj.get("host")) |v| if (v == .string) {
        cfg.host = alloc.dupe(u8, v.string) catch null;
    };
    if (obj.get("port")) |v| if (v == .integer) {
        if (v.integer > 0 and v.integer <= 65535) cfg.port = @intCast(v.integer);
    };
    if (obj.get("user")) |v| if (v == .string) {
        cfg.user = alloc.dupe(u8, v.string) catch null;
    };
    if (obj.get("pass")) |v| if (v == .string) {
        cfg.pass = alloc.dupe(u8, v.string) catch null;
    };
    if (obj.get("prefix")) |v| if (v == .string) {
        cfg.prefix = normalizePrefix(alloc, v.string) catch @constCast("");
    };
}

fn applyEnv(alloc: Allocator, cfg: *Config) void {
    if (std.process.getEnvVarOwned(alloc, "CAMERA_AGENT_HOST")) |host| {
        defer alloc.free(host);
        var port = cfg.port;
        if (splitHostPort(alloc, host, &port)) |h| {
            if (cfg.host) |old| alloc.free(old);
            cfg.host = h;
            cfg.port = port;
        } else |_| {}
    } else |_| {}
    if (std.process.getEnvVarOwned(alloc, "CAMERA_AGENT_PORT")) |p| {
        defer alloc.free(p);
        cfg.port = std.fmt.parseInt(u16, std.mem.trim(u8, p, " \t\r\n"), 10) catch cfg.port;
    } else |_| {}
    if (std.process.getEnvVarOwned(alloc, "CAMERA_AGENT_USER")) |u| {
        if (cfg.user) |old| alloc.free(old);
        cfg.user = u;
    } else |_| {}
    if (std.process.getEnvVarOwned(alloc, "CAMERA_AGENT_PASS")) |p| {
        if (cfg.pass) |old| alloc.free(old);
        cfg.pass = p;
    } else |_| {}
    if (std.process.getEnvVarOwned(alloc, "CAMERA_AGENT_PREFIX")) |p| {
        defer alloc.free(p);
        if (cfg.prefix.len > 0) alloc.free(cfg.prefix);
        cfg.prefix = normalizePrefix(alloc, p) catch @constCast("");
    } else |_| {}
}

fn jsonEscape(alloc: Allocator, s: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    for (s) |c| switch (c) {
        '"' => try list.appendSlice(alloc, "\\\""),
        '\\' => try list.appendSlice(alloc, "\\\\"),
        '\n' => try list.appendSlice(alloc, "\\n"),
        '\r' => try list.appendSlice(alloc, "\\r"),
        '\t' => try list.appendSlice(alloc, "\\t"),
        else => if (c < 0x20) {
            try list.print(alloc, "\\u{x:0>4}", .{c});
        } else try list.append(alloc, c),
    };
    return list.toOwnedSlice(alloc);
}

fn saveConfig(alloc: Allocator, cfg: *const Config) !void {
    const dir = try configDirPath(alloc);
    defer alloc.free(dir);
    try std.fs.cwd().makePath(dir);
    const path = try configFilePath(alloc);
    defer alloc.free(path);

    const host_e = try jsonEscape(alloc, cfg.host orelse "");
    defer alloc.free(host_e);
    const prefix_e = try jsonEscape(alloc, cfg.prefix);
    defer alloc.free(prefix_e);

    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(alloc);
    try list.print(alloc, "{{\n  \"host\": \"{s}\",\n  \"port\": {d},\n", .{ host_e, cfg.port });
    if (cfg.user) |u| {
        const e = try jsonEscape(alloc, u);
        defer alloc.free(e);
        try list.print(alloc, "  \"user\": \"{s}\",\n", .{e});
    } else {
        try list.appendSlice(alloc, "  \"user\": null,\n");
    }
    if (cfg.pass) |p| {
        const e = try jsonEscape(alloc, p);
        defer alloc.free(e);
        try list.print(alloc, "  \"pass\": \"{s}\",\n", .{e});
    } else {
        try list.appendSlice(alloc, "  \"pass\": null,\n");
    }
    try list.print(alloc, "  \"prefix\": \"{s}\"\n}}\n", .{prefix_e});

    const file = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer file.close();
    if (!is_windows) {
        std.posix.fchmod(file.handle, 0o600) catch {};
    }
    try file.writeAll(list.items);
}

// ---------------------------------------------------------------------------
// HTTP client
// ---------------------------------------------------------------------------

const HttpResult = struct {
    status: u16,
    body: []u8,
};

const HttpError = error{
    NoHost,
    OutOfMemory,
    ConnectFailed,
    RequestFailed,
};

fn basicAuthHeader(alloc: Allocator, user: []const u8, pass: []const u8) ![]u8 {
    const raw = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ user, pass });
    defer alloc.free(raw);
    const enc = std.base64.standard.Encoder;
    const buf = try alloc.alloc(u8, enc.calcSize(raw.len));
    defer alloc.free(buf);
    const encoded = enc.encode(buf, raw);
    return std.fmt.allocPrint(alloc, "Basic {s}", .{encoded});
}

fn httpRequest(
    alloc: Allocator,
    cfg: *const Config,
    method: std.http.Method,
    path: []const u8,
    body: ?[]const u8,
) HttpError!HttpResult {
    const host = cfg.host orelse return error.NoHost;
    const host_for_url = if (std.mem.indexOfScalar(u8, host, ':') != null)
        try std.fmt.allocPrint(alloc, "[{s}]", .{host})
    else
        try alloc.dupe(u8, host);
    defer alloc.free(host_for_url);
    const url = try std.fmt.allocPrint(alloc, "http://{s}:{d}{s}{s}", .{ host_for_url, cfg.port, cfg.prefix, path });
    defer alloc.free(url);

    var headers_buf: [3]std.http.Header = undefined;
    var headers_len: usize = 0;
    var auth_value: ?[]u8 = null;
    defer if (auth_value) |v| alloc.free(v);
    if (cfg.user) |user| {
        auth_value = basicAuthHeader(alloc, user, cfg.pass orelse "") catch return error.OutOfMemory;
        headers_buf[headers_len] = .{ .name = "Authorization", .value = auth_value.? };
        headers_len += 1;
    }
    if (body != null) {
        headers_buf[headers_len] = .{ .name = "Content-Type", .value = "application/json" };
        headers_len += 1;
    }
    headers_buf[headers_len] = .{ .name = "Accept", .value = "application/json, image/jpeg, */*" };
    headers_len += 1;

    var client: std.http.Client = .{ .allocator = alloc };
    defer client.deinit();

    const uri = std.Uri.parse(url) catch return error.RequestFailed;
    var req = client.request(method, uri, .{
        .keep_alive = false,
        .extra_headers = headers_buf[0..headers_len],
    }) catch return error.ConnectFailed;
    defer req.deinit();

    if (body) |b| {
        const mutable = alloc.dupe(u8, b) catch return error.OutOfMemory;
        defer alloc.free(mutable);
        req.sendBodyComplete(mutable) catch return error.RequestFailed;
    } else {
        req.sendBodiless() catch return error.RequestFailed;
    }

    var resp = req.receiveHead(&.{}) catch return error.RequestFailed;
    const status: u16 = @intFromEnum(resp.head.status);
    var transfer_buf: [8192]u8 = undefined;
    var reader = resp.reader(&transfer_buf);
    const data = reader.allocRemaining(alloc, .limited(max_body_bytes)) catch return error.RequestFailed;
    return .{ .status = status, .body = data };
}

fn reportHttpError(alloc: Allocator, cfg: *const Config, err: HttpError) u8 {
    switch (err) {
        error.NoHost => errOut(alloc, "camera-agent: no device configured. Run `camera-agent auth discover`, then `camera-agent auth login --host <ip>`.\n", .{}),
        error.ConnectFailed => errOut(alloc, "camera-agent: cannot connect to {s}:{d}. Is the app running with HTTP enabled, and on the same network?\n", .{ cfg.host orelse "?", cfg.port }),
        error.RequestFailed => errOut(alloc, "camera-agent: request to {s}:{d} failed mid-flight. Check the device and try again.\n", .{ cfg.host orelse "?", cfg.port }),
        error.OutOfMemory => errOut(alloc, "camera-agent: out of memory.\n", .{}),
    }
    return fail_exit;
}

/// Returns true when status is 2xx; otherwise prints a plain-language error.
fn checkStatus(alloc: Allocator, res: *const HttpResult) bool {
    if (res.status >= 200 and res.status < 300) return true;
    if (res.status == 401) {
        errOut(alloc, "camera-agent: device returned 401 Unauthorized — wrong or missing user/password. Run `camera-agent auth login` again.\n", .{});
    } else {
        const snippet = std.mem.trim(u8, res.body[0..@min(res.body.len, 200)], " \t\r\n");
        if (snippet.len > 0) {
            errOut(alloc, "camera-agent: device returned HTTP {d}: {s}\n", .{ res.status, snippet });
        } else {
            errOut(alloc, "camera-agent: device returned HTTP {d}.\n", .{res.status});
        }
    }
    return false;
}

// ---------------------------------------------------------------------------
// JSON display helpers
// ---------------------------------------------------------------------------

fn printJsonScalars(alloc: Allocator, body: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        switch (entry.value_ptr.*) {
            .null => {},
            .bool => |v| out(alloc, "{s}: {}\n", .{ entry.key_ptr.*, v }),
            .integer => |v| out(alloc, "{s}: {d}\n", .{ entry.key_ptr.*, v }),
            .float => |v| out(alloc, "{s}: {d}\n", .{ entry.key_ptr.*, v }),
            .string => |v| out(alloc, "{s}: {s}\n", .{ entry.key_ptr.*, v }),
            else => {},
        }
    }
    return true;
}

fn jsonStringField(alloc: Allocator, body: []const u8, field: []const u8) ?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const v = parsed.value.object.get(field) orelse return null;
    if (v != .string) return null;
    return alloc.dupe(u8, v.string) catch null;
}

// ---------------------------------------------------------------------------
// Time / file naming
// ---------------------------------------------------------------------------

fn timestampName(alloc: Allocator, prefix: []const u8, ext: []const u8) ![]u8 {
    const secs: i64 = std.time.timestamp();
    const days = @divFloor(secs, 86400);
    const tod = secs - days * 86400;
    const hh: u32 = @intCast(@divFloor(tod, 3600));
    const mm: u32 = @intCast(@divFloor(@mod(tod, 3600), 60));
    const ss: u32 = @intCast(@mod(tod, 60));
    // civil_from_days (Howard Hinnant's algorithm)
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe: u32 = @intCast(z - era * 146097);
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const d = doy - (153 * mp + 2) / 5 + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const year: u32 = @intCast(if (m <= 2) y + 1 else y);
    return std.fmt.allocPrint(alloc, "{s}-{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}.{s}", .{ prefix, year, m, d, hh, mm, ss, ext });
}

fn saveBytesReport(alloc: Allocator, path: []const u8, data: []const u8, what: []const u8) u8 {
    std.fs.cwd().writeFile(.{ .sub_path = path, .data = data }) catch |e| {
        errOut(alloc, "camera-agent: cannot write {s}: {s}\n", .{ path, @errorName(e) });
        return fail_exit;
    };
    out(alloc, "{s} saved to {s} ({d} bytes)\n", .{ what, path, data.len });
    return 0;
}

// ---------------------------------------------------------------------------
// Terminal prompts
// ---------------------------------------------------------------------------

fn stdinIsTty() bool {
    return std.fs.File.stdin().isTty();
}

fn readLine(alloc: Allocator) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    const stdin = std.fs.File.stdin();
    var buf: [256]u8 = undefined;
    while (true) {
        const n = try stdin.read(&buf);
        if (n == 0) break;
        for (buf[0..n]) |c| {
            if (c == '\n') return list.toOwnedSlice(alloc);
            if (c != '\r') try list.append(alloc, c);
        }
    }
    return list.toOwnedSlice(alloc);
}

fn promptLine(alloc: Allocator, label: []const u8) ![]u8 {
    std.fs.File.stderr().writeAll(label) catch {};
    return readLine(alloc);
}

fn promptPassword(alloc: Allocator, label: []const u8) ![]u8 {
    std.fs.File.stderr().writeAll(label) catch {};
    if (!stdinIsTty()) return readLine(alloc);
    if (is_windows) {
        const kernel32 = std.os.windows.kernel32;
        const handle = std.fs.File.stdin().handle;
        var mode: std.os.windows.DWORD = 0;
        if (kernel32.GetConsoleMode(handle, &mode) != 0) {
            const enable_echo_input: std.os.windows.DWORD = 0x0004;
            _ = kernel32.SetConsoleMode(handle, mode & ~enable_echo_input);
            defer _ = kernel32.SetConsoleMode(handle, mode);
            const line = try readLine(alloc);
            std.fs.File.stderr().writeAll("\n") catch {};
            return line;
        }
        return readLine(alloc);
    } else {
        const fd = std.fs.File.stdin().handle;
        const original = std.posix.tcgetattr(fd) catch return readLine(alloc);
        var no_echo = original;
        no_echo.lflag.ECHO = false;
        std.posix.tcsetattr(fd, .NOW, no_echo) catch {};
        defer std.posix.tcsetattr(fd, .NOW, original) catch {};
        const line = try readLine(alloc);
        std.fs.File.stderr().writeAll("\n") catch {};
        return line;
    }
}

// ---------------------------------------------------------------------------
// Help & guide texts
// ---------------------------------------------------------------------------

const main_help =
    \\camera-agent — control an Android Camera Agent device from the command line.
    \\
    \\Usage:
    \\  camera-agent [--host <ip[:port]>] [--port <n>] [--prefix <path>] <command> [options]
    \\
    \\Commands:
    \\  guide                     Quick-start guide
    \\  auth discover             Find devices on the local network
    \\  auth login                Log in to a device and save the config
    \\  auth status               Show saved config and test the connection
    \\  auth logout               Forget the saved config
    \\  status                    Show device status
    \\  snapshot [-o <file>]      Capture a JPEG snapshot
    \\  config get                Show camera configuration
    \\  config set [options]      Change camera configuration
    \\  warmup [--duration <s>]   Wake the camera up
    \\  version                   Print the CLI version
    \\
    \\Global options (before the command):
    \\  --host <ip[:port]>        Device address (overrides config/env)
    \\  --port <n>                Device port (default 8080)
    \\  --prefix <path>           URL path prefix, if the device uses one
    \\
    \\Config: ~/.config/camera-agent/config.json, written by `auth login`.
    \\Environment: CAMERA_AGENT_HOST, CAMERA_AGENT_PORT, CAMERA_AGENT_USER, CAMERA_AGENT_PASS, CAMERA_AGENT_PREFIX.
    \\
    \\Run `camera-agent <command> --help` for command-specific help.
    \\
;

const guide_text =
    \\camera-agent quick start
    \\==================
    \\
    \\1. Install Android Camera Agent on a spare phone, grant camera
    \\   permission, and enable the HTTP service in the app.
    \\   Note the device IP, port (default 8080) and credentials, if any.
    \\
    \\2. Find the device on your network:
    \\     camera-agent auth discover
    \\
    \\3. Log in (verifies the connection, then saves the config):
    \\     camera-agent auth login --host 192.168.1.42
    \\     camera-agent auth login --host 192.168.1.42 --user admin
    \\   The password is prompted without echo. Devices without
    \\   credentials log in directly.
    \\
    \\4. Everyday commands:
    \\     camera-agent status                       device & camera status
    \\     camera-agent snapshot                     save a JPEG photo
    \\     camera-agent snapshot -o door.jpg         ... to a chosen file
    \\     camera-agent config get                   current camera settings
    \\     camera-agent config set --facing front    switch lens
    \\     camera-agent config set --width 1280 --height 720 --fps 15 --quality 80
    \\     camera-agent warmup --duration 10         wake the camera for 10s
    \\
    \\5. Housekeeping:
    \\     camera-agent auth status                  check config + connection
    \\     camera-agent auth logout                  forget the saved config
    \\
    \\Config lives in ~/.config/camera-agent/config.json (mode 0600).
    \\CAMERA_AGENT_HOST / CAMERA_AGENT_USER / CAMERA_AGENT_PASS and the global --host flag
    \\override it for one-off use. Run `camera-agent --help` for the full list.
    \\
;

fn printCommandHelp(alloc: Allocator, cmd: []const u8) void {
    const text: []const u8 = if (std.mem.eql(u8, cmd, "guide"))
        "Usage: camera-agent guide\n\nPrint the quick-start guide.\n"
    else if (std.mem.eql(u8, cmd, "auth"))
        \\Usage: camera-agent auth <discover|login|status|logout> [options]
        \\
        \\  discover [--subnet <cidr>] [--port <n>]
        \\      Scan the local network for devices (default: this host's /24, port 8080).
        \\  login [--host <ip[:port]>] [--user <name>] [--pass <pw>] [--port <n>] [--prefix <path>]
        \\      Verify against /api/status, then save ~/.config/camera-agent/config.json.
        \\      Without --pass the password is prompted without echo.
        \\  status   Show saved config and test the connection.
        \\  logout   Delete the saved config.
        \\
    else if (std.mem.eql(u8, cmd, "status"))
        "Usage: camera-agent status\n\nShow device status from GET /api/status.\n"
    else if (std.mem.eql(u8, cmd, "snapshot"))
        "Usage: camera-agent snapshot [-o <file>]\n\nCapture a JPEG via GET /snapshot.jpg. Default file: snapshot-<timestamp>.jpg\n"
    else if (std.mem.eql(u8, cmd, "config"))
        \\Usage: camera-agent config get
        \\       camera-agent config set [--facing front|back] [--width <n>] [--height <n>]
        \\                         [--fps <n>] [--quality <n>] [--rotation <deg>]
        \\
        \\`set` sends only the fields you give (POST /api/camera).
        \\
    else if (std.mem.eql(u8, cmd, "warmup"))
        "Usage: camera-agent warmup [--duration <seconds>]\n\nWake the camera (POST /api/v1/warmup). Default duration: 5s.\n"
    else if (std.mem.eql(u8, cmd, "version"))
        "Usage: camera-agent version\n\nPrint the CLI version (same as --version).\n"
    else
        main_help;
    out(alloc, "{s}", .{text});
}

fn hasHelpFlag(args: []const []const u8) bool {
    for (args) |a| {
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return true;
    }
    return false;
}

/// Fetch the value following `flag` in args; null when absent.
fn flagValue(args: []const []const u8, flag: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], flag)) {
            if (i + 1 < args.len) return args[i + 1];
            return null;
        }
    }
    return null;
}

fn requireHost(alloc: Allocator, cfg: *const Config) bool {
    if (cfg.host != null) return true;
    errOut(alloc, "camera-agent: no device configured. Run `camera-agent auth discover`, then `camera-agent auth login --host <ip>`.\n", .{});
    return false;
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

fn cmdStatus(alloc: Allocator, cfg: *const Config) u8 {
    if (!requireHost(alloc, cfg)) return fail_exit;
    const res = httpRequest(alloc, cfg, .GET, "/api/status", null) catch |e| return reportHttpError(alloc, cfg, e);
    defer alloc.free(res.body);
    if (!checkStatus(alloc, &res)) return fail_exit;
    if (!printJsonScalars(alloc, res.body)) {
        out(alloc, "{s}\n", .{std.mem.trim(u8, res.body, " \t\r\n")});
    }
    return 0;
}

fn cmdSnapshot(alloc: Allocator, cfg: *const Config, args: []const []const u8) u8 {
    if (!requireHost(alloc, cfg)) return fail_exit;
    const out_path_owned: ?[]u8 = if (flagValue(args, "-o") == null and flagValue(args, "--output") == null)
        timestampName(alloc, "snapshot", "jpg") catch null
    else
        null;
    defer if (out_path_owned) |p| alloc.free(p);
    const out_path = flagValue(args, "-o") orelse flagValue(args, "--output") orelse out_path_owned orelse "snapshot.jpg";

    const res = httpRequest(alloc, cfg, .GET, "/snapshot.jpg", null) catch |e| return reportHttpError(alloc, cfg, e);
    defer alloc.free(res.body);
    if (!checkStatus(alloc, &res)) return fail_exit;
    if (res.body.len < 2 or res.body[0] != 0xFF or res.body[1] != 0xD8) {
        errOut(alloc, "camera-agent: device did not return a JPEG image.\n", .{});
        return fail_exit;
    }
    return saveBytesReport(alloc, out_path, res.body, "Snapshot");
}

fn cmdConfigGet(alloc: Allocator, cfg: *const Config) u8 {
    if (!requireHost(alloc, cfg)) return fail_exit;
    const res = httpRequest(alloc, cfg, .GET, "/api/camera", null) catch |e| return reportHttpError(alloc, cfg, e);
    defer alloc.free(res.body);
    if (!checkStatus(alloc, &res)) return fail_exit;
    if (!printJsonScalars(alloc, res.body)) {
        out(alloc, "{s}\n", .{std.mem.trim(u8, res.body, " \t\r\n")});
    }
    return 0;
}

fn parseIntFlag(alloc: Allocator, args: []const []const u8, flag: []const u8, min: i64, max: i64) !?i64 {
    const raw = flagValue(args, flag) orelse return null;
    const v = std.fmt.parseInt(i64, raw, 10) catch {
        errOut(alloc, "camera-agent: {s} expects an integer, got '{s}'.\n", .{ flag, raw });
        return error.Usage;
    };
    if (v < min or v > max) {
        errOut(alloc, "camera-agent: {s} must be between {d} and {d}.\n", .{ flag, min, max });
        return error.Usage;
    }
    return v;
}

fn cmdConfigSet(alloc: Allocator, cfg: *const Config, args: []const []const u8) u8 {
    if (!requireHost(alloc, cfg)) return fail_exit;

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    body.append(alloc, '{') catch return fail_exit;
    var first = true;
    const addField = struct {
        fn call(a: Allocator, list: *std.ArrayList(u8), is_first: *bool, comptime fmt: []const u8, vals: anytype) bool {
            if (!is_first.*) list.append(a, ',') catch return false;
            is_first.* = false;
            list.print(a, fmt, vals) catch return false;
            return true;
        }
    }.call;

    if (flagValue(args, "--facing")) |facing_raw| {
        const facing = if (std.ascii.eqlIgnoreCase(facing_raw, "front"))
            "front"
        else if (std.ascii.eqlIgnoreCase(facing_raw, "back"))
            "back"
        else {
            errOut(alloc, "camera-agent: --facing must be 'front' or 'back'.\n", .{});
            return usage_exit;
        };
        if (!addField(alloc, &body, &first, "\"facing\":\"{s}\"", .{facing})) return fail_exit;
    }
    const fields = .{
        .{ "--width", "targetWidth", 16, 16384 },
        .{ "--height", "targetHeight", 16, 16384 },
        .{ "--fps", "targetFps", 1, 240 },
        .{ "--quality", "jpegQuality", 10, 100 },
        .{ "--rotation", "rotationOffset", -360, 360 },
    };
    inline for (fields) |f| {
        const v = parseIntFlag(alloc, args, f[0], f[2], f[3]) catch return usage_exit;
        if (v) |value| {
            if (!addField(alloc, &body, &first, "\"{s}\":{d}", .{ f[1], value })) return fail_exit;
        }
    }
    if (first) {
        errOut(alloc, "camera-agent: nothing to set. Give at least one of --facing/--width/--height/--fps/--quality/--rotation.\n", .{});
        return usage_exit;
    }
    body.append(alloc, '}') catch return fail_exit;

    const res = httpRequest(alloc, cfg, .POST, "/api/camera", body.items) catch |e| return reportHttpError(alloc, cfg, e);
    defer alloc.free(res.body);
    if (!checkStatus(alloc, &res)) return fail_exit;
    out(alloc, "Camera updated:\n", .{});
    if (!printJsonScalars(alloc, res.body)) {
        out(alloc, "{s}\n", .{std.mem.trim(u8, res.body, " \t\r\n")});
    }
    return 0;
}

fn cmdWarmup(alloc: Allocator, cfg: *const Config, args: []const []const u8) u8 {
    if (!requireHost(alloc, cfg)) return fail_exit;
    const duration = parseIntFlag(alloc, args, "--duration", 1, 60) catch return usage_exit;
    const secs = duration orelse 5;
    const body = std.fmt.allocPrint(alloc, "{{\"durationSec\":{d}}}", .{secs}) catch return fail_exit;
    defer alloc.free(body);
    const res = httpRequest(alloc, cfg, .POST, "/api/v1/warmup", body) catch |e| return reportHttpError(alloc, cfg, e);
    defer alloc.free(res.body);
    if (!checkStatus(alloc, &res)) return fail_exit;
    if (jsonStringField(alloc, res.body, "message")) |msg| {
        defer alloc.free(msg);
        out(alloc, "{s} ({d}s)\n", .{ msg, secs });
    } else {
        out(alloc, "Camera warming up ({d}s).\n", .{secs});
    }
    return 0;
}

// -- auth -------------------------------------------------------------------

fn cmdAuthLogin(alloc: Allocator, base: *const Config, args: []const []const u8) u8 {
    var cfg = Config{};
    defer cfg.deinit(alloc);
    cfg.port = base.port;
    cfg.prefix = normalizePrefix(alloc, base.prefix) catch @constCast("");
    if (base.host) |h| cfg.host = alloc.dupe(u8, h) catch null;

    if (flagValue(args, "--host")) |host_raw| {
        var port = cfg.port;
        const host = splitHostPort(alloc, host_raw, &port) catch {
            errOut(alloc, "camera-agent: invalid --host '{s}'.\n", .{host_raw});
            return usage_exit;
        };
        if (cfg.host) |old| alloc.free(old);
        cfg.host = host;
        cfg.port = port;
    }
    if (flagValue(args, "--port")) |p| {
        cfg.port = std.fmt.parseInt(u16, p, 10) catch {
            errOut(alloc, "camera-agent: invalid --port '{s}'.\n", .{p});
            return usage_exit;
        };
    }
    if (flagValue(args, "--prefix")) |p| {
        if (cfg.prefix.len > 0) alloc.free(cfg.prefix);
        cfg.prefix = normalizePrefix(alloc, p) catch @constCast("");
    }
    if (cfg.host == null) {
        errOut(alloc, "camera-agent: no host given. Run `camera-agent auth discover` first, or pass --host <ip>.\n", .{});
        return usage_exit;
    }

    if (flagValue(args, "--user")) |u| {
        cfg.user = alloc.dupe(u8, u) catch null;
    } else if (base.user) |u| {
        cfg.user = alloc.dupe(u8, u) catch null;
    }
    if (flagValue(args, "--pass")) |p| {
        cfg.pass = alloc.dupe(u8, p) catch null;
    } else if (base.pass) |p| {
        cfg.pass = alloc.dupe(u8, p) catch null;
    }

    // First attempt: with whatever credentials we already have.
    var res = httpRequest(alloc, &cfg, .GET, "/api/status", null) catch |e| return reportHttpError(alloc, &cfg, e);
    if (res.status == 401 and stdinIsTty()) {
        // Ask for credentials interactively and retry once.
        alloc.free(res.body);
        if (cfg.user == null) {
            cfg.user = promptLine(alloc, "User: ") catch return fail_exit;
        }
        if (cfg.pass) |old| alloc.free(old);
        cfg.pass = promptPassword(alloc, "Password: ") catch return fail_exit;
        res = httpRequest(alloc, &cfg, .GET, "/api/status", null) catch |e| return reportHttpError(alloc, &cfg, e);
    } else if (res.status == 401 and cfg.user != null and cfg.pass == null and !stdinIsTty()) {
        alloc.free(res.body);
        errOut(alloc, "camera-agent: device returned 401 Unauthorized — pass the password with --pass or CAMERA_AGENT_PASS in non-interactive use.\n", .{});
        return fail_exit;
    } else if (cfg.user != null and cfg.pass == null and stdinIsTty()) {
        // User given but password missing and first try failed for another
        // reason or succeeded without auth: only prompt when needed.
        if (res.status == 401) {
            alloc.free(res.body);
            cfg.pass = promptPassword(alloc, "Password: ") catch return fail_exit;
            res = httpRequest(alloc, &cfg, .GET, "/api/status", null) catch |e| return reportHttpError(alloc, &cfg, e);
        }
    }
    defer alloc.free(res.body);
    if (!checkStatus(alloc, &res)) return fail_exit;

    saveConfig(alloc, &cfg) catch |e| {
        errOut(alloc, "camera-agent: connected, but saving the config failed: {s}\n", .{@errorName(e)});
        return fail_exit;
    };
    const state = jsonStringField(alloc, res.body, "cameraState");
    defer if (state) |s| alloc.free(s);
    if (state) |s| {
        out(alloc, "Logged in to {s}:{d} (cameraState={s}). Config saved.\n", .{ cfg.host.?, cfg.port, s });
    } else {
        out(alloc, "Logged in to {s}:{d}. Config saved.\n", .{ cfg.host.?, cfg.port });
    }
    return 0;
}

fn cmdAuthStatus(alloc: Allocator, cfg: *const Config) u8 {
    const path = configFilePath(alloc) catch return fail_exit;
    defer alloc.free(path);
    const has_file = blk: {
        std.fs.cwd().access(path, .{}) catch break :blk false;
        break :blk true;
    };
    out(alloc, "config file: {s} ({s})\n", .{ path, if (has_file) "present" else "not saved" });
    if (cfg.host) |h| {
        out(alloc, "host: {s}:{d}\n", .{ h, cfg.port });
    } else {
        out(alloc, "host: (none)\n", .{});
        errOut(alloc, "camera-agent: not logged in. Run `camera-agent auth login --host <ip>`.\n", .{});
        return fail_exit;
    }
    out(alloc, "user: {s}\n", .{cfg.user orelse "(none)"});
    out(alloc, "password: {s}\n", .{if (cfg.pass != null) "set" else "not set"});
    if (cfg.prefix.len > 0) out(alloc, "prefix: {s}\n", .{cfg.prefix});

    const res = httpRequest(alloc, cfg, .GET, "/api/status", null) catch |e| {
        _ = reportHttpError(alloc, cfg, e);
        out(alloc, "connection: failed\n", .{});
        return fail_exit;
    };
    defer alloc.free(res.body);
    if (!checkStatus(alloc, &res)) {
        out(alloc, "connection: failed\n", .{});
        return fail_exit;
    }
    const state = jsonStringField(alloc, res.body, "cameraState");
    defer if (state) |s| alloc.free(s);
    if (state) |s| {
        out(alloc, "connection: ok (cameraState={s})\n", .{s});
    } else {
        out(alloc, "connection: ok\n", .{});
    }
    return 0;
}

fn cmdAuthLogout(alloc: Allocator) u8 {
    const path = configFilePath(alloc) catch return fail_exit;
    defer alloc.free(path);
    std.fs.cwd().deleteFile(path) catch |e| switch (e) {
        error.FileNotFound => {
            out(alloc, "No saved config — already logged out.\n", .{});
            return 0;
        },
        else => {
            errOut(alloc, "camera-agent: cannot delete {s}: {s}\n", .{ path, @errorName(e) });
            return fail_exit;
        },
    };
    out(alloc, "Logged out. Saved config deleted.\n", .{});
    return 0;
}

// ---------------------------------------------------------------------------
// Discovery
// ---------------------------------------------------------------------------

const Found = struct {
    ip: [4]u8,
    summary: []u8,
};

fn parseIpv4(s: []const u8) ?[4]u8 {
    var parts: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, '.');
    var i: usize = 0;
    while (it.next()) |part| {
        if (i >= 4) return null;
        parts[i] = std.fmt.parseInt(u8, part, 10) catch return null;
        i += 1;
    }
    if (i != 4) return null;
    return parts;
}

fn ipToU32(ip: [4]u8) u32 {
    return (@as(u32, ip[0]) << 24) | (@as(u32, ip[1]) << 16) | (@as(u32, ip[2]) << 8) | ip[3];
}

fn u32ToIp(v: u32) [4]u8 {
    return .{ @intCast(v >> 24), @intCast((v >> 16) & 0xff), @intCast((v >> 8) & 0xff), @intCast(v & 0xff) };
}

fn localIpv4(alloc: Allocator) ?[4]u8 {
    var name_buf: [256]u8 = undefined;
    var env_hostname: ?[]u8 = null;
    defer if (env_hostname) |h| alloc.free(h);
    const hostname: []const u8 = if (is_windows) blk: {
        env_hostname = std.process.getEnvVarOwned(alloc, "COMPUTERNAME") catch return null;
        break :blk env_hostname.?;
    } else std.posix.gethostname(name_buf[0..std.posix.HOST_NAME_MAX]) catch return null;
    const list = std.net.getAddressList(alloc, hostname, default_port) catch return null;
    defer list.deinit();
    for (list.addrs) |addr| {
        if (addr.any.family != std.posix.AF.INET) continue;
        const text = std.fmt.allocPrint(alloc, "{f}", .{addr}) catch continue;
        defer alloc.free(text);
        const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse continue;
        const ip = parseIpv4(text[0..colon]) orelse continue;
        if (ip[0] == 127) continue;
        return ip;
    }
    return null;
}

/// One raw HTTP/1.0 GET with short timeouts. Returns the full response
/// (headers + body) or null when the host does not answer in time.
fn probeHttp(alloc: Allocator, ip: [4]u8, port: u16, path: []const u8, auth: ?[]const u8) ?[]u8 {
    const request = if (auth) |a|
        std.fmt.allocPrint(alloc, "GET {s} HTTP/1.0\r\nHost: {d}.{d}.{d}.{d}\r\nAuthorization: {s}\r\n\r\n", .{ path, ip[0], ip[1], ip[2], ip[3], a }) catch return null
    else
        std.fmt.allocPrint(alloc, "GET {s} HTTP/1.0\r\nHost: {d}.{d}.{d}.{d}\r\n\r\n", .{ path, ip[0], ip[1], ip[2], ip[3] }) catch return null;
    defer alloc.free(request);

    if (is_windows) {
        const addr = std.net.Address.initIp4(ip, port);
        var stream = std.net.tcpConnectToAddress(addr) catch return null;
        defer stream.close();
        stream.writeAll(request) catch return null;
        var list: std.ArrayList(u8) = .empty;
        var buf: [4096]u8 = undefined;
        while (list.items.len < 16384) {
            const n = stream.read(&buf) catch break;
            if (n == 0) break;
            list.appendSlice(alloc, buf[0..n]) catch break;
        }
        if (list.items.len == 0) {
            list.deinit(alloc);
            return null;
        }
        return list.toOwnedSlice(alloc) catch null;
    }

    const posix = std.posix;
    const fd = posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.NONBLOCK, 0) catch return null;
    defer posix.close(fd);
    const addr = std.net.Address.initIp4(ip, port);
    posix.connect(fd, &addr.any, addr.getOsSockLen()) catch |e| switch (e) {
        error.WouldBlock => {},
        else => return null,
    };
    // Wait for the connect to finish (300ms budget).
    var pfd = [1]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
    const ready = posix.poll(&pfd, 300) catch return null;
    if (ready == 0) return null;
    var sock_err: c_int = 0;
    _ = posix.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ERROR, std.mem.asBytes(&sock_err)) catch return null;
    if (sock_err != 0) return null;

    // Send the request.
    var sent: usize = 0;
    while (sent < request.len) {
        const n = posix.write(fd, request[sent..]) catch return null;
        if (n == 0) return null;
        sent += n;
    }
    // Read until close or a 700ms overall deadline.
    var list: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    var waited: i32 = 0;
    while (list.items.len < 16384 and waited < 700) {
        var rfd = [1]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        const r = posix.poll(&rfd, 100) catch break;
        if (r == 0) {
            waited += 100;
            continue;
        }
        const n = posix.read(fd, &buf) catch break;
        if (n == 0) break;
        list.appendSlice(alloc, buf[0..n]) catch break;
    }
    if (list.items.len == 0) {
        list.deinit(alloc);
        return null;
    }
    return list.toOwnedSlice(alloc) catch null;
}

fn probeStatusCode(response: []const u8) ?u16 {
    // "HTTP/1.1 200 OK"
    if (!std.mem.startsWith(u8, response, "HTTP/")) return null;
    const space = std.mem.indexOfScalar(u8, response, ' ') orelse return null;
    if (space + 4 > response.len) return null;
    return std.fmt.parseInt(u16, response[space + 1 .. space + 4], 10) catch null;
}

fn probeBody(response: []const u8) []const u8 {
    if (std.mem.indexOf(u8, response, "\r\n\r\n")) |idx| return response[idx + 4 ..];
    if (std.mem.indexOf(u8, response, "\n\n")) |idx| return response[idx + 2 ..];
    return "";
}

const DiscoverCtx = struct {
    alloc: Allocator,
    hosts: []const [4]u8,
    port: u16,
    prefix: []const u8,
    auth: ?[]const u8,
    next: std.atomic.Value(usize) = .init(0),
    mutex: std.Thread.Mutex = .{},
    found: std.ArrayList(Found) = .empty,
};

fn discoverWorker(ctx: *DiscoverCtx) void {
    while (true) {
        const idx = ctx.next.fetchAdd(1, .seq_cst);
        if (idx >= ctx.hosts.len) return;
        const ip = ctx.hosts[idx];
        const health_path = std.fmt.allocPrint(ctx.alloc, "{s}/health", .{ctx.prefix}) catch continue;
        defer ctx.alloc.free(health_path);
        const health = probeHttp(ctx.alloc, ip, ctx.port, health_path, null) orelse continue;
        defer ctx.alloc.free(health);
        if (probeStatusCode(health) != 200) continue;

        // It answered /health like a Camera Agent. Summarize via /api/status.
        var summary: []u8 = ctx.alloc.dupe(u8, "Camera Agent (status unavailable)") catch continue;
        const status_path = std.fmt.allocPrint(ctx.alloc, "{s}/api/status", .{ctx.prefix}) catch {
            ctx.mutex.lock();
            ctx.found.append(ctx.alloc, .{ .ip = ip, .summary = summary }) catch ctx.alloc.free(summary);
            ctx.mutex.unlock();
            continue;
        };
        defer ctx.alloc.free(status_path);
        if (probeHttp(ctx.alloc, ip, ctx.port, status_path, ctx.auth)) |status_resp| {
            defer ctx.alloc.free(status_resp);
            switch (probeStatusCode(status_resp) orelse 0) {
                200 => {
                    const body = probeBody(status_resp);
                    const state = jsonStringField(ctx.alloc, body, "cameraState");
                    const facing = jsonStringField(ctx.alloc, body, "facing");
                    defer if (state) |s| ctx.alloc.free(s);
                    defer if (facing) |s| ctx.alloc.free(s);
                    ctx.alloc.free(summary);
                    summary = std.fmt.allocPrint(ctx.alloc, "cameraState={s} facing={s}", .{ state orelse "?", facing orelse "?" }) catch ctx.alloc.dupe(u8, "Camera Agent") catch continue;
                },
                401 => {
                    ctx.alloc.free(summary);
                    summary = ctx.alloc.dupe(u8, "Camera Agent (auth required)") catch continue;
                },
                else => {},
            }
        }
        ctx.mutex.lock();
        ctx.found.append(ctx.alloc, .{ .ip = ip, .summary = summary }) catch ctx.alloc.free(summary);
        ctx.mutex.unlock();
    }
}

fn cmdAuthDiscover(alloc: Allocator, cfg: *const Config, args: []const []const u8) u8 {
    var port: u16 = cfg.port;
    if (flagValue(args, "--port")) |p| {
        port = std.fmt.parseInt(u16, p, 10) catch {
            errOut(alloc, "camera-agent: invalid --port '{s}'.\n", .{p});
            return usage_exit;
        };
    }

    var network: u32 = 0;
    var host_count: u32 = 0;
    if (flagValue(args, "--subnet")) |subnet_raw| {
        const slash = std.mem.indexOfScalar(u8, subnet_raw, '/');
        const ip_part = if (slash) |s| subnet_raw[0..s] else subnet_raw;
        const prefix_len: u32 = if (slash) |s|
            std.fmt.parseInt(u32, subnet_raw[s + 1 ..], 10) catch {
                errOut(alloc, "camera-agent: invalid --subnet '{s}' (want e.g. 192.168.1.0/24).\n", .{subnet_raw});
                return usage_exit;
            }
        else
            32;
        const ip = parseIpv4(ip_part) orelse {
            errOut(alloc, "camera-agent: invalid --subnet '{s}' (want e.g. 192.168.1.0/24).\n", .{subnet_raw});
            return usage_exit;
        };
        if (prefix_len < 16 or prefix_len > 32) {
            errOut(alloc, "camera-agent: --subnet prefix must be /16../32 (kept small on purpose).\n", .{});
            return usage_exit;
        }
        const mask: u32 = if (prefix_len == 32) 0xFFFF_FFFF else (@as(u32, 0xFFFF_FFFF) << @intCast(32 - prefix_len));
        network = ipToU32(ip) & mask;
        host_count = if (prefix_len >= 31) (@as(u32, 1) << @intCast(32 - prefix_len)) else ((@as(u32, 1) << @intCast(32 - prefix_len)) - 2);
        if (prefix_len < 31) network += 1; // skip network address
    } else {
        const local = localIpv4(alloc) orelse {
            errOut(alloc, "camera-agent: cannot determine the local network. Pass --subnet, e.g. --subnet 192.168.1.0/24.\n", .{});
            return fail_exit;
        };
        network = (ipToU32(local) & 0xFFFF_FF00) + 1;
        host_count = 254;
    }

    const hosts = alloc.alloc([4]u8, host_count) catch return fail_exit;
    defer alloc.free(hosts);
    for (hosts, 0..) |*h, i| h.* = u32ToIp(network + @as(u32, @intCast(i)));

    const auth: ?[]u8 = if (cfg.user) |u| basicAuthHeader(alloc, u, cfg.pass orelse "") catch null else null;
    defer if (auth) |a| alloc.free(a);

    const first = u32ToIp(network);
    const last = u32ToIp(network + host_count - 1);
    out(alloc, "Scanning {d}.{d}.{d}.{d}..{d}.{d}.{d}.{d} port {d} ...\n", .{ first[0], first[1], first[2], first[3], last[0], last[1], last[2], last[3], port });

    var ctx = DiscoverCtx{ .alloc = alloc, .hosts = hosts, .port = port, .prefix = cfg.prefix, .auth = auth };
    defer {
        for (ctx.found.items) |f| alloc.free(f.summary);
        ctx.found.deinit(alloc);
    }
    const worker_count = @min(@as(usize, 32), hosts.len);
    var threads: std.ArrayList(std.Thread) = .empty;
    defer threads.deinit(alloc);
    var spawned: usize = 0;
    while (spawned < worker_count) : (spawned += 1) {
        const t = std.Thread.spawn(.{}, discoverWorker, .{&ctx}) catch break;
        threads.append(alloc, t) catch break;
    }
    if (threads.items.len == 0) {
        discoverWorker(&ctx); // fall back to sequential probing
    }
    for (threads.items) |t| t.join();

    if (ctx.found.items.len == 0) {
        out(alloc, "No devices found. Check the app is running with HTTP enabled, or try --subnet/--port.\n", .{});
        return 0;
    }
    std.mem.sort(Found, ctx.found.items, {}, struct {
        fn lessThan(_: void, a: Found, b: Found) bool {
            return ipToU32(a.ip) < ipToU32(b.ip);
        }
    }.lessThan);
    out(alloc, "Found {d} device(s):\n", .{ctx.found.items.len});
    for (ctx.found.items) |f| {
        out(alloc, "  {d}.{d}.{d}.{d}:{d}  {s}\n", .{ f.ip[0], f.ip[1], f.ip[2], f.ip[3], port, f.summary });
    }
    const f0 = ctx.found.items[0].ip;
    out(alloc, "Next: camera-agent auth login --host {d}.{d}.{d}.{d}\n", .{ f0[0], f0[1], f0[2], f0[3] });
    return 0;
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

pub fn main() u8 {
    var gpa_state = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const alloc = gpa_state.allocator();

    const argv = std.process.argsAlloc(alloc) catch return fail_exit;
    defer std.process.argsFree(alloc, argv);
    const args = argv[1..];

    // Global flags come before the command token.
    var cfg = Config{};
    defer cfg.deinit(alloc);
    loadConfigFile(alloc, &cfg);
    applyEnv(alloc, &cfg);

    var i: usize = 0;
    var command: ?[]const u8 = null;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            out(alloc, "{s}", .{main_help});
            return 0;
        } else if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-V")) {
            out(alloc, "camera-agent {s}\n", .{build_options.version});
            return 0;
        } else if (std.mem.eql(u8, a, "--host")) {
            if (i + 1 >= args.len) return usageError(alloc, "--host needs a value.", .{});
            i += 1;
            var port = cfg.port;
            const host = splitHostPort(alloc, args[i], &port) catch return usageError(alloc, "invalid --host '{s}'.", .{args[i]});
            if (cfg.host) |old| alloc.free(old);
            cfg.host = host;
            cfg.port = port;
        } else if (std.mem.eql(u8, a, "--port")) {
            if (i + 1 >= args.len) return usageError(alloc, "--port needs a value.", .{});
            i += 1;
            cfg.port = std.fmt.parseInt(u16, args[i], 10) catch return usageError(alloc, "invalid --port '{s}'.", .{args[i]});
        } else if (std.mem.eql(u8, a, "--prefix")) {
            if (i + 1 >= args.len) return usageError(alloc, "--prefix needs a value.", .{});
            i += 1;
            if (cfg.prefix.len > 0) alloc.free(cfg.prefix);
            cfg.prefix = normalizePrefix(alloc, args[i]) catch @constCast("");
        } else if (std.mem.startsWith(u8, a, "-")) {
            return usageError(alloc, "unknown option '{s}'.", .{a});
        } else {
            command = a;
            i += 1;
            break;
        }
    }
    const cmd = command orelse {
        out(alloc, "{s}", .{main_help});
        return 0;
    };
    const rest = args[i..];

    if (std.mem.eql(u8, cmd, "version")) {
        if (hasHelpFlag(rest)) {
            printCommandHelp(alloc, "version");
            return 0;
        }
        out(alloc, "camera-agent {s}\n", .{build_options.version});
        return 0;
    } else if (std.mem.eql(u8, cmd, "guide")) {
        if (hasHelpFlag(rest)) {
            printCommandHelp(alloc, "guide");
            return 0;
        }
        out(alloc, "{s}", .{guide_text});
        return 0;
    } else if (std.mem.eql(u8, cmd, "auth")) {
        if (rest.len == 0 or hasHelpFlag(rest[0..1])) {
            printCommandHelp(alloc, "auth");
            return if (rest.len == 0) usage_exit else 0;
        }
        const sub = rest[0];
        const sub_args = rest[1..];
        if (std.mem.eql(u8, sub, "discover")) {
            if (hasHelpFlag(sub_args)) {
                printCommandHelp(alloc, "auth");
                return 0;
            }
            return cmdAuthDiscover(alloc, &cfg, sub_args);
        } else if (std.mem.eql(u8, sub, "login")) {
            if (hasHelpFlag(sub_args)) {
                printCommandHelp(alloc, "auth");
                return 0;
            }
            return cmdAuthLogin(alloc, &cfg, sub_args);
        } else if (std.mem.eql(u8, sub, "status")) {
            if (hasHelpFlag(sub_args)) {
                printCommandHelp(alloc, "auth");
                return 0;
            }
            return cmdAuthStatus(alloc, &cfg);
        } else if (std.mem.eql(u8, sub, "logout")) {
            if (hasHelpFlag(sub_args)) {
                printCommandHelp(alloc, "auth");
                return 0;
            }
            return cmdAuthLogout(alloc);
        }
        return usageError(alloc, "unknown auth command '{s}'.", .{sub});
    } else if (std.mem.eql(u8, cmd, "status")) {
        if (hasHelpFlag(rest)) {
            printCommandHelp(alloc, "status");
            return 0;
        }
        return cmdStatus(alloc, &cfg);
    } else if (std.mem.eql(u8, cmd, "snapshot")) {
        if (hasHelpFlag(rest)) {
            printCommandHelp(alloc, "snapshot");
            return 0;
        }
        return cmdSnapshot(alloc, &cfg, rest);
    } else if (std.mem.eql(u8, cmd, "config")) {
        if (rest.len == 0) {
            printCommandHelp(alloc, "config");
            return usage_exit;
        }
        if (hasHelpFlag(rest[0..1])) {
            printCommandHelp(alloc, "config");
            return 0;
        }
        const sub = rest[0];
        const sub_args = rest[1..];
        if (std.mem.eql(u8, sub, "get")) {
            if (hasHelpFlag(sub_args)) {
                printCommandHelp(alloc, "config");
                return 0;
            }
            return cmdConfigGet(alloc, &cfg);
        } else if (std.mem.eql(u8, sub, "set")) {
            if (hasHelpFlag(sub_args)) {
                printCommandHelp(alloc, "config");
                return 0;
            }
            return cmdConfigSet(alloc, &cfg, sub_args);
        }
        return usageError(alloc, "unknown config command '{s}'.", .{sub});
    } else if (std.mem.eql(u8, cmd, "warmup")) {
        if (hasHelpFlag(rest)) {
            printCommandHelp(alloc, "warmup");
            return 0;
        }
        return cmdWarmup(alloc, &cfg, rest);
    }
    return usageError(alloc, "unknown command '{s}'.", .{cmd});
}
