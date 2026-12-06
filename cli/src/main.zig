// camera-agent — command line client for Android Camera Agent devices.
//
// Talks to a device over its HTTP API.
// Pure Zig std, zero external dependencies.
//
// Command layout (a `guide` command plus an `auth` group with
// login/status/logout) is inspired by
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
    /// Normalized device base URL, e.g. "http://100.101.102.158:8080"
    /// or "http://100.101.102.158:8080/cam" (path part = path prefix).
    /// Never carries userinfo and never ends with '/'.
    endpoint: ?[]u8 = null,
    user: ?[]u8 = null,
    pass: ?[]u8 = null,

    fn deinit(self: *Config, alloc: Allocator) void {
        if (self.endpoint) |v| alloc.free(v);
        if (self.user) |v| alloc.free(v);
        if (self.pass) |v| alloc.free(v);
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

fn percentDecode(alloc: Allocator, s: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch {
                try list.append(alloc, s[i]);
                continue;
            };
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch {
                try list.append(alloc, s[i]);
                continue;
            };
            try list.append(alloc, hi * 16 + lo);
            i += 2;
        } else {
            try list.append(alloc, s[i]);
        }
    }
    return list.toOwnedSlice(alloc);
}

const ParsedEndpoint = struct {
    /// Normalized base URL without userinfo and without trailing '/'.
    endpoint: []u8,
    user: ?[]u8 = null,
    pass: ?[]u8 = null,

    fn deinit(self: *ParsedEndpoint, alloc: Allocator) void {
        // A parsed endpoint is never empty; len 0 means ownership was
        // already moved into a Config by applyParsedEndpoint.
        if (self.endpoint.len > 0) alloc.free(self.endpoint);
        if (self.user) |v| alloc.free(v);
        if (self.pass) |v| alloc.free(v);
    }
};

/// Parse a device endpoint into a normalized base URL.
///
/// Accepted forms:
///   http://100.101.102.158:8080        https://host:8443
///   http://100.101.102.158:8080/cam    (path = device path prefix)
///   100.101.102.158:8080/cam           (scheme defaults to http)
///   100.101.102.158                    (port defaults to 8080)
///   http://user:pass@host:8080/cam     (userinfo becomes credentials)
/// Trailing slashes on the path are dropped. Query strings and
/// fragments are rejected: an endpoint is a base URL, not a full
/// request URL.
fn parseEndpoint(alloc: Allocator, raw: []const u8) !ParsedEndpoint {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return error.InvalidEndpoint;
    for (s) |c| {
        if (c <= ' ' or c == 0x7f) return error.InvalidEndpoint;
    }
    if (std.mem.indexOfAny(u8, s, "?#") != null) return error.InvalidEndpoint;

    var scheme: []const u8 = "http";
    var rest = s;
    if (std.mem.indexOf(u8, s, "://")) |idx| {
        const given = s[0..idx];
        if (std.ascii.eqlIgnoreCase(given, "http")) {
            scheme = "http";
        } else if (std.ascii.eqlIgnoreCase(given, "https")) {
            scheme = "https";
        } else {
            return error.InvalidEndpoint;
        }
        rest = s[idx + 3 ..];
    }

    // Authority ends at the first '/'; the remainder is the path prefix.
    var authority = rest;
    var path: []const u8 = "";
    if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        authority = rest[0..slash];
        path = rest[slash..];
    }
    while (path.len > 0 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];

    var result = ParsedEndpoint{ .endpoint = undefined };
    errdefer result.deinit(alloc);

    // Optional userinfo: user[:pass]@host
    var hostport = authority;
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        const userinfo = authority[0..at];
        hostport = authority[at + 1 ..];
        if (userinfo.len == 0) return error.InvalidEndpoint;
        if (std.mem.indexOfScalar(u8, userinfo, ':')) |colon| {
            result.user = try percentDecode(alloc, userinfo[0..colon]);
            result.pass = try percentDecode(alloc, userinfo[colon + 1 ..]);
        } else {
            result.user = try percentDecode(alloc, userinfo);
        }
    }

    // Host and port.
    var host: []const u8 = hostport;
    var port: u16 = default_port;
    var bracketed = false;
    if (hostport.len > 0 and hostport[0] == '[') {
        const close = std.mem.indexOfScalar(u8, hostport, ']') orelse return error.InvalidEndpoint;
        host = hostport[1..close];
        bracketed = true;
        const tail = hostport[close + 1 ..];
        if (tail.len > 0) {
            if (tail[0] != ':') return error.InvalidEndpoint;
            port = std.fmt.parseInt(u16, tail[1..], 10) catch return error.InvalidEndpoint;
        }
    } else if (std.mem.count(u8, hostport, ":") == 1) {
        const colon = std.mem.indexOfScalar(u8, hostport, ':').?;
        host = hostport[0..colon];
        port = std.fmt.parseInt(u16, hostport[colon + 1 ..], 10) catch return error.InvalidEndpoint;
    }
    // Multiple colons without brackets: bare IPv6 host, default port.
    if (host.len == 0 or port == 0) return error.InvalidEndpoint;
    for (host) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_' or c == ':' or c == '%';
        if (!ok) return error.InvalidEndpoint;
    }

    result.endpoint = if (bracketed or std.mem.indexOfScalar(u8, host, ':') != null)
        try std.fmt.allocPrint(alloc, "{s}://[{s}]:{d}{s}", .{ scheme, host, port, path })
    else
        try std.fmt.allocPrint(alloc, "{s}://{s}:{d}{s}", .{ scheme, host, port, path });
    return result;
}

