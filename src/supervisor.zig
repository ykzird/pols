// Auto-tracking supervisor: owns the game list, polls processes, starts/stops the recorder child
// and serves the /api/games* + /api/recording* JSON payloads. See docs/AUTO_TRACKED_GAMES.md.
const std = @import("std");
const win = @import("win.zig");
const format = @import("format.zig");
const games = @import("games.zig");

pub const Error = error{ NotFound, InvalidInput, InvalidConfig, Io, OutOfMemory, NotImplemented, AlreadyActive };

const poll_interval_ms: u32 = 500;
const stop_check_slice_ms: u32 = 25;

const ActiveRecording = struct {
    /// Null for ad-hoc manual recordings (not tied to a tracked game entry).
    game_id: ?[]u8,
    label: []u8,
    exe: []u8,
    event_name: []u8,
    event_handle: win.HANDLE,
    process_handle: win.HANDLE,
    pid: u32,
    started_at: []u8,
    stopping: bool = false,
    /// True once the watched process was seen running during this recording. Manual
    /// starts for a process that is not running yet wait for it to appear instead of
    /// immediately stopping on the first poll.
    seen_running: bool = false,
};

const PrevRunning = struct {
    key: []u8, // lowercased exe basename
    running: bool = false,
    initialized: bool = false,
};

const StartFail = error{ NoExe, EventName, CreateEvent, Spawn, OutOfMemory };

pub const Supervisor = struct {
    allocator: std.mem.Allocator,
    internal_alloc: std.mem.Allocator = std.heap.smp_allocator,
    data_dir: []const u8,
    runs_dir: []const u8,
    upload_url: []const u8,

    mutex: std.Thread.Mutex = .{},
    shutdown_mutex: std.Thread.Mutex = .{},
    game_list: games.GameList,
    active: ?ActiveRecording = null,
    last_error: ?[]u8 = null,
    last_exit_code: ?u32 = null,
    last_finished_at: ?[]u8 = null,
    stop_flag: bool = false,
    started: bool = false,
    shutdown_done: bool = false,
    thread: ?std.Thread = null,
    seq: u64 = 0,
    prev: std.ArrayList(PrevRunning),
    suppressed: std.ArrayList([]u8),

    pub fn init(
        allocator: std.mem.Allocator,
        data_dir: []const u8,
        runs_dir: []const u8,
        upload_url: []const u8,
    ) Error!Supervisor {
        const internal = std.heap.smp_allocator;
        const dd = allocator.dupe(u8, data_dir) catch return error.OutOfMemory;
        errdefer allocator.free(dd);
        const rd = allocator.dupe(u8, runs_dir) catch return error.OutOfMemory;
        errdefer allocator.free(rd);
        const uu = allocator.dupe(u8, upload_url) catch return error.OutOfMemory;
        errdefer allocator.free(uu);

        var glist = games.load(internal, dd) catch |e| blk: {
            win.eprint("supervisor: failed to load games config: {s}\n", .{@errorName(e)});
            break :blk games.GameList.init(internal);
        };
        errdefer glist.deinit();

        return .{
            .allocator = allocator,
            .internal_alloc = internal,
            .data_dir = dd,
            .runs_dir = rd,
            .upload_url = uu,
            .game_list = glist,
            .prev = std.ArrayList(PrevRunning).init(internal),
            .suppressed = std.ArrayList([]u8).init(internal),
        };
    }
};

pub fn create(
    allocator: std.mem.Allocator,
    data_dir: []const u8,
    runs_dir: []const u8,
    upload_url: []const u8,
) Error!*Supervisor {
    const sup = allocator.create(Supervisor) catch return error.OutOfMemory;
    errdefer allocator.destroy(sup);
    sup.* = try Supervisor.init(allocator, data_dir, runs_dir, upload_url);
    return sup;
}

pub fn start(self: *Supervisor) void {
    self.mutex.lock();
    if (self.started or self.stop_flag) {
        self.mutex.unlock();
        return;
    }
    self.started = true;
    // Capture the startup baseline before the supervisor thread can observe a launch.
    seedNewPrevLocked(self);
    self.mutex.unlock();
    const t = std.Thread.spawn(.{}, threadMain, .{self}) catch {
        self.mutex.lock();
        self.started = false;
        self.mutex.unlock();
        return;
    };
    self.mutex.lock();
    self.thread = t;
    self.mutex.unlock();
}

pub fn stop(self: *Supervisor) void {
    self.mutex.lock();
    defer self.mutex.unlock();
    self.stop_flag = true;
    if (self.active) |*a| {
        a.stopping = true;
        _ = win.signalEvent(a.event_handle);
    }
}

