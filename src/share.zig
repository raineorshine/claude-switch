//! share.zig — `csw share` / `csw unshare` and the refresh that runs before a
//! profile is used, so local skills and user plugins of one profile stay
//! available in another.

const std = @import("std");
const display = @import("display.zig");
const paths = @import("paths.zig");
const plugins = @import("plugins.zig");
const skills = @import("skills.zig");

pub fn cmdShare(gpa: std.mem.Allocator, io: std.Io, source: []const u8, target: []const u8) !void {
    const h = try paths.home(gpa);
    defer gpa.free(h);

    const linked = skills.shareIn(gpa, h, source, target) catch |e| return reportShareError(source, target, e);
    try plugins.clearStampIn(gpa, h, target);
    const result = plugins.syncIfChangedIn(gpa, io, h, source, target) catch |e| {
        display.print("❌  Skills are shared, but plugins could not be synced into '{s}': {s}. Run `csw share {s} {s}` again to retry.\n", .{ target, @errorName(e), source, target });
        return e;
    } orelse plugins.SyncResult{};

    const msg = try std.fmt.allocPrint(
        gpa,
        "'{s}' now shares local skills and plugins from '{s}' ({d} skills linked, {d} plugins installed, {d} updated, {d} enabled states matched)",
        .{ target, source, linked, result.installed, result.updated, result.toggled },
    );
    defer gpa.free(msg);
    display.ok(msg);
    const follow_up = try std.fmt.allocPrint(gpa, "New skills and plugins in '{s}' reach '{s}' on each `csw use`, `csw run` or `csw login` of '{s}'", .{ source, target, target });
    defer gpa.free(follow_up);
    display.info(follow_up);
}

pub fn cmdUnshare(gpa: std.mem.Allocator, target: []const u8) !void {
    const h = try paths.home(gpa);
    defer gpa.free(h);

    const removed = skills.unshareIn(gpa, h, target) catch |e| {
        switch (e) {
            error.NotShared => display.print("❌  '{s}' does not share from another profile\n", .{target}),
            else => display.print("❌  Could not stop sharing into '{s}': {s}\n", .{ target, @errorName(e) }),
        }
        return e;
    };
    try plugins.clearStampIn(gpa, h, target);

    const msg = try std.fmt.allocPrint(gpa, "'{s}' no longer shares from another profile ({d} skill links removed)", .{ target, removed });
    defer gpa.free(msg);
    display.ok(msg);
    display.info("Plugins already installed there stay installed");
}

/// Brings `target` up to date with the profile it shares from, if any. A
/// plugin sync that fails returns the error, so the caller can stop before
/// switching; a skill refresh that fails only warns.
pub fn refreshIn(gpa: std.mem.Allocator, io: std.Io, base: []const u8, target: []const u8) !void {
    const source = skills.sourceForIn(gpa, base, target) catch |e| {
        display.print("⚠️  Could not read which profile '{s}' shares from: {s}\n", .{ target, @errorName(e) });
        return;
    } orelse return;
    defer gpa.free(source);

    const result = plugins.syncIfChangedIn(gpa, io, base, source, target) catch |e| {
        display.print("❌  Could not sync plugins from '{s}' into '{s}': {s}. Nothing was switched; retry once the marketplace is reachable, or run `csw unshare {s}`.\n", .{ source, target, @errorName(e), target });
        return e;
    };
    if (result) |r| if (r.changed()) {
        display.print("Synced plugins into '{s}' ({d} installed, {d} updated, {d} enabled states matched)\n", .{ target, r.installed, r.updated, r.toggled });
    };

    const linked = skills.syncIn(gpa, base, target) catch |e| {
        display.print("⚠️  Could not refresh shared skills for '{s}': {s}\n", .{ target, @errorName(e) });
        return;
    };
    if (linked > 0) display.print("Linked {d} new skills from '{s}' into '{s}'\n", .{ linked, source, target });
}

fn reportShareError(source: []const u8, target: []const u8, e: anyerror) anyerror {
    switch (e) {
        error.InvalidProfileName => display.print("❌  Invalid profile name\n", .{}),
        error.SameProfile => display.print("❌  A profile cannot share from itself\n", .{}),
        error.ProfileNotFound => display.print("❌  Both '{s}' and '{s}' must be saved profiles\n", .{ source, target }),
        error.DifferentShareSource => display.print("❌  '{s}' already shares from another profile. Run `csw unshare {s}` first.\n", .{ target, target }),
        error.ShareCycle => display.print("❌  '{s}' already shares from '{s}'; sharing back would loop\n", .{ source, target }),
        error.SkillsDirectoryIsSymlink => display.print("❌  {s}'s skills directory is a symlink; csw leaves it alone\n", .{target}),
        else => display.print("❌  Could not share '{s}' into '{s}': {s}\n", .{ source, target, @errorName(e) }),
    }
    return e;
}

test "reportShareError covers every error kind" {
    for ([_]anyerror{ error.InvalidProfileName, error.SameProfile, error.ProfileNotFound, error.DifferentShareSource, error.ShareCycle, error.SkillsDirectoryIsSymlink, error.Unexpected }) |e| {
        try std.testing.expectError(e, @as(anyerror!void, reportShareError("a", "b", e)));
    }
}
