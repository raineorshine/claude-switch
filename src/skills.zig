//! skills.zig — opt-in one-way sharing of local Claude Code skills between profiles
//!
//! A target profile that shares from a source holds a `.csw-skills-source`
//! file naming the source. Each local skill of the source that the target
//! lacks is linked into the target's `skills/` directory. Claude's
//! account-synced `skills/synced` directory is never linked.

const std = @import("std");
const desktop = @import("desktop.zig");
const paths = @import("paths.zig");
const testutil = @import("testutil.zig");

/// File inside the target profile directory that names the source profile.
pub const MARKER = ".csw-skills-source";

const MAX_NAME_LEN = 128;

/// A name csw could have created a profile directory for, and that fits on a
/// single marker line.
fn isValidName(name: []const u8) bool {
    if (name.len == 0 or name.len > MAX_NAME_LEN) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.indexOfAny(u8, name, "/\x00\r\n") == null;
}

fn markerPath(gpa: std.mem.Allocator, base: []const u8, target: []const u8) ![]const u8 {
    const dir = try paths.profileDirIn(gpa, base, target);
    defer gpa.free(dir);
    return std.fs.path.join(gpa, &.{ dir, MARKER });
}

fn skillDir(gpa: std.mem.Allocator, base: []const u8, name: []const u8) ![]const u8 {
    const dir = try paths.profileDirIn(gpa, base, name);
    defer gpa.free(dir);
    return std.fs.path.join(gpa, &.{ dir, "skills" });
}

/// The profile `target` shares from, or null when it shares from none. Caller frees.
pub fn sourceForIn(gpa: std.mem.Allocator, base: []const u8, target: []const u8) !?[]const u8 {
    const marker = try markerPath(gpa, base, target);
    defer gpa.free(marker);
    const marker_z = try gpa.dupeSentinel(u8, marker, 0);
    defer gpa.free(marker_z);
    const fd = std.c.open(marker_z, .{}, @as(std.c.mode_t, 0));
    if (fd < 0) return null;
    defer _ = std.c.close(fd);

    var buf: [MAX_NAME_LEN + 2]u8 = undefined;
    const n = std.c.read(fd, &buf, buf.len);
    if (n <= 0) return error.InvalidShareSource;
    const name = std.mem.trimEnd(u8, buf[0..@intCast(n)], "\r\n");
    if (!isValidName(name)) return error.InvalidShareSource;
    return try gpa.dupe(u8, name);
}

