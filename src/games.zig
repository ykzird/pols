// Auto-tracked games: config model/persistence, exe validation and launcher discovery.
// See docs/AUTO_TRACKED_GAMES.md for the contract. This is an initial scaffold; the games-core
// worker replaces it with the real implementation.
const std = @import("std");
const win = @import("win.zig");

pub const Error = error{ InvalidInput, Io, OutOfMemory, NotImplemented };

pub const Game = struct {
    id: []const u8,
    label: []const u8,
    exe: []const u8,
    source: []const u8,
    enabled: bool = true,
};

pub const GameList = struct {
    allocator: std.mem.Allocator,
    games: std.ArrayList(Game),

    pub fn init(allocator: std.mem.Allocator) GameList {
        return .{ .allocator = allocator, .games = std.ArrayList(Game).init(allocator) };
    }

    pub fn deinit(self: *GameList) void {
        self.games.deinit();
    }
};

pub const ScanResult = struct {
    scanned: usize = 0,
    added: usize = 0,
};

pub fn load(allocator: std.mem.Allocator, data_dir: []const u8) Error!GameList {
    _ = data_dir;
    return GameList.init(allocator);
}

pub fn save(allocator: std.mem.Allocator, data_dir: []const u8, games: []const Game) Error!void {
    _ = allocator;
    _ = data_dir;
    _ = games;
    return error.NotImplemented;
}

pub fn normalizeExe(allocator: std.mem.Allocator, raw: []const u8) Error![]const u8 {
    _ = allocator;
    _ = raw;
    return error.NotImplemented;
}

pub fn addGame(
    allocator: std.mem.Allocator,
    list: *GameList,
    label_raw: []const u8,
    exe_raw: []const u8,
    source: []const u8,
) Error!bool {
    _ = allocator;
    _ = list;
    _ = label_raw;
    _ = exe_raw;
    _ = source;
    return error.NotImplemented;
}

pub fn removeGame(list: *GameList, id: []const u8) bool {
    _ = list;
    _ = id;
    return false;
}

pub fn findGame(list: *GameList, id: []const u8) ?*Game {
    _ = list;
    _ = id;
    return null;
}

pub fn setEnabled(list: *GameList, id: []const u8, enabled: bool) bool {
    _ = list;
    _ = id;
    _ = enabled;
    return false;
}

pub fn scanInstalled(allocator: std.mem.Allocator, list: *GameList) Error!ScanResult {
    _ = allocator;
    _ = list;
    return .{};
}