/// Bounded, idempotent graceful shutdown used by `pols serve`: signal the active
/// recording's stop event, stop the polling thread, and wait up to timeout_ms for the
/// recorder child to finalize (and upload while the HTTP listener is still serving).
pub fn shutdownGraceful(self: *Supervisor, timeout_ms: u32) void {
    self.shutdown_mutex.lock();
    defer self.shutdown_mutex.unlock();

    self.mutex.lock();
    if (self.shutdown_done) {
        self.mutex.unlock();
        return;
    }
    self.stop_flag = true;
    if (self.active) |*a| {
        a.stopping = true;
        _ = win.signalEvent(a.event_handle);
    }
    const t = self.thread;
    self.thread = null;
    self.mutex.unlock();

    // Joining the polling thread first removes the only other reaper of the active
    // process handle, so waiting on it below is race-free. Stopping the poller does
    // not affect the recorder child or its upload.
    if (t) |th| th.join();

    self.mutex.lock();
    const proc: ?win.HANDLE = if (self.active) |a| a.process_handle else null;
    self.mutex.unlock();

    if (proc) |ph| {
        const step_ms: u32 = stop_check_slice_ms;
        const max_steps: u64 = (@as(u64, timeout_ms) + step_ms - 1) / step_ms;
        var steps: u64 = 0;
        while (steps < max_steps) : (steps += 1) {
            if (win.processExited(ph)) break;
            win.sleepMs(step_ms);
        }
    }

    self.mutex.lock();
    updateActiveLocked(self);
    self.shutdown_done = true;
    self.mutex.unlock();
}

// ---------------------------------------------------------------------------
// Polling thread
// ---------------------------------------------------------------------------

fn threadMain(self: *Supervisor) void {
    while (true) {
        self.mutex.lock();
        const should_stop = self.stop_flag;
        self.mutex.unlock();
        if (should_stop) break;

        pollOnce(self);

        var waited: u32 = 0;
        while (waited < poll_interval_ms) : (waited += stop_check_slice_ms) {
            self.mutex.lock();
            const s = self.stop_flag;
            self.mutex.unlock();
            if (s) return;
            win.sleepMs(stop_check_slice_ms);
        }
    }
}

fn pollOnce(self: *Supervisor) void {
    self.mutex.lock();
    defer self.mutex.unlock();

    updateActiveLocked(self);

    var i: usize = 0;
    while (i < self.game_list.games.items.len) : (i += 1) {
        const g = &self.game_list.games.items[i];
        const key = lowerDupe(self.internal_alloc, g.exe) orelse continue;

        var entry: ?*PrevRunning = null;
        for (self.prev.items) |*p| {
            if (std.mem.eql(u8, p.key, key)) {
                entry = p;
                break;
            }
        }
        if (entry == null) {
            self.prev.append(.{ .key = key, .running = false, .initialized = false }) catch {
                self.internal_alloc.free(key);
                continue;
            };
            entry = &self.prev.items[self.prev.items.len - 1];
        } else {
            self.internal_alloc.free(key);
        }
        const p = entry.?;
        const running = win.processRunning(g.exe);
        if (!p.initialized) {
            // Baseline: a game that is already running (or newly added while running)
            // is not auto-started.
            p.running = running;
            p.initialized = true;
        } else {
            const was_running = p.running;
            p.running = running;
            if (g.enabled and !was_running and running and self.active == null and !isSuppressedLocked(self, g.exe)) {
                startRecordingLocked(self, g);
            }
        }
    }

    // Drop prev state for games that no longer exist.
    var pi: usize = 0;
    while (pi < self.prev.items.len) {
        if (gameListHasExeKey(self, self.prev.items[pi].key)) {
            pi += 1;
        } else {
            self.internal_alloc.free(self.prev.items[pi].key);
            _ = self.prev.orderedRemove(pi);
        }
    }

    cleanupSuppressionLocked(self);
}

fn updateActiveLocked(self: *Supervisor) void {
    var active_ptr: ?*ActiveRecording = if (self.active != null) &self.active.? else null;
    const a = active_ptr orelse return;

    // If the watched game disappeared (after having been observed running), signal the
    // child so it finalizes/uploads even if its own --watch poll lags behind. Manual
    // starts for a not-yet-running exe wait for it to appear instead of stopping here.
    if (!a.seen_running) {
        if (win.processRunning(a.exe)) a.seen_running = true;
    } else if (!a.stopping and !win.processRunning(a.exe)) {
        a.stopping = true;
        _ = win.signalEvent(a.event_handle);
    }

    if (win.processExitCodeIfExited(a.process_handle)) |code| {
        const still_running = win.processRunning(a.exe);
        if (still_running) addSuppressionLocked(self, a.exe);
        if (code != 0) {
            var buf: [64]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "recorder exited with code {d}", .{code}) catch "recorder failed";
            setLastErrorLocked(self, msg);
        }
        self.last_exit_code = code;
        setLastFinishedNowLocked(self);
        freeActiveLocked(self, a);
        self.active = null;
        active_ptr = null;
    }
}

fn exeBasename(exe: []const u8) []const u8 {
    var base = exe;
    if (std.mem.lastIndexOfAny(u8, base, "\\/")) |p| base = base[p + 1 ..];
    return base;
}

