// Auto-tracked games: config model/persistence, exe validation and launcher discovery.
// See docs/AUTO_TRACKED_GAMES.md for the contract.
const std = @import("std");
const win = @import("win.zig");

pub const Error = error{ InvalidInput, Io, OutOfMemory, NotImplemented };

pub const max_exe_len: usize = 120;
pub const max_label_len: usize = 80;
const max_config_bytes: usize = 4 * 1024 * 1024;
const max_manifest_bytes: usize = 4 * 1024 * 1024;
const max_vdf_bytes: usize = 2 * 1024 * 1024;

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
        for (self.games.items) |g| {
            self.allocator.free(g.id);
            self.allocator.free(g.label);
            self.allocator.free(g.exe);
            self.allocator.free(g.source);
        }
        self.games.deinit();
    }
};

pub const ScanResult = struct {
    scanned: usize = 0,
    added: usize = 0,
    updated: usize = 0,
};

// ---------------------------------------------------------------------------
// Small string helpers
// ---------------------------------------------------------------------------

fn endsWithIgnoreCase(s: []const u8, suffix: []const u8) bool {
    if (s.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(s[s.len - suffix.len ..], suffix);
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn exeStem(exe: []const u8) []const u8 {
    if (endsWithIgnoreCase(exe, ".exe") and exe.len >= 4) return exe[0 .. exe.len - 4];
    return exe;
}

fn truncateUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

fn isValidSource(source: []const u8) bool {
    return std.mem.eql(u8, source, "manual") or
        std.mem.eql(u8, source, "steam") or
        std.mem.eql(u8, source, "epic");
}

fn isValidStoredId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    for (id) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or c == '-' or c == '_';
        if (!ok) return false;
    }
    return true;
}

fn trimRoot(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n\"");
    while (s.len > 1 and (s[s.len - 1] == '\\' or s[s.len - 1] == '/')) {
        if (s.len == 3 and s[1] == ':') break; // keep "C:\"
        s = s[0 .. s.len - 1];
    }
    return s;
}

fn dataFilePath(allocator: std.mem.Allocator, data_dir: []const u8, name: []const u8) Error![]u8 {
    if (data_dir.len == 0) return allocator.dupe(u8, name) catch error.OutOfMemory;
    return std.fs.path.join(allocator, &.{ data_dir, name }) catch error.OutOfMemory;
}

// ---------------------------------------------------------------------------
// Normalization / ids
// ---------------------------------------------------------------------------

/// Normalize a user-supplied executable path/name to a validated basename ending in `.exe`
/// (case-insensitive). Returned slice is owned by the caller.
pub fn normalizeExe(allocator: std.mem.Allocator, raw: []const u8) Error![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidInput;

    // Reject path traversal segments anywhere in the path.
    var segs = std.mem.tokenizeAny(u8, trimmed, "/\\");
    while (segs.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return error.InvalidInput;
    }

    var base = trimmed;
    if (std.mem.lastIndexOfAny(u8, trimmed, "/\\")) |idx| {
        base = trimmed[idx + 1 ..];
    }

    if (base.len <= 4 or base.len > max_exe_len) return error.InvalidInput;
    if (!endsWithIgnoreCase(base, ".exe")) return error.InvalidInput;
    if (!std.unicode.utf8ValidateSlice(base)) return error.InvalidInput;

    for (base) |c| {
        if (c < 0x20 or c == 0x7f) return error.InvalidInput;
        switch (c) {
            '<', '>', ':', '"', '/', '\\', '|', '?', '*' => return error.InvalidInput,
            else => {},
        }
    }

    // The stem must contain at least one non-whitespace byte.
    const stem = base[0 .. base.len - 4];
    if (std.mem.trim(u8, stem, " ").len == 0) return error.InvalidInput;

    return allocator.dupe(u8, base) catch error.OutOfMemory;
}

fn normalizeLabel(allocator: std.mem.Allocator, raw: []const u8, exe: []const u8) Error![]const u8 {
    var filtered = std.ArrayList(u8).init(allocator);
    defer filtered.deinit();

    for (raw) |c| {
        if (c < 0x20 or c == 0x7f) continue;
        filtered.append(c) catch return error.OutOfMemory;
    }

    var label = std.mem.trim(u8, filtered.items, " \t\r\n");
    if (label.len > max_label_len) label = truncateUtf8(label, max_label_len);
    label = std.mem.trim(u8, label, " \t\r\n");

    if (label.len == 0) {
        var stem = exeStem(exe);
        if (stem.len > max_label_len) stem = truncateUtf8(stem, max_label_len);
        if (stem.len == 0) stem = "Game";
        return allocator.dupe(u8, stem) catch error.OutOfMemory;
    }
    return allocator.dupe(u8, label) catch error.OutOfMemory;
}

fn slugifyAlloc(allocator: std.mem.Allocator, s: []const u8) Error![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    var last_dash = true;
    for (s) |ch| {
        if (out.items.len >= 48) break;
        const c = std.ascii.toLower(ch);
        if ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9')) {
            out.append(c) catch return error.OutOfMemory;
            last_dash = false;
        } else if (c == '_' or c == '-') {
            out.append(c) catch return error.OutOfMemory;
            last_dash = false;
        } else if (!last_dash and out.items.len > 0) {
            out.append('-') catch return error.OutOfMemory;
            last_dash = true;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') _ = out.pop();
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// Sanitize an externally provided id fragment (catalog/app id), preserving case.
fn explicitIdPartAlloc(allocator: std.mem.Allocator, raw: []const u8) Error!?[]u8 {
    var out = std.ArrayList(u8).init(allocator);
    defer out.deinit();
    var any_alnum = false;
    const t = std.mem.trim(u8, raw, " \t\r\n");
    for (t) |ch| {
        if (out.items.len >= 64) break;
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or ch == '-' or ch == '_';
        if (ok) {
            out.append(ch) catch return error.OutOfMemory;
            if (ch != '-' and ch != '_') any_alnum = true;
        } else if (out.items.len > 0 and out.items[out.items.len - 1] != '-') {
            out.append('-') catch return error.OutOfMemory;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') _ = out.pop();
    var start: usize = 0;
    while (start < out.items.len and out.items[start] == '-') start += 1;
    if (!any_alnum or start >= out.items.len) return null;
    return allocator.dupe(u8, out.items[start..]) catch error.OutOfMemory;
}

fn makeFallbackIdBase(allocator: std.mem.Allocator, source: []const u8, exe: []const u8) Error![]const u8 {
    const stem = exeStem(exe);
    const slug = slugifyAlloc(allocator, stem) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Io,
    };
    defer allocator.free(slug);
    const slug_use = if (slug.len > 0) slug else "game";

    if (std.mem.eql(u8, source, "manual")) {
        return allocator.dupe(u8, slug_use) catch error.OutOfMemory;
    }

    const lower = allocator.alloc(u8, exe.len) catch return error.OutOfMemory;
    defer allocator.free(lower);
    for (exe, 0..) |c, i| lower[i] = std.ascii.toLower(c);
    const h: u32 = @truncate(std.hash.Wyhash.hash(0x9e3779b9, lower));
    return std.fmt.allocPrint(allocator, "{s}-{s}-{x:0>8}", .{ source, slug_use, h }) catch error.OutOfMemory;
}

fn uniqueIdAlloc(allocator: std.mem.Allocator, list: *GameList, base: []const u8) Error![]const u8 {
    if (findGame(list, base) == null) {
        return allocator.dupe(u8, base) catch error.OutOfMemory;
    }
    var n: usize = 2;
    while (n < 100000) : (n += 1) {
        const cand = std.fmt.allocPrint(allocator, "{s}-{d}", .{ base, n }) catch return error.OutOfMemory;
        if (findGame(list, cand) == null) return cand;
        allocator.free(cand);
    }
    return error.OutOfMemory;
}

// ---------------------------------------------------------------------------
// Persistence
// ---------------------------------------------------------------------------

fn jsonStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn appendLoadedGame(allocator: std.mem.Allocator, list: *GameList, v: std.json.Value) Error!bool {
    if (v != .object) return false;
    const obj = v.object;

    const id_raw = jsonStr(obj, "id") orelse return false;
    const label_raw = jsonStr(obj, "label") orelse return false;
    const exe_raw = jsonStr(obj, "exe") orelse return false;
    const source_raw = jsonStr(obj, "source") orelse return false;
    if (!isValidStoredId(id_raw)) return false;
    if (!isValidSource(source_raw)) return false;

    var enabled = true;
    if (obj.get("enabled")) |ev| {
        switch (ev) {
            .bool => |b| enabled = b,
            else => return false,
        }
    }

    const exe = normalizeExe(allocator, exe_raw) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (findByExe(list, exe) != null) {
        allocator.free(exe);
        return true; // ignore duplicate exe entries in config
    }
    errdefer allocator.free(exe);

    const label = normalizeLabel(allocator, label_raw, exe) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            allocator.free(exe);
            return false;
        },
    };
    errdefer allocator.free(label);

    const id = uniqueIdAlloc(allocator, list, id_raw) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            allocator.free(exe);
            allocator.free(label);
            return false;
        },
    };
    errdefer allocator.free(id);

    const source = allocator.dupe(u8, source_raw) catch return error.OutOfMemory;
    errdefer allocator.free(source);

    list.games.append(.{
        .id = id,
        .label = label,
        .exe = exe,
        .source = source,
        .enabled = enabled,
    }) catch return error.OutOfMemory;
    return true;
}

