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

    /// Capture defaults from the config file's "override" object:
    /// shared fields plus per-command refinements. Edited by hand
    /// (or by an agent) in config.json; see `camera-agent guide`.
    ov_shared: CaptureOptions = .{},
    ov_photo: CaptureOptions = .{},
    ov_video: CaptureOptions = .{},
    ov_facing_shared: ?[]u8 = null,
    ov_facing_photo: ?[]u8 = null,
    ov_facing_video: ?[]u8 = null,
    /// Output-location defaults (override.out): a value ending
    /// in '/' is a directory for timestamped names, anything
    /// else is the exact file path.
    ov_out_shared: ?[]u8 = null,
    ov_out_photo: ?[]u8 = null,
    ov_out_video: ?[]u8 = null,
    /// Validation problem with the override object, if any. Only
    /// photo/video enforce it; other commands keep working.
    override_error: ?[]u8 = null,
    /// The override object re-serialized, so `auth login` rewriting
    /// the config file preserves it (even when currently invalid).
    override_raw: ?[]u8 = null,

    /// Selected profile name; null = the root (default) profile.
    /// The endpoint/user/pass/override fields above always hold
    /// the ACTIVE profile's values.
    profile_name: ?[]u8 = null,
    /// A profile was selected but is not in the config file.
    profile_missing: bool = false,
    /// Bookkeeping so rewriting the config file (auth login /
    /// logout) preserves everything it does not own: the root
    /// profile's stored fields, every named profile, and
    /// unknown top-level keys verbatim.
    root_endpoint: ?[]u8 = null,
    root_user: ?[]u8 = null,
    root_pass: ?[]u8 = null,
    root_override_raw: ?[]u8 = null,
    root_extra_raw: ?[]u8 = null,
    profiles: []ProfileEntry = &.{},

    fn deinit(self: *Config, alloc: Allocator) void {
        if (self.endpoint) |v| alloc.free(v);
        if (self.user) |v| alloc.free(v);
        if (self.pass) |v| alloc.free(v);
        if (self.ov_facing_shared) |v| alloc.free(v);
        if (self.ov_facing_photo) |v| alloc.free(v);
        if (self.ov_facing_video) |v| alloc.free(v);
        if (self.ov_out_shared) |v| alloc.free(v);
        if (self.ov_out_photo) |v| alloc.free(v);
        if (self.ov_out_video) |v| alloc.free(v);
        if (self.override_error) |v| alloc.free(v);
        if (self.override_raw) |v| alloc.free(v);
        if (self.profile_name) |v| alloc.free(v);
        if (self.root_endpoint) |v| alloc.free(v);
        if (self.root_user) |v| alloc.free(v);
        if (self.root_pass) |v| alloc.free(v);
        if (self.root_override_raw) |v| alloc.free(v);
        if (self.root_extra_raw) |v| alloc.free(v);
        for (self.profiles) |*pe| pe.deinit(alloc);
        if (self.profiles.len > 0) alloc.free(self.profiles);
    }
};

/// One named profile from the config file's "profiles" object.
/// endpoint/user/pass/override_raw mirror the root fields;
/// extra_raw preserves unknown keys inside the entry verbatim,
/// and raw_value preserves a non-object entry as-is.
const ProfileEntry = struct {
    name: []u8,
    endpoint: ?[]u8 = null,
    user: ?[]u8 = null,
    pass: ?[]u8 = null,
    override_raw: ?[]u8 = null,
    extra_raw: ?[]u8 = null,
    raw_value: ?[]u8 = null,

    fn deinit(self: *ProfileEntry, alloc: Allocator) void {
        alloc.free(self.name);
        if (self.endpoint) |v| alloc.free(v);
        if (self.user) |v| alloc.free(v);
        if (self.pass) |v| alloc.free(v);
        if (self.override_raw) |v| alloc.free(v);
        if (self.extra_raw) |v| alloc.free(v);
        if (self.raw_value) |v| alloc.free(v);
    }
};

fn validProfileName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (!std.ascii.isAlphanumeric(name[0])) return false;
    if (std.mem.indexOf(u8, name, "..") != null) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    }
    return true;
}

fn findProfile(cfg: *const Config, name: []const u8) ?*ProfileEntry {
    for (cfg.profiles) |*pe| {
        if (std.mem.eql(u8, pe.name, name)) return pe;
    }
    return null;
}

/// Serialize the entries of `obj` whose keys are not in `known`
/// as `"key": value` fragments joined with ",\n" (null when
/// none). This is how unknown config keys survive a rewrite.
fn extraEntriesRaw(alloc: Allocator, obj: std.json.ObjectMap, known: []const []const u8) ?[]u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(alloc);
    var first = true;
    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        var is_known = false;
        for (known) |k| {
            if (std.mem.eql(u8, key, k)) {
                is_known = true;
                break;
            }
        }
        if (is_known) continue;
        const key_e = jsonEscape(alloc, key) catch return null;
        defer alloc.free(key_e);
        const val_s = std.json.Stringify.valueAlloc(alloc, entry.value_ptr.*, .{ .whitespace = .indent_2 }) catch return null;
        defer alloc.free(val_s);
        if (!first) list.appendSlice(alloc, ",\n") catch return null;
        first = false;
        list.print(alloc, "\"{s}\": {s}", .{ key_e, val_s }) catch return null;
    }
    if (first) return null;
    return list.toOwnedSlice(alloc) catch null;
}

/// Deep-copy the rewrite bookkeeping (profile selection, root
/// fields, profiles, unknown keys, active override) so
/// `auth login` can build a fresh Config without losing data.
fn cloneBookkeeping(alloc: Allocator, dst: *Config, src: *const Config) void {
    if (src.profile_name) |n| dst.profile_name = alloc.dupe(u8, n) catch null;
    if (src.root_endpoint) |v| dst.root_endpoint = alloc.dupe(u8, v) catch null;
    if (src.root_user) |v| dst.root_user = alloc.dupe(u8, v) catch null;
    if (src.root_pass) |v| dst.root_pass = alloc.dupe(u8, v) catch null;
    if (src.root_override_raw) |v| dst.root_override_raw = alloc.dupe(u8, v) catch null;
    if (src.root_extra_raw) |v| dst.root_extra_raw = alloc.dupe(u8, v) catch null;
    if (src.override_raw) |v| dst.override_raw = alloc.dupe(u8, v) catch null;
    if (src.profiles.len > 0) {
        var entries: std.ArrayList(ProfileEntry) = .empty;
        for (src.profiles) |*pe| {
            var copy = ProfileEntry{ .name = alloc.dupe(u8, pe.name) catch continue };
            if (pe.endpoint) |v| copy.endpoint = alloc.dupe(u8, v) catch null;
            if (pe.user) |v| copy.user = alloc.dupe(u8, v) catch null;
            if (pe.pass) |v| copy.pass = alloc.dupe(u8, v) catch null;
            if (pe.override_raw) |v| copy.override_raw = alloc.dupe(u8, v) catch null;
            if (pe.extra_raw) |v| copy.extra_raw = alloc.dupe(u8, v) catch null;
            if (pe.raw_value) |v| copy.raw_value = alloc.dupe(u8, v) catch null;
            entries.append(alloc, copy) catch copy.deinit(alloc);
        }
        dst.profiles = entries.toOwnedSlice(alloc) catch &.{};
    }
}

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

fn jsonIntValue(v: std.json.Value) ?i64 {
    return switch (v) {
        .integer => |n| n,
        .float => |f| if (f == @floor(f) and f >= -9.0e18 and f <= 9.0e18) @intFromFloat(f) else null,
        else => null,
    };
}

/// Parse one override object (shared or per-command) into capture
/// options. Field names and ranges match the CLI flags. On any
/// problem, `err_msg` names the offending field path.
fn parseOverrideFields(
    alloc: Allocator,
    value: std.json.Value,
    path: []const u8,
    facing_slot: *?[]u8,
    out_slot: *?[]u8,
    err_msg: *?[]u8,
) !CaptureOptions {
    if (value != .object) {
        err_msg.* = std.fmt.allocPrint(alloc, "{s} must be an object", .{path}) catch null;
        return error.InvalidOverride;
    }
    var opts = CaptureOptions{};
    var it = value.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "facing")) {
            if (val != .string or (!std.mem.eql(u8, val.string, "front") and !std.mem.eql(u8, val.string, "back"))) {
                err_msg.* = std.fmt.allocPrint(alloc, "{s}.facing must be 'front' or 'back'", .{path}) catch null;
                return error.InvalidOverride;
            }
            facing_slot.* = try alloc.dupe(u8, val.string);
            opts.facing = facing_slot.*.?;
            continue;
        }
        if (std.mem.eql(u8, key, "out")) {
            if (val != .string or val.string.len == 0) {
                err_msg.* = std.fmt.allocPrint(alloc, "{s}.out must be a non-empty string", .{path}) catch null;
                return error.InvalidOverride;
            }
            out_slot.* = try alloc.dupe(u8, val.string);
            continue;
        }
        const ranges = .{
            .{ "width", 16, 16384 },
            .{ "height", 16, 16384 },
            .{ "fps", 1, 240 },
            .{ "quality", 10, 100 },
            .{ "rotation", -360, 360 },
        };
        var matched = false;
        inline for (ranges) |r| {
            if (std.mem.eql(u8, key, r[0])) {
                matched = true;
                const n = jsonIntValue(val) orelse {
                    err_msg.* = std.fmt.allocPrint(alloc, "{s}.{s} must be an integer", .{ path, key }) catch null;
                    return error.InvalidOverride;
                };
                if (n < r[1] or n > r[2]) {
                    err_msg.* = std.fmt.allocPrint(alloc, "{s}.{s} must be between {d} and {d}", .{ path, key, r[1], r[2] }) catch null;
                    return error.InvalidOverride;
                }
                if (std.mem.eql(u8, key, "width")) opts.width = n;
                if (std.mem.eql(u8, key, "height")) opts.height = n;
                if (std.mem.eql(u8, key, "fps")) opts.fps = n;
                if (std.mem.eql(u8, key, "quality")) opts.quality = n;
                if (std.mem.eql(u8, key, "rotation")) opts.rotation = n;
            }
        }
        if (matched) continue;
        // Nested per-command objects are handled by loadOverrides.
        if (std.mem.eql(u8, path, "override") and
            (std.mem.eql(u8, key, "photo") or std.mem.eql(u8, key, "video")))
        {
            continue;
        }
        err_msg.* = std.fmt.allocPrint(alloc, "unknown key '{s}.{s}' (want facing, width, height, fps, quality, rotation, out{s})", .{
            path, key, if (std.mem.eql(u8, path, "override")) ", photo, video" else "",
        }) catch null;
        return error.InvalidOverride;
    }
    return opts;
}

fn loadOverrides(alloc: Allocator, cfg: *Config, obj: std.json.ObjectMap) void {
    const v = obj.get("override") orelse return;
    cfg.override_raw = std.json.Stringify.valueAlloc(alloc, v, .{ .whitespace = .indent_2 }) catch null;
    var msg: ?[]u8 = null;
    cfg.ov_shared = parseOverrideFields(alloc, v, "override", &cfg.ov_facing_shared, &cfg.ov_out_shared, &msg) catch {
        cfg.override_error = msg;
        return;
    };
    if (v == .object) {
        if (v.object.get("photo")) |sv| {
            cfg.ov_photo = parseOverrideFields(alloc, sv, "override.photo", &cfg.ov_facing_photo, &cfg.ov_out_photo, &msg) catch {
                cfg.override_error = msg;
                return;
            };
        }
        if (v.object.get("video")) |vv| {
            cfg.ov_video = parseOverrideFields(alloc, vv, "override.video", &cfg.ov_facing_video, &cfg.ov_out_video, &msg) catch {
                cfg.override_error = msg;
                return;
            };
        }
    }
}

/// Per-field merge: primary wins, fallback fills the gaps.
fn mergeOptions(primary: CaptureOptions, fallback: CaptureOptions) CaptureOptions {
    return .{
        .facing = primary.facing orelse fallback.facing,
        .width = primary.width orelse fallback.width,
        .height = primary.height orelse fallback.height,
        .fps = primary.fps orelse fallback.fps,
        .quality = primary.quality orelse fallback.quality,
        .rotation = primary.rotation orelse fallback.rotation,
    };
}

/// The override layer for one command: per-command fields over
/// shared fields.
fn commandOverrides(cfg: *const Config, is_video: bool) CaptureOptions {
    return mergeOptions(if (is_video) cfg.ov_video else cfg.ov_photo, cfg.ov_shared);
}