/// Apply a parsed endpoint to cfg, moving ownership. Credentials from
/// the endpoint's userinfo fill in only where cfg has none yet.
fn applyParsedEndpoint(cfg: *Config, alloc: Allocator, parsed: *ParsedEndpoint) void {
    if (cfg.endpoint) |old| alloc.free(old);
    cfg.endpoint = parsed.endpoint;
    parsed.endpoint = @constCast("");
    if (cfg.user == null) {
        cfg.user = parsed.user;
        parsed.user = null;
    }
    if (cfg.pass == null) {
        cfg.pass = parsed.pass;
        parsed.pass = null;
    }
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

    if (obj.get("user")) |v| if (v == .string) {
        cfg.user = alloc.dupe(u8, v.string) catch null;
    };
    if (obj.get("pass")) |v| if (v == .string) {
        cfg.pass = alloc.dupe(u8, v.string) catch null;
    };

    if (obj.get("endpoint")) |v| if (v == .string) {
        if (parseEndpoint(alloc, v.string)) |ep| {
            var owned = ep;
            applyParsedEndpoint(cfg, alloc, &owned);
            owned.deinit(alloc);
            return;
        } else |_| {}
    };

    // Legacy format {host, port, prefix}: compose an endpoint so old
    // configs keep working; the next `auth login` rewrites the file
    // in the new format.
    const host_v = obj.get("host") orelse return;
    if (host_v != .string or host_v.string.len == 0) return;
    var port: u16 = default_port;
    if (obj.get("port")) |v| if (v == .integer) {
        if (v.integer > 0 and v.integer <= 65535) port = @intCast(v.integer);
    };
    var prefix: []u8 = alloc.dupe(u8, "") catch return;
    defer alloc.free(prefix);
    if (obj.get("prefix")) |v| if (v == .string) {
        alloc.free(prefix);
        prefix = normalizePrefix(alloc, v.string) catch alloc.dupe(u8, "") catch return;
    };
    const host = host_v.string;
    const composed = if (std.mem.indexOfScalar(u8, host, ':') != null and host[0] != '[')
        std.fmt.allocPrint(alloc, "http://[{s}]:{d}{s}", .{ host, port, prefix }) catch return
    else
        std.fmt.allocPrint(alloc, "http://{s}:{d}{s}", .{ host, port, prefix }) catch return;
    defer alloc.free(composed);
    if (parseEndpoint(alloc, composed)) |ep| {
        var owned = ep;
        applyParsedEndpoint(cfg, alloc, &owned);
        owned.deinit(alloc);
    } else |_| {}
}