fn parseConfig(allocator: std.mem.Allocator, data: []const u8) Error!GameList {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, arena, data, .{}) catch {
        return GameList.init(allocator);
    };
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return GameList.init(allocator),
    };
    if (root.get("version")) |vv| {
        switch (vv) {
            .integer => {},
            else => return GameList.init(allocator),
        }
    }
    const games_val = root.get("games") orelse return GameList.init(allocator);
    const arr = switch (games_val) {
        .array => |ar| ar,
        else => return GameList.init(allocator),
    };

    var list = GameList.init(allocator);
    for (arr.items) |item| {
        const ok = appendLoadedGame(allocator, &list, item) catch |e| switch (e) {
            error.OutOfMemory => {
                list.deinit();
                return error.OutOfMemory;
            },
            else => {
                list.deinit();
                return GameList.init(allocator);
            },
        };
        if (!ok) {
            list.deinit();
            return GameList.init(allocator);
        }
    }
    return list;
}

pub fn load(allocator: std.mem.Allocator, data_dir: []const u8) Error!GameList {
    const path = try dataFilePath(allocator, data_dir, "games.json");
    defer allocator.free(path);

    const file = std.fs.cwd().openFile(path, .{}) catch |e| switch (e) {
        error.FileNotFound => return GameList.init(allocator),
        else => return error.Io,
    };
    defer file.close();

    const data = file.readToEndAlloc(allocator, max_config_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Io,
    };
    defer allocator.free(data);

    return parseConfig(allocator, data);
}

pub fn save(allocator: std.mem.Allocator, data_dir: []const u8, games: []const Game) Error!void {
    var buf = std.ArrayList(u8).init(allocator);
    defer buf.deinit();

    const Doc = struct {
        version: u32 = 1,
        games: []const Game,
    };
    const doc = Doc{ .version = 1, .games = games };
    std.json.stringify(doc, .{}, buf.writer()) catch return error.OutOfMemory;
    buf.append('\n') catch return error.OutOfMemory;

    if (data_dir.len > 0) std.fs.cwd().makePath(data_dir) catch return error.Io;

    const path = try dataFilePath(allocator, data_dir, "games.json");
    defer allocator.free(path);
    const tmp = try dataFilePath(allocator, data_dir, "games.json.tmp");
    defer allocator.free(tmp);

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
// CRUD
// ---------------------------------------------------------------------------

pub fn addGame(
    allocator: std.mem.Allocator,
    list: *GameList,
    label_raw: []const u8,
    exe_raw: []const u8,
    source: []const u8,
) Error!bool {
    return addGameInternal(allocator, list, label_raw, exe_raw, source, null);
}

fn addGameInternal(
    allocator: std.mem.Allocator,
    list: *GameList,
    label_raw: []const u8,
    exe_raw: []const u8,
    source: []const u8,
    explicit_id_base: ?[]const u8,
) Error!bool {
    if (!isValidSource(source)) return error.InvalidInput;

    const exe = try normalizeExe(allocator, exe_raw);
    errdefer allocator.free(exe);
    if (findByExe(list, exe) != null) {
        allocator.free(exe);
        return false;
    }

    const label = try normalizeLabel(allocator, label_raw, exe);
    errdefer allocator.free(label);

    var owned_base: ?[]const u8 = null;
    defer if (owned_base) |b| allocator.free(b);
    var base: []const u8 = undefined;
    if (explicit_id_base) |eb| {
        if (explicitIdPartAlloc(allocator, eb) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Io,
        }) |cleaned| {
            owned_base = cleaned;
            base = cleaned;
        } else {
            owned_base = try makeFallbackIdBase(allocator, source, exe);
            base = owned_base.?;
        }
    } else {
        owned_base = try makeFallbackIdBase(allocator, source, exe);
        base = owned_base.?;
    }
    // Explicit bases from scanners already carry their source prefix ("steam-...", "epic-...").
    // A bare base from a caller is used as-is; sanitize already ran above.

    const id = try uniqueIdAlloc(allocator, list, base);
    errdefer allocator.free(id);
    const source_copy = allocator.dupe(u8, source) catch return error.OutOfMemory;
    errdefer allocator.free(source_copy);

    list.games.append(.{
        .id = id,
        .label = label,
        .exe = exe,
        .source = source_copy,
        .enabled = true,
    }) catch return error.OutOfMemory;
    return true;
}

pub fn removeGame(list: *GameList, id: []const u8) bool {
    var i: usize = 0;
    while (i < list.games.items.len) : (i += 1) {
        if (std.mem.eql(u8, list.games.items[i].id, id)) {
            const g = list.games.orderedRemove(i);
            list.allocator.free(g.id);
            list.allocator.free(g.label);
            list.allocator.free(g.exe);
            list.allocator.free(g.source);
            return true;
        }
    }
    return false;
}

pub fn findGame(list: *GameList, id: []const u8) ?*Game {
    for (list.games.items) |*g| {
        if (std.mem.eql(u8, g.id, id)) return g;
    }
    return null;
}

fn findByExe(list: *GameList, exe: []const u8) ?*Game {
    for (list.games.items) |*g| {
        if (std.ascii.eqlIgnoreCase(g.exe, exe)) return g;
    }
    return null;
}

pub fn setEnabled(list: *GameList, id: []const u8, enabled: bool) bool {
    if (findGame(list, id)) |g| {
        g.enabled = enabled;
        return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Discovery helpers (VDF tokenizer, exe heuristic search)
// ---------------------------------------------------------------------------

fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8, max: usize) ?[]u8 {
    const f = std.fs.cwd().openFile(path, .{}) catch return null;
    defer f.close();
    return f.readToEndAlloc(allocator, max) catch null;
}

fn quotedTokens(allocator: std.mem.Allocator, data: []const u8) error{OutOfMemory}![]const []const u8 {
    var tokens = std.ArrayList([]const u8).init(allocator);
    var i: usize = 0;
    while (i < data.len) {
        if (data[i] != '"') {
            i += 1;
            continue;
        }
        i += 1;
        var buf = std.ArrayList(u8).init(allocator);
        while (i < data.len and data[i] != '"') {
            if (data[i] == '\\' and i + 1 < data.len) {
                const c = data[i + 1];
                if (c == '\\' or c == '"') {
                    try buf.append(c);
                    i += 2;
                } else {
                    // Keep unrecognized escapes (e.g. an unescaped Windows path separator).
                    try buf.append('\\');
                    i += 1;
                }
            } else {
                try buf.append(data[i]);
                i += 1;
            }
        }
        if (i < data.len and data[i] == '"') i += 1;
        try tokens.append(try buf.toOwnedSlice());
    }
    return try tokens.toOwnedSlice();
}

fn kvGet(tokens: []const []const u8, key: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + 1 < tokens.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(tokens[i], key)) return tokens[i + 1];
    }
    return null;
}

