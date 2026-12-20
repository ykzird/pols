// Windows-login autostart: the HKCU Run value that launches `pols serve --hidden` at sign-in.
// Registry failures come back as `Error` so the hub can answer 500 instead of crashing.
// See docs/AUTO_TRACKED_GAMES.md ("Windows-login autostart").
const std = @import("std");
const win = @import("win.zig");
const format = @import("format.zig");

pub const Error = error{ Io, OutOfMemory };

pub const value_name = "Pols Hub";
pub const default_run_key = "Software\\Microsoft\\Windows\\CurrentVersion\\Run";
/// Test seam: when set (non-empty), this HKCU subkey path replaces the Run key.
pub const key_env = "POLS_AUTOSTART_REG_KEY";
const serve_args_hidden = " serve --hidden";
const serve_args_visible = " serve";

/// `{"enabled":bool,"command":"\"<pols.exe>\" serve --hidden"}\n`
pub fn statusJson(allocator: std.mem.Allocator) Error![]u8 {
    return statusJsonWith(allocator, true);
}

/// Same as `statusJson` with an explicit `--hidden` flag in the reported command.
pub fn statusJsonWith(allocator: std.mem.Allocator, hidden: bool) Error![]u8 {
    const enabled = try isEnabled(allocator);
    return renderStatus(allocator, enabled, hidden);
}

/// Writes (enabled) or deletes (disabled) the Run value, then returns the status JSON.
pub fn setEnabled(allocator: std.mem.Allocator, enabled: bool) Error![]u8 {
    return setEnabledWith(allocator, enabled, true);
}

/// Same as `setEnabled` with an explicit hidden flag for the `serve` command line.
pub fn setEnabledWith(allocator: std.mem.Allocator, enabled: bool, hidden: bool) Error![]u8 {
    const run_key = try runKeyPath(allocator);
    defer allocator.free(run_key);
    if (enabled) {
        const command = try commandLine(allocator, hidden);
        defer allocator.free(command);
        const key = win.regCreateKey(win.HKEY_CURRENT_USER, run_key, win.KEY_WRITE) catch |e| return mapRegError(e);
        defer win.regCloseKey(key);
        win.regSetString(key, value_name, command) catch |e| return mapRegError(e);
    } else {
        const key = win.regOpenKey(win.HKEY_CURRENT_USER, run_key, win.KEY_WRITE) catch |e| switch (e) {
            error.NotFound => return renderStatus(allocator, false, hidden),
            else => return mapRegError(e),
        };
        defer win.regCloseKey(key);
        win.regDeleteValue(key, value_name) catch |e| switch (e) {
            error.NotFound => {},
            else => return mapRegError(e),
        };
    }
    return statusJsonWith(allocator, hidden);
}

pub fn isEnabled(allocator: std.mem.Allocator) Error!bool {
    const run_key = try runKeyPath(allocator);
    defer allocator.free(run_key);
    const key = win.regOpenKey(win.HKEY_CURRENT_USER, run_key, win.KEY_QUERY_VALUE) catch |e| switch (e) {
        error.NotFound => return false,
        else => return mapRegError(e),
    };
    defer win.regCloseKey(key);
    const value = win.regQueryString(allocator, key, value_name) catch |e| switch (e) {
        error.NotFound => return false,
        else => return mapRegError(e),
    };
    allocator.free(value);
    return true;
}

fn runKeyPath(allocator: std.mem.Allocator) Error![]u8 {
    if (win.getEnvUtf8(allocator, key_env)) |override| {
        if (override.len > 0) return override;
        allocator.free(override);
    }
    return allocator.dupe(u8, default_run_key) catch error.OutOfMemory;
}

/// `"<full path to pols.exe>" serve [--hidden]` with the path always quoted.
fn commandLine(allocator: std.mem.Allocator, hidden: bool) Error![]u8 {
    const exe = win.selfExePath(allocator) orelse return error.Io;
    defer allocator.free(exe);
    const suffix = if (hidden) serve_args_hidden else serve_args_visible;
    return std.fmt.allocPrint(allocator, "\"{s}\"{s}", .{ exe, suffix }) catch error.OutOfMemory;
}

fn renderStatus(allocator: std.mem.Allocator, enabled: bool, hidden: bool) Error![]u8 {
    const command = try commandLine(allocator, hidden);
    defer allocator.free(command);
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try w.print("{{\"enabled\":{s},\"command\":", .{if (enabled) "true" else "false"});
    try format.writeJsonString(w, command);
    try w.writeAll("}\n");
    return out.toOwnedSlice();
}

fn mapRegError(e: win.RegError) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Io,
    };
}

// ---------------------------------------------------------------------------
// Tests (always use an HKCU test key via the env seam; never the real Run key)
// ---------------------------------------------------------------------------

fn cleanupTestKey(path: []const u8) void {
    if (win.regOpenKey(win.HKEY_CURRENT_USER, path, win.KEY_WRITE)) |key| {
        win.regDeleteValue(key, value_name) catch {};
        win.regCloseKey(key);
    } else |_| {}
    win.regDeleteKey(win.HKEY_CURRENT_USER, path) catch {};
}