fn applyEnv(alloc: Allocator, cfg: *Config) void {
    if (std.process.getEnvVarOwned(alloc, "CAMERA_AGENT_ENDPOINT")) |raw| {
        defer alloc.free(raw);
        if (parseEndpoint(alloc, raw)) |ep| {
            var owned = ep;
            applyParsedEndpoint(cfg, alloc, &owned);
            owned.deinit(alloc);
        } else |_| {
            errOut(alloc, "camera-agent: ignoring invalid CAMERA_AGENT_ENDPOINT '{s}' (want e.g. http://100.101.102.158:8080).\n", .{raw});
        }
    } else |_| {}
    if (std.process.getEnvVarOwned(alloc, "CAMERA_AGENT_USER")) |u| {
        if (cfg.user) |old| alloc.free(old);
        cfg.user = u;
    } else |_| {}
    if (std.process.getEnvVarOwned(alloc, "CAMERA_AGENT_PASS")) |p| {
        if (cfg.pass) |old| alloc.free(old);
        cfg.pass = p;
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

    const endpoint_e = try jsonEscape(alloc, cfg.endpoint orelse "");
    defer alloc.free(endpoint_e);

    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(alloc);
    try list.print(alloc, "{{\n  \"endpoint\": \"{s}\",\n", .{endpoint_e});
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
        try list.print(alloc, "  \"pass\": \"{s}\"\n", .{e});
    } else {
        try list.appendSlice(alloc, "  \"pass\": null\n");
    }
    try list.appendSlice(alloc, "}\n");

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
    NoEndpoint,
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
    const endpoint = cfg.endpoint orelse return error.NoEndpoint;
    // Endpoint already carries scheme, host, port and any path prefix;
    // request paths always start with '/'.
    const url = try std.fmt.allocPrint(alloc, "{s}{s}", .{ endpoint, path });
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
        error.NoEndpoint => errOut(alloc, "camera-agent: no device configured. Run `camera-agent auth login` (interactive) or `camera-agent auth login <endpoint>`.\n", .{}),
        error.ConnectFailed => errOut(alloc, "camera-agent: cannot connect to {s}. Is the app running with HTTP enabled, and reachable from here?\n", .{cfg.endpoint orelse "?"}),
        error.RequestFailed => errOut(alloc, "camera-agent: request to {s} failed mid-flight. Check the device and try again.\n", .{cfg.endpoint orelse "?"}),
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
    \\  camera-agent [--endpoint <url>] <command> [options]
    \\
    \\Commands:
    \\  guide                     Quick-start guide
    \\  auth login                Log in to a device and save the config
    \\  auth status               Show saved config and test the connection
    \\  auth logout               Forget the saved config
    \\  status                    Show device status
    \\  snapshot [-o <file>] [camera options]
    \\                            Capture a JPEG snapshot
    \\  video [-o <file>] [--duration <s>] [--frames <n>] [camera options]
    \\                            Record an MJPEG video clip
    \\  config get                Show camera configuration
    \\  config set [options]      Change camera configuration
    \\  warmup [--duration <s>]   Wake the camera up
    \\  version                   Print the CLI version
    \\
    \\Global options (before the command):
    \\  --endpoint <url>          Device base URL (overrides config/env), e.g.
    \\                            http://100.101.102.158:8080 — include the
    \\                            device path prefix in the URL if it has one,
    \\                            e.g. http://100.101.102.158:8080/cam
    \\
    \\Config: ~/.config/camera-agent/config.json, written by `auth login`.
    \\Environment: CAMERA_AGENT_ENDPOINT, CAMERA_AGENT_USER, CAMERA_AGENT_PASS.
    \\
    \\Run `camera-agent <command> --help` for command-specific help.
    \\
;

const guide_text =
    \\camera-agent quick start
    \\==================
    \\
    \\1. Install Android Camera Agent on a spare phone, grant camera
    \\   permission, and enable the HTTP service in the app. Note the
    \\   device endpoint (its base URL: IP, port — default 8080 — and
    \\   path prefix if you set one) and its credentials, if any.
    \\
    \\2. Log in (verifies the connection, then saves the config).
    \\   Interactive — prompts for endpoint, username and password:
    \\     camera-agent auth login
    \\   Or with parameters:
    \\     camera-agent auth login http://100.101.102.158:8080
    \\     camera-agent auth login http://100.101.102.158:8080/cam --user admin
    \\   The endpoint is the device base URL; when the device uses a
    \\   path prefix, include it in the URL (the /cam above). Bare
    \\   forms like 100.101.102.158:8080/cam or just 100.101.102.158
    \\   work too. The password is prompted without echo when needed.
    \\   Devices without credentials: leave the username empty.
    \\
    \\3. Everyday commands:
    \\     camera-agent status                       device & camera status
    \\     camera-agent snapshot                     save a JPEG photo
    \\     camera-agent snapshot -o door.jpg         ... to a chosen file
    \\     camera-agent snapshot --facing back --width 1920 --quality 90
    \\                                               one-off settings for this shot only
    \\     camera-agent video                        record 10s of MJPEG video
    \\     camera-agent video --duration 30 -o clip.mjpeg
    \\     camera-agent video --frames 100 --fps 10 --quality 70
    \\     camera-agent config get                   current camera settings
    \\     camera-agent config set --facing front    switch lens
    \\     camera-agent config set --width 1280 --height 720 --fps 15 --quality 80
    \\     camera-agent warmup --duration 10         wake the camera for 10s
    \\
    \\4. Housekeeping:
    \\     camera-agent auth status                  check config + connection
    \\     camera-agent auth logout                  forget the saved config
    \\
    \\Config lives in ~/.config/camera-agent/config.json (mode 0600).
    \\CAMERA_AGENT_ENDPOINT / CAMERA_AGENT_USER / CAMERA_AGENT_PASS and
    \\the global --endpoint flag override it for one-off use.
    \\Run `camera-agent --help` for the full list.
    \\
;

fn printCommandHelp(alloc: Allocator, cmd: []const u8) void {
    const text: []const u8 = if (std.mem.eql(u8, cmd, "guide"))
        "Usage: camera-agent guide\n\nPrint the quick-start guide.\n"
    else if (std.mem.eql(u8, cmd, "auth"))
        \\Usage: camera-agent auth <login|status|logout> [options]
        \\
        \\  login [endpoint] [--user <name>] [--pass <pw>]
        \\      Log in to a device: verify against /api/status, then save
        \\      ~/.config/camera-agent/config.json (saved only on success).
        \\      The endpoint is the device base URL, including its path
        \\      prefix if it has one, e.g. http://100.101.102.158:8080/cam
        \\      Bare forms work too: 100.101.102.158:8080/cam, 100.101.102.158
        \\      (default port 8080), or with credentials in the URL:
        \\      http://admin:secret@100.101.102.158:8080
        \\      Interactive: run with no arguments in a terminal and it
        \\      prompts for endpoint, username (empty = no auth) and
        \\      password (no echo). Parameters and prompts mix: give
        \\      --user without --pass and the password is prompted.
        \\  status   Show saved config and test the connection.
        \\  logout   Delete the saved config.
        \\
    else if (std.mem.eql(u8, cmd, "status"))
        "Usage: camera-agent status\n\nShow device status from GET /api/status.\n"
    else if (std.mem.eql(u8, cmd, "snapshot"))
        \\Usage: camera-agent snapshot [-o <file>] [--facing front|back]
        \\                         [--width <n>] [--height <n>] [--fps <n>]
        \\                         [--quality <n>] [--rotation <deg>]
        \\

        \\Capture a JPEG via GET /snapshot.jpg. Default file:
        \\snapshot-<timestamp>.jpg
        \\

        \\Camera options are temporary: they apply to this capture
        \\only and do not change the device configuration (use
        \\`config set` for lasting changes).
        \\Example: camera-agent snapshot -o door.jpg --facing back --width 1920 --height 1080 --quality 90
        \\

    else if (std.mem.eql(u8, cmd, "config"))
        \\Usage: camera-agent config get
        \\       camera-agent config set [--facing front|back] [--width <n>] [--height <n>]
        \\                         [--fps <n>] [--quality <n>] [--rotation <deg>]
        \\
        \\`set` sends only the fields you give (POST /api/camera).
        \\
    else if (std.mem.eql(u8, cmd, "video"))
        \\Usage: camera-agent video [-o <file>] [--duration <seconds>]
        \\                         [--frames <n>] [--facing front|back]
        \\                         [--width <n>] [--height <n>] [--fps <n>]
        \\                         [--quality <n>] [--rotation <deg>]
        \\

        \\Record the MJPEG stream (GET /video.mjpeg) to a file.
        \\Default: 10 seconds to video-<timestamp>.mjpeg. Recording
        \\stops at whichever of --duration / --frames comes first.
        \\The file is a standard MJPEG stream (playable in VLC etc.).
        \\Camera options are temporary, as with snapshot.
        \\Example: camera-agent video --duration 30 --facing back --quality 70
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

fn requireEndpoint(alloc: Allocator, cfg: *const Config) bool {
    if (cfg.endpoint != null) return true;
    errOut(alloc, "camera-agent: no device configured. Run `camera-agent auth login` (interactive) or `camera-agent auth login <endpoint>`.\n", .{});
    return false;
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

fn cmdStatus(alloc: Allocator, cfg: *const Config) u8 {
    if (!requireEndpoint(alloc, cfg)) return fail_exit;
    const res = httpRequest(alloc, cfg, .GET, "/api/status", null) catch |e| return reportHttpError(alloc, cfg, e);
    defer alloc.free(res.body);
    if (!checkStatus(alloc, &res)) return fail_exit;
    if (!printJsonScalars(alloc, res.body)) {
        out(alloc, "{s}\n", .{std.mem.trim(u8, res.body, " \t\r\n")});
    }
    return 0;
}

/// Build a POST /api/camera JSON body from the camera config flags
/// (--facing/--width/--height/--fps/--quality/--rotation) present in
/// `args`. Returns null when no config flag is given. Shared by
/// `config set` and `snapshot`.
/// Build temporary camera settings as a query string
/// (facing=front&targetWidth=1920&...) from the shared camera
/// flags, or null when none were given. Same validation as
/// buildCameraBody; the device applies these to one request only.
fn buildCameraQuery(alloc: Allocator, args: []const []const u8) !?[]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var first = true;

    if (flagValue(args, "--facing")) |facing| {
        if (!std.mem.eql(u8, facing, "front") and !std.mem.eql(u8, facing, "back")) {
            errOut(alloc, "camera-agent: --facing must be 'front' or 'back'.\n", .{});
            return error.Usage;
        }
        try list.print(alloc, "facing={s}", .{facing});
        first = false;
    }
    const fields = .{
        .{ "--width", "targetWidth", 16, 16384 },
        .{ "--height", "targetHeight", 16, 16384 },
        .{ "--fps", "targetFps", 1, 240 },
        .{ "--quality", "jpegQuality", 10, 100 },
        .{ "--rotation", "rotationOffset", -360, 360 },
    };
    inline for (fields) |f| {
        if (try parseIntFlag(alloc, args, f[0], f[2], f[3])) |v| {
            if (!first) try list.append(alloc, '&');
            first = false;
            try list.print(alloc, "{s}={d}", .{ f[1], v });
        }
    }
    if (first) {
        list.deinit(alloc);
        return null;
    }
    return try list.toOwnedSlice(alloc);
}

fn buildCameraBody(alloc: Allocator, args: []const []const u8) !?[]u8 {
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(alloc);
    try body.append(alloc, '{');
    var first = true;
    const addField = struct {
        fn call(a: Allocator, list: *std.ArrayList(u8), is_first: *bool, comptime fmt: []const u8, vals: anytype) !void {
            if (!is_first.*) try list.append(a, ',');
            is_first.* = false;
            try list.print(a, fmt, vals);
        }
    }.call;

    if (flagValue(args, "--facing")) |facing_raw| {
        const facing = if (std.ascii.eqlIgnoreCase(facing_raw, "front"))
            "front"
        else if (std.ascii.eqlIgnoreCase(facing_raw, "back"))
            "back"
        else {
            errOut(alloc, "camera-agent: --facing must be 'front' or 'back'.\n", .{});
            return error.Usage;
        };
        try addField(alloc, &body, &first, "\"facing\":\"{s}\"", .{facing});
    }
    const fields = .{
        .{ "--width", "targetWidth", 16, 16384 },
        .{ "--height", "targetHeight", 16, 16384 },
        .{ "--fps", "targetFps", 1, 240 },
        .{ "--quality", "jpegQuality", 10, 100 },
        .{ "--rotation", "rotationOffset", -360, 360 },
    };
    inline for (fields) |f| {
        const v = try parseIntFlag(alloc, args, f[0], f[2], f[3]);
        if (v) |value| {
            try addField(alloc, &body, &first, "\"{s}\":{d}", .{ f[1], value });
        }
    }
    if (first) {
        body.deinit(alloc);
        return null;
    }
    try body.append(alloc, '}');
    return try body.toOwnedSlice(alloc);
}

/// Reject unknown capture options so a typo'd flag fails loudly
/// instead of silently taking a photo with the old settings.
fn validateCaptureArgs(alloc: Allocator, args: []const []const u8, comptime allow_video_flags: bool) bool {
    const known = if (allow_video_flags)
        [_][]const u8{ "-o", "--output", "--duration", "--frames", "--facing", "--width", "--height", "--fps", "--quality", "--rotation" }
    else
        [_][]const u8{ "-o", "--output", "--facing", "--width", "--height", "--fps", "--quality", "--rotation" };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        var is_known = false;
        for (known) |k| {
            if (std.mem.eql(u8, a, k)) {
                is_known = true;
                break;
            }
        }
        if (!is_known) {
            errOut(alloc, "camera-agent: unknown option '{s}'. Run `camera-agent {s} --help`.\n", .{ a, if (allow_video_flags) "video" else "snapshot" });
            return false;
        }
        if (i + 1 >= args.len) {
            errOut(alloc, "camera-agent: {s} needs a value.\n", .{a});
            return false;
        }
        i += 1; // skip the flag's value
    }
    return true;
}

fn cmdSnapshot(alloc: Allocator, cfg: *const Config, args: []const []const u8) u8 {
    if (!requireEndpoint(alloc, cfg)) return fail_exit;
    if (!validateCaptureArgs(alloc, args, false)) return usage_exit;
    const out_path_owned: ?[]u8 = if (flagValue(args, "-o") == null and flagValue(args, "--output") == null)
        timestampName(alloc, "snapshot", "jpg") catch null
    else
        null;
    defer if (out_path_owned) |p| alloc.free(p);
    const out_path = flagValue(args, "-o") orelse flagValue(args, "--output") orelse out_path_owned orelse "snapshot.jpg";

    // Optional camera options ride along as query parameters: the
    // device applies them to this capture only and keeps its stored
    // configuration untouched.
    const query = buildCameraQuery(alloc, args) catch return usage_exit;
    defer if (query) |q| alloc.free(q);
    const path = if (query) |q|
        std.fmt.allocPrint(alloc, "/snapshot.jpg?{s}", .{q}) catch return fail_exit
    else
        alloc.dupe(u8, "/snapshot.jpg") catch return fail_exit;
    defer alloc.free(path);

    const res = httpRequest(alloc, cfg, .GET, path, null) catch |e| return reportHttpError(alloc, cfg, e);
    defer alloc.free(res.body);
    if (!checkStatus(alloc, &res)) return fail_exit;
    if (res.body.len < 2 or res.body[0] != 0xFF or res.body[1] != 0xD8) {
        errOut(alloc, "camera-agent: device did not return a JPEG image.\n", .{});
        return fail_exit;
    }
    return saveBytesReport(alloc, out_path, res.body, "Snapshot");
}

/// Record the MJPEG stream to a file for a bounded time/frame
/// count. The raw multipart stream is stored as-is (standard
/// MJPEG), counting frames by their boundary delimiters.
fn cmdVideo(alloc: Allocator, cfg: *const Config, args: []const []const u8) u8 {
    if (!requireEndpoint(alloc, cfg)) return fail_exit;
    if (!validateCaptureArgs(alloc, args, true)) return usage_exit;
    const duration = parseIntFlag(alloc, args, "--duration", 1, 3600) catch return usage_exit;
    const duration_s: u64 = @intCast(duration orelse 10);
    const frames_cap = parseIntFlag(alloc, args, "--frames", 1, 100000) catch return usage_exit;
    const out_path_owned: ?[]u8 = if (flagValue(args, "-o") == null and flagValue(args, "--output") == null)
        timestampName(alloc, "video", "mjpeg") catch null
    else
        null;
    defer if (out_path_owned) |p| alloc.free(p);
    const out_path = flagValue(args, "-o") orelse flagValue(args, "--output") orelse out_path_owned orelse "video.mjpeg";

    const query = buildCameraQuery(alloc, args) catch return usage_exit;
    defer if (query) |q| alloc.free(q);
    const path = if (query) |q|
        std.fmt.allocPrint(alloc, "/video.mjpeg?{s}", .{q}) catch return fail_exit
    else
        alloc.dupe(u8, "/video.mjpeg") catch return fail_exit;
    defer alloc.free(path);

    const endpoint = cfg.endpoint.?;
    const url = std.fmt.allocPrint(alloc, "{s}{s}", .{ endpoint, path }) catch return fail_exit;
    defer alloc.free(url);

    var headers_buf: [2]std.http.Header = undefined;
    var headers_len: usize = 0;
    var auth_value: ?[]u8 = null;
    defer if (auth_value) |v| alloc.free(v);
    if (cfg.user) |user| {
        auth_value = basicAuthHeader(alloc, user, cfg.pass orelse "") catch return fail_exit;
        headers_buf[headers_len] = .{ .name = "Authorization", .value = auth_value.? };
        headers_len += 1;
    }
    headers_buf[headers_len] = .{ .name = "Accept", .value = "multipart/x-mixed-replace, */*" };
    headers_len += 1;

    var client: std.http.Client = .{ .allocator = alloc };
    defer client.deinit();
    const uri = std.Uri.parse(url) catch return reportHttpError(alloc, cfg, error.RequestFailed);
    var req = client.request(.GET, uri, .{
        .keep_alive = false,
        .extra_headers = headers_buf[0..headers_len],
    }) catch return reportHttpError(alloc, cfg, error.ConnectFailed);
    defer req.deinit();
    req.sendBodiless() catch return reportHttpError(alloc, cfg, error.RequestFailed);

    var redirect_buf: [4096]u8 = undefined;
    var response = req.receiveHead(&redirect_buf) catch return reportHttpError(alloc, cfg, error.RequestFailed);
    if (response.head.status != .ok) {
        // Drain a little body for the error message, then report.
        var err_buf: [2048]u8 = undefined;
        const reader = response.reader(&err_buf);
        const body = reader.allocRemaining(alloc, .limited(8192)) catch &[_]u8{};
        defer if (body.len > 0) alloc.free(body);
        const res = HttpResult{ .status = @intFromEnum(response.head.status), .body = @constCast(body) };
        _ = checkStatus(alloc, &res);
        return fail_exit;
    }

    // Frame delimiter: "--" + boundary from the Content-Type.
    var boundary: []const u8 = "frameboundary";
    var header_it = response.head.iterateHeaders();
    while (header_it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
            if (std.mem.indexOf(u8, h.value, "boundary=")) |idx| {
                boundary = std.mem.trim(u8, h.value[idx + "boundary=".len..], " \"");
            }
        }
    }
    const delimiter = std.fmt.allocPrint(alloc, "--{s}", .{boundary}) catch return fail_exit;
    defer alloc.free(delimiter);

    const file = std.fs.cwd().createFile(out_path, .{ .truncate = true }) catch |e| {
        errOut(alloc, "camera-agent: cannot create {s}: {s}\n", .{ out_path, @errorName(e) });
        return fail_exit;
    };
    defer file.close();

    out(alloc, "Recording video to {s} (up to {d}s)...\n", .{ out_path, duration_s });

    var reader_buf: [4096]u8 = undefined;
    const reader = response.reader(&reader_buf);
    // Small reads: readSliceShort waits for a full buffer, so a big
    // chunk would overshoot the duration/frame limits on slow
    // streams. 1 KiB keeps the overshoot to about one frame.
    var chunk: [1024]u8 = undefined;
    var tail: std.ArrayList(u8) = .empty;
    defer tail.deinit(alloc);
    var frames: u64 = 0;
    var bytes_written: u64 = 0;
    const start_ms = std.time.milliTimestamp();
    const deadline_ms = start_ms + @as(i64, @intCast(duration_s)) * 1000;

    while (true) {
        if (std.time.milliTimestamp() >= deadline_ms) break;
        if (frames_cap) |cap| {
            if (frames >= @as(u64, @intCast(cap))) break;
        }
        const n = reader.readSliceShort(&chunk) catch break;
        if (n == 0) break;
        const data = chunk[0..n];
        file.writeAll(data) catch |e| {
            errOut(alloc, "camera-agent: write to {s} failed: {s}\n", .{ out_path, @errorName(e) });
            return fail_exit;
        };
        bytes_written += n;

        // Count delimiters across chunk boundaries: keep a tail of
        // the previous chunk so a split delimiter still counts, but
        // only count delimiters that complete in the new data.
        const prev_tail_len = tail.items.len;
        const combined_len = prev_tail_len + data.len;
        var combined = alloc.alloc(u8, combined_len) catch return fail_exit;
        defer alloc.free(combined);
        @memcpy(combined[0..prev_tail_len], tail.items);
        @memcpy(combined[prev_tail_len..], data);
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, combined, pos, delimiter)) |idx| {
            const completes_in_new_data = idx + delimiter.len > prev_tail_len;
            if (completes_in_new_data) {
                // A delimiter at the very start of the stream opens
                // the first frame; later ones follow a CRLF.
                if (idx == 0 and prev_tail_len == 0) {
                    frames += 1;
                } else if (idx >= 2 and combined[idx - 2] == '\r' and combined[idx - 1] == '\n') {
                    frames += 1;
                }
            }
            pos = idx + delimiter.len;
        }
        const keep = @min(delimiter.len + 2, combined.len);
        tail.clearRetainingCapacity();
        tail.appendSlice(alloc, combined[combined.len - keep ..]) catch return fail_exit;
    }

    const elapsed_s = @as(f64, @floatFromInt(std.time.milliTimestamp() - start_ms)) / 1000.0;
    if (frames == 0) {
        errOut(alloc, "camera-agent: no video frames received from the device.\n", .{});
        return fail_exit;
    }
    out(alloc, "Video saved: {s} ({d} frames, {d} bytes, {d:.1}s)\n", .{ out_path, frames, bytes_written, elapsed_s });
    return 0;
}