/// Host endpoint argv for the hidden recorder child. Tracked recordings carry
/// `--game-id <id> --game-exe <exe basename>`; ad-hoc manual starts carry only
/// `--game-exe <exe basename>`.
pub fn recorderArgs(
    allocator: std.mem.Allocator,
    label: []const u8,
    exe: []const u8,
    upload_url: []const u8,
    stop_event: []const u8,
    game_id: ?[]const u8,
) ![]const []const u8 {
    var args = std.ArrayList([]const u8).init(allocator);
    errdefer args.deinit();
    try args.appendSlice(&.{ "record", "--label", label, "--watch", exe, "--upload", upload_url, "--stop-event", stop_event });
    if (game_id) |gid| {
        if (gid.len > 0) try args.appendSlice(&.{ "--game-id", gid });
    }
    const base = exeBasename(exe);
    if (base.len > 0) try args.appendSlice(&.{ "--game-exe", base });
    return args.toOwnedSlice();
}

fn createActiveLocked(
    self: *Supervisor,
    game_id: ?[]const u8,
    label_in: []const u8,
    exe_in: []const u8,
    seen_running: bool,
) StartFail!ActiveRecording {
    const ia = self.internal_alloc;
    const exe_path = win.selfExePath(ia) orelse return error.NoExe;
    defer ia.free(exe_path);

    self.seq +%= 1;
    const event_name = std.fmt.allocPrint(ia, "Local\\PolsStop-{d}-{d}", .{ win.currentProcessId(), self.seq }) catch return error.EventName;
    errdefer ia.free(event_name);

    const ev = win.createNamedEvent(event_name) orelse return error.CreateEvent;
    errdefer win.closeHandle(ev);

    const gid: ?[]u8 = if (game_id) |gid_in| try ia.dupe(u8, gid_in) else null;
    errdefer if (gid) |g| ia.free(g);
    const label = try ia.dupe(u8, label_in);
    errdefer ia.free(label);
    const exe = try ia.dupe(u8, exe_in);
    errdefer ia.free(exe);
    const started = nowRfc3339(ia) orelse return error.OutOfMemory;
    errdefer ia.free(started);

    const argv = recorderArgs(ia, label_in, exe_in, self.upload_url, event_name, game_id) catch return error.OutOfMemory;
    defer ia.free(argv);
    const proc = win.spawnHiddenProcess(ia, exe_path, argv) orelse return error.Spawn;

    return .{
        .game_id = gid,
        .label = label,
        .exe = exe,
        .event_name = event_name,
        .event_handle = ev,
        .process_handle = proc.process,
        .pid = proc.pid,
        .started_at = started,
        .stopping = false,
        .seen_running = seen_running,
    };
}

fn startRecordingLocked(self: *Supervisor, g: *const games.Game) void {
    // Auto-start is triggered by a launch edge, so the game is already running.
    const active = createActiveLocked(self, g.id, g.label, g.exe, true) catch |e| {
        const msg: []const u8 = switch (e) {
            error.NoExe => "failed to locate pols executable",
            error.EventName => "failed to create stop event name",
            error.CreateEvent => "failed to create stop event",
            error.Spawn => "failed to start recorder",
            error.OutOfMemory => "out of memory",
        };
        setLastErrorLocked(self, msg);
        addSuppressionLocked(self, g.exe);
        return;
    };
    if (self.last_error) |old| {
        self.internal_alloc.free(old);
        self.last_error = null;
    }
    self.active = active;
}

fn freeActiveLocked(self: *Supervisor, a: *ActiveRecording) void {
    const ia = self.internal_alloc;
    if (a.game_id) |gid| ia.free(gid);
    ia.free(a.label);
    ia.free(a.exe);
    ia.free(a.event_name);
    ia.free(a.started_at);
    win.closeHandle(a.process_handle);
    win.closeHandle(a.event_handle);
}

fn setLastErrorLocked(self: *Supervisor, msg: []const u8) void {
    const ia = self.internal_alloc;
    if (self.last_error) |old| ia.free(old);
    self.last_error = ia.dupe(u8, msg) catch null;
}

fn setLastFinishedNowLocked(self: *Supervisor) void {
    const ia = self.internal_alloc;
    const s = nowRfc3339(ia) orelse return;
    if (self.last_finished_at) |old| ia.free(old);
    self.last_finished_at = s;
}

fn nowRfc3339(allocator: std.mem.Allocator) ?[]u8 {
    const st = win.getLocalTime();
    var buf: [64]u8 = undefined;
    const s = win.formatRfc3339Local(st, &buf);
    if (s.len == 0) return null;
    return allocator.dupe(u8, s) catch null;
}