test "autostart set/query/delete on a unique HKCU test key" {
    const allocator = std.testing.allocator;
    const test_key = try std.fmt.allocPrint(allocator, "Software\\PolsAutostartTest-{d}", .{win.currentProcessId()});
    defer allocator.free(test_key);

    const prev = win.getEnvUtf8(allocator, key_env);
    defer {
        _ = win.setEnvUtf8(key_env, if (prev) |p| p else null);
        if (prev) |p| allocator.free(p);
    }
    cleanupTestKey(test_key);
    defer cleanupTestKey(test_key);
    try std.testing.expect(win.setEnvUtf8(key_env, test_key));

    const off = try statusJson(allocator);
    defer allocator.free(off);
    try std.testing.expect(std.mem.indexOf(u8, off, "\"enabled\":false,\"command\":") != null);

    const on = try setEnabled(allocator, true);
    defer allocator.free(on);
    try std.testing.expect(std.mem.indexOf(u8, on, "\"enabled\":true,\"command\":") != null);

    const exe = win.selfExePath(allocator) orelse return error.SkipZigTest;
    defer allocator.free(exe);
    const expected_command = try std.fmt.allocPrint(allocator, "\"{s}\" serve --hidden", .{exe});
    defer allocator.free(expected_command);
    {
        const key = try win.regOpenKey(win.HKEY_CURRENT_USER, test_key, win.KEY_QUERY_VALUE);
        defer win.regCloseKey(key);
        const stored = try win.regQueryString(allocator, key, value_name);
        defer allocator.free(stored);
        try std.testing.expectEqualStrings(expected_command, stored);
    }

    const still_on = try statusJson(allocator);
    defer allocator.free(still_on);
    try std.testing.expect(std.mem.indexOf(u8, still_on, "\"enabled\":true,\"command\":") != null);

    const off_again = try setEnabled(allocator, false);
    defer allocator.free(off_again);
    try std.testing.expect(std.mem.indexOf(u8, off_again, "\"enabled\":false,\"command\":") != null);

    const idempotent = try setEnabled(allocator, false);
    defer allocator.free(idempotent);
    try std.testing.expect(std.mem.indexOf(u8, idempotent, "\"enabled\":false,\"command\":") != null);
}

test "autostart hidden flag controls the serve command line" {
    const allocator = std.testing.allocator;
    const test_key = try std.fmt.allocPrint(allocator, "Software\\PolsAutostartHiddenTest-{d}", .{win.currentProcessId()});
    defer allocator.free(test_key);

    const prev = win.getEnvUtf8(allocator, key_env);
    defer {
        _ = win.setEnvUtf8(key_env, if (prev) |p| p else null);
        if (prev) |p| allocator.free(p);
    }
    cleanupTestKey(test_key);
    defer cleanupTestKey(test_key);
    try std.testing.expect(win.setEnvUtf8(key_env, test_key));

    const exe = win.selfExePath(allocator) orelse return error.SkipZigTest;
    defer allocator.free(exe);

    const off = try statusJsonWith(allocator, false);
    defer allocator.free(off);
    const expected_visible = try std.fmt.allocPrint(allocator, "\"{s}\" serve", .{exe});
    defer allocator.free(expected_visible);
    try std.testing.expect(std.mem.indexOf(u8, off, "serve --hidden") == null);
    var expected_json = std.ArrayList(u8).init(allocator);
    defer expected_json.deinit();
    try expected_json.appendSlice("{\"enabled\":false,\"command\":");
    try format.writeJsonString(expected_json.writer(), expected_visible);
    try expected_json.appendSlice("}\n");
    try std.testing.expectEqualStrings(expected_json.items, off);

    const on_visible = try setEnabledWith(allocator, true, false);
    defer allocator.free(on_visible);
    try std.testing.expect(std.mem.indexOf(u8, on_visible, "serve --hidden") == null);
    {
        const key = try win.regOpenKey(win.HKEY_CURRENT_USER, test_key, win.KEY_QUERY_VALUE);
        defer win.regCloseKey(key);
        const stored = try win.regQueryString(allocator, key, value_name);
        defer allocator.free(stored);
        try std.testing.expectEqualStrings(expected_visible, stored);
    }

    const on_hidden = try setEnabledWith(allocator, true, true);
    defer allocator.free(on_hidden);
    const expected_hidden = try std.fmt.allocPrint(allocator, "\"{s}\" serve --hidden", .{exe});
    defer allocator.free(expected_hidden);
    {
        const key = try win.regOpenKey(win.HKEY_CURRENT_USER, test_key, win.KEY_QUERY_VALUE);
        defer win.regCloseKey(key);
        const stored = try win.regQueryString(allocator, key, value_name);
        defer allocator.free(stored);
        try std.testing.expectEqualStrings(expected_hidden, stored);
    }
}