/// The override output location for one command.
fn overrideOut(cfg: *const Config, is_video: bool) ?[]const u8 {
    return (if (is_video) cfg.ov_out_video else cfg.ov_out_photo) orelse cfg.ov_out_shared;
}

/// "facing=front, width=1920, fps=10" for the fields that are set.
fn formatOptions(alloc: Allocator, opts: CaptureOptions, out_val: ?[]const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var first = true;
    if (opts.facing) |f| {
        try list.print(alloc, "facing={s}", .{f});
        first = false;
    }
    const fields = .{
        .{ "width", opts.width },
        .{ "height", opts.height },
        .{ "fps", opts.fps },
        .{ "quality", opts.quality },
        .{ "rotation", opts.rotation },
    };
    inline for (fields) |f| {
        if (f[1]) |n| {
            if (!first) try list.appendSlice(alloc, ", ");
            first = false;
            try list.print(alloc, "{s}={d}", .{ f[0], n });
        }
    }
    if (out_val) |o| {
        if (!first) try list.appendSlice(alloc, ", ");
        try list.print(alloc, "out={s}", .{o});
    }
    return list.toOwnedSlice(alloc);
}

/// Legacy {host, port, prefix} root config: compose an endpoint
/// string so old configs keep working; the next save rewrites
/// the file in the new format.
fn legacyEndpoint(alloc: Allocator, obj: std.json.ObjectMap) ?[]u8 {
    const host_v = obj.get("host") orelse return null;
    if (host_v != .string or host_v.string.len == 0) return null;
    var port: u16 = default_port;
    if (obj.get("port")) |v| if (v == .integer) {
        if (v.integer > 0 and v.integer <= 65535) port = @intCast(v.integer);
    };
    var prefix: []u8 = alloc.dupe(u8, "") catch return null;
    defer alloc.free(prefix);
    if (obj.get("prefix")) |v| if (v == .string) {
        alloc.free(prefix);
        prefix = normalizePrefix(alloc, v.string) catch alloc.dupe(u8, "") catch return null;
    };
    const host = host_v.string;
    if (std.mem.indexOfScalar(u8, host, ':') != null and host[0] != '[')
        return std.fmt.allocPrint(alloc, "http://[{s}]:{d}{s}", .{ host, port, prefix }) catch null;
    return std.fmt.allocPrint(alloc, "http://{s}:{d}{s}", .{ host, port, prefix }) catch null;
}

fn applyEndpointString(alloc: Allocator, cfg: *Config, raw: []const u8) void {
    if (parseEndpoint(alloc, raw)) |ep| {
        var owned = ep;
        applyParsedEndpoint(cfg, alloc, &owned);
        owned.deinit(alloc);
    } else |_| {}
}

fn loadConfigFile(alloc: Allocator, cfg: *Config, profile_name: ?[]const u8) void {
    if (profile_name) |n| cfg.profile_name = alloc.dupe(u8, n) catch null;
    const path = configFilePath(alloc) catch return;
    defer alloc.free(path);
    const data = std.fs.cwd().readFileAlloc(alloc, path, 256 * 1024) catch return;
    defer alloc.free(data);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const obj = parsed.value.object;

    // Root (default) profile bookkeeping.
    if (obj.get("endpoint")) |v| if (v == .string) {
        cfg.root_endpoint = alloc.dupe(u8, v.string) catch null;
    };
    if (obj.get("user")) |v| if (v == .string) {
        cfg.root_user = alloc.dupe(u8, v.string) catch null;
    };
    if (obj.get("pass")) |v| if (v == .string) {
        cfg.root_pass = alloc.dupe(u8, v.string) catch null;
    };
    if (obj.get("override")) |v| {
        cfg.root_override_raw = std.json.Stringify.valueAlloc(alloc, v, .{ .whitespace = .indent_2 }) catch null;
    }
    if (cfg.root_endpoint == null) {
        if (legacyEndpoint(alloc, obj)) |composed| cfg.root_endpoint = composed;
    }

    // Named profiles.
    var profiles_obj: ?std.json.ObjectMap = null;
    if (obj.get("profiles")) |v| if (v == .object) {
        profiles_obj = v.object;
    };
    if (profiles_obj) |pobj| {
        var entries: std.ArrayList(ProfileEntry) = .empty;
        var it = pobj.iterator();
        while (it.next()) |entry| {
            var pe = ProfileEntry{ .name = alloc.dupe(u8, entry.key_ptr.*) catch continue };
            const val = entry.value_ptr.*;
            if (val == .object) {
                const eo = val.object;
                if (eo.get("endpoint")) |v| if (v == .string) {
                    pe.endpoint = alloc.dupe(u8, v.string) catch null;
                };
                if (eo.get("user")) |v| if (v == .string) {
                    pe.user = alloc.dupe(u8, v.string) catch null;
                };
                if (eo.get("pass")) |v| if (v == .string) {
                    pe.pass = alloc.dupe(u8, v.string) catch null;
                };
                if (eo.get("override")) |v| {
                    pe.override_raw = std.json.Stringify.valueAlloc(alloc, v, .{ .whitespace = .indent_2 }) catch null;
                }
                pe.extra_raw = extraEntriesRaw(alloc, eo, &.{ "endpoint", "user", "pass", "override" });
            } else {
                pe.raw_value = std.json.Stringify.valueAlloc(alloc, val, .{ .whitespace = .indent_2 }) catch null;
            }
            entries.append(alloc, pe) catch pe.deinit(alloc);
        }
        cfg.profiles = entries.toOwnedSlice(alloc) catch &.{};
    }

    // Unknown top-level keys survive rewrites verbatim. A
    // malformed (non-object) "profiles" value is preserved
    // this way too, and simply ignored as profiles.
    cfg.root_extra_raw = if (profiles_obj != null)
        extraEntriesRaw(alloc, obj, &.{ "endpoint", "user", "pass", "override", "profiles", "host", "port", "prefix" })
    else
        extraEntriesRaw(alloc, obj, &.{ "endpoint", "user", "pass", "override", "host", "port", "prefix" });

    // Resolve the active profile into cfg's live fields.
    if (cfg.profile_name) |name| {
        const entry = findProfile(cfg, name) orelse {
            cfg.profile_missing = true;
            return;
        };
        if (entry.user) |u| cfg.user = alloc.dupe(u8, u) catch null;
        if (entry.pass) |p| cfg.pass = alloc.dupe(u8, p) catch null;
        if (entry.endpoint) |raw| applyEndpointString(alloc, cfg, raw);
        if (profiles_obj) |pobj| {
            if (pobj.get(name)) |ev| if (ev == .object) loadOverrides(alloc, cfg, ev.object);
        }
        return;
    }
    if (cfg.root_user) |u| cfg.user = alloc.dupe(u8, u) catch null;
    if (cfg.root_pass) |p| cfg.pass = alloc.dupe(u8, p) catch null;
    loadOverrides(alloc, cfg, obj);
    if (cfg.root_endpoint) |raw| applyEndpointString(alloc, cfg, raw);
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

fn strFrag(alloc: Allocator, key: []const u8, value: []const u8) ![]u8 {
    const e = try jsonEscape(alloc, value);
    defer alloc.free(e);
    return std.fmt.allocPrint(alloc, "\"{s}\": \"{s}\"", .{ key, e });
}

fn nullableStrFrag(alloc: Allocator, key: []const u8, value: ?[]const u8) ![]u8 {
    if (value) |v| return strFrag(alloc, key, v);
    return std.fmt.allocPrint(alloc, "\"{s}\": null", .{key});
}

/// One profile entry as `"name": { ... }` (or verbatim for a
/// non-object entry). When `active` is set, the entry's fields
/// come from the live config (auth login may have updated them).
fn profileEntryText(alloc: Allocator, pe: *const ProfileEntry, active: ?*const Config) ![]u8 {
    const name_e = try jsonEscape(alloc, pe.name);
    defer alloc.free(name_e);
    if (pe.raw_value) |raw| {
        if (active == null) return std.fmt.allocPrint(alloc, "\"{s}\": {s}", .{ name_e, raw });
    }
    const endpoint = if (active) |c| c.endpoint else pe.endpoint;
    const user = if (active) |c| c.user else pe.user;
    const pass = if (active) |c| c.pass else pe.pass;
    const override_raw = if (active) |c| c.override_raw else pe.override_raw;

    var frags: std.ArrayList([]u8) = .empty;
    defer {
        for (frags.items) |f| alloc.free(f);
        frags.deinit(alloc);
    }
    if (endpoint) |e| try frags.append(alloc, try strFrag(alloc, "endpoint", e));
    if (endpoint != null or user != null) try frags.append(alloc, try nullableStrFrag(alloc, "user", user));
    if (endpoint != null or pass != null) try frags.append(alloc, try nullableStrFrag(alloc, "pass", pass));
    if (override_raw) |raw| try frags.append(alloc, try std.fmt.allocPrint(alloc, "\"override\": {s}", .{raw}));
    if (pe.extra_raw) |extra| try frags.append(alloc, try alloc.dupe(u8, extra));

    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    try list.print(alloc, "\"{s}\": {{", .{name_e});
    for (frags.items, 0..) |f, idx| {
        if (idx > 0) try list.appendSlice(alloc, ",");
        try list.appendSlice(alloc, "\n      ");
        try list.appendSlice(alloc, f);
    }
    if (frags.items.len > 0) try list.appendSlice(alloc, "\n    ");
    try list.appendSlice(alloc, "}");
    return list.toOwnedSlice(alloc);
}

/// Rewrite the config file from the live config plus its
/// bookkeeping: the root section reflects the root profile,
/// the profiles section every named profile, and unknown keys
/// are written back verbatim. Nothing the CLI does not own is
/// dropped.
fn saveConfig(alloc: Allocator, cfg: *const Config) !void {
    const dir = try configDirPath(alloc);
    defer alloc.free(dir);
    try std.fs.cwd().makePath(dir);
    const path = try configFilePath(alloc);
    defer alloc.free(path);

    const active_is_root = cfg.profile_name == null;
    const r_endpoint = if (active_is_root) cfg.endpoint else cfg.root_endpoint;
    const r_user = if (active_is_root) cfg.user else cfg.root_user;
    const r_pass = if (active_is_root) cfg.pass else cfg.root_pass;
    const r_override = if (active_is_root) cfg.override_raw else cfg.root_override_raw;

    var frags: std.ArrayList([]u8) = .empty;
    defer {
        for (frags.items) |f| alloc.free(f);
        frags.deinit(alloc);
    }
    if (r_endpoint) |e| try frags.append(alloc, try strFrag(alloc, "endpoint", e));
    if (r_endpoint != null or r_user != null) try frags.append(alloc, try nullableStrFrag(alloc, "user", r_user));
    if (r_endpoint != null or r_pass != null) try frags.append(alloc, try nullableStrFrag(alloc, "pass", r_pass));
    if (r_override) |raw| try frags.append(alloc, try std.fmt.allocPrint(alloc, "\"override\": {s}", .{raw}));

    if (cfg.profiles.len > 0 or cfg.profile_name != null) {
        var plist: std.ArrayList(u8) = .empty;
        errdefer plist.deinit(alloc);
        try plist.appendSlice(alloc, "\"profiles\": {");
        var first = true;
        var wrote_active = false;
        for (cfg.profiles) |*pe| {
            if (!first) try plist.appendSlice(alloc, ",");
            first = false;
            const is_active = cfg.profile_name != null and std.mem.eql(u8, pe.name, cfg.profile_name.?);
            if (is_active) wrote_active = true;
            const text = try profileEntryText(alloc, pe, if (is_active) cfg else null);
            defer alloc.free(text);
            try plist.appendSlice(alloc, "\n    ");
            try plist.appendSlice(alloc, text);
        }
        if (cfg.profile_name != null and !wrote_active) {
            if (!first) try plist.appendSlice(alloc, ",");
            const pe = ProfileEntry{ .name = cfg.profile_name.? };
            const text = try profileEntryText(alloc, &pe, cfg);
            defer alloc.free(text);
            try plist.appendSlice(alloc, "\n    ");
            try plist.appendSlice(alloc, text);
        }
        try plist.appendSlice(alloc, "\n  }");
        try frags.append(alloc, try plist.toOwnedSlice(alloc));
    }
    if (cfg.root_extra_raw) |extra| try frags.append(alloc, try alloc.dupe(u8, extra));

    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(alloc);
    try list.appendSlice(alloc, "{\n");
    for (frags.items, 0..) |f, idx| {
        if (idx > 0) try list.appendSlice(alloc, ",\n");
        try list.appendSlice(alloc, "  ");
        try list.appendSlice(alloc, f);
    }
    try list.appendSlice(alloc, "\n}\n");

    const file = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer file.close();
    if (!is_windows) {
        std.posix.fchmod(file.handle, 0o600) catch {};
    }
    try file.writeAll(list.items);
}

/// True when nothing would remain in the config file: no root
/// fields, no profiles, no unknown keys.
fn configIsEmpty(cfg: *const Config) bool {
    return cfg.root_endpoint == null and cfg.root_user == null and cfg.root_pass == null and
        cfg.root_override_raw == null and cfg.profiles.len == 0 and cfg.root_extra_raw == null;
}

/// Point the live fields back at the root profile (used by
/// logout after removing a named profile, before saving).
fn resetActiveToRoot(alloc: Allocator, cfg: *Config) void {
    if (cfg.endpoint) |v| alloc.free(v);
    if (cfg.user) |v| alloc.free(v);
    if (cfg.pass) |v| alloc.free(v);
    if (cfg.override_raw) |v| alloc.free(v);
    cfg.endpoint = if (cfg.root_endpoint) |v| alloc.dupe(u8, v) catch null else null;
    cfg.user = if (cfg.root_user) |v| alloc.dupe(u8, v) catch null else null;
    cfg.pass = if (cfg.root_pass) |v| alloc.dupe(u8, v) catch null else null;
    cfg.override_raw = if (cfg.root_override_raw) |v| alloc.dupe(u8, v) catch null else null;
    if (cfg.profile_name) |n| alloc.free(n);
    cfg.profile_name = null;
    cfg.profile_missing = false;
}

fn basicAuthHeader(alloc: Allocator, user: []const u8, pass: []const u8) ![]u8 {
    const raw = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ user, pass });
    defer alloc.free(raw);
    const enc = std.base64.standard.Encoder;
    const buf = try alloc.alloc(u8, enc.calcSize(raw.len));
    defer alloc.free(buf);
    const encoded = enc.encode(buf, raw);
    return std.fmt.allocPrint(alloc, "Basic {s}", .{encoded});
}