fn kvGetAll(allocator: std.mem.Allocator, tokens: []const []const u8, key: []const u8) error{OutOfMemory}![]const []const u8 {
    var out = std.ArrayList([]const u8).init(allocator);
    var i: usize = 0;
    while (i + 1 < tokens.len) {
        if (std.ascii.eqlIgnoreCase(tokens[i], key)) {
            try out.append(tokens[i + 1]);
            i += 2;
        } else {
            i += 1;
        }
    }
    return try out.toOwnedSlice();
}

fn appendUniquePath(allocator: std.mem.Allocator, paths: *std.ArrayList([]const u8), raw: []const u8) !void {
    const p = trimRoot(raw);
    if (p.len == 0) return;
    for (paths.items) |existing| {
        if (std.ascii.eqlIgnoreCase(existing, p)) return;
    }
    try paths.append(try allocator.dupe(u8, p));
}

fn normAlnumAlloc(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    for (s) |ch| {
        const c = std.ascii.toLower(ch);
        if ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9')) try out.append(c);
    }
    return out.toOwnedSlice();
}

fn skipDirName(name: []const u8) bool {
    if (name.len == 0) return true;
    if (name[0] == '.') return true;
    // Model/asset/tool directories can contain thousands of files. Walking them wastes the
    // entry budget and rarely holds the playable executable (Unreal keeps it in Binaries/).
    const bad_sub = [_][]const u8{
        "redist",         "directx",      "vcredist",  "dotnet",
        "support",        "installer",    "crashreport", "crashhandler",
        "easyanticheat",  "battleye",     "_commonredist", "prereq",
        "localization",   "locales",      "streamingassets", "shadercache",
        "screenshots",    "userdata",
    };
    for (bad_sub) |b| {
        if (containsIgnoreCase(name, b)) return true;
    }
    const bad_exact = [_][]const u8{
        "art",      "assets",  "audio",    "bundles", "bundles2", "cache",
        "content",  "data",    "fonts",    "logs",    "media",    "movies",
        "music",    "paks",    "saved",    "shaders", "sound",    "sounds",
        "textures", "video",   "videos",   "workshop", "sdk",     "tools",
        "plugins",  "extension", "language", "languages",
    };
    for (bad_exact) |b| {
        if (std.ascii.eqlIgnoreCase(name, b)) return true;
    }
    return false;
}

/// Executables that should never be chosen as the game executable even as a fallback.
fn isHardBadExe(name: []const u8) bool {
    const stem = exeStem(name);
    const bad = [_][]const u8{
        "unins",     "uninstall",  "redist",    "vcredist",  "vc_redist",
        "dxsetup",   "dxwebsetup", "directx",   "dotnet",    "oalinst",
        "prereq",    "crash",      "bugreport", "werfault",  "setup",
        "install",   "webhelper",  "subprocess", "touchup",  "cleanup",
        "helper",    "easyanticheat", "battleye", "eac_launcher", "eaclauncher",
        "reportclient", "attestation", "downloader", "cleaner",
    };
    for (bad) |b| {
        if (containsIgnoreCase(stem, b)) return true;
    }
    return false;
}

/// Launcher-style names are avoided when a better candidate exists, but accepted as a fallback.
fn isSoftBadExe(name: []const u8) bool {
    const stem = exeStem(name);
    const soft = [_][]const u8{
        "launcher", "bootstrapper", "updater", "downloader", "installer",
        "cleaner", "editor", "server", "showroom", "benchmark", "config",
    };
    for (soft) |b| {
        if (containsIgnoreCase(stem, b)) return true;
    }
    return std.ascii.eqlIgnoreCase(stem, "start") or
        std.ascii.eqlIgnoreCase(stem, "play") or
        std.ascii.eqlIgnoreCase(stem, "launch") or
        std.ascii.eqlIgnoreCase(stem, "repair");
}

fn matchScore(allocator: std.mem.Allocator, stem: []const u8, game_norm: []const u8) i64 {
    if (game_norm.len == 0) return 0;
    const stem_norm = normAlnumAlloc(allocator, stem) catch return 0;
    if (stem_norm.len == 0) return 0;
    if (std.mem.eql(u8, stem_norm, game_norm)) return 1000;

    var score: i64 = 0;
    if (stem_norm.len >= 3 and std.mem.indexOf(u8, game_norm, stem_norm) != null) {
        score = 600;
    } else if (game_norm.len >= 3 and std.mem.indexOf(u8, stem_norm, game_norm) != null) {
        score = 600;
    }
    if (score > 0) {
        if (std.mem.startsWith(u8, stem_norm, game_norm) or
            std.mem.startsWith(u8, game_norm, stem_norm))
        {
            score += 100;
        }
    }
    return score;
}

const max_walk_entries: usize = 6000;

const WalkCtx = struct {
    best_name: ?[]const u8 = null,
    best_size: u64 = 0,
    best_depth: u32 = 4,
    best_score: i64 = std.math.minInt(i64),
};

fn considerExe(
    allocator: std.mem.Allocator,
    raw_name: []const u8,
    size: u64,
    depth: u32,
    game_norm: []const u8,
    ctx: *WalkCtx,
) void {
    if (isHardBadExe(raw_name)) return;
    const name = normalizeExe(allocator, raw_name) catch return;

    // The playable binary is normally much larger than launchers/wrappers/placeholder stubs,
    // so file size is the primary signal (log2 gives each doubling 100 points). Name
    // similarity is a small tie-breaker and shallower paths win close calls.
    var score: i64 = 0;
    if (size > 0) score += @as(i64, @intCast(63 - @clz(size))) * 100;
    score += @divTrunc(matchScore(allocator, exeStem(name), game_norm), 10);
    const d: i64 = @intCast(@min(depth, 3));
    score += (3 - d) * 20;
    if (isSoftBadExe(name)) score -= 1_000_000;

    const better = if (ctx.best_name == null)
        true
    else if (score != ctx.best_score)
        score > ctx.best_score
    else if (size != ctx.best_size)
        size > ctx.best_size
    else if (depth != ctx.best_depth)
        depth < ctx.best_depth
    else
        std.mem.lessThan(u8, name, ctx.best_name.?);

    if (better) {
        ctx.best_name = name;
        ctx.best_size = size;
        ctx.best_depth = depth;
        ctx.best_score = score;
    }
}

