//! plugins.zig — mirror user-scoped Claude Code plugins between shared profiles
//!
//! Everything goes through Claude's own `claude plugin` commands, run with
//! CLAUDE_CONFIG_DIR set to each profile. Account-synced plugins, plugin data
//! and plugin caches stay in their own profiles.

const std = @import("std");
const desktop = @import("desktop.zig");
const display = @import("display.zig");
const paths = @import("paths.zig");
const testutil = @import("testutil.zig");

/// Fingerprint of the plugin state of both profiles at the last full sync,
/// kept in the target profile directory.
pub const STAMP = ".csw-plugins-synced";

/// Files whose size and mtime change whenever Claude installs, updates,
/// enables or disables a plugin, or adds a marketplace.
const STATE_FILES = [_][]const []const u8{
    &.{ "plugins", "installed_plugins.json" },
    &.{ "plugins", "known_marketplaces.json" },
    &.{"settings.json"},
};

pub const SyncResult = struct {
    installed: usize = 0,
    updated: usize = 0,
    toggled: usize = 0,
    /// Plugins csw cannot install because their marketplace cannot be re-added.
    skipped: usize = 0,

    pub fn changed(self: SyncResult) bool {
        return self.installed + self.updated + self.toggled > 0;
    }
};

fn stringField(value: std.json.Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    return if (field == .string) field.string else null;
}

fn boolField(value: std.json.Value, key: []const u8) ?bool {
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    return if (field == .bool) field.bool else null;
}

fn items(value: std.json.Value) ![]const std.json.Value {
    if (value != .array) return error.InvalidPluginList;
    return value.array.items;
}

fn findByName(list: []const std.json.Value, name: []const u8) ?std.json.Value {
    for (list) |item| {
        const actual = stringField(item, "name") orelse continue;
        if (std.mem.eql(u8, actual, name)) return item;
    }
    return null;
}

fn findUserPlugin(list: []const std.json.Value, id: []const u8) ?std.json.Value {
    for (list) |item| {
        const item_id = stringField(item, "id") orelse continue;
        const scope = stringField(item, "scope") orelse continue;
        if (std.mem.eql(u8, item_id, id) and std.mem.eql(u8, scope, "user")) return item;
    }
    return null;
}

/// Where `claude plugin marketplace add` can fetch a marketplace from again.
fn marketplaceSource(value: std.json.Value) ?[]const u8 {
    const kind = stringField(value, "source") orelse return null;
    if (std.mem.eql(u8, kind, "github")) return stringField(value, "repo");
    if (std.mem.eql(u8, kind, "git") or std.mem.eql(u8, kind, "url")) return stringField(value, "url");
    if (std.mem.eql(u8, kind, "directory")) return stringField(value, "path");
    return null;
}

/// The marketplace part of a plugin ID such as `blunt@blunt`.
fn marketplaceOf(id: []const u8) ?[]const u8 {
    const at = std.mem.lastIndexOfScalar(u8, id, '@') orelse return null;
    if (at == 0 or at + 1 == id.len) return null;
    return id[at + 1 ..];
}

/// Runs `claude <args>` against `config_dir` and returns its stdout. Caller frees.
fn runClaude(gpa: std.mem.Allocator, io: std.Io, config_dir: []const u8, args: []const []const u8) ![]u8 {
    const env_arg = try std.fmt.allocPrint(gpa, "CLAUDE_CONFIG_DIR={s}", .{config_dir});
    defer gpa.free(env_arg);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "env", "-u", "CLAUDE_CODE_PLUGIN_CACHE_DIR", env_arg, "claude" });
    try argv.appendSlice(gpa, args);
    const result = std.process.run(gpa, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch |e| {
        display.err("Could not run 'claude'. Is it installed and on your PATH?");
        return e;
    };
    defer gpa.free(result.stderr);
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        gpa.free(result.stdout);
        const detail = std.mem.trim(u8, result.stderr, " \r\n");
        const shown = std.mem.join(gpa, " ", args) catch "";
        defer if (shown.len > 0) gpa.free(shown);
        display.print("❌  `claude {s}` failed{s}{s}\n", .{ shown, if (detail.len > 0) ": " else "", detail });
        return error.ClaudePluginCommandFailed;
    }
    return result.stdout;
}

fn readList(gpa: std.mem.Allocator, io: std.Io, config_dir: []const u8, args: []const []const u8) !std.json.Parsed(std.json.Value) {
    const output = try runClaude(gpa, io, config_dir, args);
    defer gpa.free(output);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, output, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    _ = try items(parsed.value);
    return parsed;
}

fn runQuiet(gpa: std.mem.Allocator, io: std.Io, config_dir: []const u8, args: []const []const u8) !void {
    gpa.free(try runClaude(gpa, io, config_dir, args));
}