fn writeMarkerIn(gpa: std.mem.Allocator, base: []const u8, target: []const u8, source: []const u8) !void {
    const marker = try markerPath(gpa, base, target);
    defer gpa.free(marker);
    const marker_z = try gpa.dupeSentinel(u8, marker, 0);
    defer gpa.free(marker_z);
    const fd = std.c.open(marker_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.CreateMarkerFailed;
    defer _ = std.c.close(fd);
    if (std.c.write(fd, source.ptr, source.len) != source.len) return error.WriteMarkerFailed;
}

fn entryName(entry: *const std.c.dirent) []const u8 {
    const raw = &entry.name;
    const end = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
    return raw[0..end];
}

fn isSharable(name: []const u8) bool {
    return name.len > 0 and name[0] != '.' and !std.mem.eql(u8, name, "synced");
}

/// Links each skill of `source` that `target` lacks. Returns how many links were added.
fn linkMissingIn(gpa: std.mem.Allocator, base: []const u8, source: []const u8, target: []const u8) !usize {
    const from = try skillDir(gpa, base, source);
    defer gpa.free(from);
    const to = try skillDir(gpa, base, target);
    defer gpa.free(to);
    if (desktop.isSymlink(gpa, to)) return error.SkillsDirectoryIsSymlink;

    const from_z = try gpa.dupeSentinel(u8, from, 0);
    defer gpa.free(from_z);
    const dir = std.c.opendir(from_z) orelse return 0; // the source may have no skills yet
    defer _ = std.c.closedir(dir);

    var added: usize = 0;
    while (std.c.readdir(dir)) |entry| {
        const name = entryName(entry);
        if (!isSharable(name)) continue;

        const source_skill = try std.fs.path.join(gpa, &.{ from, name });
        defer gpa.free(source_skill);
        const manifest = try std.fs.path.join(gpa, &.{ source_skill, "SKILL.md" });
        defer gpa.free(manifest);
        if (!desktop.pathExists(gpa, manifest)) continue;

        const target_skill = try std.fs.path.join(gpa, &.{ to, name });
        defer gpa.free(target_skill);
        if (desktop.pathExists(gpa, target_skill) or desktop.isSymlink(gpa, target_skill)) continue;

        if (added == 0) try desktop.mkdirAllC(gpa, to);
        try symlink(gpa, source_skill, target_skill);
        added += 1;
    }
    return added;
}

fn symlink(gpa: std.mem.Allocator, target: []const u8, link: []const u8) !void {
    const target_z = try gpa.dupeSentinel(u8, target, 0);
    defer gpa.free(target_z);
    const link_z = try gpa.dupeSentinel(u8, link, 0);
    defer gpa.free(link_z);
    if (std.c.symlink(target_z, link_z) != 0) return error.SymlinkFailed;
}

/// Starts sharing `source` into `target` (or refreshes an existing share from
/// the same source). Returns how many skill links were added.
pub fn shareIn(gpa: std.mem.Allocator, base: []const u8, source: []const u8, target: []const u8) !usize {
    if (!isValidName(source) or !isValidName(target)) return error.InvalidProfileName;
    if (std.mem.eql(u8, source, target)) return error.SameProfile;
    try requireProfileIn(gpa, base, source);
    try requireProfileIn(gpa, base, target);

    const existing = try sourceForIn(gpa, base, target);
    defer if (existing) |name| gpa.free(name);
    if (existing) |name| {
        if (!std.mem.eql(u8, name, source)) return error.DifferentShareSource;
    } else {
        // A target cannot also be a source further up a chain that leads back to it.
        const upstream = try sourceForIn(gpa, base, source);
        defer if (upstream) |name| gpa.free(name);
        if (upstream) |name| if (std.mem.eql(u8, name, target)) return error.ShareCycle;
        try writeMarkerIn(gpa, base, target, source);
    }
    return linkMissingIn(gpa, base, source, target);
}

/// Links skills added to the source since the last refresh. Returns 0 when
/// `target` shares from no profile.
pub fn syncIn(gpa: std.mem.Allocator, base: []const u8, target: []const u8) !usize {
    const source = try sourceForIn(gpa, base, target) orelse return 0;
    defer gpa.free(source);
    try requireProfileIn(gpa, base, source);
    return linkMissingIn(gpa, base, source, target);
}

/// Stops sharing into `target` and removes the skill links that point at the
/// source. Returns how many links were removed.
pub fn unshareIn(gpa: std.mem.Allocator, base: []const u8, target: []const u8) !usize {
    const source = try sourceForIn(gpa, base, target) orelse return error.NotShared;
    defer gpa.free(source);
    const removed = try unlinkFromIn(gpa, base, source, target);
    const marker = try markerPath(gpa, base, target);
    defer gpa.free(marker);
    desktop.deletePathC(gpa, marker);
    return removed;
}

fn unlinkFromIn(gpa: std.mem.Allocator, base: []const u8, source: []const u8, target: []const u8) !usize {
    return relinkIn(gpa, base, source, null, target);
}

/// For each link in `target/skills` that points at `old_source/skills/<name>`,
/// removes it (new_source null) or re-points it at `new_source/skills/<name>`.
fn relinkIn(gpa: std.mem.Allocator, base: []const u8, old_source: []const u8, new_source: ?[]const u8, target: []const u8) !usize {
    const to = try skillDir(gpa, base, target);
    defer gpa.free(to);
    if (desktop.isSymlink(gpa, to)) return error.SkillsDirectoryIsSymlink;
    const old_dir = try skillDir(gpa, base, old_source);
    defer gpa.free(old_dir);
    const new_dir = if (new_source) |n| try skillDir(gpa, base, n) else null;
    defer if (new_dir) |d| gpa.free(d);

    const to_z = try gpa.dupeSentinel(u8, to, 0);
    defer gpa.free(to_z);
    const dir = std.c.opendir(to_z) orelse return 0;
    defer _ = std.c.closedir(dir);

    var changed: usize = 0;
    while (std.c.readdir(dir)) |entry| {
        const name = entryName(entry);
        if (!isSharable(name)) continue;
        const link = try std.fs.path.join(gpa, &.{ to, name });
        defer gpa.free(link);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = desktop.readLinkC(gpa, link, &buf) catch continue;
        const expected = try std.fs.path.join(gpa, &.{ old_dir, name });
        defer gpa.free(expected);
        if (!std.mem.eql(u8, buf[0..n], expected)) continue;
        desktop.deletePathC(gpa, link);
        if (new_dir) |d| {
            const moved = try std.fs.path.join(gpa, &.{ d, name });
            defer gpa.free(moved);
            try symlink(gpa, moved, link);
        }
        changed += 1;
    }
    return changed;
}

/// The first profile in `profiles` that shares from `source`, or null. Caller frees.
pub fn dependentIn(gpa: std.mem.Allocator, base: []const u8, profiles: []const []const u8, source: []const u8) !?[]const u8 {
    for (profiles) |p| {
        if (std.mem.eql(u8, p, source)) continue;
        const s = sourceForIn(gpa, base, p) catch continue;
        defer if (s) |owned| gpa.free(owned);
        if (s != null and std.mem.eql(u8, s.?, source)) return try gpa.dupe(u8, p);
    }
    return null;
}

/// After the source profile `old` was renamed to `new`, points every profile
/// that shared from it at the new name and re-targets its skill links.
/// Returns how many profiles were updated.
pub fn renameSourceIn(gpa: std.mem.Allocator, base: []const u8, profiles: []const []const u8, old: []const u8, new: []const u8) !usize {
    var updated: usize = 0;
    for (profiles) |p| {
        if (std.mem.eql(u8, p, old) or std.mem.eql(u8, p, new)) continue;
        const s = sourceForIn(gpa, base, p) catch continue;
        defer if (s) |owned| gpa.free(owned);
        if (s == null or !std.mem.eql(u8, s.?, old)) continue;
        try writeMarkerIn(gpa, base, p, new);
        _ = try relinkIn(gpa, base, old, new, p);
        updated += 1;
    }
    return updated;
}

fn requireProfileIn(gpa: std.mem.Allocator, base: []const u8, name: []const u8) !void {
    const json = try paths.profileJsonIn(gpa, base, name);
    defer gpa.free(json);
    if (!desktop.pathExists(gpa, json)) return error.ProfileNotFound;
}

// --- tests ---

fn tmpBase(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.Options.debug_io, &buf);
    return alloc.dupe(u8, buf[0..len]);
}