fn findBestExeLimited(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    game_name: []const u8,
    max_entries: usize,
) ?[]const u8 {
    const game_norm = normAlnumAlloc(allocator, game_name) catch "";
    var ctx = WalkCtx{};
    const DirItem = struct { path: []const u8, depth: u32 };
    var queue = std.ArrayList(DirItem).init(allocator);
    queue.append(.{ .path = dir_path, .depth = 0 }) catch return null;

    var visited: usize = 0;
    var qi: usize = 0;
    while (qi < queue.items.len and visited < max_entries) : (qi += 1) {
        const item = queue.items[qi];
        var dir = std.fs.cwd().openDir(item.path, .{ .iterate = true }) catch continue;
        defer dir.close();
        var it = dir.iterate();
        while (it.next() catch null) |entry| {
            if (visited >= max_entries) break;
            visited += 1;
            if (entry.kind == .sym_link) continue;

            const full = std.fs.path.join(allocator, &.{ item.path, entry.name }) catch break;
            if (entry.kind == .directory) {
                if (item.depth < 3 and !skipDirName(entry.name)) {
                    queue.append(.{ .path = full, .depth = item.depth + 1 }) catch {};
                }
                continue;
            }
            if (entry.kind != .file and entry.kind != .unknown) continue;
            if (!endsWithIgnoreCase(entry.name, ".exe")) continue;

            var size: u64 = 0;
            if (std.fs.cwd().statFile(full)) |st| {
                size = st.size;
            } else |_| {}
            considerExe(allocator, entry.name, size, item.depth, game_norm, &ctx);
        }
    }
    return ctx.best_name;
}

/// Find a plausible game executable under `dir_path` (bounded depth <= 3).
/// Returned basename is allocated with `allocator`.
fn findBestExe(allocator: std.mem.Allocator, dir_path: []const u8, game_name: []const u8) ?[]const u8 {
    return findBestExeLimited(allocator, dir_path, game_name, max_walk_entries);
}

// ---------------------------------------------------------------------------
// Steam discovery
// ---------------------------------------------------------------------------

fn scanSteamLibrary(
    temp: std.mem.Allocator,
    allocator: std.mem.Allocator,
    list: *GameList,
    lib: []const u8,
    result: *ScanResult,
) Error!void {
    const apps_path = std.fs.path.join(temp, &.{ lib, "steamapps" }) catch return error.OutOfMemory;
    var dir = std.fs.cwd().openDir(apps_path, .{ .iterate = true }) catch return;
    defer dir.close();

    var it = dir.iterate();
    while (it.next() catch null) |entry| {
        if (entry.kind == .directory) continue;
        if (!endsWithIgnoreCase(entry.name, ".acf")) continue;
        if (!std.ascii.startsWithIgnoreCase(entry.name, "appmanifest_")) continue;

        const manifest_path = std.fs.path.join(temp, &.{ apps_path, entry.name }) catch continue;
        const data = readFileAlloc(temp, manifest_path, max_vdf_bytes) orelse continue;
        const tokens = quotedTokens(temp, data) catch continue;

        const installdir_raw = kvGet(tokens, "installdir") orelse continue;
        const installdir = std.mem.trim(u8, installdir_raw, " \t\r\n");
        if (installdir.len == 0 or std.mem.eql(u8, installdir, ".") or std.mem.eql(u8, installdir, "..")) continue;
        if (std.mem.indexOfAny(u8, installdir, "/\\") != null) continue;
        if (std.mem.indexOfScalar(u8, installdir, ':') != null) continue;
        var has_control = false;
        for (installdir) |c| {
            if (c < 0x20 or c == 0x7f) {
                has_control = true;
                break;
            }
        }
        if (has_control) continue;

        const name_raw = kvGet(tokens, "name") orelse "";
        const name = std.mem.trim(u8, name_raw, " \t\r\n");

        const game_dir = std.fs.path.join(temp, &.{ lib, "steamapps", "common", installdir }) catch continue;
        const exe_name = findBestExe(temp, game_dir, name) orelse continue;

        var id_base: ?[]const u8 = null;
        if (kvGet(tokens, "appid")) |appid_raw| {
            const appid = std.mem.trim(u8, appid_raw, " \t\r\n");
            if (appid.len > 0) {
                if (explicitIdPartAlloc(temp, appid) catch null) |part| {
                    id_base = std.fmt.allocPrint(temp, "steam-{s}", .{part}) catch null;
                }
            }
        }

        try scanRecord(allocator, list, name, exe_name, "steam", id_base, result);
    }
}

/// Add a discovered game, or update the exe of an existing scanned entry with the same id
/// (so re-scanning after heuristic improvements fixes earlier launcher/wrapper picks in place).
fn scanRecord(
    allocator: std.mem.Allocator,
    list: *GameList,
    label: []const u8,
    exe_name: []const u8,
    source: []const u8,
    id_base: ?[]const u8,
    result: *ScanResult,
) Error!void {
    if (id_base) |ib| {
        if (findGame(list, ib)) |g| {
            if (std.mem.eql(u8, g.source, source)) {
                const new_exe = try normalizeExe(allocator, exe_name);
                if (std.ascii.eqlIgnoreCase(g.exe, new_exe)) {
                    allocator.free(new_exe);
                } else if (findByExe(list, new_exe) == null) {
                    allocator.free(g.exe);
                    g.exe = new_exe;
                    result.updated += 1;
                } else {
                    allocator.free(new_exe);
                }
                result.scanned += 1;
                return;
            }
        }
    }
    result.scanned += 1;
    if (try addGameInternal(allocator, list, label, exe_name, source, id_base)) {
        result.added += 1;
    }
}

/// Scan Steam libraries using an explicit list of Steam root directories.
pub fn scanSteamRoots(
    allocator: std.mem.Allocator,
    list: *GameList,
    roots: []const []const u8,
) Error!ScanResult {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    var result = ScanResult{};
    var libs = std.ArrayList([]const u8).init(temp);

    for (roots) |raw_root| {
        const root = trimRoot(raw_root);
        if (root.len == 0) continue;
        appendUniquePath(temp, &libs, root) catch return error.OutOfMemory;

        const vdf_path = std.fs.path.join(temp, &.{ root, "steamapps", "libraryfolders.vdf" }) catch continue;
        if (readFileAlloc(temp, vdf_path, max_vdf_bytes)) |data| {
            if (quotedTokens(temp, data)) |tokens| {
                if (kvGetAll(temp, tokens, "path")) |paths| {
                    for (paths) |p| {
                        appendUniquePath(temp, &libs, p) catch return error.OutOfMemory;
                    }
                } else |_| {}
            } else |_| {}
        }
    }

    for (libs.items) |lib| {
        try scanSteamLibrary(temp, allocator, list, lib, &result);
    }
    return result;
}

fn collectSteamRoots(temp: std.mem.Allocator) Error![]const []const u8 {
    var roots = std.ArrayList([]const u8).init(temp);
    if (win.getEnvUtf8(temp, "POLS_STEAM_DIR")) |ov| {
        const t = trimRoot(ov);
        if (t.len > 0) roots.append(t) catch return error.OutOfMemory;
        return roots.toOwnedSlice() catch error.OutOfMemory;
    }

    const bases = [_]?[]u8{
        win.getEnvUtf8(temp, "ProgramFiles(x86)"),
        win.getEnvUtf8(temp, "ProgramFiles"),
        win.getEnvUtf8(temp, "LOCALAPPDATA"),
    };
    for (bases) |maybe_base| {
        const base = maybe_base orelse continue;
        const b = trimRoot(base);
        if (b.len == 0) continue;
        const candidate = std.fs.path.join(temp, &.{ b, "Steam" }) catch continue;
        var dir = std.fs.cwd().openDir(candidate, .{}) catch continue;
        dir.close();
        appendUniquePath(temp, &roots, candidate) catch return error.OutOfMemory;
    }
    return roots.toOwnedSlice() catch error.OutOfMemory;
}

// ---------------------------------------------------------------------------
// Epic discovery
// ---------------------------------------------------------------------------