fn lowerDupe(allocator: std.mem.Allocator, s: []const u8) ?[]u8 {
    const out = allocator.alloc(u8, s.len) catch return null;
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

fn isSuppressedLocked(self: *Supervisor, exe: []const u8) bool {
    for (self.suppressed.items) |key| {
        if (std.ascii.eqlIgnoreCase(key, exe)) return true;
    }
    return false;
}

fn addSuppressionLocked(self: *Supervisor, exe: []const u8) void {
    if (isSuppressedLocked(self, exe)) return;
    const key = lowerDupe(self.internal_alloc, exe) orelse return;
    self.suppressed.append(key) catch {
        self.internal_alloc.free(key);
    };
}

/// Manual record-now clears any stale stop-suppression for the exe.
fn clearSuppressionLocked(self: *Supervisor, exe: []const u8) void {
    var i: usize = 0;
    while (i < self.suppressed.items.len) {
        if (std.ascii.eqlIgnoreCase(self.suppressed.items[i], exe)) {
            const key = self.suppressed.orderedRemove(i);
            self.internal_alloc.free(key);
        } else {
            i += 1;
        }
    }
}

fn cleanupSuppressionLocked(self: *Supervisor) void {
    var i: usize = 0;
    while (i < self.suppressed.items.len) {
        const key = self.suppressed.items[i];
        var keep = false;
        for (self.game_list.games.items) |g| {
            if (std.ascii.eqlIgnoreCase(g.exe, key)) {
                if (g.enabled and win.processRunning(g.exe)) keep = true;
                break;
            }
        }
        if (keep) {
            i += 1;
        } else {
            self.internal_alloc.free(key);
            _ = self.suppressed.orderedRemove(i);
        }
    }
}

fn gameListHasExeKey(self: *Supervisor, key: []const u8) bool {
    for (self.game_list.games.items) |g| {
        if (std.ascii.eqlIgnoreCase(g.exe, key)) return true;
    }
    return false;
}

/// Seed previous-running state for games that don't have it yet, using the current
/// process table. This baseline ensures a game is only auto-started on a real
/// not-running -> running transition after the hub/game entry exists.
fn seedNewPrevLocked(self: *Supervisor) void {
    for (self.game_list.games.items) |g| seedPrevForExeLocked(self, g.exe);
}

fn seedPrevForExeLocked(self: *Supervisor, exe: []const u8) void {
    const key = lowerDupe(self.internal_alloc, exe) orelse return;
    for (self.prev.items) |*p| {
        if (std.mem.eql(u8, p.key, key)) {
            self.internal_alloc.free(key);
            return;
        }
    }
    self.prev.append(.{
        .key = key,
        .running = win.processRunning(exe),
        .initialized = true,
    }) catch {
        self.internal_alloc.free(key);
    };
}

fn mapGamesError(e: anyerror) Error {
    return switch (e) {
        error.InvalidInput => error.InvalidInput,
        error.InvalidConfig => error.InvalidConfig,
        error.Io => error.Io,
        error.OutOfMemory => error.OutOfMemory,
        error.NotImplemented => error.NotImplemented,
        else => error.Io,
    };
}

fn saveLocked(self: *Supervisor) Error!void {
    var arena = std.heap.ArenaAllocator.init(self.internal_alloc);
    defer arena.deinit();
    games.save(arena.allocator(), self.data_dir, self.game_list.games.items) catch |e| return mapGamesError(e);
}

// ---------------------------------------------------------------------------
// JSON API
// ---------------------------------------------------------------------------

fn writeGameJson(w: anytype, g: games.Game) !void {
    try w.writeAll("{\"id\":");
    try format.writeJsonString(w, g.id);
    try w.writeAll(",\"label\":");
    try format.writeJsonString(w, g.label);
    try w.writeAll(",\"exe\":");
    try format.writeJsonString(w, g.exe);
    try w.writeAll(",\"source\":");
    try format.writeJsonString(w, g.source);
    try w.writeAll(",\"enabled\":");
    try w.writeAll(if (g.enabled) "true" else "false");
    try w.writeByte('}');
}

fn writeStatusLocked(self: *Supervisor, w: anytype) !void {
    try w.writeAll("{\"active\":");
    try w.writeAll(if (self.active != null) "true" else "false");
    const state: []const u8 = if (self.active) |a| (if (a.stopping) "stopping" else "recording") else "idle";
    try w.writeAll(",\"state\":\"");
    try w.writeAll(state);
    try w.writeByte('"');
    if (self.active) |a| {
        try w.writeAll(",\"gameId\":");
        if (a.game_id) |gid| {
            try format.writeJsonString(w, gid);
        } else {
            try w.writeAll("null");
        }
        try w.writeAll(",\"label\":");
        try format.writeJsonString(w, a.label);
        try w.writeAll(",\"exe\":");
        try format.writeJsonString(w, a.exe);
        try w.print(",\"pid\":{d}", .{a.pid});
        try w.writeAll(",\"startedAt\":");
        try format.writeJsonString(w, a.started_at);
    } else {
        try w.writeAll(",\"gameId\":null,\"label\":null,\"exe\":null,\"pid\":null,\"startedAt\":null");
    }
    try w.writeAll(",\"lastError\":");
    if (self.last_error) |le| {
        try format.writeJsonString(w, le);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(",\"lastExitCode\":");
    if (self.last_exit_code) |code| {
        try w.print("{d}", .{code});
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(",\"lastFinishedAt\":");
    if (self.last_finished_at) |lf| {
        try format.writeJsonString(w, lf);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll("}\n");
}

pub fn listGamesJson(self: *Supervisor, allocator: std.mem.Allocator) ![]u8 {
    self.mutex.lock();
    defer self.mutex.unlock();
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try w.writeAll("{\"games\":[");
    for (self.game_list.games.items, 0..) |g, idx| {
        if (idx > 0) try w.writeByte(',');
        try writeGameJson(w, g);
    }
    try w.writeAll("]}\n");
    return out.toOwnedSlice();
}

pub fn addGameJson(self: *Supervisor, allocator: std.mem.Allocator, label: []const u8, exe_raw: []const u8) ![]u8 {
    self.mutex.lock();
    defer self.mutex.unlock();
    const ia = self.internal_alloc;

    const added = games.addGame(ia, &self.game_list, label, exe_raw, "manual") catch |e| return mapGamesError(e);
    if (added) {
        try saveLocked(self);
        // Seed the new game's baseline immediately: if it is not running yet, a fast
        // launch right after Add should still be seen as a launch edge.
        seedNewPrevLocked(self);
    }

    var arena = std.heap.ArenaAllocator.init(ia);
    defer arena.deinit();
    const ta = arena.allocator();
    const norm = games.normalizeExe(ta, exe_raw) catch |e| return mapGamesError(e);
    var found: ?*games.Game = null;
    for (self.game_list.games.items) |*g| {
        if (std.ascii.eqlIgnoreCase(g.exe, norm)) {
            found = g;
            break;
        }
    }
    const game = found orelse return error.InvalidInput;

    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try w.writeAll("{\"game\":");
    try writeGameJson(w, game.*);
    try w.writeAll(if (added) ",\"added\":true}\n" else ",\"added\":false}\n");
    return out.toOwnedSlice();
}

pub fn patchGameJson(self: *Supervisor, allocator: std.mem.Allocator, id: []const u8, body: []const u8) ![]u8 {
    const ia = self.internal_alloc;
    var parse_arena = std.heap.ArenaAllocator.init(ia);
    defer parse_arena.deinit();
    const parsed = std.json.parseFromSlice(std.json.Value, parse_arena.allocator(), body, .{ .duplicate_field_behavior = .use_last }) catch return error.InvalidInput;
    const enabled: bool = switch (parsed.value) {
        .object => |obj| blk: {
            const v = obj.get("enabled") orelse return error.InvalidInput;
            break :blk switch (v) {
                .bool => |b| b,
                else => return error.InvalidInput,
            };
        },
        else => return error.InvalidInput,
    };

    self.mutex.lock();
    defer self.mutex.unlock();
    const game = games.findGame(&self.game_list, id) orelse return error.NotFound;
    if (!games.setEnabled(&self.game_list, id, enabled)) return error.NotFound;
    try saveLocked(self);

    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try w.writeAll("{\"game\":");
    try writeGameJson(w, game.*);
    try w.writeAll("}\n");
    return out.toOwnedSlice();
}

pub fn deleteGameJson(self: *Supervisor, allocator: std.mem.Allocator, id: []const u8) ![]u8 {
    self.mutex.lock();
    defer self.mutex.unlock();
    if (!games.removeGame(&self.game_list, id)) return error.NotFound;
    try saveLocked(self);

    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try w.writeAll("{\"deleted\":");
    try format.writeJsonString(w, id);
    try w.writeAll("}\n");
    return out.toOwnedSlice();
}

pub fn scanGamesJson(self: *Supervisor, allocator: std.mem.Allocator) ![]u8 {
    self.mutex.lock();
    defer self.mutex.unlock();

    const res = games.scanInstalled(self.internal_alloc, &self.game_list) catch |e| return mapGamesError(e);
    if (res.added > 0 or res.updated > 0) {
        try saveLocked(self);
        seedNewPrevLocked(self);
    }

    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try w.print("{{\"scanned\":{d},\"added\":{d},\"updated\":{d},\"games\":[", .{ res.scanned, res.added, res.updated });
    for (self.game_list.games.items, 0..) |g, idx| {
        if (idx > 0) try w.writeByte(',');
        try writeGameJson(w, g);
    }
    try w.writeAll("]}\n");
    return out.toOwnedSlice();
}

pub fn statusJson(self: *Supervisor, allocator: std.mem.Allocator) ![]u8 {
    self.mutex.lock();
    defer self.mutex.unlock();
    return writeStatusAllocLocked(self, allocator);
}

fn writeStatusAllocLocked(self: *Supervisor, allocator: std.mem.Allocator) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    try writeStatusLocked(self, out.writer());
    return out.toOwnedSlice();
}

pub fn stopRecordingJson(self: *Supervisor, allocator: std.mem.Allocator) ![]u8 {
    self.mutex.lock();
    defer self.mutex.unlock();
    if (self.active) |*a| {
        a.stopping = true;
        _ = win.signalEvent(a.event_handle);
        addSuppressionLocked(self, a.exe);
    }
    return writeStatusAllocLocked(self, allocator);
}

fn truncateUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

/// Same rules as manual add (games.normalizeLabel): strip control characters, trim,
/// length-limit, and default an empty label to the exe stem.
fn normalizeAdhocLabel(allocator: std.mem.Allocator, raw: []const u8, exe: []const u8) Error![]const u8 {
    var filtered = std.ArrayList(u8).init(allocator);
    defer filtered.deinit();
    for (raw) |c| {
        if (c < 0x20 or c == 0x7f) continue;
        filtered.append(c) catch return error.OutOfMemory;
    }
    var label = std.mem.trim(u8, filtered.items, " \t\r\n");
    if (label.len > games.max_label_len) label = truncateUtf8(label, games.max_label_len);
    label = std.mem.trim(u8, label, " \t\r\n");
    if (label.len == 0) {
        var stem = exe;
        if (stem.len >= 4 and std.ascii.eqlIgnoreCase(stem[stem.len - 4 ..], ".exe")) {
            stem = stem[0 .. stem.len - 4];
        }
        if (stem.len > games.max_label_len) stem = truncateUtf8(stem, games.max_label_len);
        if (stem.len == 0) stem = "Game";
        return allocator.dupe(u8, stem) catch error.OutOfMemory;
    }
    return allocator.dupe(u8, label) catch error.OutOfMemory;
}

/// POST /api/recording/start: `{"gameId":"<id>"}` for a tracked game or
/// `{"label":"...","exe":"Game.exe"}` for an ad-hoc recording.
pub fn startRecordingJson(self: *Supervisor, allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    const ia = self.internal_alloc;
    var arena = std.heap.ArenaAllocator.init(ia);
    defer arena.deinit();
    const ta = arena.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, ta, body, .{ .duplicate_field_behavior = .use_last }) catch return error.InvalidInput;
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidInput,
    };

    var game_id: ?[]const u8 = null;
    if (obj.get("gameId")) |v| {
        switch (v) {
            .string => |s| {
                if (s.len == 0) return error.InvalidInput;
                game_id = s;
            },
            else => return error.InvalidInput,
        }
    }

    var adhoc_label: []const u8 = "";
    var adhoc_exe: []const u8 = "";
    if (game_id == null) {
        const exe_val = obj.get("exe") orelse return error.InvalidInput;
        const exe_raw = switch (exe_val) {
            .string => |s| s,
            else => return error.InvalidInput,
        };
        if (exe_raw.len == 0) return error.InvalidInput;
        var raw_label: []const u8 = "";
        if (obj.get("label")) |v| {
            switch (v) {
                .string => |s| raw_label = s,
                .null => {},
                else => return error.InvalidInput,
            }
        }
        adhoc_exe = games.normalizeExe(ta, exe_raw) catch |e| return mapGamesError(e);
        adhoc_label = normalizeAdhocLabel(ta, raw_label, adhoc_exe) catch |e| return e;
    }

    self.mutex.lock();
    defer self.mutex.unlock();
    if (self.active != null) return error.AlreadyActive;

    var id_arg: ?[]const u8 = null;
    var label_arg: []const u8 = adhoc_label;
    var exe_arg: []const u8 = adhoc_exe;
    if (game_id) |gid| {
        const g = games.findGame(&self.game_list, gid) orelse return error.NotFound;
        id_arg = g.id;
        label_arg = g.label;
        exe_arg = g.exe;
    }

    clearSuppressionLocked(self, exe_arg);
    const active = createActiveLocked(self, id_arg, label_arg, exe_arg, win.processRunning(exe_arg)) catch |e| {
        const msg: []const u8 = switch (e) {
            error.NoExe => "failed to locate pols executable",
            error.EventName => "failed to create stop event name",
            error.CreateEvent => "failed to create stop event",
            error.Spawn => "failed to start recorder",
            error.OutOfMemory => "out of memory",
        };
        setLastErrorLocked(self, msg);
        return error.Io;
    };
    if (self.last_error) |old| {
        ia.free(old);
        self.last_error = null;
    }
    self.active = active;
    return writeStatusAllocLocked(self, allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "idle status JSON shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sup = try create(arena.allocator(), "testdata", "testdata\\runs", "http://127.0.0.1:1/api/runs");
    const json = try statusJson(sup, arena.allocator());
    try std.testing.expectEqualStrings(
        "{\"active\":false,\"state\":\"idle\",\"gameId\":null,\"label\":null,\"exe\":null,\"pid\":null,\"startedAt\":null,\"lastError\":null,\"lastExitCode\":null,\"lastFinishedAt\":null}\n",
        json,
    );
}

test "list games empty and idle stop no-op" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sup = try create(arena.allocator(), "testdata", "testdata\\runs", "http://127.0.0.1:1/api/runs");
    const list = try listGamesJson(sup, arena.allocator());
    try std.testing.expectEqualStrings("{\"games\":[]}\n", list);
    const stopped = try stopRecordingJson(sup, arena.allocator());
    try std.testing.expect(std.mem.indexOf(u8, stopped, "\"state\":\"idle\"") != null);
}

test "patch validation and unknown id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sup = try create(arena.allocator(), "testdata", "testdata\\runs", "http://127.0.0.1:1/api/runs");
    try std.testing.expectError(error.InvalidInput, patchGameJson(sup, arena.allocator(), "g", "not json"));
    try std.testing.expectError(error.InvalidInput, patchGameJson(sup, arena.allocator(), "g", "{}"));
    try std.testing.expectError(error.InvalidInput, patchGameJson(sup, arena.allocator(), "g", "{\"enabled\":\"yes\"}"));
    try std.testing.expectError(error.NotFound, patchGameJson(sup, arena.allocator(), "g", "{\"enabled\":false}"));
}