fn addSkill(alloc: std.mem.Allocator, base: []const u8, profile: []const u8, rel: []const u8) ![]const u8 {
    const dir = try skillDir(alloc, base, profile);
    defer alloc.free(dir);
    const skill = try std.fs.path.join(alloc, &.{ dir, rel });
    defer alloc.free(skill);
    try desktop.mkdirAllC(alloc, skill);
    const manifest = try std.fs.path.join(alloc, &.{ skill, "SKILL.md" });
    const manifest_z = try alloc.dupeSentinel(u8, manifest, 0);
    defer alloc.free(manifest_z);
    const fd = std.c.open(manifest_z, .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.CreateFileFailed;
    _ = std.c.close(fd);
    return manifest;
}

fn skillPath(alloc: std.mem.Allocator, base: []const u8, profile: []const u8, name: []const u8) ![]const u8 {
    const dir = try skillDir(alloc, base, profile);
    defer alloc.free(dir);
    return std.fs.path.join(alloc, &.{ dir, name });
}

test "share links missing skills, keeps same-named ones and never links synced" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpBase(alloc, &tmp);
    defer alloc.free(base);
    try testutil.addProfile(alloc, base, "primary", "{}");
    try testutil.addProfile(alloc, base, "overflow", "{}");

    alloc.free(try addSkill(alloc, base, "primary", "first"));
    alloc.free(try addSkill(alloc, base, "primary", "synced/cloud"));
    const local = try addSkill(alloc, base, "overflow", "first");
    defer alloc.free(local);

    try std.testing.expectEqual(@as(usize, 0), try shareIn(alloc, base, "primary", "overflow"));
    const first = try skillPath(alloc, base, "overflow", "first");
    defer alloc.free(first);
    try std.testing.expect(!desktop.isSymlink(alloc, first));
    const synced = try skillPath(alloc, base, "overflow", "synced");
    defer alloc.free(synced);
    try std.testing.expect(!desktop.pathExists(alloc, synced));

    const second_manifest = try addSkill(alloc, base, "primary", "second");
    defer alloc.free(second_manifest);
    try std.testing.expectEqual(@as(usize, 1), try syncIn(alloc, base, "overflow"));
    const second = try skillPath(alloc, base, "overflow", "second");
    defer alloc.free(second);
    try std.testing.expect(desktop.isSymlink(alloc, second));
    try std.testing.expectEqual(@as(usize, 0), try syncIn(alloc, base, "overflow"));

    try std.testing.expectEqual(@as(usize, 1), try unshareIn(alloc, base, "overflow"));
    try std.testing.expect(!desktop.isSymlink(alloc, second));
    try std.testing.expect(desktop.pathExists(alloc, local));
    try std.testing.expect(desktop.pathExists(alloc, second_manifest));
    try std.testing.expectEqual(@as(?[]const u8, null), try sourceForIn(alloc, base, "overflow"));
    try std.testing.expectError(error.NotShared, unshareIn(alloc, base, "overflow"));
}