fn scanEpicManifestDir(
    temp: std.mem.Allocator,
    allocator: std.mem.Allocator,
    list: *GameList,
    dir_path: []const u8,
    result: *ScanResult,
) Error!void {
    var dir = std.fs.cwd().openDir(dir_path, .{ .iterate = true }) catch return;
    defer dir.close();

    var it = dir.iterate();
    while (it.next() catch null) |entry| {
        if (entry.kind == .directory) continue;
        if (!endsWithIgnoreCase(entry.name, ".item")) continue;

        const path = std.fs.path.join(temp, &.{ dir_path, entry.name }) catch continue;
        const data = readFileAlloc(temp, path, max_manifest_bytes) orelse continue;
        const parsed = std.json.parseFromSlice(std.json.Value, temp, data, .{}) catch continue;
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => continue,
        };

        const display_name_raw = jsonStr(obj, "DisplayName") orelse "";
        const display_name = std.mem.trim(u8, display_name_raw, " \t\r\n");
        const launch_raw = jsonStr(obj, "LaunchExecutable") orelse "";
        const install_raw = jsonStr(obj, "InstallLocation") orelse "";
        const catalog_raw = jsonStr(obj, "CatalogItemId") orelse "";
        const appname_raw = jsonStr(obj, "AppName") orelse "";

        var exe_name: ?[]const u8 = null;
        if (std.mem.trim(u8, launch_raw, " \t\r\n").len > 0) {
            exe_name = normalizeExe(temp, launch_raw) catch null;
        }
        if (exe_name == null) {
            const install = trimRoot(install_raw);
            if (install.len > 0) {
                exe_name = findBestExe(temp, install, display_name);
            }
        }
        const exe = exe_name orelse continue;

        var id_base: ?[]const u8 = null;
        {
            const cat = std.mem.trim(u8, catalog_raw, " \t\r\n");
            if (cat.len > 0) {
                if (explicitIdPartAlloc(temp, cat) catch null) |part| {
                    id_base = std.fmt.allocPrint(temp, "epic-{s}", .{part}) catch null;
                }
            }
        }
        if (id_base == null) {
            const an = std.mem.trim(u8, appname_raw, " \t\r\n");
            if (an.len > 0) {
                if (explicitIdPartAlloc(temp, an) catch null) |part| {
                    id_base = std.fmt.allocPrint(temp, "epic-{s}", .{part}) catch null;
                }
            }
        }

        try scanRecord(allocator, list, display_name, exe, "epic", id_base, result);
    }
}

/// Scan Epic manifests using an explicit list of manifest directories.
pub fn scanEpicManifestDirs(
    allocator: std.mem.Allocator,
    list: *GameList,
    dirs: []const []const u8,
) Error!ScanResult {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    var result = ScanResult{};
    for (dirs) |raw_dir| {
        const d = trimRoot(raw_dir);
        if (d.len == 0) continue;
        try scanEpicManifestDir(temp, allocator, list, d, &result);
    }
    return result;
}

fn collectEpicManifestDirs(temp: std.mem.Allocator) Error![]const []const u8 {
    var dirs = std.ArrayList([]const u8).init(temp);
    if (win.getEnvUtf8(temp, "POLS_EPIC_MANIFESTS_DIR")) |ov| {
        const t = trimRoot(ov);
        if (t.len > 0) dirs.append(t) catch return error.OutOfMemory;
        return dirs.toOwnedSlice() catch error.OutOfMemory;
    }

    const base_owned: ?[]const u8 = win.getEnvUtf8(temp, "PROGRAMDATA");
    const base = blk: {
        if (base_owned) |b| {
            const t = trimRoot(b);
            if (t.len > 0) break :blk t;
        }
        break :blk "C:\\ProgramData";
    };
    const path = std.fs.path.join(temp, &.{ base, "Epic", "EpicGamesLauncher", "Data", "Manifests" }) catch return error.OutOfMemory;
    dirs.append(path) catch return error.OutOfMemory;
    return dirs.toOwnedSlice() catch error.OutOfMemory;
}

// ---------------------------------------------------------------------------
// Public scan entry point
// ---------------------------------------------------------------------------

pub fn scanInstalled(allocator: std.mem.Allocator, list: *GameList) Error!ScanResult {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const temp = arena_state.allocator();

    var total = ScanResult{};

    const steam_roots = collectSteamRoots(temp) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Io,
    };
    const sr = try scanSteamRoots(allocator, list, steam_roots);
    total.scanned += sr.scanned;
    total.added += sr.added;
    total.updated += sr.updated;

    const epic_dirs = collectEpicManifestDirs(temp) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Io,
    };
    const er = try scanEpicManifestDirs(allocator, list, epic_dirs);
    total.scanned += er.scanned;
    total.added += er.added;
    total.updated += er.updated;

    return total;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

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
        const path = try std.fmt.allocPrint(a, "{s}\\pols-games-test-{s}-{d}", .{ base, tag, @as(u64, @truncate(@as(u128, @bitCast(stamp)))) });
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

fn writeFileRel(allocator: std.mem.Allocator, base: []const u8, rel: []const u8, content: []const u8) !void {
    const full = try std.fs.path.join(allocator, &.{ base, rel });
    if (std.fs.path.dirname(full)) |d| try std.fs.cwd().makePath(d);
    const f = try std.fs.cwd().createFile(full, .{ .truncate = true });
    defer f.close();
    try f.writeAll(content);
}

fn writeExeRel(allocator: std.mem.Allocator, base: []const u8, rel: []const u8, size: usize) !void {
    const data = try allocator.alloc(u8, size);
    @memset(data, 'M');
    try writeFileRel(allocator, base, rel, data);
}

fn readFileRel(allocator: std.mem.Allocator, base: []const u8, rel: []const u8) ![]u8 {
    const full = try std.fs.path.join(allocator, &.{ base, rel });
    const f = try std.fs.cwd().openFile(full, .{});
    defer f.close();
    return f.readToEndAlloc(allocator, 1024 * 1024);
}

fn vdfEscape(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    for (path) |c| {
        if (c == '\\' or c == '"') try out.append('\\');
        try out.append(c);
    }
    return out.toOwnedSlice();
}

test "normalizeExe accepts paths, normalizes basename and rejects invalid input" {
    const a = testing.allocator;

    const cases = [_]struct { raw: []const u8, want: []const u8 }{
        .{ .raw = "Game.exe", .want = "Game.exe" },
        .{ .raw = "  Game.exe  ", .want = "Game.exe" },
        .{ .raw = "C:\\Program Files\\My Game\\MyGame.EXE", .want = "MyGame.EXE" },
        .{ .raw = "D:/Games/Other/other.exe", .want = "other.exe" },
        .{ .raw = "deep/relative/dir/Game.exe", .want = "Game.exe" },
    };
    for (cases) |c| {
        const got = try normalizeExe(a, c.raw);
        defer a.free(got);
        try testing.expectEqualStrings(c.want, got);
    }

    const bad = [_][]const u8{
        "",
        "   ",
        "game.txt",
        ".exe",
        "C:\\Games\\",
        "..\\evil.exe",
        "C:\\Games\\..\\evil.exe",
        "a/../b.exe",
        "ga:me.exe",
        "game?.exe",
        "game*.exe",
        "game\".exe",
        "game<>.exe",
        "game|.exe",
        "bad\x01name.exe",
        "../../x.exe",
        " .exe",
    };
    for (bad) |raw| {
        try testing.expectError(error.InvalidInput, normalizeExe(a, raw));
    }

    // > 120 bytes rejected, exactly 120 accepted.
    var buf: [130]u8 = undefined;
    @memset(&buf, 'a');
    @memcpy(buf[120..124], ".exe"); // 124 bytes total
    try testing.expectError(error.InvalidInput, normalizeExe(a, buf[0..124]));
    @memcpy(buf[116..120], ".exe"); // 120 bytes total
    const ok = try normalizeExe(a, buf[0..120]);
    defer a.free(ok);
    try testing.expectEqual(@as(usize, 120), ok.len);
}