test "delete unknown id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sup = try create(arena.allocator(), "testdata", "testdata\\runs", "http://127.0.0.1:1/api/runs");
    try std.testing.expectError(error.NotFound, deleteGameJson(sup, arena.allocator(), "nope"));
}

test "manual start validation, unknown game id and idle stop no-op" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sup = try create(arena.allocator(), "testdata", "testdata\\runs", "http://127.0.0.1:1/api/runs");
    const a = arena.allocator();

    try std.testing.expectError(error.InvalidInput, startRecordingJson(sup, a, "not json"));
    try std.testing.expectError(error.InvalidInput, startRecordingJson(sup, a, "{}"));
    try std.testing.expectError(error.InvalidInput, startRecordingJson(sup, a, "[]"));
    try std.testing.expectError(error.InvalidInput, startRecordingJson(sup, a, "{\"gameId\":123}"));
    try std.testing.expectError(error.InvalidInput, startRecordingJson(sup, a, "{\"gameId\":\"\"}"));
    try std.testing.expectError(error.InvalidInput, startRecordingJson(sup, a, "{\"exe\":123}"));
    try std.testing.expectError(error.InvalidInput, startRecordingJson(sup, a, "{\"exe\":\"\"}"));
    try std.testing.expectError(error.InvalidInput, startRecordingJson(sup, a, "{\"exe\":\"notexe.txt\"}"));
    try std.testing.expectError(error.InvalidInput, startRecordingJson(sup, a, "{\"exe\":\"../Game.exe\"}"));
    try std.testing.expectError(error.InvalidInput, startRecordingJson(sup, a, "{\"label\":123,\"exe\":\"Game.exe\"}"));
    try std.testing.expectError(error.NotFound, startRecordingJson(sup, a, "{\"gameId\":\"unknown-game\"}"));

    const st = try statusJson(sup, a);
    try std.testing.expect(std.mem.indexOf(u8, st, "\"state\":\"idle\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, st, "\"active\":false") != null);
}