// ---------------------------------------------------------------------------
// HTTP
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

const CivilTime = struct { year: u32, month: u32, day: u32, hour: u32, minute: u32, second: u32 };

/// Current local wall-clock time. Saved-file names use local time
/// (what the user sees on their clock), not UTC.
fn localCivilTime(alloc: Allocator) CivilTime {
    if (@import("builtin").os.tag == .windows) {
        const SystemTime = extern struct {
            year: u16,
            month: u16,
            day_of_week: u16,
            day: u16,
            hour: u16,
            minute: u16,
            second: u16,
            milliseconds: u16,
        };
        const GetLocalTime = struct {
            extern "kernel32" fn GetLocalTime(*SystemTime) void;
        }.GetLocalTime;
        var st: SystemTime = undefined;
        GetLocalTime(&st);
        return .{
            .year = st.year,
            .month = st.month,
            .day = st.day,
            .hour = st.hour,
            .minute = st.minute,
            .second = st.second,
        };
    }
    const secs: i64 = std.time.timestamp();
    return civilFromEpoch(secs + localUtcOffset(alloc, secs));
}

/// Seconds to add to UTC to get local time at `epoch_secs`.
/// POSIX: resolves the TZ environment variable (zone name, TZif
/// file, or POSIX TZ string), falling back to /etc/localtime and
/// finally to UTC. Implemented in pure Zig so the binary stays
/// self-contained (no libc timezone dependency).
fn localUtcOffset(alloc: Allocator, epoch_secs: i64) i64 {
    if (@import("builtin").os.tag == .windows) return 0; // unused on Windows
    if (std.posix.getenv("TZ")) |tz| {
        if (tz.len == 0) return 0; // empty TZ means UTC (glibc behavior)
        var name = tz;
        if (name[0] == ':') name = name[1..];
        if (name.len == 0) return 0;
        // Absolute path to a TZif file.
        if (name[0] == '/') {
            if (tzifOffsetFromFile(alloc, name, epoch_secs)) |off| return off;
            return 0;
        }
        // Zone name under the zoneinfo directory.
        const tzdir = std.posix.getenv("TZDIR") orelse "/usr/share/zoneinfo";
        if (std.fs.path.join(alloc, &.{ tzdir, name })) |path| {
            defer alloc.free(path);
            if (tzifOffsetFromFile(alloc, path, epoch_secs)) |off| return off;
        } else |_| {}
        // POSIX TZ string such as CST-8 or EST5EDT,M3.2.0/2,M11.1.0/2.
        if (posixTzOffset(name, epoch_secs)) |off| return off;
        return 0;
    }
    if (tzifOffsetFromFile(alloc, "/etc/localtime", epoch_secs)) |off| return off;
    return 0;
}

fn tzifOffsetFromFile(alloc: Allocator, path: []const u8, epoch_secs: i64) ?i64 {
    const data = std.fs.cwd().readFileAlloc(alloc, path, 1024 * 1024) catch return null;
    defer alloc.free(data);
    return tzifOffset(data, epoch_secs);
}

fn readBe32(data: []const u8, off: usize) ?i64 {
    if (off + 4 > data.len) return null;
    return std.mem.readInt(i32, data[off..][0..4], .big);
}

fn readBe64(data: []const u8, off: usize) ?i64 {
    if (off + 8 > data.len) return null;
    return std.mem.readInt(i64, data[off..][0..8], .big);
}

const TzifCounts = struct { isut: usize, isstd: usize, leap: usize, time: usize, type_: usize, char: usize };

fn tzifCounts(data: []const u8, off: usize) ?TzifCounts {
    if (off + 44 > data.len) return null;
    if (!std.mem.eql(u8, data[off..][0..4], "TZif")) return null;
    return .{
        .isut = @intCast(readBe32(data, off + 20) orelse return null),
        .isstd = @intCast(readBe32(data, off + 24) orelse return null),
        .leap = @intCast(readBe32(data, off + 28) orelse return null),
        .time = @intCast(readBe32(data, off + 32) orelse return null),
        .type_ = @intCast(readBe32(data, off + 36) orelse return null),
        .char = @intCast(readBe32(data, off + 40) orelse return null),
    };
}

fn tzifBlockSize(c: TzifCounts, wide: bool) usize {
    const tsz: usize = if (wide) 8 else 4;
    return c.time * tsz + c.time + c.type_ * 6 + c.char +
        c.leap * (tsz + 4) + c.isstd + c.isut;
}

/// UTC offset from TZif data (RFC 8536) at `epoch_secs`.
fn tzifOffset(data: []const u8, epoch_secs: i64) ?i64 {
    const c1 = tzifCounts(data, 0) orelse return null;
    const version = data[4];
    var counts = c1;
    var block: usize = 44;
    var wide = false;
    if (version >= '2') {
        block += tzifBlockSize(c1, false);
        counts = tzifCounts(data, block) orelse return null;
        block += 44;
        wide = true;
    }
    if (counts.type_ == 0) return null;
    const tsz: usize = if (wide) 8 else 4;
    const times_off = block;
    const idx_off = times_off + counts.time * tsz;
    const types_off = idx_off + counts.time;
    if (types_off + counts.type_ * 6 > data.len) return null;
    const typeOffset = struct {
        fn get(d: []const u8, off: usize, idx: usize) ?i64 {
            return readBe32(d, off + idx * 6);
        }
        fn isDst(d: []const u8, off: usize, idx: usize) bool {
            return d[off + idx * 6 + 4] != 0;
        }
    };
    const readTime = struct {
        fn get(d: []const u8, off: usize, i: usize, w: bool) ?i64 {
            return if (w) readBe64(d, off + i * 8) else readBe32(d, off + i * 4);
        }
    };
    // Before the first transition: first standard-time type, else type 0.
    if (counts.time == 0 or epoch_secs < (readTime.get(data, times_off, 0, wide) orelse return null)) {
        var i: usize = 0;
        while (i < counts.type_) : (i += 1) {
            if (!typeOffset.isDst(data, types_off, i)) return typeOffset.get(data, types_off, i);
        }
        return typeOffset.get(data, types_off, 0);
    }
    // Binary search: last transition at or before epoch_secs.
    var lo: usize = 0;
    var hi: usize = counts.time;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        const t = readTime.get(data, times_off, mid, wide) orelse return null;
        if (t <= epoch_secs) lo = mid else hi = mid;
    }
    const last_t = readTime.get(data, times_off, counts.time - 1, wide) orelse return null;
    if (epoch_secs > last_t and wide) {
        // Beyond the transition table: use the POSIX footer if present.
        const footer_off = block + tzifBlockSize(counts, true);
        if (footer_off < data.len) {
            const footer = std.mem.trim(u8, data[footer_off..], "\n");
            if (footer.len > 0) {
                if (posixTzOffset(footer, epoch_secs)) |off| return off;
            }
        }
    }
    const type_idx: usize = data[idx_off + lo];
    if (type_idx >= counts.type_) return null;
    return typeOffset.get(data, types_off, type_idx);
}

/// Parse a POSIX TZ string; returns the UTC offset in effect.
/// Format: std offset [dst [offset][,start[/time],end[/time]]]
/// where offsets are what you add to local time to get UTC.
fn posixTzOffset(tz: []const u8, epoch_secs: i64) ?i64 {
    var pos: usize = 0;
    const std_name = parseTzName(tz, &pos) orelse return null;
    _ = std_name;
    const std_off = parseTzOffset(tz, &pos) orelse return null; // local->UTC
    const std_utc = -std_off;
    if (pos >= tz.len) return std_utc;
    const dst_name = parseTzName(tz, &pos) orelse return std_utc;
    _ = dst_name;
    var dst_off = std_off - 3600;
    if (pos < tz.len and tz[pos] != ',') {
        dst_off = parseTzOffset(tz, &pos) orelse return std_utc;
    }
    const dst_utc = -dst_off;
    if (pos >= tz.len) {
        // DST named but no rules: POSIX default (US rules) — use
        // the common M3.2.0/2:00,M11.1.0/2:00.
        return dstInEffect(epoch_secs, std_utc, dst_utc, .{ .month = 3, .week = 2, .weekday = 0, .time = 7200 }, .{ .month = 11, .week = 1, .weekday = 0, .time = 7200 });
    }
    if (tz[pos] != ',') return std_utc;
    pos += 1;
    const start = parseTzRule(tz, &pos) orelse return std_utc;
    if (pos >= tz.len or tz[pos] != ',') return std_utc;
    pos += 1;
    const end = parseTzRule(tz, &pos) orelse return std_utc;
    return dstInEffect(epoch_secs, std_utc, dst_utc, start, end);
}

const TzRule = struct {
    kind: enum { month_week, julian_no_leap, day_of_year } = .month_week,
    month: u32 = 1,
    week: u32 = 1,
    weekday: u32 = 0, // 0 = Sunday
    day: u32 = 0,
    time: i64 = 7200, // seconds into the day, may be negative or > 86400
};

fn parseTzName(tz: []const u8, pos: *usize) ?[]const u8 {
    if (pos.* >= tz.len) return null;
    if (tz[pos.*] == '<') {
        const end = std.mem.indexOfScalarPos(u8, tz, pos.* + 1, '>') orelse return null;
        if (end == pos.* + 1) return null;
        const name = tz[pos.* + 1 .. end];
        pos.* = end + 1;
        return name;
    }
    const start = pos.*;
    while (pos.* < tz.len and std.ascii.isAlphabetic(tz[pos.*])) pos.* += 1;
    if (pos.* - start < 3) return null;
    return tz[start..pos.*];
}

/// [+-]hh[:mm[:ss]] — returns signed seconds as written.
fn parseTzOffset(tz: []const u8, pos: *usize) ?i64 {
    var sign: i64 = 1;
    if (pos.* < tz.len and (tz[pos.*] == '-' or tz[pos.*] == '+')) {
        if (tz[pos.*] == '-') sign = -1;
        pos.* += 1;
    }
    const hh = parseTzNum(tz, pos) orelse return null;
    if (hh > 24) return null;
    var total: i64 = @as(i64, @intCast(hh)) * 3600;
    if (pos.* < tz.len and tz[pos.*] == ':') {
        pos.* += 1;
        const mm = parseTzNum(tz, pos) orelse return null;
        if (mm > 59) return null;
        total += @as(i64, @intCast(mm)) * 60;
        if (pos.* < tz.len and tz[pos.*] == ':') {
            pos.* += 1;
            const ss = parseTzNum(tz, pos) orelse return null;
            if (ss > 59) return null;
            total += @as(i64, @intCast(ss));
        }
    }
    return sign * total;
}

