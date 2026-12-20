// Auto-tracking supervisor: owns the game list, polls processes, starts/stops the recorder child
// and serves the /api/games* + /api/recording* JSON payloads. See docs/AUTO_TRACKED_GAMES.md.
// This is an initial scaffold; the record-supervisor worker replaces it with the real implementation.
const std = @import("std");
const games = @import("games.zig");

pub const Error = error{ NotFound, InvalidInput, InvalidConfig, Io, OutOfMemory, NotImplemented };

pub const Supervisor = struct {
    allocator: std.mem.Allocator,
    data_dir: []const u8,
    runs_dir: []const u8,
    upload_url: []const u8,

    pub fn init(
        allocator: std.mem.Allocator,
        data_dir: []const u8,
        runs_dir: []const u8,
        upload_url: []const u8,
    ) Error!Supervisor {
        return .{
            .allocator = allocator,
            .data_dir = allocator.dupe(u8, data_dir) catch return error.OutOfMemory,
            .runs_dir = allocator.dupe(u8, runs_dir) catch return error.OutOfMemory,
            .upload_url = allocator.dupe(u8, upload_url) catch return error.OutOfMemory,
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
    sup.* = try Supervisor.init(allocator, data_dir, runs_dir, upload_url);
    return sup;
}

pub fn start(self: *Supervisor) void {
    _ = self;
}

pub fn stop(self: *Supervisor) void {
    _ = self;
}

const empty_games_json = "{\"games\":[]}\n";
const idle_status_json =
    "{\"active\":false,\"state\":\"idle\",\"gameId\":null,\"label\":null,\"exe\":null,\"pid\":null,\"startedAt\":null,\"lastError\":null,\"lastExitCode\":null,\"lastFinishedAt\":null}\n";

pub fn listGamesJson(self: *Supervisor, allocator: std.mem.Allocator) ![]u8 {
    _ = self;
    return allocator.dupe(u8, empty_games_json);
}

pub fn addGameJson(self: *Supervisor, allocator: std.mem.Allocator, label: []const u8, exe_raw: []const u8) ![]u8 {
    _ = self;
    _ = allocator;
    _ = label;
    _ = exe_raw;
    return error.InvalidInput;
}

pub fn patchGameJson(self: *Supervisor, allocator: std.mem.Allocator, id: []const u8, body: []const u8) ![]u8 {
    _ = self;
    _ = allocator;
    _ = id;
    _ = body;
    return error.NotFound;
}

pub fn deleteGameJson(self: *Supervisor, allocator: std.mem.Allocator, id: []const u8) ![]u8 {
    _ = self;
    _ = allocator;
    _ = id;
    return error.NotFound;
}

pub fn scanGamesJson(self: *Supervisor, allocator: std.mem.Allocator) ![]u8 {
    _ = self;
    return allocator.dupe(u8, "{\"scanned\":0,\"added\":0,\"games\":[]}\n");
}

pub fn statusJson(self: *Supervisor, allocator: std.mem.Allocator) ![]u8 {
    _ = self;
    return allocator.dupe(u8, idle_status_json);
}

pub fn stopRecordingJson(self: *Supervisor, allocator: std.mem.Allocator) ![]u8 {
    _ = self;
    return allocator.dupe(u8, idle_status_json);
}