test "manual start rejects already active and status supports ad-hoc gameId null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sup = try create(arena.allocator(), "testdata", "testdata\\runs", "http://127.0.0.1:1/api/runs");
    const a = arena.allocator();
    const ia = sup.internal_alloc;

    const added = try games.addGame(ia, &sup.game_list, "Tracked", "Tracked.exe", "manual");
    try std.testing.expect(added);
    const gid = sup.game_list.games.items[0].id;

    const ev_name = try std.fmt.allocPrint(std.testing.allocator, "Local\\PolsTestActive-{d}-{d}", .{ win.currentProcessId(), @as(u32, @truncate(@intFromPtr(sup))) });
    defer std.testing.allocator.free(ev_name);
    const ev = win.createNamedEvent(ev_name) orelse return error.TestUnexpectedResult;

    sup.mutex.lock();
    sup.active = .{
        .game_id = null,
        .label = try ia.dupe(u8, "Ad Hoc"),
        .exe = try ia.dupe(u8, "AdHoc.exe"),
        .event_name = try ia.dupe(u8, ev_name),
        .event_handle = ev,
        .process_handle = ev,
        .pid = 4242,
        .started_at = try ia.dupe(u8, "2026-01-01T00:00:00Z"),
        .stopping = false,
        .seen_running = false,
    };
    sup.mutex.unlock();
    defer {
        sup.mutex.lock();
        if (sup.active) |*act| {
            if (act.game_id) |g| ia.free(g);
            ia.free(act.label);
            ia.free(act.exe);
            ia.free(act.event_name);
            ia.free(act.started_at);
            sup.active = null;
        }
        sup.mutex.unlock();
        win.closeHandle(ev);
    }

    const st = try statusJson(sup, a);
    try std.testing.expectEqualStrings(
        "{\"active\":true,\"state\":\"recording\",\"gameId\":null,\"label\":\"Ad Hoc\",\"exe\":\"AdHoc.exe\",\"pid\":4242,\"startedAt\":\"2026-01-01T00:00:00Z\",\"lastError\":null,\"lastExitCode\":null,\"lastFinishedAt\":null}\n",
        st,
    );
    try std.testing.expectError(error.AlreadyActive, startRecordingJson(sup, a, "{\"exe\":\"Other.exe\"}"));
    var gid_body_buf: [256]u8 = undefined;
    const gid_body = try std.fmt.bufPrint(&gid_body_buf, "{{\"gameId\":\"{s}\"}}", .{gid});
    try std.testing.expectError(error.AlreadyActive, startRecordingJson(sup, a, gid_body));

    const stopped = try stopRecordingJson(sup, a);
    try std.testing.expect(std.mem.indexOf(u8, stopped, "\"state\":\"stopping\"") != null);
    try std.testing.expect(win.eventSignaled(ev));
}