test "addGame validation, labels, ids and duplicates" {
    var list = GameList.init(testing.allocator);
    defer list.deinit();

    // Full path normalized, label trimmed/control-stripped, id slug of exe stem.
    try testing.expect(try addGame(testing.allocator, &list, "  My\x01 Game  ", "C:\\Games\\Hello.EXE", "manual"));
    try testing.expectEqual(@as(usize, 1), list.games.items.len);
    {
        const g = list.games.items[0];
        try testing.expectEqualStrings("hello", g.id);
        try testing.expectEqualStrings("My Game", g.label);
        try testing.expectEqualStrings("Hello.EXE", g.exe);
        try testing.expectEqualStrings("manual", g.source);
        try testing.expect(g.enabled);
    }

    // Blank label defaults to exe stem; different stem is added.
    try testing.expect(try addGame(testing.allocator, &list, "   ", "C:\\Other\\Second Game.exe", "manual"));
    try testing.expectEqualStrings("Second Game", list.games.items[1].label);
    try testing.expectEqualStrings("second-game", list.games.items[1].id);

    // Duplicate exe (case-insensitive, different path/label) is a no-op.
    try testing.expect(!try addGame(testing.allocator, &list, "Renamed", "d:/elsewhere/HELLO.exe", "manual"));
    try testing.expectEqual(@as(usize, 2), list.games.items.len);
    try testing.expectEqualStrings("My Game", list.games.items[0].label);

    // Label length limit ~80 bytes.
    var long_label: [200]u8 = undefined;
    @memset(&long_label, 'L');
    try testing.expect(try addGame(testing.allocator, &list, &long_label, "LongOne.exe", "manual"));
    try testing.expectEqual(@as(usize, max_label_len), list.games.items[2].label.len);

    // Deterministic slug collision gets a numeric suffix.
    try testing.expect(try addGame(testing.allocator, &list, "Dash", "second-game.exe", "manual"));
    try testing.expect(!try addGame(testing.allocator, &list, "Dash", "SECOND-GAME.EXE", "manual"));
    try testing.expectEqualStrings("second-game-2", list.games.items[3].id);

    // Invalid exe and invalid source.
    try testing.expectError(error.InvalidInput, addGame(testing.allocator, &list, "Bad", "bad.txt", "manual"));
    try testing.expectError(error.InvalidInput, addGame(testing.allocator, &list, "Bad", "..\\bad.exe", "manual"));
    try testing.expectError(error.InvalidInput, addGame(testing.allocator, &list, "Bad", "Bad.exe", "origin"));
    try testing.expectEqual(@as(usize, 4), list.games.items.len);
}

test "find, setEnabled and remove" {
    var list = GameList.init(testing.allocator);
    defer list.deinit();
    try testing.expect(try addGame(testing.allocator, &list, "", "Alpha.exe", "manual"));
    try testing.expect(try addGame(testing.allocator, &list, "", "Beta.exe", "manual"));

    try testing.expect(findGame(&list, "alpha") != null);
    try testing.expect(findGame(&list, "nope") == null);
    try testing.expect(setEnabled(&list, "alpha", false));
    try testing.expect(!findGame(&list, "alpha").?.enabled);
    try testing.expect(!setEnabled(&list, "nope", false));

    try testing.expect(removeGame(&list, "alpha"));
    try testing.expect(!removeGame(&list, "alpha"));
    try testing.expectEqual(@as(usize, 1), list.games.items.len);
    try testing.expectEqualStrings("Beta.exe", list.games.items[0].exe);
}

test "config save/load roundtrip and missing config" {
    var td = try TestDir.init(testing.allocator, "roundtrip");
    defer td.deinit();
    const ta = td.alloc();
    const data_dir = try std.fs.path.join(ta, &.{ td.path, "data" });

    // Missing file -> empty list.
    {
        var empty = try load(testing.allocator, data_dir);
        defer empty.deinit();
        try testing.expectEqual(@as(usize, 0), empty.games.items.len);
    }

    // Build, save, verify JSON shape and absence of tmp file.
    var list = GameList.init(testing.allocator);
    defer list.deinit();
    try testing.expect(try addGame(testing.allocator, &list, "Starfield", "C:\\Games\\Starfield.exe", "manual"));
    try testing.expect(try addGame(testing.allocator, &list, "", "Second.exe", "manual"));
    try testing.expect(setEnabled(&list, "second", false));

    try save(testing.allocator, data_dir, list.games.items);

    const raw = try readFileRel(ta, data_dir, "games.json");
    try testing.expect(std.mem.indexOf(u8, raw, "\"version\":1") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "\"id\":\"starfield\"") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "\"enabled\":false") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "\"source\":\"manual\"") != null);
    try testing.expectError(error.FileNotFound, std.fs.cwd().openFile(try std.fs.path.join(ta, &.{ data_dir, "games.json.tmp" }), .{}));

    // Reload.
    var loaded = try load(testing.allocator, data_dir);
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 2), loaded.games.items.len);
    try testing.expectEqualStrings("starfield", loaded.games.items[0].id);
    try testing.expectEqualStrings("Starfield", loaded.games.items[0].label);
    try testing.expectEqualStrings("Starfield.exe", loaded.games.items[0].exe);
    try testing.expectEqualStrings("manual", loaded.games.items[0].source);
    try testing.expect(loaded.games.items[0].enabled);
    try testing.expectEqualStrings("second", loaded.games.items[1].id);
    try testing.expectEqualStrings("Second", loaded.games.items[1].label);
    try testing.expect(!loaded.games.items[1].enabled);

    // Saving over an existing file replaces it atomically.
    try testing.expect(removeGame(&list, "second"));
    try save(testing.allocator, data_dir, list.games.items);
    var reloaded = try load(testing.allocator, data_dir);
    defer reloaded.deinit();
    try testing.expectEqual(@as(usize, 1), reloaded.games.items.len);
    try testing.expectEqualStrings("starfield", reloaded.games.items[0].id);
}

test "malformed config loads as empty list" {
    var td = try TestDir.init(testing.allocator, "malformed");
    defer td.deinit();
    const ta = td.alloc();
    const data_dir = try std.fs.path.join(ta, &.{ td.path, "data" });
    try std.fs.cwd().makePath(data_dir);

    const cases = [_][]const u8{
        "{not json",
        "",
        "[]",
        "{\"version\":1}",
        "{\"version\":1,\"games\":\"nope\"}",
        "{\"version\":\"1\",\"games\":[]}",
        "{\"version\":1,\"games\":[{\"id\":\"x\",\"label\":\"X\",\"exe\":\"x.txt\",\"source\":\"manual\"}]}",
        "{\"version\":1,\"games\":[{\"id\":\"x\",\"label\":\"X\",\"exe\":\"x.exe\",\"source\":\"bogus\"}]}",
        "{\"version\":1,\"games\":[{\"id\":\"bad id\",\"label\":\"X\",\"exe\":\"x.exe\",\"source\":\"manual\"}]}",
        "{\"version\":1,\"games\":[{\"id\":\"x\",\"label\":\"X\",\"exe\":\"x.exe\",\"source\":\"manual\",\"enabled\":\"yes\"}]}",
    };
    for (cases) |content| {
        try writeFileRel(ta, data_dir, "games.json", content);
        var loaded = try load(testing.allocator, data_dir);
        defer loaded.deinit();
        try testing.expectEqual(@as(usize, 0), loaded.games.items.len);
    }

    // A valid config saved after malformed content replaces it.
    var list = GameList.init(testing.allocator);
    defer list.deinit();
    try testing.expect(try addGame(testing.allocator, &list, "", "Recovered.exe", "manual"));
    try save(testing.allocator, data_dir, list.games.items);
    var ok = try load(testing.allocator, data_dir);
    defer ok.deinit();
    try testing.expectEqual(@as(usize, 1), ok.games.items.len);
    try testing.expectEqualStrings("Recovered.exe", ok.games.items[0].exe);
}