/// Installs the source's user-scoped plugins that the target lacks, matches
/// enabled states and updates plugins whose version differs. Plugins only the
/// target has are left alone.
pub fn syncIn(gpa: std.mem.Allocator, io: std.Io, base: []const u8, source: []const u8, target: []const u8) !SyncResult {
    const source_dir = try paths.profileDirIn(gpa, base, source);
    defer gpa.free(source_dir);
    const target_dir = try paths.profileDirIn(gpa, base, target);
    defer gpa.free(target_dir);
    if (!desktop.pathExists(gpa, source_dir) or !desktop.pathExists(gpa, target_dir)) return error.ProfileNotFound;

    var source_plugins = try readList(gpa, io, source_dir, &.{ "plugin", "list", "--json" });
    defer source_plugins.deinit();
    var target_plugins = try readList(gpa, io, target_dir, &.{ "plugin", "list", "--json" });
    defer target_plugins.deinit();
    var source_markets = try readList(gpa, io, source_dir, &.{ "plugin", "marketplace", "list", "--json" });
    defer source_markets.deinit();
    var target_markets = try readList(gpa, io, target_dir, &.{ "plugin", "marketplace", "list", "--json" });
    defer target_markets.deinit();

    const from = try items(source_plugins.value);
    const to = try items(target_plugins.value);
    const from_markets = try items(source_markets.value);
    const to_markets = try items(target_markets.value);

    var result: SyncResult = .{};
    var added_markets: std.StringHashMapUnmanaged(void) = .empty;
    defer added_markets.deinit(gpa);

    for (from) |plugin| {
        const scope = stringField(plugin, "scope") orelse continue;
        if (!std.mem.eql(u8, scope, "user")) continue;
        const id = stringField(plugin, "id") orelse return error.InvalidPluginList;
        const want_enabled = boolField(plugin, "enabled") orelse return error.InvalidPluginList;

        const existing = findUserPlugin(to, id) orelse {
            const marketplace = marketplaceOf(id) orelse return error.InvalidPluginId;
            if (findByName(to_markets, marketplace) == null and !added_markets.contains(marketplace)) {
                const origin = if (findByName(from_markets, marketplace)) |market| marketplaceSource(market) else null;
                if (origin == null) {
                    display.print("⚠️  Skipping '{s}': csw cannot add its marketplace '{s}' to '{s}'. Install it there by hand.\n", .{ id, marketplace, target });
                    result.skipped += 1;
                    continue;
                }
                display.print("Adding marketplace '{s}' to '{s}'\n", .{ marketplace, target });
                try runQuiet(gpa, io, target_dir, &.{ "plugin", "marketplace", "add", origin.?, "--json" });
                try added_markets.put(gpa, marketplace, {});
            }
            display.print("Installing '{s}' in '{s}'\n", .{ id, target });
            try runQuiet(gpa, io, target_dir, &.{ "plugin", "install", id, "--scope", "user", "--json" });
            result.installed += 1;
            if (!want_enabled) {
                try runQuiet(gpa, io, target_dir, &.{ "plugin", "disable", id, "--scope", "user", "--json" });
                result.toggled += 1;
            }
            continue;
        };

        const is_enabled = boolField(existing, "enabled") orelse return error.InvalidPluginList;
        if (is_enabled != want_enabled) {
            display.print("Matching enabled state of '{s}' in '{s}'\n", .{ id, target });
            const action: []const u8 = if (want_enabled) "enable" else "disable";
            try runQuiet(gpa, io, target_dir, &.{ "plugin", action, id, "--scope", "user", "--json" });
            result.toggled += 1;
        }

        const source_version = stringField(plugin, "version") orelse continue;
        const target_version = stringField(existing, "version") orelse continue;
        if (!std.mem.eql(u8, source_version, target_version)) {
            display.print("Updating '{s}' in '{s}'\n", .{ id, target });
            try runQuiet(gpa, io, target_dir, &.{ "plugin", "update", id, "--scope", "user", "--json" });
            result.updated += 1;
        }
    }
    return result;
}

/// Same as `syncIn`, but skipped when neither profile's plugin state changed
/// since the last sync, so starting a session does not spawn `claude plugin`
/// four times. Returns null when it was skipped.
pub fn syncIfChangedIn(gpa: std.mem.Allocator, io: std.Io, base: []const u8, source: []const u8, target: []const u8) !?SyncResult {
    const before = try fingerprintIn(gpa, io, base, source, target);
    defer gpa.free(before);
    const stamp = try stampPath(gpa, base, target);
    defer gpa.free(stamp);
    if (readSmall(gpa, stamp)) |saved| {
        defer gpa.free(saved);
        if (std.mem.eql(u8, saved, before)) return null;
    }

    const result = try syncIn(gpa, io, base, source, target);
    const after = try fingerprintIn(gpa, io, base, source, target);
    defer gpa.free(after);
    writeSmall(gpa, stamp, after) catch {};
    return result;
}

/// Forgets the last sync, so the next one runs in full.
pub fn clearStampIn(gpa: std.mem.Allocator, base: []const u8, target: []const u8) !void {
    const stamp = try stampPath(gpa, base, target);
    defer gpa.free(stamp);
    desktop.deletePathC(gpa, stamp);
}

fn stampPath(gpa: std.mem.Allocator, base: []const u8, target: []const u8) ![]const u8 {
    const dir = try paths.profileDirIn(gpa, base, target);
    defer gpa.free(dir);
    return std.fs.path.join(gpa, &.{ dir, STAMP });
}