fn parseTzNum(tz: []const u8, pos: *usize) ?u32 {
    const start = pos.*;
    var v: u32 = 0;
    while (pos.* < tz.len and std.ascii.isDigit(tz[pos.*])) {
        v = v * 10 + (tz[pos.*] - '0');
        if (v > 100000) return null;
        pos.* += 1;
    }
    if (pos.* == start) return null;
    return v;
}

fn parseTzRule(tz: []const u8, pos: *usize) ?TzRule {
    if (pos.* >= tz.len) return null;
    var rule = TzRule{};
    if (tz[pos.*] == 'M') {
        pos.* += 1;
        rule.kind = .month_week;
        rule.month = parseTzNum(tz, pos) orelse return null;
        if (rule.month < 1 or rule.month > 12) return null;
        if (pos.* >= tz.len or tz[pos.*] != '.') return null;
        pos.* += 1;
        rule.week = parseTzNum(tz, pos) orelse return null;
        if (rule.week < 1 or rule.week > 5) return null;
        if (pos.* >= tz.len or tz[pos.*] != '.') return null;
        pos.* += 1;
        rule.weekday = parseTzNum(tz, pos) orelse return null;
        if (rule.weekday > 6) return null;
    } else if (tz[pos.*] == 'J') {
        pos.* += 1;
        rule.kind = .julian_no_leap;
        rule.day = parseTzNum(tz, pos) orelse return null;
        if (rule.day < 1 or rule.day > 365) return null;
    } else {
        rule.kind = .day_of_year;
        rule.day = parseTzNum(tz, pos) orelse return null;
        if (rule.day > 365) return null;
    }
    if (pos.* < tz.len and tz[pos.*] == '/') {
        pos.* += 1;
        rule.time = parseTzOffset(tz, pos) orelse return null;
    }
    return rule;
}

fn isLeapYear(y: i64) bool {
    return (@mod(y, 4) == 0 and @mod(y, 100) != 0) or @mod(y, 400) == 0;
}

fn daysBeforeMonth(y: i64, m: u32) i64 {
    const table = [_]i64{ 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };
    var d = table[m - 1];
    if (m > 2 and isLeapYear(y)) d += 1;
    return d;
}

/// Epoch day number (days since 1970-01-01) of the rule date in year y.
fn ruleDay(y: i64, rule: TzRule) i64 {
    const jan1 = daysFromCivil(y, 1, 1);
    switch (rule.kind) {
        .julian_no_leap => {
            var d: i64 = @as(i64, @intCast(rule.day)) - 1;
            if (isLeapYear(y) and rule.day >= 60) d += 1;
            return jan1 + d;
        },
        .day_of_year => return jan1 + @as(i64, @intCast(rule.day)),
        .month_week => {
            const first = jan1 + daysBeforeMonth(y, rule.month);
            // Weekday of epoch day: 1970-01-01 was Thursday (4).
            const wd_first: i64 = @mod(first + 4, 7);
            var delta: i64 = @as(i64, @intCast(rule.weekday)) - wd_first;
            if (delta < 0) delta += 7;
            var day = first + delta + @as(i64, @intCast(rule.week - 1)) * 7;
            // Week 5 means the last such weekday of the month.
            const month_len: i64 = blk: {
                const next = if (rule.month == 12) daysFromCivil(y + 1, 1, 1) else jan1 + daysBeforeMonth(y, rule.month + 1);
                break :blk next - first;
            };
            if (day - first >= month_len) day -= 7;
            return day;
        },
    }
}