test "Steam scan from fake root and libraries" {
    var td = try TestDir.init(testing.allocator, "steam");
    defer td.deinit();
    const ta = td.alloc();
    const steam_root = try std.fs.path.join(ta, &.{ td.path, "Steam" });
    const extra_lib = try std.fs.path.join(ta, &.{ td.path, "SteamLibrary" });

    // Root library: one game, with a larger crash handler and uninstaller that must be skipped.
    try writeExeRel(ta, steam_root, "steamapps\\common\\OtherGame\\OtherGame.exe", 1000);
    try writeExeRel(ta, steam_root, "steamapps\\common\\OtherGame\\UnityCrashHandler64.exe", 9000);
    try writeExeRel(ta, steam_root, "steamapps\\common\\OtherGame\\Uninstall.exe", 8000);
    try writeFileRel(ta, steam_root,
        \\steamapps\appmanifest_999.acf
    ,
        \\"AppState"
        \\{
        \\  "appid" "999"
        \\  "name" "Other Game"
        \\  "installdir" "OtherGame"
        \\}
        \\
    );

    // Extra library referenced by libraryfolders.vdf (escaped backslashes).
    const escaped_lib = try vdfEscape(ta, extra_lib);
    const vdf = try std.fmt.allocPrint(ta,
        \\"libraryfolders"
        \\{{
        \\  "0"
        \\  {{
        \\    "path" "{s}"
        \\  }}
        \\  "1"
        \\  {{
        \\    "path" "{s}"
        \\  }}
        \\}}
        \\
    , .{ try vdfEscape(ta, steam_root), escaped_lib });
    try writeFileRel(ta, steam_root, "steamapps\\libraryfolders.vdf", vdf);

    try writeExeRel(ta, extra_lib, "steamapps\\common\\SpaceGame\\SpaceGame.exe", 1500);
    try writeExeRel(ta, extra_lib, "steamapps\\common\\SpaceGame\\Helper\\SomethingHelper.exe", 7000);
    try writeExeRel(ta, extra_lib, "steamapps\\common\\SpaceGame\\Launcher.exe", 9000);
    try writeFileRel(ta, extra_lib,
        \\steamapps\appmanifest_12345.acf
    ,
        \\"AppState"
        \\{
        \\  "appid" "12345"
        \\  "name" "Space Game"
        \\  "installdir" "SpaceGame"
        \\}
        \\
    );
    // Invalid manifest is skipped.
    try writeFileRel(ta, extra_lib, "steamapps\\appmanifest_bad.acf", "\"AppState\" { \"name\" \"Broken\" }\n");

    var list = GameList.init(testing.allocator);
    defer list.deinit();

    const roots = [_][]const u8{steam_root};
    const res = try scanSteamRoots(testing.allocator, &list, &roots);
    try testing.expectEqual(@as(usize, 2), res.scanned);
    try testing.expectEqual(@as(usize, 2), res.added);
    try testing.expectEqual(@as(usize, 2), list.games.items.len);

    const space = findGame(&list, "steam-12345") orelse return error.TestExpectedFound;
    try testing.expectEqualStrings("Space Game", space.label);
    try testing.expectEqualStrings("SpaceGame.exe", space.exe);
    try testing.expectEqualStrings("steam", space.source);
    try testing.expect(space.enabled);

    const other = findGame(&list, "steam-999") orelse return error.TestExpectedFound;
    try testing.expectEqualStrings("Other Game", other.label);
    try testing.expectEqualStrings("OtherGame.exe", other.exe);

    // Repeat scan adds nothing and does not duplicate entries.
    const res2 = try scanSteamRoots(testing.allocator, &list, &roots);
    try testing.expectEqual(@as(usize, 2), res2.scanned);
    try testing.expectEqual(@as(usize, 0), res2.added);
    try testing.expectEqual(@as(usize, 2), list.games.items.len);

    // Dedupe against manually tracked exe.
    var list2 = GameList.init(testing.allocator);
    defer list2.deinit();
    try testing.expect(try addGame(testing.allocator, &list2, "Manual Space", "C:\\Elsewhere\\spacegame.exe", "manual"));
    const res3 = try scanSteamRoots(testing.allocator, &list2, &roots);
    try testing.expectEqual(@as(usize, 2), res3.scanned);
    try testing.expectEqual(@as(usize, 1), res3.added);
    try testing.expectEqual(@as(usize, 2), list2.games.items.len);
    try testing.expectEqualStrings("Manual Space", findGame(&list2, "spacegame").?.label);

    // Re-scan fixes an existing scanned entry whose exe came from an older heuristic.
    var list3 = GameList.init(testing.allocator);
    defer list3.deinit();
    try testing.expect(try addGame(testing.allocator, &list3, "Space Game", "OldLauncher.exe", "manual"));
    testing.allocator.free(list3.games.items[0].id);
    list3.games.items[0].id = try testing.allocator.dupe(u8, "steam-12345");
    testing.allocator.free(list3.games.items[0].source);
    list3.games.items[0].source = try testing.allocator.dupe(u8, "steam");
    const res4 = try scanSteamRoots(testing.allocator, &list3, &roots);
    try testing.expectEqual(@as(usize, 2), res4.scanned);
    try testing.expectEqual(@as(usize, 1), res4.added);
    try testing.expectEqual(@as(usize, 1), res4.updated);
    try testing.expectEqual(@as(usize, 2), list3.games.items.len);
    try testing.expectEqualStrings("SpaceGame.exe", findGame(&list3, "steam-12345").?.exe);
}

test "exe selection prefers large game binary and scans root files before asset dirs" {
    var td = try TestDir.init(testing.allocator, "exe-choice");
    defer td.deinit();
    const ta = td.alloc();

    // Assetto Corsa-style: label-matching launcher is smaller than the real acs.exe.
    const assetto = try std.fs.path.join(ta, &.{ td.path, "assettocorsa" });
    try writeExeRel(ta, assetto, "AssettoCorsa.exe", 1000);
    try writeExeRel(ta, assetto, "acs.exe", 8000);
    try writeExeRel(ta, assetto, "Launcher.exe", 12000);
    try testing.expectEqualStrings("acs.exe", findBestExe(ta, assetto, "Assetto Corsa").?);

    // Stalker 2-style: tiny root stub plus huge Unreal shipping exe three levels down.
    const stalker = try std.fs.path.join(ta, &.{ td.path, "Stalker" });
    try writeExeRel(ta, stalker, "Stalker2.exe", 1000);
    try writeExeRel(ta, stalker, "Stalker2\\Binaries\\Win64\\Stalker2-Win64-Shipping.exe", 9000);
    try writeExeRel(ta, stalker, "Engine\\Binaries\\Win64\\CrashReportClient.exe", 29000);
    try testing.expectEqualStrings("Stalker2-Win64-Shipping.exe", findBestExe(ta, stalker, "S.T.A.L.K.E.R. 2 Heart of Chornobyl").?);

    // Path of Exile 2-style: large main executable plus tiny placeholder/wrapper.
    const poe = try std.fs.path.join(ta, &.{ td.path, "Path of Exile 2" });
    try writeExeRel(ta, poe, "PathOfExile_x64Steam.exe", 500);
    try writeExeRel(ta, poe, "PathOfExileSteam.exe", 9000);
    try testing.expectEqualStrings("PathOfExileSteam.exe", findBestExe(ta, poe, "Path of Exile 2").?);

    // Root files must be seen even when an earlier sibling directory has more entries than budget.
    const root = try std.fs.path.join(ta, &.{ td.path, "HugeAssetsRoot" });
    for (0..24) |i| {
        const rel = try std.fmt.allocPrint(ta, "Bundles2\\asset_{d}.bin", .{i});
        try writeFileRel(ta, root, rel, "x");
    }
    try writeExeRel(ta, root, "ActualGame.exe", 2000);
    try testing.expectEqualStrings("ActualGame.exe", findBestExeLimited(ta, root, "Huge Assets Root", 8).?);
}