/// Source name plus size and mtime of each plugin state file of both profiles. Caller frees.
fn fingerprintIn(gpa: std.mem.Allocator, io: std.Io, base: []const u8, source: []const u8, target: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, source);
    try out.append(gpa, '\n');
    for ([_][]const u8{ source, target }) |name| {
        const dir = try paths.profileDirIn(gpa, base, name);
        defer gpa.free(dir);
        for (STATE_FILES) |rel| {
            var parts: std.ArrayList([]const u8) = .empty;
            defer parts.deinit(gpa);
            try parts.append(gpa, dir);
            try parts.appendSlice(gpa, rel);
            const path = try std.fs.path.join(gpa, parts.items);
            defer gpa.free(path);
            const line = if (std.Io.Dir.cwd().statFile(io, path, .{})) |st|
                try std.fmt.allocPrint(gpa, "{d}:{d}\n", .{ st.size, st.mtime.nanoseconds })
            else |_|
                try gpa.dupe(u8, "-\n");
            defer gpa.free(line);
            try out.appendSlice(gpa, line);
        }
    }
    return out.toOwnedSlice(gpa);
}

fn readSmall(gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
    const path_z = gpa.dupeSentinel(u8, path, 0) catch return null;
    defer gpa.free(path_z);
    const fd = std.c.open(path_z, .{}, @as(std.c.mode_t, 0));
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var buf: [4096]u8 = undefined;
    const n = std.c.read(fd, &buf, buf.len);
    if (n <= 0) return null;
    return gpa.dupe(u8, buf[0..@intCast(n)]) catch null;
}

fn writeSmall(gpa: std.mem.Allocator, path: []const u8, content: []const u8) !void {
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    const fd = std.c.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.CreateFileFailed;
    defer _ = std.c.close(fd);
    if (std.c.write(fd, content.ptr, content.len) != content.len) return error.WriteFailed;
}

// --- tests ---

test "plugin list helpers match exact user-scoped IDs" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\[{"id":"blunt@blunt","scope":"user","enabled":true,"version":"0.41.0"},
        \\ {"id":"emotive@emotive","scope":"user","enabled":false,"version":"0.9.0"},
        \\ {"id":"local@team","scope":"project","enabled":true,"version":"1.0.0"}]
    , .{});
    defer parsed.deinit();
    const list = try items(parsed.value);
    try std.testing.expect(findUserPlugin(list, "blunt@blunt") != null);
    try std.testing.expect(findUserPlugin(list, "blunt") == null);
    try std.testing.expect(findUserPlugin(list, "local@team") == null);
    try std.testing.expectEqual(false, boolField(findUserPlugin(list, "emotive@emotive").?, "enabled").?);
}

test "marketplace helpers read the ID suffix and every re-addable source" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqualStrings("blunt", marketplaceOf("blunt@blunt").?);
    try std.testing.expectEqualStrings("market", marketplaceOf("a@b@market").?);
    try std.testing.expect(marketplaceOf("blunt") == null);
    try std.testing.expect(marketplaceOf("blunt@") == null);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\[{"name":"blunt","source":"github","repo":"raineorshine/blunt"},
        \\ {"name":"gitm","source":"git","url":"https://example.com/m.git"},
        \\ {"name":"dir","source":"directory","path":"/tmp/m"},
        \\ {"name":"odd","source":"npm","package":"x"}]
    , .{});
    defer parsed.deinit();
    const list = try items(parsed.value);
    try std.testing.expectEqualStrings("raineorshine/blunt", marketplaceSource(findByName(list, "blunt").?).?);
    try std.testing.expectEqualStrings("https://example.com/m.git", marketplaceSource(findByName(list, "gitm").?).?);
    try std.testing.expectEqualStrings("/tmp/m", marketplaceSource(findByName(list, "dir").?).?);
    try std.testing.expect(marketplaceSource(findByName(list, "odd").?) == null);
    try std.testing.expect(findByName(list, "missing") == null);
}

test "the fingerprint changes when either profile's plugin state changes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.Options.debug_io, &buf);
    const base = buf[0..len];
    const io = std.Options.debug_io;
    try testutil.addProfile(alloc, base, "primary", "{}");
    try testutil.addProfile(alloc, base, "overflow", "{}");

    const first = try fingerprintIn(alloc, io, base, "primary", "overflow");
    defer alloc.free(first);
    const again = try fingerprintIn(alloc, io, base, "primary", "overflow");
    defer alloc.free(again);
    try std.testing.expectEqualStrings(first, again);

    const settings = try std.fs.path.join(alloc, &.{ base, ".claude.overflow", "settings.json" });
    defer alloc.free(settings);
    try writeSmall(alloc, settings, "{\"enabledPlugins\":{}}");
    const changed = try fingerprintIn(alloc, io, base, "primary", "overflow");
    defer alloc.free(changed);
    try std.testing.expect(!std.mem.eql(u8, first, changed));

    const other_source = try fingerprintIn(alloc, io, base, "overflow", "primary");
    defer alloc.free(other_source);
    try std.testing.expect(!std.mem.eql(u8, changed, other_source));
}
