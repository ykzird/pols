// Persisted hub settings (<data>/settings.json, version 1) with thread-safe access.
// See docs/LIBRARY_UI.md ("Settings backend").
const std = @import("std");
const win = @import("win.zig");
const format = @import("format.zig");

pub const version: u32 = 1;
pub const file_name = "settings.json";
pub const tmp_name = "settings.json.tmp";
const max_config_bytes: usize = 1 << 20;

pub const Error = error{ InvalidInput, Io, OutOfMemory };

pub const Data = struct {
    notify_started: bool = true,
    notify_finished: bool = true,
    notify_errors: bool = true,
    show_tray_icon: bool = true,
    start_minimized: bool = true,
};

pub const Settings = struct {
    allocator: std.mem.Allocator,
    data_dir: []u8,
    mutex: std.Thread.Mutex = .{},
    data: Data = .{},

    /// Loads `<data_dir>/settings.json` (missing or malformed -> defaults with a warning).
    pub fn create(allocator: std.mem.Allocator, data_dir: []const u8) Error!*Settings {
        const self = allocator.create(Settings) catch return error.OutOfMemory;
        errdefer allocator.destroy(self);
        const dir = allocator.dupe(u8, data_dir) catch return error.OutOfMemory;
        errdefer allocator.free(dir);
        self.* = .{ .allocator = allocator, .data_dir = dir };
        self.data = loadData(dir);
        return self;
    }

    pub fn destroy(self: *Settings) void {
        const alloc = self.allocator;
        alloc.free(self.data_dir);
        alloc.destroy(self);
    }

    pub fn dataDir(self: *const Settings) []const u8 {
        return self.data_dir;
    }

    pub fn snapshot(self: *Settings) Data {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.data;
    }

    pub fn statusJson(self: *Settings, allocator: std.mem.Allocator) Error![]u8 {
        const snap = self.snapshot();
        return renderStatusJson(allocator, snap, self.data_dir);
    }

    /// Validates and applies a partial JSON object of known boolean settings,
    /// persists atomically, and returns the resulting snapshot.
    pub fn updateJson(self: *Settings, body: []const u8) Error!Data {
        const patch = try parsePatch(body);
        self.mutex.lock();
        defer self.mutex.unlock();
        var next = self.data;
        patch.apply(&next);
        try saveData(self, next);
        self.data = next;
        return next;
    }
};

/// Module-level convenience wrapper around `Settings.create`.
pub fn create(allocator: std.mem.Allocator, data_dir: []const u8) Error!*Settings {
    return Settings.create(allocator, data_dir);
}