test "Epic scan from fake manifests with heuristic fallback" {
    var td = try TestDir.init(testing.allocator, "epic");
    defer td.deinit();
    const ta = td.alloc();
    const manifests_dir = try std.fs.path.join(ta, &.{ td.path, "Manifests" });
    const install2 = try std.fs.path.join(ta, &.{ td.path, "Installs", "Fallback" });
    try std.fs.cwd().makePath(manifests_dir);

    // Manifest 1: valid LaunchExecutable, label + catalog id.
    try writeFileRel(ta, manifests_dir, "first.item",
        \\{
        \\  "DisplayName": "Epic Game",
        \\  "LaunchExecutable": "Binaries\\EpicGame.exe",
        \\  "InstallLocation": "C:\\DoesNotNeedToExist\\EpicGame",
        \\  "CatalogItemId": "cat-123",
        \\  "AppName": "epic_app"
        \\}
    );

    // Manifest 2: invalid/empty LaunchExecutable -> heuristic search under InstallLocation.
    const install2_json = try vdfEscape(ta, install2);
    const m2 = try std.fmt.allocPrint(ta,
        \\{{
        \\  "DisplayName": "Fallback Game",
        \\  "LaunchExecutable": "not-an-exe.txt",
        \\  "InstallLocation": "{s}",
        \\  "AppName": "fallback_app"
        \\}}
    , .{install2_json});
    try writeFileRel(ta, manifests_dir, "second.item", m2);

    try writeExeRel(ta, install2, "Deep\\Sub\\RealGame.exe", 800);
    try writeExeRel(ta, install2, "Deep\\Sub\\UnityCrashHandler64.exe", 8000);
    try writeExeRel(ta, install2, "Deep\\Sub\\Launcher.exe", 12000);

    // Broken / unreadable entries are skipped.
    try writeFileRel(ta, manifests_dir, "broken.item", "{ nope");
    try writeFileRel(ta, manifests_dir, "empty.item", "{}");
    try writeFileRel(ta, manifests_dir, "ignored.txt", "{}");

    var list = GameList.init(testing.allocator);
    defer list.deinit();

    const dirs = [_][]const u8{manifests_dir};
    const res = try scanEpicManifestDirs(testing.allocator, &list, &dirs);
    try testing.expectEqual(@as(usize, 2), res.scanned);
    try testing.expectEqual(@as(usize, 2), res.added);
    try testing.expectEqual(@as(usize, 2), list.games.items.len);

    const epic1 = findGame(&list, "epic-cat-123") orelse return error.TestExpectedFound;
    try testing.expectEqualStrings("Epic Game", epic1.label);
    try testing.expectEqualStrings("EpicGame.exe", epic1.exe);
    try testing.expectEqualStrings("epic", epic1.source);

    const epic2 = findGame(&list, "epic-fallback_app") orelse return error.TestExpectedFound;
    try testing.expectEqualStrings("Fallback Game", epic2.label);
    try testing.expectEqualStrings("RealGame.exe", epic2.exe);
    try testing.expectEqualStrings("epic", epic2.source);

    // Repeat scan: no duplicates.
    const res2 = try scanEpicManifestDirs(testing.allocator, &list, &dirs);
    try testing.expectEqual(@as(usize, 2), res2.scanned);
    try testing.expectEqual(@as(usize, 0), res2.added);
    try testing.expectEqual(@as(usize, 2), list.games.items.len);

    // Dedupe against a manual entry with the same exe (case-insensitive).
    var list2 = GameList.init(testing.allocator);
    defer list2.deinit();
    try testing.expect(try addGame(testing.allocator, &list2, "My Epic", "epicgame.EXE", "manual"));
    const res3 = try scanEpicManifestDirs(testing.allocator, &list2, &dirs);
    try testing.expectEqual(@as(usize, 2), res3.scanned);
    try testing.expectEqual(@as(usize, 1), res3.added);
    try testing.expectEqual(@as(usize, 2), list2.games.items.len);
}

fn setTestEnv(allocator: std.mem.Allocator, comptime name: []const u8, value: ?[]const u8) void {
    const wname = std.unicode.utf8ToUtf16LeStringLiteral(name);
    if (value) |v| {
        const wv = std.unicode.utf8ToUtf16LeAllocZ(allocator, v) catch return;
        defer allocator.free(wv);
        _ = std.os.windows.kernel32.SetEnvironmentVariableW(wname.ptr, wv.ptr);
    } else {
        _ = std.os.windows.kernel32.SetEnvironmentVariableW(wname.ptr, null);
    }
}

test "scanInstalled honors POLS_STEAM_DIR and POLS_EPIC_MANIFESTS_DIR overrides" {
    var td = try TestDir.init(testing.allocator, "env");
    defer td.deinit();
    const ta = td.alloc();

    const steam_root = try std.fs.path.join(ta, &.{ td.path, "Steam" });
    const manifests_dir = try std.fs.path.join(ta, &.{ td.path, "Manifests" });
    try writeExeRel(ta, steam_root, "steamapps\\common\\EnvGame\\EnvGame.exe", 1000);
    try writeFileRel(ta, steam_root, "steamapps\\appmanifest_77.acf",
        \\"AppState"
        \\{
        \\  "appid" "77"
        \\  "name" "Env Game"
        \\  "installdir" "EnvGame"
        \\}
        \\
    );
    try writeFileRel(ta, manifests_dir, "env.item",
        \\{
        \\  "DisplayName": "Env Epic",
        \\  "LaunchExecutable": "EnvEpic.exe",
        \\  "CatalogItemId": "env-epic"
        \\}
    );

    const old_steam = win.getEnvUtf8(testing.allocator, "POLS_STEAM_DIR");
    defer if (old_steam) |v| testing.allocator.free(v);
    const old_epic = win.getEnvUtf8(testing.allocator, "POLS_EPIC_MANIFESTS_DIR");
    defer if (old_epic) |v| testing.allocator.free(v);
    defer setTestEnv(ta, "POLS_STEAM_DIR", old_steam);
    defer setTestEnv(ta, "POLS_EPIC_MANIFESTS_DIR", old_epic);

    setTestEnv(ta, "POLS_STEAM_DIR", steam_root);
    setTestEnv(ta, "POLS_EPIC_MANIFESTS_DIR", manifests_dir);

    var list = GameList.init(testing.allocator);
    defer list.deinit();

    const res = try scanInstalled(testing.allocator, &list);
    try testing.expectEqual(@as(usize, 2), res.scanned);
    try testing.expectEqual(@as(usize, 2), res.added);
    try testing.expect(findGame(&list, "steam-77") != null);
    try testing.expect(findGame(&list, "epic-env-epic") != null);

    const res2 = try scanInstalled(testing.allocator, &list);
    try testing.expectEqual(@as(usize, 2), res2.scanned);
    try testing.expectEqual(@as(usize, 0), res2.added);
}

test "missing discovery roots are tolerated" {
    var tx = try TestDir.init(testing.allocator, "missing");
    defer tx.deinit();
    const ta = tx.alloc();
    const nope = try std.fs.path.join(ta, &.{ tx.path, "does-not-exist" });

    var list = GameList.init(testing.allocator);
    defer list.deinit();
    const roots = [_][]const u8{nope};
    const sr = try scanSteamRoots(testing.allocator, &list, &roots);
    try testing.expectEqual(@as(usize, 0), sr.scanned);
    try testing.expectEqual(@as(usize, 0), sr.added);
    const er = try scanEpicManifestDirs(testing.allocator, &list, &roots);
    try testing.expectEqual(@as(usize, 0), er.scanned);
    try testing.expectEqual(@as(usize, 0), er.added);
}