test "graceful shutdown idle is bounded and idempotent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sup = try create(arena.allocator(), "testdata", "testdata\\runs", "http://127.0.0.1:1/api/runs");
    stop(sup);
    shutdownGraceful(sup, 50);
    shutdownGraceful(sup, 50);
    const st = try statusJson(sup, arena.allocator());
    try std.testing.expect(std.mem.indexOf(u8, st, "\"state\":\"idle\"") != null);
}

test "graceful shutdown signals stop event and reaps exited child" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sup = try create(arena.allocator(), "testdata", "testdata\\runs", "http://127.0.0.1:1/api/runs");
    const ia = sup.internal_alloc;

    const sysroot_owned: ?[]u8 = win.getEnvUtf8(ia, "SystemRoot");
    const sysroot: []const u8 = sysroot_owned orelse "C:\\Windows";
    const ping_path = std.fmt.allocPrint(ia, "{s}\\System32\\ping.exe", .{sysroot}) catch return error.SkipZigTest;
    if (!win.pathExistsW(ping_path)) return error.SkipZigTest;
    const proc = win.spawnHiddenProcess(ia, ping_path, &.{ "-n", "1", "127.0.0.1" }) orelse return error.SkipZigTest;

    const ev_name = std.fmt.allocPrint(std.testing.allocator, "Local\\PolsTestShutdown-{d}-{d}", .{ win.currentProcessId(), @as(u32, @truncate(@intFromPtr(sup))) }) catch return error.SkipZigTest;
    defer std.testing.allocator.free(ev_name);
    const ev = win.createNamedEvent(ev_name) orelse return error.SkipZigTest;
    const observer = win.createNamedEvent(ev_name) orelse {
        win.closeHandle(ev);
        return error.SkipZigTest;
    };
    defer win.closeHandle(observer);

    sup.mutex.lock();
    sup.active = .{
        .game_id = null,
        .label = try ia.dupe(u8, "Ping"),
        .exe = try ia.dupe(u8, "Ping.exe"),
        .event_name = try ia.dupe(u8, ev_name),
        .event_handle = ev,
        .process_handle = proc.process,
        .pid = proc.pid,
        .started_at = try ia.dupe(u8, "2026-01-01T00:00:00Z"),
        .stopping = false,
        .seen_running = true,
    };
    sup.mutex.unlock();

    shutdownGraceful(sup, 5000);
    try std.testing.expect(win.eventSignaled(observer));
    try std.testing.expect(sup.active == null);
    try std.testing.expectEqual(@as(?u32, 0), sup.last_exit_code);
    try std.testing.expect(sup.last_finished_at != null);

    shutdownGraceful(sup, 100);
}