pub fn renderStatusJson(allocator: std.mem.Allocator, data: Data, data_dir: []const u8) Error![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    w.print(
        "{{\"version\":{d},\"notifyStarted\":{s},\"notifyFinished\":{s},\"notifyErrors\":{s},\"showTrayIcon\":{s},\"startMinimized\":{s},\"dataDir\":",
        .{
            version,
            boolStr(data.notify_started),
            boolStr(data.notify_finished),
            boolStr(data.notify_errors),
            boolStr(data.show_tray_icon),
            boolStr(data.start_minimized),
        },
    ) catch return error.OutOfMemory;
    format.writeJsonString(w, data_dir) catch return error.OutOfMemory;
    w.writeAll("}\n") catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn boolStr(v: bool) []const u8 {
    return if (v) "true" else "false";
}

fn writeStoredJson(w: anytype, d: Data) !void {
    try w.print(
        "{{\"version\":{d},\"notifyStarted\":{s},\"notifyFinished\":{s},\"notifyErrors\":{s},\"showTrayIcon\":{s},\"startMinimized\":{s}}}\n",
        .{
            version,
            boolStr(d.notify_started),
            boolStr(d.notify_finished),
            boolStr(d.notify_errors),
            boolStr(d.show_tray_icon),
            boolStr(d.start_minimized),
        },
    );
}

fn loadData(data_dir: []const u8) Data {
    const A = std.heap.smp_allocator;
    const path = std.fs.path.join(A, &.{ data_dir, file_name }) catch {
        return .{};
    };
    defer A.free(path);

    const file = std.fs.cwd().openFile(path, .{}) catch |e| switch (e) {
        error.FileNotFound => return .{},
        else => {
            win.eprint("settings: cannot read {s}: {s}, using defaults\n", .{ path, @errorName(e) });
            return .{};
        },
    };
    defer file.close();
    const raw = file.readToEndAlloc(A, max_config_bytes) catch |e| {
        win.eprint("settings: cannot read {s}: {s}, using defaults\n", .{ path, @errorName(e) });
        return .{};
    };
    defer A.free(raw);

    var arena_state = std.heap.ArenaAllocator.init(A);
    defer arena_state.deinit();
    if (parseStored(arena_state.allocator(), raw)) |d| return d;
    win.eprint("settings: malformed {s}, using defaults\n", .{path});
    return .{};
}

fn jsonBool(v: std.json.Value) ?bool {
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

fn parseStored(allocator: std.mem.Allocator, raw: []const u8) ?Data {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{ .duplicate_field_behavior = .use_last }) catch return null;
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };
    if (obj.get("version")) |v| {
        switch (v) {
            .integer => |n| if (n != version) return null,
            else => return null,
        }
    }
    var d = Data{};
    if (obj.get("notifyStarted")) |v| d.notify_started = jsonBool(v) orelse return null;
    if (obj.get("notifyFinished")) |v| d.notify_finished = jsonBool(v) orelse return null;
    if (obj.get("notifyErrors")) |v| d.notify_errors = jsonBool(v) orelse return null;
    if (obj.get("showTrayIcon")) |v| d.show_tray_icon = jsonBool(v) orelse return null;
    if (obj.get("startMinimized")) |v| d.start_minimized = jsonBool(v) orelse return null;
    return d;
}

const Patch = struct {
    notify_started: ?bool = null,
    notify_finished: ?bool = null,
    notify_errors: ?bool = null,
    show_tray_icon: ?bool = null,
    start_minimized: ?bool = null,

    fn apply(self: Patch, d: *Data) void {
        if (self.notify_started) |v| d.notify_started = v;
        if (self.notify_finished) |v| d.notify_finished = v;
        if (self.notify_errors) |v| d.notify_errors = v;
        if (self.show_tray_icon) |v| d.show_tray_icon = v;
        if (self.start_minimized) |v| d.start_minimized = v;
    }
};

fn parsePatch(body: []const u8) Error!Patch {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena_state.deinit();
    const parsed = std.json.parseFromSlice(std.json.Value, arena_state.allocator(), body, .{ .duplicate_field_behavior = .use_last }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidInput,
    };
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidInput,
    };
    if (obj.count() == 0) return error.InvalidInput;

    var p = Patch{};
    var it = obj.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        const b = jsonBool(e.value_ptr.*) orelse return error.InvalidInput;
        if (std.mem.eql(u8, key, "notifyStarted")) {
            p.notify_started = b;
        } else if (std.mem.eql(u8, key, "notifyFinished")) {
            p.notify_finished = b;
        } else if (std.mem.eql(u8, key, "notifyErrors")) {
            p.notify_errors = b;
        } else if (std.mem.eql(u8, key, "showTrayIcon")) {
            p.show_tray_icon = b;
        } else if (std.mem.eql(u8, key, "startMinimized")) {
            p.start_minimized = b;
        } else {
            return error.InvalidInput;
        }
    }
    return p;
}