fn cmdConfigGet(alloc: Allocator, cfg: *const Config) u8 {
    if (!requireEndpoint(alloc, cfg)) return fail_exit;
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
    if (!requireEndpoint(alloc, cfg)) return fail_exit;

    const body = buildCameraBody(alloc, args) catch return usage_exit;
    const payload = body orelse {
        errOut(alloc, "camera-agent: nothing to set. Give at least one of --facing/--width/--height/--fps/--quality/--rotation.\n", .{});
        return usage_exit;
    };
    defer alloc.free(payload);

    const res = httpRequest(alloc, cfg, .POST, "/api/camera", payload) catch |e| return reportHttpError(alloc, cfg, e);
    defer alloc.free(res.body);
    if (!checkStatus(alloc, &res)) return fail_exit;
    out(alloc, "Camera updated:\n", .{});
    if (!printJsonScalars(alloc, res.body)) {
        out(alloc, "{s}\n", .{std.mem.trim(u8, res.body, " \t\r\n")});
    }
    return 0;
}

fn cmdWarmup(alloc: Allocator, cfg: *const Config, args: []const []const u8) u8 {
    if (!requireEndpoint(alloc, cfg)) return fail_exit;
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
    // Arguments: one optional positional endpoint plus --user/--pass.
    // Interactive prompts fill in whatever is missing (see below), so
    // parameters and prompts can be mixed freely.
    var endpoint_arg: ?[]const u8 = null;
    var user_arg: ?[]const u8 = null;
    var pass_arg: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--user")) {
            if (i + 1 >= args.len) return usageError(alloc, "--user needs a value.", .{});
            i += 1;
            user_arg = args[i];
        } else if (std.mem.eql(u8, a, "--pass")) {
            if (i + 1 >= args.len) return usageError(alloc, "--pass needs a value.", .{});
            i += 1;
            pass_arg = args[i];
        } else if (std.mem.eql(u8, a, "--host") or std.mem.eql(u8, a, "--port") or std.mem.eql(u8, a, "--prefix")) {
            return usageError(alloc, "{s} was replaced by the endpoint argument. Use e.g. `camera-agent auth login http://100.101.102.158:8080` (include the path prefix in the URL if the device has one).", .{a});
        } else if (std.mem.startsWith(u8, a, "-")) {
            return usageError(alloc, "unknown option '{s}'.", .{a});
        } else if (endpoint_arg == null) {
            endpoint_arg = a;
        } else {
            return usageError(alloc, "unexpected argument '{s}' (one endpoint only).", .{a});
        }
    }

    var cfg = Config{};
    defer cfg.deinit(alloc);
    const tty = stdinIsTty();
    var prompted_password = false;
    var interactive_endpoint = false;

    // Endpoint: argument > interactive prompt > configured base
    // (global --endpoint flag, CAMERA_AGENT_ENDPOINT, saved config).
    if (endpoint_arg) |raw| {
        var parsed = parseEndpoint(alloc, raw) catch
            return usageError(alloc, "invalid endpoint '{s}' (want e.g. http://100.101.102.158:8080 or http://100.101.102.158:8080/cam).", .{raw});
        applyParsedEndpoint(&cfg, alloc, &parsed);
        parsed.deinit(alloc);
    } else if (tty) {
        interactive_endpoint = true;
        const label = if (base.endpoint) |e|
            std.fmt.allocPrint(alloc, "Endpoint [{s}]: ", .{e}) catch return fail_exit
        else
            alloc.dupe(u8, "Endpoint: ") catch return fail_exit;
        defer alloc.free(label);
        const line = promptLine(alloc, label) catch return fail_exit;
        defer alloc.free(line);
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) {
            if (base.endpoint) |e| {
                cfg.endpoint = alloc.dupe(u8, e) catch return fail_exit;
            } else {
                return usageError(alloc, "endpoint is required (e.g. http://100.101.102.158:8080).", .{});
            }
        } else {
            var parsed = parseEndpoint(alloc, trimmed) catch
                return usageError(alloc, "invalid endpoint '{s}' (want e.g. http://100.101.102.158:8080 or http://100.101.102.158:8080/cam).", .{trimmed});
            applyParsedEndpoint(&cfg, alloc, &parsed);
            parsed.deinit(alloc);
        }
    } else if (base.endpoint) |e| {
        cfg.endpoint = alloc.dupe(u8, e) catch return fail_exit;
    } else {
        return usageError(alloc, "no endpoint given. Pass one, e.g. `camera-agent auth login http://100.101.102.158:8080`, or run in a terminal for interactive login.", .{});
    }

    // Username: --user > endpoint userinfo > prompt (interactive
    // endpoint) > configured base. An empty --user means "no auth".
    var user_from_base = false;
    if (user_arg) |u| {
        if (cfg.user) |old| alloc.free(old);
        cfg.user = if (u.len > 0) alloc.dupe(u8, u) catch return fail_exit else null;
    } else if (cfg.user != null) {
        // From endpoint userinfo.
    } else if (interactive_endpoint) {
        const line = promptLine(alloc, "Username (leave empty if no auth): ") catch return fail_exit;
        defer alloc.free(line);
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len > 0) cfg.user = alloc.dupe(u8, trimmed) catch return fail_exit;
    } else if (base.user) |u| {
        cfg.user = alloc.dupe(u8, u) catch return fail_exit;
        user_from_base = true;
    }

    // Password: --pass > endpoint userinfo > base (only when the
    // username also came from base) > prompt.
    if (pass_arg) |p| {
        if (cfg.pass) |old| alloc.free(old);
        cfg.pass = alloc.dupe(u8, p) catch return fail_exit;
    } else if (cfg.pass != null) {
        // From endpoint userinfo.
    } else if (user_from_base) {
        if (base.pass) |p| cfg.pass = alloc.dupe(u8, p) catch return fail_exit;
    }
    if (cfg.user != null and cfg.pass == null and tty) {
        cfg.pass = promptPassword(alloc, "Password: ") catch return fail_exit;
        prompted_password = true;
    }

    // Verify against /api/status; save only on success.
    var res = httpRequest(alloc, &cfg, .GET, "/api/status", null) catch |e| return reportHttpError(alloc, &cfg, e);
    if (res.status == 401 and tty and !prompted_password) {
        // Credentials were missing or stale: ask once and retry.
        alloc.free(res.body);
        if (cfg.user == null) {
            const line = promptLine(alloc, "Username: ") catch return fail_exit;
            defer alloc.free(line);
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            if (trimmed.len == 0) {
                errOut(alloc, "camera-agent: device returned 401 Unauthorized — this device needs a username and password.\n", .{});
                return fail_exit;
            }
            cfg.user = alloc.dupe(u8, trimmed) catch return fail_exit;
        }
        if (cfg.pass) |old| alloc.free(old);
        cfg.pass = promptPassword(alloc, "Password: ") catch return fail_exit;
        res = httpRequest(alloc, &cfg, .GET, "/api/status", null) catch |e| return reportHttpError(alloc, &cfg, e);
    }
    defer alloc.free(res.body);
    if (res.status == 401 and !tty) {
        errOut(alloc, "camera-agent: device returned 401 Unauthorized — pass credentials with --user/--pass or CAMERA_AGENT_USER/CAMERA_AGENT_PASS in non-interactive use.\n", .{});
        return fail_exit;
    }
    if (!checkStatus(alloc, &res)) return fail_exit;

    saveConfig(alloc, &cfg) catch |e| {
        errOut(alloc, "camera-agent: connected, but saving the config failed: {s}\n", .{@errorName(e)});
        return fail_exit;
    };
    const state = jsonStringField(alloc, res.body, "cameraState");
    defer if (state) |s| alloc.free(s);
    if (state) |s| {
        out(alloc, "Logged in to {s} (cameraState={s}). Config saved.\n", .{ cfg.endpoint.?, s });
    } else {
        out(alloc, "Logged in to {s}. Config saved.\n", .{cfg.endpoint.?});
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
    if (cfg.endpoint) |e| {
        out(alloc, "endpoint: {s}\n", .{e});
    } else {
        out(alloc, "endpoint: (none)\n", .{});
        errOut(alloc, "camera-agent: not logged in. Run `camera-agent auth login` (interactive) or `camera-agent auth login <endpoint>`.\n", .{});
        return fail_exit;
    }
    out(alloc, "user: {s}\n", .{cfg.user orelse "(none)"});
    out(alloc, "password: {s}\n", .{if (cfg.pass != null) "set" else "not set"});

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
        } else if (std.mem.eql(u8, a, "--endpoint")) {
            if (i + 1 >= args.len) return usageError(alloc, "--endpoint needs a value.", .{});
            i += 1;
            var parsed = parseEndpoint(alloc, args[i]) catch
                return usageError(alloc, "invalid --endpoint '{s}' (want e.g. http://100.101.102.158:8080 or http://100.101.102.158:8080/cam).", .{args[i]});
            applyParsedEndpoint(&cfg, alloc, &parsed);
            parsed.deinit(alloc);
        } else if (std.mem.eql(u8, a, "--host") or std.mem.eql(u8, a, "--port") or std.mem.eql(u8, a, "--prefix")) {
            return usageError(alloc, "{s} was replaced by --endpoint. Use e.g. --endpoint http://100.101.102.158:8080 (include the path prefix in the URL if the device has one).", .{a});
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
        if (std.mem.eql(u8, sub, "login")) {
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
    } else if (std.mem.eql(u8, cmd, "video")) {
        if (hasHelpFlag(rest)) {
            printCommandHelp(alloc, "video");
            return 0;
        }
        return cmdVideo(alloc, &cfg, rest);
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