test "share refuses bad names, a second source and a cycle" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpBase(alloc, &tmp);
    defer alloc.free(base);
    try std.testing.expectError(error.InvalidProfileName, shareIn(alloc, base, "../primary", "overflow"));
    try std.testing.expectError(error.SameProfile, shareIn(alloc, base, "primary", "primary"));
    try std.testing.expectError(error.ProfileNotFound, shareIn(alloc, base, "primary", "overflow"));
    for ([_][]const u8{ "primary", "other", "overflow" }) |name| try testutil.addProfile(alloc, base, name, "{}");

    try std.testing.expectEqual(@as(usize, 0), try shareIn(alloc, base, "primary", "overflow"));
    try std.testing.expectEqual(@as(usize, 0), try shareIn(alloc, base, "primary", "overflow"));
    try std.testing.expectError(error.DifferentShareSource, shareIn(alloc, base, "other", "overflow"));
    try std.testing.expectError(error.ShareCycle, shareIn(alloc, base, "overflow", "primary"));
}

test "dependentIn finds the profile that shares from a source" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpBase(alloc, &tmp);
    defer alloc.free(base);
    for ([_][]const u8{ "primary", "overflow" }) |name| try testutil.addProfile(alloc, base, name, "{}");
    const profiles: []const []const u8 = &.{ "overflow", "primary" };

    try std.testing.expectEqual(@as(?[]const u8, null), try dependentIn(alloc, base, profiles, "primary"));
    _ = try shareIn(alloc, base, "primary", "overflow");
    const dependent = (try dependentIn(alloc, base, profiles, "primary")).?;
    defer alloc.free(dependent);
    try std.testing.expectEqualStrings("overflow", dependent);
    try std.testing.expectEqual(@as(?[]const u8, null), try dependentIn(alloc, base, profiles, "overflow"));
}

test "renameSourceIn re-points the marker and the skill links" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpBase(alloc, &tmp);
    defer alloc.free(base);
    for ([_][]const u8{ "primary", "overflow" }) |name| try testutil.addProfile(alloc, base, name, "{}");
    alloc.free(try addSkill(alloc, base, "primary", "first"));
    try std.testing.expectEqual(@as(usize, 1), try shareIn(alloc, base, "primary", "overflow"));

    const old_dir = try paths.profileDirIn(alloc, base, "primary");
    defer alloc.free(old_dir);
    const new_dir = try paths.profileDirIn(alloc, base, "main");
    defer alloc.free(new_dir);
    try desktop.renameC(alloc, old_dir, new_dir);

    try std.testing.expectEqual(@as(usize, 1), try renameSourceIn(alloc, base, &.{ "main", "overflow" }, "primary", "main"));
    const source = (try sourceForIn(alloc, base, "overflow")).?;
    defer alloc.free(source);
    try std.testing.expectEqualStrings("main", source);

    const link = try skillPath(alloc, base, "overflow", "first");
    defer alloc.free(link);
    const link_manifest = try std.fs.path.join(alloc, &.{ link, "SKILL.md" });
    defer alloc.free(link_manifest);
    try std.testing.expect(desktop.pathExists(alloc, link_manifest));
    try std.testing.expectEqual(@as(usize, 0), try syncIn(alloc, base, "overflow"));
}