fn daysFromCivil(y_in: i64, m: u32, d: u32) i64 {
    var y = y_in;
    if (m <= 2) y -= 1;
    const era = @divFloor(y, 400);
    const yoe: i64 = y - era * 400;
    const mp: i64 = if (m > 2) @as(i64, @intCast(m)) - 3 else @as(i64, @intCast(m)) + 9;
    const doy = @divFloor(153 * mp + 2, 5) + @as(i64, @intCast(d)) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn dstInEffect(epoch_secs: i64, std_utc: i64, dst_utc: i64, start: TzRule, end: TzRule) i64 {
    const year = civilFromEpoch(epoch_secs + std_utc).year;
    // Transition instants: rule wall time is read in the offset in
    // effect before the transition (std for start, dst for end).
    const start_epoch = ruleDay(year, start) * 86400 + start.time - std_utc;
    const end_epoch = ruleDay(year, end) * 86400 + end.time - dst_utc;
    const in_dst = if (start_epoch < end_epoch)
        epoch_secs >= start_epoch and epoch_secs < end_epoch
    else
        epoch_secs >= start_epoch or epoch_secs < end_epoch;
    return if (in_dst) dst_utc else std_utc;
}

fn civilFromEpoch(secs: i64) CivilTime {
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
    return .{ .year = year, .month = @intCast(m), .day = @intCast(d), .hour = hh, .minute = mm, .second = ss };
}

fn timestampName(alloc: Allocator, prefix: []const u8, ext: []const u8) ![]u8 {
    const t = localCivilTime(alloc);
    return std.fmt.allocPrint(alloc, "{s}-{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}.{s}", .{ prefix, t.year, t.month, t.day, t.hour, t.minute, t.second, ext });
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
    \\  camera-agent [--endpoint <url>] [--profile <name>] <command> [options]
    \\
    \\Commands:
    \\  guide                     Quick-start guide
    \\  auth login                Log in to a device and save the config
    \\  auth status               Show saved config and test the connection
    \\  auth logout               Forget the saved config (selected profile only, with --profile)
    \\  status                    Show device status
    \\  photo [-o <file>] [camera options]
    \\                            Capture a JPEG photo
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
    \\  --profile <name>          Use a named profile from the config file
    \\                            (see `camera-agent guide`)
    \\
    \\Config: ~/.config/camera-agent/config.json, written by `auth login`.
    \\Environment: CAMERA_AGENT_ENDPOINT, CAMERA_AGENT_USER, CAMERA_AGENT_PASS,
    \\CAMERA_AGENT_PROFILE.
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
    \\     camera-agent photo                     save a JPEG photo
    \\     camera-agent photo -o door.jpg         ... to a chosen file
    \\     camera-agent photo --facing back --width 1920 --quality 90
    \\                                               one-off settings for this shot only
    \\     camera-agent video                        record 10s of MJPEG video
    \\     camera-agent video --duration 30 -o clip.mjpeg
    \\     camera-agent video --frames 100 --fps 10 --quality 70
    \\     camera-agent config get                   current camera settings
    \\     camera-agent config set --facing front    switch lens
    \\     camera-agent config set --width 1280 --height 720 --fps 15 --quality 80
    \\     camera-agent warmup --duration 10         wake the camera for 10s
    \\
    \\4. Capture defaults (override):
    \\     photo/video options can be made persistent for this
    \\     client in ~/.config/camera-agent/config.json under
    \\     "override". There is no management command: edit the
    \\     JSON directly (agents: this is the supported way), then
    \\     check with `camera-agent auth status`.
    \\       "override": {
    \\         "rotation": 90, "quality": 95,
    \\         "out": "~/pics/camera/",
    \\         "video": { "fps": 10 },
    \\         "photo": { "quality": 100 }
    \\       }
    \\     Fields: facing (front|back), width, height, fps,
    \\     quality, rotation — same ranges as the flags — plus
    \\     "out", the output location: a value ending in / is a
    \\     directory (timestamped names are created inside it,
    \\     e.g. "~/pics/camera/"); any other value is the exact
    \\     file path, overwritten on each capture (e.g.
    \\     "~/pics/latest.jpg"). ~ expands to your home
    \\     directory; the directory must already exist.
    \\     Precedence: -o flag > override.<command>.out >
    \\     override.out > timestamped name in the current
    \\     directory. The Output line marks override paths
    \\     (default). Shared
    \\     fields apply to both commands; the "photo"/"video"
    \\     sub-objects refine them per command. Precedence per
    \\     field: flag > override.<command> > override > device
    \\     configuration. Captures print the source of each value:
    \\     (temporary) = flag, (default) = override, unmarked =
    \\     device. --no-overrides skips the override layer for one
    \\     capture. An invalid override (unknown key, out of range)
    \\     fails photo/video with the field named; other
    \\     commands keep working. Overrides never change the
    \\     device's stored configuration.
    \\

    \\5. Profiles (multiple devices):
    \\     One config file can hold several devices. The top-level
    \\     endpoint/user/pass/override are the default profile;
    \\     named profiles live under "profiles", each with its
    \\     own endpoint, credentials and override:
    \\       "profiles": {
    \\         "porch": {
    \\           "endpoint": "http://100.101.102.159:8080",
    \\           "user": "cam", "pass": "secret",
    \\           "override": { "rotation": 180, "out": "~/pics/porch/" }
    \\         }
    \\       }
    \\     Select one with the global --profile flag (before the
    \\     command) or CAMERA_AGENT_PROFILE:
    \\       camera-agent --profile porch photo
    \\     Create or update a profile by logging in with it:
    \\       camera-agent --profile porch auth login http://100.101.102.159:8080
    \\     auth status lists the profiles; auth logout removes
    \\     the selected one (plain logout clears the default
    \\     profile and keeps named ones). --endpoint still
    \\     overrides the endpoint for one run. Profile names:
    \\     letters, digits, '.', '_' and '-', starting with a
    \\     letter or digit. There are no profile management
    \\     commands: edit the JSON directly (agents: this is
    \\     the supported way), or create profiles via login.
    \\     Rewriting the config (login/logout) preserves
    \\     profiles and any other keys it does not own.
    \\
    \\6. Housekeeping:
    \\     camera-agent auth status                  check config + connection
    \\     camera-agent auth logout                  forget the saved config
    \\
    \\Config lives in ~/.config/camera-agent/config.json (mode 0600).
    \\CAMERA_AGENT_ENDPOINT / CAMERA_AGENT_USER / CAMERA_AGENT_PASS /
    \\CAMERA_AGENT_PROFILE and the global --endpoint / --profile
    \\flags override it for one-off use.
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
        \\  logout   Forget the saved config. With --profile, removes
        \\      only that profile; otherwise clears the default
        \\      profile and keeps named ones.
        \\
    else if (std.mem.eql(u8, cmd, "status"))
        "Usage: camera-agent status\n\nShow device status from GET /api/status.\n"
    else if (std.mem.eql(u8, cmd, "photo"))
        \\Usage: camera-agent photo [-o <file>] [-q] [--no-overrides]
        \\                         [--facing front|back]
        \\                         [--width <n>] [--height <n>] [--fps <n>]
        \\                         [--quality <n>] [--rotation <deg>]
        \\

        \\Capture a JPEG photo via GET /snapshot.jpg. Default file:
        \\photo-<timestamp>.jpg
        \\

        \\Camera options are temporary: they apply to this capture
        \\only and do not change the device configuration (use
        \\`config set` for lasting changes).
        \\
        \\Before capturing, the effective parameters are printed
        \\step by step: endpoint, output file, and the camera
        \\settings (the device configuration merged with the
        \\temporary options, marked "(temporary)"), followed by
        \\the result and the time taken. -q / --quiet silences
        \\all of it (errors still go to stderr).
        \\
        \\Persistent per-client defaults can live in the config
        \\file's "override" object (marked "(default)" above),
        \\including the output location ("out": a directory
        \\ending in /, or an exact path). --no-overrides skips
        \\them for one capture. See `camera-agent guide`.
        \\Example: camera-agent photo -o door.jpg --facing back --width 1920 --height 1080 --quality 90
        \\

    else if (std.mem.eql(u8, cmd, "config"))
        \\Usage: camera-agent config get
        \\       camera-agent config set [--facing front|back] [--width <n>] [--height <n>]
        \\                         [--fps <n>] [--quality <n>] [--rotation <deg>]
        \\
        \\`set` sends only the fields you give (POST /api/camera).
        \\
    else if (std.mem.eql(u8, cmd, "video"))
        \\Usage: camera-agent video [-o <file>] [-q] [--no-overrides]
        \\                         [--duration <seconds>]
        \\                         [--frames <n>] [--format avi|mjpeg]
        \\                         [--facing front|back] [--width <n>]
        \\                         [--height <n>] [--fps <n>]
        \\                         [--quality <n>] [--rotation <deg>]
        \\
        \\Record the MJPEG stream (GET /video.mjpeg) to a file.
        \\Default: 10 seconds to video-<timestamp>.avi in local
        \\time, as AVI (MJPG) with the measured frame rate, which
        \\players pace and seek correctly. --format mjpeg writes
        \\bare back-to-back JPEG frames instead. Recording stops
        \\at whichever of --duration / --frames comes first.
        \\Camera options are temporary, as with photo.
        \\Before recording, the effective parameters are printed
        \\step by step (endpoint, output, merged camera settings),
        \\and the result line reports frames, size, time and fps.
        \\-q / --quiet silences all of it (errors still go to
        \\stderr). Config-file "override" defaults (marked
        \\"(default)") apply as with photo, including the
        \\output location ("out"); --no-overrides skips them
        \\for one recording. See `camera-agent guide`.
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
    if (cfg.profile_missing) {
        errOut(alloc, "camera-agent: profile '{s}' not found in config. Create it with `camera-agent --profile {s} auth login <endpoint>`, or list profiles with `camera-agent auth status`.\n", .{ cfg.profile_name.?, cfg.profile_name.? });
        return false;
    }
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
/// `config set` and `photo`.
/// Build temporary camera settings as a query string
/// (facing=front&targetWidth=1920&...) from the shared camera
/// flags, or null when none were given. Same validation as
/// buildCameraBody; the device applies these to one request only.
/// Temporary camera options from capture flags (photo/video).
/// Null fields keep the device's stored value for this capture.
const CaptureOptions = struct {
    facing: ?[]const u8 = null,
    width: ?i64 = null,
    height: ?i64 = null,
    fps: ?i64 = null,
    quality: ?i64 = null,
    rotation: ?i64 = null,

    fn isEmpty(self: CaptureOptions) bool {
        return self.facing == null and self.width == null and self.height == null and
            self.fps == null and self.quality == null and self.rotation == null;
    }
};

fn parseCaptureOptions(alloc: Allocator, args: []const []const u8) !CaptureOptions {
    var opts = CaptureOptions{};
    if (flagValue(args, "--facing")) |facing| {
        if (!std.mem.eql(u8, facing, "front") and !std.mem.eql(u8, facing, "back")) {
            errOut(alloc, "camera-agent: --facing must be 'front' or 'back'.\n", .{});
            return error.Usage;
        }
        opts.facing = facing;
    }
    opts.width = try parseIntFlag(alloc, args, "--width", 16, 16384);
    opts.height = try parseIntFlag(alloc, args, "--height", 16, 16384);
    opts.fps = try parseIntFlag(alloc, args, "--fps", 1, 240);
    opts.quality = try parseIntFlag(alloc, args, "--quality", 10, 100);
    opts.rotation = try parseIntFlag(alloc, args, "--rotation", -360, 360);
    return opts;
}

fn buildCameraQuery(alloc: Allocator, opts: CaptureOptions) !?[]u8 {
    if (opts.isEmpty()) return null;
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var first = true;
    if (opts.facing) |facing| {
        try list.print(alloc, "facing={s}", .{facing});
        first = false;
    }
    const fields = .{
        .{ "targetWidth", opts.width },
        .{ "targetHeight", opts.height },
        .{ "targetFps", opts.fps },
        .{ "jpegQuality", opts.quality },
        .{ "rotationOffset", opts.rotation },
    };
    inline for (fields) |f| {
        if (f[1]) |v| {
            if (!first) try list.append(alloc, '&');
            first = false;
            try list.print(alloc, "{s}={d}", .{ f[0], v });
        }
    }
    return try list.toOwnedSlice(alloc);
}

/// The device's stored camera configuration, as far as
/// GET /api/camera exposes it (Legacy exposes facing only).
const DeviceCamera = struct {
    facing: ?[]u8 = null, // lowercase, owned
    width: ?i64 = null,
    height: ?i64 = null,
    fps: ?i64 = null,
    quality: ?i64 = null,
    rotation: ?i64 = null,
    enabled: ?bool = null,

    fn deinit(self: *DeviceCamera, alloc: Allocator) void {
        if (self.facing) |f| alloc.free(f);
    }
};

fn jsonIntField(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

/// Best-effort device config fetch for display; null on any
/// failure (the capture itself will surface real errors).
fn fetchDeviceCamera(alloc: Allocator, cfg: *const Config) ?DeviceCamera {
    const res = httpRequest(alloc, cfg, .GET, "/api/camera", null) catch return null;
    defer alloc.free(res.body);
    if (res.status != 200) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, res.body, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    var dev = DeviceCamera{};
    if (obj.get("facing")) |v| {
        if (v == .string) {
            dev.facing = std.ascii.allocLowerString(alloc, v.string) catch null;
        }
    }
    dev.width = jsonIntField(obj, "targetWidth");
    dev.height = jsonIntField(obj, "targetHeight");
    dev.fps = jsonIntField(obj, "targetFps");
    dev.quality = jsonIntField(obj, "jpegQuality");
    dev.rotation = jsonIntField(obj, "rotationOffset");
    if (obj.get("enabled")) |v| {
        if (v == .bool) dev.enabled = v.bool;
    }
    return dev;
}

fn hasFlag(args: []const []const u8, name: []const u8) bool {
    for (args) |a| {
        if (std.mem.eql(u8, a, name)) return true;
    }
    return false;
}

fn isQuiet(args: []const []const u8) bool {
    return hasFlag(args, "-q") or hasFlag(args, "--quiet");
}

/// Print the parameters a capture will run with: the device's
/// stored configuration merged with the config-file override
/// defaults (marked "(default)") and this command's flags
/// (marked "(temporary)"). Unknown device values (the Legacy
/// app before v1.2.8 exposed facing only) show as "?".
fn printCaptureParams(
    alloc: Allocator,
    cfg: *const Config,
    out_path: []const u8,
    out_from_override: bool,
    out_note: ?[]const u8,
    flags: CaptureOptions,
    ov: CaptureOptions,
    device: ?*const DeviceCamera,
) void {
    out(alloc, "Endpoint: {s}\n", .{cfg.endpoint.?});
    out(alloc, "Output: {s}{s}", .{ out_path, if (out_from_override) " (default)" else "" });
    if (out_note) |note| out(alloc, " ({s})", .{note});
    out(alloc, "\n", .{});

    const Source = enum { flag, override, device, none };
    const Resolved = struct { v: ?i64, src: Source };
    const resolve = struct {
        fn int(f: ?i64, o: ?i64, d: ?i64) Resolved {
            if (f) |n| return .{ .v = n, .src = .flag };
            if (o) |n| return .{ .v = n, .src = .override };
            if (d) |n| return .{ .v = n, .src = .device };
            return .{ .v = null, .src = .none };
        }
        fn marker(src: Source) []const u8 {
            return switch (src) {
                .flag => " (temporary)",
                .override => " (default)",
                else => "",
            };
        }
    };

    const dev_facing: ?[]const u8 = if (device) |d| d.facing else null;
    const facing_src: Source = if (flags.facing != null) .flag else if (ov.facing != null) .override else if (dev_facing != null) .device else .none;
    const facing_val: ?[]const u8 = flags.facing orelse ov.facing orelse dev_facing;
    const w = resolve.int(flags.width, ov.width, if (device) |d| d.width else null);
    const h = resolve.int(flags.height, ov.height, if (device) |d| d.height else null);
    const fps = resolve.int(flags.fps, ov.fps, if (device) |d| d.fps else null);
    const quality = resolve.int(flags.quality, ov.quality, if (device) |d| d.quality else null);
    const rotation = resolve.int(flags.rotation, ov.rotation, if (device) |d| d.rotation else null);
    const size_src: Source = if (w.src == .flag or h.src == .flag) .flag else if (w.src == .override or h.src == .override) .override else if (w.src == .device or h.src == .device) .device else .none;

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    var first = true;
    const appendSeg = struct {
        fn seg(l: *std.ArrayList(u8), a: Allocator, first_ptr: *bool, text: []const u8) bool {
            if (!first_ptr.*) l.appendSlice(a, ", ") catch return false;
            first_ptr.* = false;
            l.appendSlice(a, text) catch return false;
            return true;
        }
    }.seg;

    if (device != null) {
        line.appendSlice(alloc, "Camera: ") catch return;
        var buf: [128]u8 = undefined;
        if (!appendSeg(&line, alloc, &first, std.fmt.bufPrint(&buf, "facing={s}{s}", .{ facing_val orelse "?", resolve.marker(facing_src) }) catch return)) return;
        const size_text = blk: {
            if (w.v != null and h.v != null) break :blk std.fmt.bufPrint(&buf, "size={d}x{d}{s}", .{ w.v.?, h.v.?, resolve.marker(size_src) }) catch return;
            if (w.v != null) break :blk std.fmt.bufPrint(&buf, "size={d}x?{s}", .{ w.v.?, resolve.marker(size_src) }) catch return;
            if (h.v != null) break :blk std.fmt.bufPrint(&buf, "size=?x{d}{s}", .{ h.v.?, resolve.marker(size_src) }) catch return;
            break :blk "size=?";
        };
        if (!appendSeg(&line, alloc, &first, size_text)) return;
        const fields = .{
            .{ "fps", fps },
            .{ "quality", quality },
            .{ "rotation", rotation },
        };
        inline for (fields) |f| {
            const text = if (f[1].v) |n|
                std.fmt.bufPrint(&buf, "{s}={d}{s}", .{ f[0], n, resolve.marker(f[1].src) }) catch return
            else
                std.fmt.bufPrint(&buf, "{s}=?", .{f[0]}) catch return;
            if (!appendSeg(&line, alloc, &first, text)) return;
        }
        out(alloc, "{s}\n", .{line.items});
        if (device.?.enabled) |enabled| {
            if (!enabled) out(alloc, "Note: camera is disabled on the device.\n", .{});
        }
        return;
    }

    // Device config unavailable: show what was requested locally.
    const any_requested = facing_src == .flag or facing_src == .override or
        size_src == .flag or size_src == .override or
        fps.src == .flag or fps.src == .override or
        quality.src == .flag or quality.src == .override or
        rotation.src == .flag or rotation.src == .override;
    if (!any_requested) {
        out(alloc, "Camera: device defaults (config unavailable)\n", .{});
        return;
    }
    line.appendSlice(alloc, "Camera: device config unavailable; requested: ") catch return;
    var buf: [128]u8 = undefined;
    if (facing_src == .flag or facing_src == .override) {
        if (!appendSeg(&line, alloc, &first, std.fmt.bufPrint(&buf, "facing={s}{s}", .{ facing_val.?, resolve.marker(facing_src) }) catch return)) return;
    }
    if (size_src == .flag or size_src == .override) {
        const size_text = blk: {
            if (w.v != null and h.v != null) break :blk std.fmt.bufPrint(&buf, "size={d}x{d}{s}", .{ w.v.?, h.v.?, resolve.marker(size_src) }) catch return;
            if (w.v != null) break :blk std.fmt.bufPrint(&buf, "size={d}x?{s}", .{ w.v.?, resolve.marker(size_src) }) catch return;
            break :blk std.fmt.bufPrint(&buf, "size=?x{d}{s}", .{ h.v.?, resolve.marker(size_src) }) catch return;
        };
        if (!appendSeg(&line, alloc, &first, size_text)) return;
    }
    const fields = .{
        .{ "fps", fps },
        .{ "quality", quality },
        .{ "rotation", rotation },
    };
    inline for (fields) |f| {
        if (f[1].src == .flag or f[1].src == .override) {
            const text = std.fmt.bufPrint(&buf, "{s}={d}{s}", .{ f[0], f[1].v.?, resolve.marker(f[1].src) }) catch return;
            if (!appendSeg(&line, alloc, &first, text)) return;
        }
    }
    out(alloc, "{s}\n", .{line.items});
}

/// The override layer for one capture: camera options plus the
/// output-location default.
const CapDefaults = struct {
    opts: CaptureOptions = .{},
    out: ?[]const u8 = null,
};

/// Gate for photo/video: a broken override object fails the
/// capture with a named error, unless --no-overrides skips the
/// layer entirely. Returns the override layer to apply.
fn captureOverrides(alloc: Allocator, cfg: *const Config, args: []const []const u8, is_video: bool) ?CapDefaults {
    if (hasFlag(args, "--no-overrides")) return .{};
    if (cfg.override_error) |e| {
        errOut(alloc, "camera-agent: invalid override in config: {s}.\n", .{e});
        errOut(alloc, "Fix the \"override\" object in ~/.config/camera-agent/config.json, or pass --no-overrides for this capture.\n", .{});
        return null;
    }
    return .{ .opts = commandOverrides(cfg, is_video), .out = overrideOut(cfg, is_video) };
}

fn dirExists(path: []const u8) bool {
    var d = if (std.fs.path.isAbsolute(path))
        std.fs.openDirAbsolute(path, .{}) catch return false
    else
        std.fs.cwd().openDir(path, .{}) catch return false;
    d.close();
    return true;
}

fn parentDirExists(path: []const u8) bool {
    return dirExists(std.fs.path.dirname(path) orelse ".");
}

/// Expand a leading ~ or ~/ to the home directory.
fn expandHome(alloc: Allocator, path: []const u8) ?[]u8 {
    const tilde = std.mem.eql(u8, path, "~") or std.mem.startsWith(u8, path, "~/") or std.mem.startsWith(u8, path, "~\\");
    if (!tilde) return alloc.dupe(u8, path) catch null;
    const home = std.process.getEnvVarOwned(alloc, "HOME") catch
        std.process.getEnvVarOwned(alloc, "USERPROFILE") catch {
        errOut(alloc, "camera-agent: cannot expand '~' in override.out: HOME is not set.\n", .{});
        return null;
    };
    defer alloc.free(home);
    if (path.len == 1) return alloc.dupe(u8, home) catch null;
    return std.fs.path.join(alloc, &.{ home, path[2..] }) catch null;
}

const ResolvedOut = struct { path: []u8, from_override: bool };

/// Resolve the output path: -o flag > override.out > the
/// timestamped default name. An override.out ending in '/' is a
/// directory that receives the timestamped name; any other
/// value is the exact file path (overwritten each capture).
/// The directory must already exist. Prints its own error and
/// returns null on failure.
fn resolveOutPath(alloc: Allocator, flag_out: ?[]const u8, ov_out: ?[]const u8, default_name: []const u8) ?ResolvedOut {
    if (flag_out) |f| {
        if (!parentDirExists(f)) {
            errOut(alloc, "camera-agent: output directory does not exist: {s}\n", .{std.fs.path.dirname(f) orelse "."});
            return null;
        }
        return .{ .path = alloc.dupe(u8, f) catch return null, .from_override = false };
    }
    if (ov_out) |o| {
        const dir_form = o.len > 0 and (o[o.len - 1] == '/' or o[o.len - 1] == '\\');
        const expanded = expandHome(alloc, o) orelse return null;
        defer alloc.free(expanded);
        if (dir_form) {
            const trimmed = std.mem.trimRight(u8, expanded, "/\\");
            const dir_path = if (trimmed.len == 0) expanded[0..1] else trimmed;
            if (!dirExists(dir_path)) {
                errOut(alloc, "camera-agent: output directory does not exist: {s} (from override.out; create it or fix the path)\n", .{dir_path});
                return null;
            }
            const joined = std.fs.path.join(alloc, &.{ dir_path, default_name }) catch return null;
            return .{ .path = joined, .from_override = true };
        }
        if (!parentDirExists(expanded)) {
            errOut(alloc, "camera-agent: output directory does not exist: {s} (parent of override.out {s}; create it or fix the path)\n", .{ std.fs.path.dirname(expanded) orelse ".", o });
            return null;
        }
        return .{ .path = alloc.dupe(u8, expanded) catch return null, .from_override = true };
    }
    return .{ .path = alloc.dupe(u8, default_name) catch return null, .from_override = false };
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
        [_][]const u8{ "-o", "--output", "--duration", "--frames", "--format", "--facing", "--width", "--height", "--fps", "--quality", "--rotation", "-q", "--quiet", "--no-overrides" }
    else
        [_][]const u8{ "-o", "--output", "--facing", "--width", "--height", "--fps", "--quality", "--rotation", "-q", "--quiet", "--no-overrides" };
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
            errOut(alloc, "camera-agent: unknown option '{s}'. Run `camera-agent {s} --help`.\n", .{ a, if (allow_video_flags) "video" else "photo" });
            return false;
        }
        if (std.mem.eql(u8, a, "-q") or std.mem.eql(u8, a, "--quiet") or std.mem.eql(u8, a, "--no-overrides")) continue; // valueless
        if (i + 1 >= args.len) {
            errOut(alloc, "camera-agent: {s} needs a value.\n", .{a});
            return false;
        }
        i += 1; // skip the flag's value
    }
    return true;
}

fn cmdPhoto(alloc: Allocator, cfg: *const Config, args: []const []const u8) u8 {
    if (!requireEndpoint(alloc, cfg)) return fail_exit;
    if (!validateCaptureArgs(alloc, args, false)) return usage_exit;
    const quiet = isQuiet(args);
    const flag_opts = parseCaptureOptions(alloc, args) catch return usage_exit;
    const defaults = captureOverrides(alloc, cfg, args, false) orelse return fail_exit;
    const ov = defaults.opts;
    const opts = mergeOptions(flag_opts, ov);
    const default_name_owned: ?[]u8 = timestampName(alloc, "photo", "jpg") catch null;
    defer if (default_name_owned) |p| alloc.free(p);
    const resolved = resolveOutPath(alloc, flagValue(args, "-o") orelse flagValue(args, "--output"), defaults.out, default_name_owned orelse "photo.jpg") orelse return fail_exit;
    defer alloc.free(resolved.path);
    const out_path = resolved.path;

    const start_ms = std.time.milliTimestamp();
    if (!quiet) {
        var device = fetchDeviceCamera(alloc, cfg);
        defer if (device) |*d| d.deinit(alloc);
        printCaptureParams(alloc, cfg, out_path, resolved.from_override, null, flag_opts, ov, if (device) |*d| d else null);
        out(alloc, "Capturing photo...\n", .{});
    }

    // Optional camera options ride along as query parameters: the
    // device applies them to this capture only and keeps its stored
    // configuration untouched.
    const query = buildCameraQuery(alloc, opts) catch return usage_exit;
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
    std.fs.cwd().writeFile(.{ .sub_path = out_path, .data = res.body }) catch |e| {
        // Do not leave a partial image behind on write failure.
        std.fs.cwd().deleteFile(out_path) catch {};
        errOut(alloc, "camera-agent: cannot write {s}: {s}\n", .{ out_path, @errorName(e) });
        return fail_exit;
    };
    if (!quiet) {
        const elapsed_s = @as(f64, @floatFromInt(std.time.milliTimestamp() - start_ms)) / 1000.0;
        out(alloc, "Photo saved to {s} ({d} bytes, {d:.2}s)\n", .{ out_path, res.body.len, elapsed_s });
    }
    return 0;
}

/// Scan one JPEG frame starting at buf[0..2] == SOI. Returns the
/// frame length in bytes (through EOI), .incomplete when more
/// bytes are needed, or .invalid when the bytes cannot be a JPEG
/// frame. Marker-aware: segment payloads (including EXIF
/// thumbnails inside APP1) are skipped by length, and entropy
/// data is scanned honoring 0xFF00 stuffing and restart markers,
/// so an EOI inside a thumbnail never cuts a frame short.
const FrameScan = union(enum) { complete: usize, incomplete, invalid };

fn scanJpegFrame(buf: []const u8) FrameScan {
    if (buf.len < 2) return .incomplete;
    if (buf[0] != 0xFF or buf[1] != 0xD8) return .invalid;
    var pos: usize = 2;
    while (true) {
        // Marker: 0xFF, optional 0xFF fill bytes, marker byte.
        if (pos >= buf.len) return .incomplete;
        if (buf[pos] != 0xFF) return .invalid;
        var mpos = pos + 1;
        while (mpos < buf.len and buf[mpos] == 0xFF) mpos += 1;
        if (mpos >= buf.len) return .incomplete;
        const marker = buf[mpos];
        if (marker == 0x00) return .invalid; // stuffed byte outside entropy data
        if (marker == 0xD9) return .{ .complete = mpos + 1 }; // EOI
        if (marker == 0x01 or (marker >= 0xD0 and marker <= 0xD8)) {
            pos = mpos + 1; // standalone marker, no payload
            continue;
        }
        // Segment with a 2-byte length that includes itself.
        if (mpos + 3 > buf.len) return .incomplete;
        const seg_len = std.mem.readInt(u16, buf[mpos + 1 ..][0..2], .big);
        if (seg_len < 2) return .invalid;
        const seg_end = mpos + 1 + seg_len;
        if (seg_end > buf.len) return .incomplete;
        if (marker != 0xDA) { // not SOS: skip segment
            pos = seg_end;
            continue;
        }
        // SOS: entropy-coded data until EOI or the next marker.
        var i = seg_end;
        while (true) {
            const ff = std.mem.indexOfScalarPos(u8, buf, i, 0xFF) orelse return .incomplete;
            if (ff + 1 >= buf.len) return .incomplete;
            const next = buf[ff + 1];
            if (next == 0x00 or (next >= 0xD0 and next <= 0xD7)) {
                i = ff + 2; // stuffed byte or restart marker
                continue;
            }
            if (next == 0xFF) {
                i = ff + 1; // fill byte
                continue;
            }
            if (next == 0xD9) return .{ .complete = ff + 2 }; // EOI
            pos = ff; // another marker (e.g. next scan): parse it
            break;
        }
    }
}


fn dropFront(list: *std.ArrayList(u8), count: usize) void {
    if (count == 0) return;
    const rest = list.items.len - count;
    std.mem.copyForwards(u8, list.items[0..rest], list.items[count..]);
    list.shrinkRetainingCapacity(rest);
}


/// Width/height from a JPEG frame's SOF segment, if present.
fn jpegDimensions(buf: []const u8) ?struct { width: u32, height: u32 } {
    if (buf.len < 2 or buf[0] != 0xFF or buf[1] != 0xD8) return null;
    var pos: usize = 2;
    while (pos + 4 <= buf.len) {
        if (buf[pos] != 0xFF) return null;
        var mpos = pos + 1;
        while (mpos < buf.len and buf[mpos] == 0xFF) mpos += 1;
        if (mpos >= buf.len) return null;
        const marker = buf[mpos];
        if (marker == 0xD9 or marker == 0xDA) return null;
        if (marker == 0x01 or (marker >= 0xD0 and marker <= 0xD8)) {
            pos = mpos + 1;
            continue;
        }
        if (mpos + 3 > buf.len) return null;
        const seg_len = std.mem.readInt(u16, buf[mpos + 1 ..][0..2], .big);
        if (seg_len < 2) return null;
        const is_sof = (marker >= 0xC0 and marker <= 0xCF and marker != 0xC4 and marker != 0xC8 and marker != 0xCC);
        if (is_sof) {
            if (mpos + 8 > buf.len) return null;
            return .{
                .height = std.mem.readInt(u16, buf[mpos + 4 ..][0..2], .big),
                .width = std.mem.readInt(u16, buf[mpos + 6 ..][0..2], .big),
            };
        }
        pos = mpos + 1 + seg_len;
    }
    return null;
}

/// Minimal AVI (MJPG) writer. Raw MJPEG files carry no frame
/// rate, so players guess the duration and pacing (GStreamer
/// showed a 3-second clip as 23 hours). AVI stores an explicit
/// frame rate measured from the stream, which every player
/// honors. Frames are appended as they arrive; header sizes and
/// the idx1 index are patched in at the end. The frame rate is
/// measured between frame-start (SOI) arrival times, so frame
/// size and scan delay do not skew it. AVI 1.0 stores sizes and
/// index offsets in u32, so recording stops before the finished
/// file would pass 4 GiB (error.AviTooLarge).
const AviWriter = struct {
    file: std.fs.File,
    pos: u64 = 0,
    movi_data_start: u64 = 0,
    movi_bytes: u64 = 0, // chunk bytes after the "movi" fourcc
    index: std.ArrayList(IndexEntry) = .empty,
    width: u32 = 0,
    height: u32 = 0,
    max_frame: u32 = 0,
    total_frame_bytes: u64 = 0,
    frames: u64 = 0,
    first_frame_ms: i64 = 0,
    last_frame_ms: i64 = 0,

    const IndexEntry = struct { offset: u32, size: u32 };
    const header_len: u64 = 232;
    /// Ceiling for the finished file (frame chunks + idx1):
    /// RIFF size, movi size, and idx1 offsets are all u32.
    const max_file_bytes: u64 = 0xFFFF_FF00;

    /// Would appending a frame of this size (plus its idx1
    /// entry at finalize time) pass the 4 GiB ceiling?
    fn wouldExceed(self: *const AviWriter, jpeg_len: usize) bool {
        const chunk = 8 + jpeg_len + (jpeg_len % 2);
        const index_bytes = 8 + (self.frames + 1) * 16;
        return self.pos + chunk + index_bytes > max_file_bytes;
    }

    fn writeAll(self: *AviWriter, bytes: []const u8) !void {
        try self.file.writeAll(bytes);
        self.pos += bytes.len;
    }

    fn writeU32(self: *AviWriter, v: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, v, .little);
        try self.writeAll(&buf);
    }

    fn patchU32(self: *AviWriter, at: u64, v: u32) !void {
        try self.file.seekTo(at);
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, v, .little);
        try self.file.writeAll(&buf);
    }

    fn patchU16(self: *AviWriter, at: u64, v: u16) !void {
        try self.file.seekTo(at);
        var buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf, v, .little);
        try self.file.writeAll(&buf);
    }

    /// Write the placeholder header; sizes/fps/dimensions are
    /// patched by finalize().
    fn init(file: std.fs.File) !AviWriter {
        var w = AviWriter{ .file = file };
        try w.writeAll("RIFF");
        try w.writeU32(0); // RIFF size, patched
        try w.writeAll("AVI ");
        try w.writeAll("LIST");
        try w.writeU32(200); // hdrl size
        try w.writeAll("hdrl");
        try w.writeAll("avih");
        try w.writeU32(56);
        try w.writeAll(&[_]u8{0} ** 56);
        try w.writeAll("LIST");
        try w.writeU32(124); // strl size
        try w.writeAll("strl");
        try w.writeAll("strh");
        try w.writeU32(64);
        try w.writeAll("vids");
        try w.writeAll("MJPG");
        try w.writeAll(&[_]u8{0} ** 56);
        try w.writeAll("strf");
        try w.writeU32(40);
        try w.writeU32(40); // biSize
        try w.writeAll(&[_]u8{0} ** 36);
        try w.writeAll("LIST");
        try w.writeU32(0); // movi size, patched
        try w.writeAll("movi");
        std.debug.assert(w.pos == header_len);
        w.movi_data_start = w.pos;
        return w;
    }

    /// frame_start_ms is when this frame's SOI bytes arrived,
    /// not when the scan completed.
    fn writeFrame(self: *AviWriter, alloc: Allocator, jpeg: []const u8, frame_start_ms: i64) !void {
        if (self.wouldExceed(jpeg.len)) return error.AviTooLarge;
        if (self.frames == 0) {
            self.first_frame_ms = frame_start_ms;
            if (jpegDimensions(jpeg)) |d| {
                self.width = d.width;
                self.height = d.height;
            }
        }
        self.last_frame_ms = frame_start_ms;
        const offset: u32 = @intCast(self.pos - self.movi_data_start);
        try self.writeAll("00dc");
        try self.writeU32(@intCast(jpeg.len));
        try self.writeAll(jpeg);
        if (jpeg.len % 2 == 1) try self.writeAll(&[_]u8{0});
        try self.index.append(alloc, .{ .offset = offset, .size = @intCast(jpeg.len) });
        self.movi_bytes = self.pos - self.movi_data_start;
        self.frames += 1;
        self.total_frame_bytes += jpeg.len;
        if (jpeg.len > self.max_frame) self.max_frame = @intCast(jpeg.len);
    }

    fn fpsRational(self: *const AviWriter, elapsed_ms: i64) struct { num: u32, den: u32 } {
        var num: u64 = 10;
        var den: u64 = 1;
        if (self.frames >= 2 and self.last_frame_ms > self.first_frame_ms) {
            num = (self.frames - 1) * 1000;
            den = @intCast(self.last_frame_ms - self.first_frame_ms);
        } else if (self.frames >= 1 and elapsed_ms > 0) {
            num = self.frames * 1000;
            den = @intCast(elapsed_ms);
        }
        const g = std.math.gcd(num, den);
        num /= g;
        den /= g;
        if (num > 240 * den) {
            num = 240;
            den = 1;
        }
        if (num < den) {
            num = 1;
            den = 1;
        }
        return .{ .num = @intCast(num), .den = @intCast(den) };
    }

    fn finalize(self: *AviWriter, elapsed_ms: i64) !void {
        const fps = self.fpsRational(elapsed_ms);
        // idx1 index
        try self.writeAll("idx1");
        try self.writeU32(@intCast(self.index.items.len * 16));
        for (self.index.items) |e| {
            try self.writeAll("00dc");
            try self.writeU32(0x10); // keyframe
            try self.writeU32(e.offset);
            try self.writeU32(e.size);
        }
        const file_size = self.pos;
        const usec_per_frame: u32 = @intCast(1_000_000 * @as(u64, fps.den) / fps.num);
        const max_bytes_per_sec: u32 = if (self.frames > 0)
            @intCast(self.total_frame_bytes * fps.num / (self.frames * fps.den))
        else
            0;
        // RIFF size and movi size
        try self.patchU32(4, @intCast(file_size - 8));
        try self.patchU32(224, @intCast(4 + self.movi_bytes));
        // avih fields (data starts at 32)
        try self.patchU32(32, usec_per_frame);
        try self.patchU32(36, max_bytes_per_sec);
        try self.patchU32(44, 0x10); // AVIF_HASINDEX
        try self.patchU32(48, @intCast(self.frames));
        try self.patchU32(56, 1); // dwStreams
        try self.patchU32(60, self.max_frame);
        try self.patchU32(64, self.width);
        try self.patchU32(68, self.height);
        // strh fields (data starts at 108)
        try self.patchU32(128, fps.den); // dwScale
        try self.patchU32(132, fps.num); // dwRate
        try self.patchU32(140, @intCast(self.frames)); // dwLength
        try self.patchU32(144, self.max_frame);
        try self.patchU32(148, 0xFFFF_FFFF); // dwQuality
        try self.patchU16(160, @intCast(@min(self.width, 32767))); // rcFrame.right
        try self.patchU16(162, @intCast(@min(self.height, 32767))); // rcFrame.bottom
        // strf fields (data starts at 180)
        try self.patchU32(184, self.width);
        try self.patchU32(188, self.height);
        try self.patchU16(192, 1); // biPlanes
        try self.patchU16(194, 24); // biBitCount
        try self.file.seekTo(196);
        try self.file.writeAll("MJPG"); // biCompression
        try self.patchU32(200, self.width * self.height * 3); // biSizeImage
    }

    fn fpsFloat(self: *const AviWriter, elapsed_ms: i64) f64 {
        const fps = self.fpsRational(elapsed_ms);
        return @as(f64, @floatFromInt(fps.num)) / @as(f64, @floatFromInt(fps.den));
    }
};