test "recorder args carry tracked game metadata and ad-hoc exe basename" {
    const a = std.testing.allocator;
    const tracked = try recorderArgs(a, "My Game", "path\\to\\MyGame.exe", "http://127.0.0.1:8787/api/runs", "Local\\Evt", "steam:42");
    defer a.free(tracked);
    var has_id = false;
    var has_exe = false;
    for (tracked, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--game-id")) {
            has_id = true;
            try std.testing.expectEqualStrings("steam:42", tracked[i + 1]);
        }
        if (std.mem.eql(u8, arg, "--game-exe")) {
            has_exe = true;
            try std.testing.expectEqualStrings("MyGame.exe", tracked[i + 1]);
        }
    }
    try std.testing.expect(has_id and has_exe);

    const adhoc = try recorderArgs(a, "Ad Hoc", "C:/Games/AdHoc.exe", "http://127.0.0.1:8787/api/runs", "Local\\Evt2", null);
    defer a.free(adhoc);
    has_id = false;
    has_exe = false;
    for (adhoc, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--game-id")) has_id = true;
        if (std.mem.eql(u8, arg, "--game-exe")) {
            has_exe = true;
            try std.testing.expectEqualStrings("AdHoc.exe", adhoc[i + 1]);
        }
    }
    try std.testing.expect(!has_id and has_exe);
    // Existing flags keep their order at the front.
    try std.testing.expectEqualStrings("record", adhoc[0]);
    try std.testing.expectEqualStrings("--label", adhoc[1]);
    try std.testing.expectEqualStrings("--stop-event", adhoc[7]);
}