fn saveData(self: *Settings, data: Data) Error!void {
    const A = std.heap.smp_allocator;
    var buf = std.ArrayList(u8).init(A);
    defer buf.deinit();
    writeStoredJson(buf.writer(), data) catch return error.OutOfMemory;

    if (self.data_dir.len > 0) std.fs.cwd().makePath(self.data_dir) catch return error.Io;

    const path = std.fs.path.join(A, &.{ self.data_dir, file_name }) catch return error.OutOfMemory;
    defer A.free(path);
    const tmp = std.fs.path.join(A, &.{ self.data_dir, tmp_name }) catch return error.OutOfMemory;
    defer A.free(tmp);

    {
        const f = std.fs.cwd().createFile(tmp, .{ .truncate = true }) catch return error.Io;
        defer f.close();
        f.writeAll(buf.items) catch return error.Io;
    }
    std.fs.cwd().rename(tmp, path) catch {
        // On Windows, replace the destination explicitly if the direct rename was refused.
        std.fs.cwd().deleteFile(path) catch {};
        std.fs.cwd().rename(tmp, path) catch {
            std.fs.cwd().deleteFile(tmp) catch {};
            return error.Io;
        };
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const TestDir = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,

    fn init(allocator: std.mem.Allocator, tag: []const u8) !TestDir {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const base_raw = win.getEnvUtf8(a, "TEMP") orelse win.getEnvUtf8(a, "TMP") orelse "C:\\Windows\\Temp";
        const base = std.mem.trimRight(u8, base_raw, "\\/");
        const stamp = std.time.nanoTimestamp();
        const path = try std.fmt.allocPrint(a, "{s}\\pols-settings-test-{s}-{d}", .{ base, tag, @as(u64, @truncate(@as(u128, @bitCast(stamp)))) });
        try std.fs.cwd().makePath(path);
        return .{ .arena = arena, .path = path };
    }

    fn alloc(self: *TestDir) std.mem.Allocator {
        return self.arena.allocator();
    }

    fn deinit(self: *TestDir) void {
        std.fs.cwd().deleteTree(self.path) catch {};
        self.arena.deinit();
    }
};

fn writeFile(path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try std.fs.cwd().makePath(d);
    const f = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer f.close();
    try f.writeAll(content);
}

test "defaults and status JSON shape" {
    var td = try TestDir.init(std.testing.allocator, "defaults");
    defer td.deinit();
    const a = td.alloc();
    const dir = try std.fs.path.join(a, &.{ td.path, "data" });

    const s = try Settings.create(std.testing.allocator, dir);
    defer s.destroy();
    const snap = s.snapshot();
    try std.testing.expect(snap.notify_started);
    try std.testing.expect(snap.notify_finished);
    try std.testing.expect(snap.notify_errors);
    try std.testing.expect(snap.show_tray_icon);
    try std.testing.expect(snap.start_minimized);

    const json = try s.statusJson(a);
    var out = std.ArrayList(u8).init(a);
    try out.appendSlice("{\"version\":1,\"notifyStarted\":true,\"notifyFinished\":true,\"notifyErrors\":true,\"showTrayIcon\":true,\"startMinimized\":true,\"dataDir\":");
    try format.writeJsonString(out.writer(), dir);
    try out.appendSlice("}\n");
    try std.testing.expectEqualStrings(out.items, json);
}

test "settings persistence roundtrip and atomic save" {
    var td = try TestDir.init(std.testing.allocator, "roundtrip");
    defer td.deinit();
    const a = td.alloc();
    const dir = try std.fs.path.join(a, &.{ td.path, "data" });

    {
        const s = try Settings.create(std.testing.allocator, dir);
        defer s.destroy();
        const updated = try s.updateJson("{\"notifyStarted\":false,\"showTrayIcon\":false,\"startMinimized\":false}");
        try std.testing.expect(!updated.notify_started);
        try std.testing.expect(updated.notify_finished);
        try std.testing.expect(updated.notify_errors);
        try std.testing.expect(!updated.show_tray_icon);
        try std.testing.expect(!updated.start_minimized);
    }

    const stored_path = try std.fs.path.join(a, &.{ dir, file_name });
    const raw = try std.fs.cwd().readFileAlloc(a, stored_path, 1 << 16);
    try std.testing.expectEqualStrings(
        "{\"version\":1,\"notifyStarted\":false,\"notifyFinished\":true,\"notifyErrors\":true,\"showTrayIcon\":false,\"startMinimized\":false}\n",
        raw,
    );
    const tmp_path = try std.fs.path.join(a, &.{ dir, tmp_name });
    try std.testing.expectError(error.FileNotFound, std.fs.cwd().openFile(tmp_path, .{}));

    const reloaded = try Settings.create(std.testing.allocator, dir);
    defer reloaded.destroy();
    const snap = reloaded.snapshot();
    try std.testing.expect(!snap.notify_started);
    try std.testing.expect(snap.notify_finished);
    try std.testing.expect(snap.notify_errors);
    try std.testing.expect(!snap.show_tray_icon);
    try std.testing.expect(!snap.start_minimized);
}

test "malformed config loads defaults with warnings" {
    var td = try TestDir.init(std.testing.allocator, "malformed");
    defer td.deinit();
    const a = td.alloc();
    const dir = try std.fs.path.join(a, &.{ td.path, "data" });
    const path = try std.fs.path.join(a, &.{ dir, file_name });

    try writeFile(path, "not json at all");
    {
        const s = try Settings.create(std.testing.allocator, dir);
        defer s.destroy();
        const snap = s.snapshot();
        try std.testing.expect(snap.notify_started and snap.notify_finished and snap.notify_errors and snap.show_tray_icon and snap.start_minimized);
    }

    try writeFile(path, "{\"version\":1,\"notifyErrors\":\"no\"}");
    {
        const s = try Settings.create(std.testing.allocator, dir);
        defer s.destroy();
        try std.testing.expect(s.snapshot().notify_errors);
    }

    try writeFile(path, "{\"version\":99,\"notifyErrors\":false}");
    {
        const s = try Settings.create(std.testing.allocator, dir);
        defer s.destroy();
        try std.testing.expect(s.snapshot().notify_errors);
    }
}

test "updateJson validation and save error mapping" {
    var td = try TestDir.init(std.testing.allocator, "validation");
    defer td.deinit();
    const a = td.alloc();
    const dir = try std.fs.path.join(a, &.{ td.path, "data" });

    const s = try Settings.create(std.testing.allocator, dir);
    defer s.destroy();

    try std.testing.expectError(error.InvalidInput, s.updateJson("{}"));
    try std.testing.expectError(error.InvalidInput, s.updateJson("[]"));
    try std.testing.expectError(error.InvalidInput, s.updateJson("not json"));
    try std.testing.expectError(error.InvalidInput, s.updateJson("{\"notifyStarted\":\"true\"}"));
    try std.testing.expectError(error.InvalidInput, s.updateJson("{\"notifyStarted\":1}"));
    try std.testing.expectError(error.InvalidInput, s.updateJson("{\"unknown\":true}"));
    try std.testing.expectError(error.InvalidInput, s.updateJson("{\"version\":1}"));
    try std.testing.expectError(error.InvalidInput, s.updateJson("{\"notifyStarted\":true,\"bogus\":false}"));
    // Failed validation leaves state untouched and does not create a file.
    try std.testing.expect(s.snapshot().notify_started);
    const stored = try std.fs.path.join(a, &.{ dir, file_name });
    try std.testing.expectError(error.FileNotFound, std.fs.cwd().openFile(stored, .{}));

    // Saving into a path blocked by an existing file maps to error.Io.
    const blocker = try std.fs.path.join(a, &.{ td.path, "blocker" });
    try writeFile(blocker, "x");
    const bad_dir = try std.fs.path.join(a, &.{ blocker, "sub" });
    const bad = try Settings.create(std.testing.allocator, bad_dir);
    defer bad.destroy();
    try std.testing.expectError(error.Io, bad.updateJson("{\"notifyErrors\":false}"));
    try std.testing.expect(bad.snapshot().notify_errors);
}