test "avi writer refuses frames that would pass the 4 GiB cap" {
    var w = AviWriter{ .file = undefined, .pos = AviWriter.max_file_bytes - 100, .frames = 3 };
    // 200-byte frame: chunk 208 + idx1 share 72 = 280 > 100 left.
    try std.testing.expect(w.wouldExceed(200));
    // 10-byte frame: chunk 18 + idx1 share 72 = 90 <= 100 left.
    try std.testing.expect(!w.wouldExceed(10));
    // A fresh writer accepts ordinary frames.
    var fresh = AviWriter{ .file = undefined, .pos = AviWriter.header_len };
    try std.testing.expect(!fresh.wouldExceed(1_000_000));
}

test "avi fps is measured between frame-start arrivals" {
    // 3 frames whose SOIs arrived 500ms apart: 2 intervals over
    // 1000ms = 2 fps, regardless of total elapsed time.
    var w = AviWriter{ .file = undefined, .frames = 3, .first_frame_ms = 1000, .last_frame_ms = 2000 };
    const fps = w.fpsRational(5000);
    try std.testing.expectEqual(@as(u32, 2), fps.num);
    try std.testing.expectEqual(@as(u32, 1), fps.den);
}

/// Record the MJPEG stream to a file for a bounded time/frame
/// count. Complete JPEG frames are extracted from the multipart
/// stream (a trailing partial frame is dropped, never written)
/// and stored as AVI (MJPG) by default: raw MJPEG carries no
/// frame rate, so players guess the pacing and duration badly.
/// --format mjpeg writes the bare back-to-back JPEG frames.
fn cmdVideo(alloc: Allocator, cfg: *const Config, args: []const []const u8) u8 {
    if (!requireEndpoint(alloc, cfg)) return fail_exit;
    if (!validateCaptureArgs(alloc, args, true)) return usage_exit;
    const duration = parseIntFlag(alloc, args, "--duration", 1, 3600) catch return usage_exit;
    const duration_s: u64 = @intCast(duration orelse 10);
    const frames_cap = parseIntFlag(alloc, args, "--frames", 1, 100000) catch return usage_exit;
    const format_name = flagValue(args, "--format") orelse "avi";
    const format: enum { avi, mjpeg } = if (std.mem.eql(u8, format_name, "avi"))
        .avi
    else if (std.mem.eql(u8, format_name, "mjpeg"))
        .mjpeg
    else {
        errOut(alloc, "camera-agent: --format must be avi or mjpeg.\n", .{});
        return usage_exit;
    };
    const quiet = isQuiet(args);
    const flag_opts = parseCaptureOptions(alloc, args) catch return usage_exit;
    const defaults = captureOverrides(alloc, cfg, args, true) orelse return fail_exit;
    const ov = defaults.opts;
    const opts = mergeOptions(flag_opts, ov);
    const default_name_owned: ?[]u8 = timestampName(alloc, "video", if (format == .avi) "avi" else "mjpeg") catch null;
    defer if (default_name_owned) |p| alloc.free(p);
    const resolved = resolveOutPath(alloc, flagValue(args, "-o") orelse flagValue(args, "--output"), defaults.out, default_name_owned orelse (if (format == .avi) "video.avi" else "video.mjpeg")) orelse return fail_exit;
    defer alloc.free(resolved.path);
    const out_path = resolved.path;
    if (!quiet) {
        var device = fetchDeviceCamera(alloc, cfg);
        defer if (device) |*d| d.deinit(alloc);
        const note = std.fmt.allocPrint(alloc, "{s}, up to {d}s", .{ format_name, duration_s }) catch null;
        defer if (note) |n| alloc.free(n);
        printCaptureParams(alloc, cfg, out_path, resolved.from_override, note, flag_opts, ov, if (device) |*d| d else null);
    }

    const query = buildCameraQuery(alloc, opts) catch return usage_exit;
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

    const file = std.fs.cwd().createFile(out_path, .{ .truncate = true }) catch |e| {
        errOut(alloc, "camera-agent: cannot create {s}: {s}\n", .{ out_path, @errorName(e) });
        return fail_exit;
    };
    // A failed recording must not leave a header-only or partial
    // file behind that looks like a damaged video: every failure
    // path below deletes the output, success keeps it.
    var succeeded = false;
    defer {
        file.close();
        if (!succeeded) std.fs.cwd().deleteFile(out_path) catch {};
    }

    var avi: ?AviWriter = null;
    defer if (avi) |*a| a.index.deinit(alloc);
    if (format == .avi) {
        avi = AviWriter.init(file) catch |e| {
            errOut(alloc, "camera-agent: cannot write {s}: {s}\n", .{ out_path, @errorName(e) });
            return fail_exit;
        };
    }

    if (!quiet) out(alloc, "Recording video to {s} (up to {d}s)...\n", .{ out_path, duration_s });

    var reader_buf: [4096]u8 = undefined;
    const reader = response.reader(&reader_buf);
    // Small reads: readSliceShort waits for a full buffer, so a big
    // chunk would overshoot the duration/frame limits on slow
    // streams. 1 KiB keeps the overshoot to about one frame.
    var chunk: [1024]u8 = undefined;
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(alloc);
    var frames: u64 = 0;
    var bytes_written: u64 = 0;
    var hit_size_cap = false;
    const start_ms = std.time.milliTimestamp();
    const deadline_ms = start_ms + @as(i64, @intCast(duration_s)) * 1000;
    // Frame timestamps use SOI arrival, not scan completion:
    // chunk_ms is when the chunk being scanned arrived, and
    // frame_soi_ms remembers the chunk in which the current
    // frame's SOI first appeared (a frame can span many chunks).
    var chunk_ms: i64 = start_ms;
    var frame_soi_ms: ?i64 = null;

    recording: while (true) {
        if (std.time.milliTimestamp() >= deadline_ms) break;
        if (frames_cap) |cap| {
            if (frames >= @as(u64, @intCast(cap))) break;
        }
        const n = reader.readSliceShort(&chunk) catch break;
        if (n == 0) break;
        chunk_ms = std.time.milliTimestamp();
        pending.appendSlice(alloc, chunk[0..n]) catch return fail_exit;

        // Extract every complete frame now buffered. Bytes before
        // an SOI are multipart framing and are skipped.
        while (true) {
            if (frames_cap) |cap| {
                if (frames >= @as(u64, @intCast(cap))) break;
            }
            const soi = std.mem.indexOf(u8, pending.items, "\xff\xd8") orelse {
                // Keep a trailing 0xFF: it may be half of a split SOI.
                const keep: usize = if (pending.items.len > 0 and pending.items[pending.items.len - 1] == 0xFF) 1 else 0;
                dropFront(&pending, pending.items.len - keep);
                break;
            };
            if (soi > 0) dropFront(&pending, soi);
            if (frame_soi_ms == null) frame_soi_ms = chunk_ms;
            switch (scanJpegFrame(pending.items)) {
                .complete => |frame_len| {
                    const frame_bytes = pending.items[0..frame_len];
                    if (avi) |*a| {
                        a.writeFrame(alloc, frame_bytes, frame_soi_ms orelse chunk_ms) catch |e| {
                            if (e == error.AviTooLarge) {
                                // Finalize what we have instead of
                                // overflowing the u32 sizes/offsets.
                                hit_size_cap = true;
                                break :recording;
                            }
                            errOut(alloc, "camera-agent: write to {s} failed: {s}\n", .{ out_path, @errorName(e) });
                            return fail_exit;
                        };
                    } else {
                        file.writeAll(frame_bytes) catch |e| {
                            errOut(alloc, "camera-agent: write to {s} failed: {s}\n", .{ out_path, @errorName(e) });
                            return fail_exit;
                        };
                        bytes_written += frame_len;
                    }
                    frames += 1;
                    dropFront(&pending, frame_len);
                    frame_soi_ms = null;
                },
                .incomplete => break,
                .invalid => {
                    dropFront(&pending, 1); // resync past this 0xFF
                    frame_soi_ms = null;
                },
            }
        }
        // A stream that never completes a frame must not grow the
        // buffer without bound.
        if (pending.items.len > 64 * 1024 * 1024) break;
    }

    const elapsed_ms = std.time.milliTimestamp() - start_ms;
    const elapsed_s = @as(f64, @floatFromInt(elapsed_ms)) / 1000.0;
    if (frames == 0) {
        errOut(alloc, "camera-agent: no video frames received from the device.\n", .{});
        return fail_exit;
    }
    if (avi) |*a| {
        a.finalize(elapsed_ms) catch |e| {
            errOut(alloc, "camera-agent: cannot finish {s}: {s}\n", .{ out_path, @errorName(e) });
            return fail_exit;
        };
        bytes_written = a.pos;
        succeeded = true;
        if (!quiet) {
            if (hit_size_cap) out(alloc, "camera-agent: stopped at the AVI 4 GiB size limit; the recording was finalized early. Use --format mjpeg for longer recordings.\n", .{});
            out(alloc, "Video saved: {s} ({d} frames, {d} bytes, {d:.1}s, {d:.1} fps)\n", .{ out_path, frames, bytes_written, elapsed_s, a.fpsFloat(elapsed_ms) });
        }
        return 0;
    }
    succeeded = true;
    if (!quiet) out(alloc, "Video saved: {s} ({d} frames, {d} bytes, {d:.1}s)\n", .{ out_path, frames, bytes_written, elapsed_s });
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
        } else if (std.mem.eql(u8, a, "--profile")) {
            return usageError(alloc, "--profile is a global option: put it before the command, e.g. `camera-agent --profile porch auth login <endpoint>`.", .{});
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
    // Carry the rewrite bookkeeping (profile selection, root
    // fields, other profiles, unknown keys, and the active
    // profile's override) so saving the new login does not
    // wipe data this login does not own.
    cloneBookkeeping(alloc, &cfg, base);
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
    if (cfg.profile_name) |name| {
        if (state) |s| {
            out(alloc, "Logged in to {s} (profile '{s}', cameraState={s}). Config saved.\n", .{ cfg.endpoint.?, name, s });
        } else {
            out(alloc, "Logged in to {s} (profile '{s}'). Config saved.\n", .{ cfg.endpoint.?, name });
        }
    } else if (state) |s| {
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
    if (cfg.profile_name) |n| {
        out(alloc, "profile: {s}\n", .{n});
    } else {
        out(alloc, "profile: (default)\n", .{});
    }
    if (cfg.profiles.len > 0) {
        var names: std.ArrayList(u8) = .empty;
        defer names.deinit(alloc);
        for (cfg.profiles, 0..) |*pe, i| {
            if (i > 0) names.appendSlice(alloc, ", ") catch {};
            names.appendSlice(alloc, pe.name) catch {};
            if (cfg.profile_name != null and std.mem.eql(u8, pe.name, cfg.profile_name.?)) {
                names.appendSlice(alloc, " (active)") catch {};
            }
        }
        out(alloc, "profiles: {s}\n", .{names.items});
    }
    if (cfg.profile_missing) {
        errOut(alloc, "camera-agent: profile '{s}' not found in config. Create it with `camera-agent --profile {s} auth login <endpoint>`.\n", .{ cfg.profile_name.?, cfg.profile_name.? });
        return fail_exit;
    }
    if (cfg.endpoint) |e| {
        out(alloc, "endpoint: {s}\n", .{e});
    } else {
        out(alloc, "endpoint: (none)\n", .{});
        errOut(alloc, "camera-agent: not logged in. Run `camera-agent auth login` (interactive) or `camera-agent auth login <endpoint>`.\n", .{});
        return fail_exit;
    }
    out(alloc, "user: {s}\n", .{cfg.user orelse "(none)"});
    out(alloc, "password: {s}\n", .{if (cfg.pass != null) "set" else "not set"});
    if (cfg.override_error) |e| {
        out(alloc, "overrides: invalid ({s})\n", .{e});
    } else {
        const layers = .{
            .{ "overrides", cfg.ov_shared, cfg.ov_out_shared },
            .{ "overrides (photo)", cfg.ov_photo, cfg.ov_out_photo },
            .{ "overrides (video)", cfg.ov_video, cfg.ov_out_video },
        };
        inline for (layers) |layer| {
            if (!layer[1].isEmpty() or layer[2] != null) {
                if (formatOptions(alloc, layer[1], layer[2])) |text| {
                    defer alloc.free(text);
                    out(alloc, "{s}: {s}\n", .{ layer[0], text });
                } else |_| {}
            }
        }
    }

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

fn cmdAuthLogout(alloc: Allocator, cfg: *Config) u8 {
    const path = configFilePath(alloc) catch return fail_exit;
    defer alloc.free(path);
    const exists = blk: {
        std.fs.cwd().access(path, .{}) catch break :blk false;
        break :blk true;
    };
    if (!exists) {
        out(alloc, "No saved config — already logged out.\n", .{});
        return 0;
    }

    if (cfg.profile_name) |name| {
        // Remove just this profile; root and other profiles stay.
        var idx: ?usize = null;
        for (cfg.profiles, 0..) |*pe, i| {
            if (std.mem.eql(u8, pe.name, name)) {
                idx = i;
                break;
            }
        }
        if (idx == null) {
            out(alloc, "Profile '{s}' not found — nothing to remove.\n", .{name});
            return 0;
        }
        cfg.profiles[idx.?].deinit(alloc);
        const kept = alloc.alloc(ProfileEntry, cfg.profiles.len - 1) catch return fail_exit;
        var w: usize = 0;
        for (cfg.profiles, 0..) |pe, i| {
            if (i == idx.?) continue;
            kept[w] = pe;
            w += 1;
        }
        alloc.free(cfg.profiles);
        cfg.profiles = kept;
        const removed_name = alloc.dupe(u8, name) catch return fail_exit;
        defer alloc.free(removed_name);
        resetActiveToRoot(alloc, cfg);
        if (configIsEmpty(cfg)) {
            std.fs.cwd().deleteFile(path) catch |e| {
                errOut(alloc, "camera-agent: cannot delete {s}: {s}\n", .{ path, @errorName(e) });
                return fail_exit;
            };
            out(alloc, "Logged out profile '{s}'. Saved config deleted.\n", .{removed_name});
            return 0;
        }
        saveConfig(alloc, cfg) catch |e| {
            errOut(alloc, "camera-agent: cannot save {s}: {s}\n", .{ path, @errorName(e) });
            return fail_exit;
        };
        out(alloc, "Logged out profile '{s}'.\n", .{removed_name});
        return 0;
    }

    // Default profile: clear the root fields, keep profiles and
    // unknown keys. Delete the file only when nothing remains.
    if (cfg.root_endpoint) |v| alloc.free(v);
    if (cfg.root_user) |v| alloc.free(v);
    if (cfg.root_pass) |v| alloc.free(v);
    if (cfg.root_override_raw) |v| alloc.free(v);
    cfg.root_endpoint = null;
    cfg.root_user = null;
    cfg.root_pass = null;
    cfg.root_override_raw = null;
    if (cfg.endpoint) |v| alloc.free(v);
    if (cfg.user) |v| alloc.free(v);
    if (cfg.pass) |v| alloc.free(v);
    if (cfg.override_raw) |v| alloc.free(v);
    cfg.endpoint = null;
    cfg.user = null;
    cfg.pass = null;
    cfg.override_raw = null;
    if (configIsEmpty(cfg)) {
        std.fs.cwd().deleteFile(path) catch |e| {
            errOut(alloc, "camera-agent: cannot delete {s}: {s}\n", .{ path, @errorName(e) });
            return fail_exit;
        };
        out(alloc, "Logged out. Saved config deleted.\n", .{});
        return 0;
    }
    saveConfig(alloc, cfg) catch |e| {
        errOut(alloc, "camera-agent: cannot save {s}: {s}\n", .{ path, @errorName(e) });
        return fail_exit;
    };
    out(alloc, "Logged out. Default profile cleared; {d} profile(s) kept.\n", .{cfg.profiles.len});
    return 0;
}

pub fn main() u8 {
    var gpa_state = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const alloc = gpa_state.allocator();

    const argv = std.process.argsAlloc(alloc) catch return fail_exit;
    defer std.process.argsFree(alloc, argv);
    const args = argv[1..];

    // Global flags come before the command token. They are
    // collected first because --profile decides which config
    // the command sees; --endpoint then overrides the selected
    // profile's endpoint for this run.
    var cfg = Config{};
    defer cfg.deinit(alloc);

    var endpoint_flag: ?[]const u8 = null;
    var profile_flag: ?[]const u8 = null;
    var env_profile: ?[]u8 = null;
    defer if (env_profile) |p| alloc.free(p);
    if (std.process.getEnvVarOwned(alloc, "CAMERA_AGENT_PROFILE")) |p| {
        env_profile = p;
        profile_flag = p;
    } else |_| {}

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
            endpoint_flag = args[i];
        } else if (std.mem.eql(u8, a, "--profile")) {
            if (i + 1 >= args.len) return usageError(alloc, "--profile needs a value.", .{});
            i += 1;
            profile_flag = args[i];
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
    if (profile_flag) |n| {
        if (!validProfileName(n)) {
            return usageError(alloc, "invalid profile name '{s}' (want letters, digits, '.', '_' or '-', starting with a letter or digit).", .{n});
        }
    }
    loadConfigFile(alloc, &cfg, profile_flag);
    applyEnv(alloc, &cfg);
    if (endpoint_flag) |raw| {
        var parsed = parseEndpoint(alloc, raw) catch
            return usageError(alloc, "invalid --endpoint '{s}' (want e.g. http://100.101.102.158:8080 or http://100.101.102.158:8080/cam).", .{raw});
        applyParsedEndpoint(&cfg, alloc, &parsed);
        parsed.deinit(alloc);
    }
    const cmd = command orelse {
        out(alloc, "{s}", .{main_help});
        return 0;
    };
    const rest = args[i..];

    if (std.mem.eql(u8, cmd, "snapshot")) {
        return usageError(alloc, "'snapshot' was renamed to 'photo' in v2.0.0. Use `camera-agent photo`.", .{});
    }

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
            return cmdAuthLogout(alloc, &cfg);
        }
        return usageError(alloc, "unknown auth command '{s}'.", .{sub});
    } else if (std.mem.eql(u8, cmd, "status")) {
        if (hasHelpFlag(rest)) {
            printCommandHelp(alloc, "status");
            return 0;
        }
        return cmdStatus(alloc, &cfg);
    } else if (std.mem.eql(u8, cmd, "photo")) {
        if (hasHelpFlag(rest)) {
            printCommandHelp(alloc, "photo");
            return 0;
        }
        return cmdPhoto(alloc, &cfg, rest);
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
