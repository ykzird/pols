// AMD Adrenalin log importer (port of hub/amd.go).
const std = @import("std");
const format = @import("format.zig");
const win = @import("win.zig");

pub const ImportResult = struct {
    header: format.Header,
    samples: []format.SampleRow,
};

const ticks_per_ms: i64 = 10_000; // 100ns ticks per millisecond
const max_file_bytes: usize = 512 * 1024 * 1024;
const frametime_max_diff: i64 = 6 * 1000 * ticks_per_ms; // 6s
const fps_match_max_diff: i64 = 1500 * ticks_per_ms; // 1.5s

// ---------------------------------------------------------------------------
// Small string helpers (Go-like semantics)
// ---------------------------------------------------------------------------

fn trimSpace(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, &std.ascii.whitespace);
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn hasNonZeroDigit(s: []const u8) bool {
    for (s) |c| {
        if (c >= '1' and c <= '9') return true;
    }
    return false;
}

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    if (s.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

fn endsWithIgnoreCase(s: []const u8, suffix: []const u8) bool {
    if (s.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(s[s.len - suffix.len ..], suffix);
}

fn trimSuffix(s: []const u8, suffix: []const u8) []const u8 {
    if (std.mem.endsWith(u8, s, suffix)) return s[0 .. s.len - suffix.len];
    return s;
}

fn toUpperAlloc(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = std.ascii.toUpper(c);
    return out;
}

/// Go filepath.Ext: suffix from the final dot of the final path element.
fn goExt(name: []const u8) []const u8 {
    var i: usize = name.len;
    while (i > 0) {
        i -= 1;
        const c = name[i];
        if (c == '/' or c == '\\') return "";
        if (c == '.') return name[i..];
    }
    return "";
}

fn stripExt(name: []const u8) []const u8 {
    return trimSuffix(name, goExt(name));
}

fn isSpecialFloatLiteral(s: []const u8) bool {
    var t = s;
    if (t.len > 0 and (t[0] == '+' or t[0] == '-')) t = t[1..];
    return std.ascii.eqlIgnoreCase(t, "inf") or
        std.ascii.eqlIgnoreCase(t, "infinity") or
        std.ascii.eqlIgnoreCase(t, "nan");
}

/// Parse like Go strconv.ParseFloat, returning null on any Go-level error
/// (including overflow/underflow range errors).
fn parseGoFloat(s: []const u8) ?f64 {
    const t = trimSpace(s);
    if (t.len == 0) return null;
    const v = std.fmt.parseFloat(f64, t) catch return null;
    if (!isSpecialFloatLiteral(t)) {
        if (std.math.isInf(v)) return null; // Go returns ErrRange for overflow
        if (v == 0 and hasNonZeroDigit(t)) return null; // Go returns ErrRange for underflow
    }
    return v;
}

fn parseCsvFloat(s: []const u8) f64 {
    const t = trimSpace(s);
    if (t.len == 0 or std.ascii.eqlIgnoreCase(t, "N/A")) return std.math.nan(f64);
    return parseGoFloat(t) orelse std.math.nan(f64);
}

fn digitsAt(s: []const u8, start: usize, n: usize) ?u32 {
    if (start + n > s.len) return null;
    var v: u32 = 0;
    for (s[start .. start + n]) |c| {
        if (!isDigit(c)) return null;
        v = v * 10 + (c - '0');
    }
    return v;
}

// ---------------------------------------------------------------------------
// Timestamps (local civil time -> UTC 100ns ticks since 1601)
// ---------------------------------------------------------------------------

fn daysInMonth(month: u32, year: u32) u32 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if ((year % 4 == 0 and year % 100 != 0) or year % 400 == 0) 29 else 28,
        else => 0,
    };
}

const ParsedTime = struct {
    ticks: i64,
    st: win.SYSTEMTIME, // local civil time
};

/// Parse "YYYY-MM-DD HH:MM:SS[.fff...]" as local time.
fn parseAmdTime(s_in: []const u8) ?ParsedTime {
    const s = trimSpace(s_in);
    if (s.len < 19) return null;
    if (s[4] != '-' or s[7] != '-' or s[10] != ' ' or s[13] != ':' or s[16] != ':') return null;

    const year = digitsAt(s, 0, 4) orelse return null;
    const month = digitsAt(s, 5, 2) orelse return null;
    const day = digitsAt(s, 8, 2) orelse return null;
    const hour = digitsAt(s, 11, 2) orelse return null;
    const minute = digitsAt(s, 14, 2) orelse return null;
    const sec = digitsAt(s, 17, 2) orelse return null;
    if (month < 1 or month > 12 or hour > 23 or minute > 59 or sec > 59) return null;
    if (day < 1 or day > daysInMonth(month, year)) return null;

    // Optional fractional seconds (any number of digits, 100ns precision).
    var frac7: u64 = 0;
    if (s.len > 19) {
        if (s[19] != '.' and s[19] != ',') return null;
        const digits = s[20..];
        if (digits.len == 0) return null;
        for (digits) |c| {
            if (!isDigit(c)) return null;
        }
        var k: usize = 0;
        while (k < digits.len and k < 7) : (k += 1) {
            frac7 = frac7 * 10 + (digits[k] - '0');
        }
        while (k < 7) : (k += 1) frac7 *= 10;
    }

    const st = win.SYSTEMTIME{
        .wYear = @intCast(year),
        .wMonth = @intCast(month),
        .wDayOfWeek = 0,
        .wDay = @intCast(day),
        .wHour = @intCast(hour),
        .wMinute = @intCast(minute),
        .wSecond = @intCast(sec),
        .wMilliseconds = @intCast(frac7 / 10_000),
    };
    const base = win.localToUtcTicks(&st) orelse return null;
    return .{ .ticks = @intCast(base + frac7 % 10_000), .st = st };
}

/// Parse a compact local timestamp "YYYYMMDD-HHMMSS" (log file names).
fn parseCompactLocal(s: []const u8) ?i64 {
    if (s.len != 15 or s[8] != '-') return null;
    const year = digitsAt(s, 0, 4) orelse return null;
    const month = digitsAt(s, 4, 2) orelse return null;
    const day = digitsAt(s, 6, 2) orelse return null;
    const hour = digitsAt(s, 9, 2) orelse return null;
    const minute = digitsAt(s, 11, 2) orelse return null;
    const sec = digitsAt(s, 13, 2) orelse return null;
    if (month < 1 or month > 12 or hour > 23 or minute > 59 or sec > 59) return null;
    if (day < 1 or day > daysInMonth(month, year)) return null;

    const st = win.SYSTEMTIME{
        .wYear = @intCast(year),
        .wMonth = @intCast(month),
        .wDayOfWeek = 0,
        .wDay = @intCast(day),
        .wHour = @intCast(hour),
        .wMinute = @intCast(minute),
        .wSecond = @intCast(sec),
        .wMilliseconds = 0,
    };
    const ticks = win.localToUtcTicks(&st) orelse return null;
    return @intCast(ticks);
}

// ---------------------------------------------------------------------------
// CSV reading (Go encoding/csv with FieldsPerRecord=-1, LazyQuotes=true)
// ---------------------------------------------------------------------------

const Record = []const []const u8;

const CsvData = struct {
    header: []const []const u8,
    rows: []const Record,
};

const LineReader = struct {
    data: []u8,
    pos: usize = 0,

    const Line = struct {
        text: []u8,
        eof: bool, // true == Go's readLine returned io.EOF
    };

    fn next(self: *LineReader) Line {
        if (self.pos >= self.data.len) {
            return .{ .text = self.data[self.data.len..], .eof = true };
        }
        const start = self.pos;
        if (std.mem.indexOfScalarPos(u8, self.data, start, '\n')) |nl| {
            self.pos = nl + 1;
            var text = self.data[start .. nl + 1];
            // Normalize "\r\n" to "\n" in place, like Go's readLine.
            if (text.len >= 2 and text[text.len - 2] == '\r') {
                text[text.len - 2] = '\n';
                text = text[0 .. text.len - 1];
            }
            return .{ .text = text, .eof = false };
        }
        self.pos = self.data.len;
        var text = self.data[start..];
        // Drop a trailing \r before EOF (Go compatibility).
        if (text.len > 0 and text[text.len - 1] == '\r') text = text[0 .. text.len - 1];
        return .{ .text = text, .eof = false };
    }
};

fn lengthNl(line: []const u8) usize {
    if (line.len > 0 and line[line.len - 1] == '\n') return 1;
    return 0;
}

/// Read one CSV record; null at end of input. Mirrors Go's readRecord.
fn parseCsvRecord(allocator: std.mem.Allocator, reader: *LineReader) !?Record {
    var line: []u8 = "";
    var eof = false;
    while (!eof) {
        const l = reader.next();
        line = l.text;
        eof = l.eof;
        if (!eof and line.len == lengthNl(line)) continue; // skip empty lines
        break;
    }
    if (eof) return null;

    var buf = std.ArrayList(u8).init(allocator);
    var ends = std.ArrayList(usize).init(allocator);

    parse_fields: while (true) {
        if (line.len == 0 or line[0] != '"') {
            // Non-quoted field.
            const field: []const u8 = if (std.mem.indexOfScalar(u8, line, ',')) |ci|
                line[0..ci]
            else
                line[0 .. line.len - lengthNl(line)];
            try buf.appendSlice(field);
            try ends.append(buf.items.len);
            if (std.mem.indexOfScalar(u8, line, ',')) |ci| {
                line = line[ci + 1 ..];
                continue :parse_fields;
            }
            break :parse_fields;
        }

        // Quoted field.
        line = line[1..];
        while (true) {
            if (std.mem.indexOfScalar(u8, line, '"')) |qi| {
                try buf.appendSlice(line[0..qi]);
                line = line[qi + 1 ..];
                if (line.len > 0 and line[0] == '"') {
                    // `""` -> literal quote.
                    try buf.append('"');
                    line = line[1..];
                } else if (line.len > 0 and line[0] == ',') {
                    // `",` -> end of field.
                    line = line[1..];
                    try ends.append(buf.items.len);
                    continue :parse_fields;
                } else if (line.len == lengthNl(line)) {
                    // `"\n` -> end of record.
                    try ends.append(buf.items.len);
                    break :parse_fields;
                } else {
                    // LazyQuotes: bare quote, treat literally.
                    try buf.append('"');
                }
            } else if (line.len > 0) {
                // End of line inside a quoted field; keep the newline.
                try buf.appendSlice(line);
                if (eof) break :parse_fields;
                const l = reader.next();
                line = l.text;
                eof = l.eof;
                if (eof) eof = false; // Go: errRead == io.EOF -> nil
            } else {
                // Abrupt end of file (accepted with LazyQuotes).
                try ends.append(buf.items.len);
                break :parse_fields;
            }
        }
    }

    const field_ends = try ends.toOwnedSlice();
    const bytes = try buf.toOwnedSlice();
    const fields = try allocator.alloc([]const u8, field_ends.len);
    var prev: usize = 0;
    for (field_ends, 0..) |e, i| {
        fields[i] = bytes[prev..e];
        prev = e;
    }
    return fields;
}

fn readCsv(allocator: std.mem.Allocator, path: []const u8) !CsvData {
    const data = try std.fs.cwd().readFileAlloc(allocator, path, max_file_bytes);
    var reader = LineReader{ .data = data };
    var records = std.ArrayList(Record).init(allocator);
    while (try parseCsvRecord(allocator, &reader)) |rec| {
        try records.append(rec);
    }
    if (records.items.len == 0) return error.EmptyCsv;
    const recs = try records.toOwnedSlice();

    const raw_hdr = recs[0];
    const hdr = try allocator.alloc([]const u8, raw_hdr.len);
    for (raw_hdr, 0..) |field_in, i| {
        var field = field_in;
        if (i == 0 and std.mem.startsWith(u8, field, "\xef\xbb\xbf")) field = field[3..];
        hdr[i] = try allocator.dupe(u8, trimSpace(field));
    }
    return .{ .header = hdr, .rows = recs[1..] };
}

// ---------------------------------------------------------------------------
// AMD log parsing
// ---------------------------------------------------------------------------

const HwRow = struct {
    t: i64,
    st: win.SYSTEMTIME, // local civil time
    vals: std.StringHashMap(f64),
};

const HwData = struct {
    header: []const []const u8,
    upper: []const []const u8, // upper-cased header names, parallel to header
    rows: []HwRow,
};

fn parseHardwareCsv(allocator: std.mem.Allocator, path: []const u8) !HwData {
    const csv = try readCsv(allocator, path);

    const upper = try allocator.alloc([]const u8, csv.header.len);
    for (csv.header, 0..) |h, i| upper[i] = try toUpperAlloc(allocator, h);

    var rows = std.ArrayList(HwRow).init(allocator);
    for (csv.rows) |rec| {
        if (rec.len == 0) continue;
        const pt = parseAmdTime(rec[0]) orelse continue;
        var vals = std.StringHashMap(f64).init(allocator);
        var i: usize = 1;
        while (i < csv.header.len and i < rec.len) : (i += 1) {
            try vals.put(upper[i], parseCsvFloat(rec[i]));
        }
        try rows.append(.{ .t = pt.ticks, .st = pt.st, .vals = vals });
    }
    if (rows.items.len == 0) return error.NoTimestampedRows;
    return .{ .header = csv.header, .upper = upper, .rows = try rows.toOwnedSlice() };
}

const FpsRow = struct {
    t: i64,
    process: []const u8,
    api: []const u8,
    fps: f64,
    frame_time: f64,
    fps99: f64,
    micro_stutter: f64,
    heavy_stutter: f64,
};

fn csvField(rec: Record, idx: *const std.StringHashMap(usize), name: []const u8) []const u8 {
    const i = idx.get(name) orelse return "";
    if (i >= rec.len) return "";
    return trimSpace(rec[i]);
}

fn parseFpsLatencyCsv(allocator: std.mem.Allocator, path: []const u8) ![]const FpsRow {
    const csv = try readCsv(allocator, path);
    var idx = std.StringHashMap(usize).init(allocator);
    for (csv.header, 0..) |h, i| {
        try idx.put(try toUpperAlloc(allocator, trimSpace(h)), i);
    }

    var rows = std.ArrayList(FpsRow).init(allocator);
    for (csv.rows) |rec| {
        if (rec.len == 0) continue;
        const pt = parseAmdTime(rec[0]) orelse continue;
        try rows.append(.{
            .t = pt.ticks,
            .process = csvField(rec, &idx, "PROCESS"),
            .api = csvField(rec, &idx, "GRAPHICS API"),
            .fps = parseCsvFloat(csvField(rec, &idx, "FPS")),
            .frame_time = parseCsvFloat(csvField(rec, &idx, "AVG FRAME TIME")),
            .fps99 = parseCsvFloat(csvField(rec, &idx, "99TH% FPS")),
            .micro_stutter = parseCsvFloat(csvField(rec, &idx, "MICRO STUTTER")),
            .heavy_stutter = parseCsvFloat(csvField(rec, &idx, "HEAVY STUTTER RATE")),
        });
    }
    return rows.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// FrameTime stats
// ---------------------------------------------------------------------------

const FrameStats = struct {
    fps_avg_frames: f64,
    fps1_low: f64,
    fps01_low: f64,
    frame_p99_ms: f64,
    frame_p999_ms: f64,
    frame_count: f64,
};

fn percentileIndex(p: f64, n: usize) usize {
    const c = @ceil(p * @as(f64, @floatFromInt(n)));
    var i: i64 = @as(i64, @intFromFloat(c)) - 1;
    if (i < 0) i = 0;
    const ni: i64 = @intCast(n);
    if (i >= ni) i = ni - 1;
    return @intCast(i);
}

fn frameTimeStats(allocator: std.mem.Allocator, path: []const u8) ?FrameStats {
    const data = std.fs.cwd().readFileAlloc(allocator, path, max_file_bytes) catch return null;
    var vals = std.ArrayList(f64).init(allocator);
    var first = true;
    var i: usize = 0;
    while (i < data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, i, '\n') orelse data.len;
        var line = data[i..nl];
        i = if (nl < data.len) nl + 1 else data.len;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        const trimmed = trimSpace(line);
        if (first) {
            first = false;
            // Skip a leading non-numeric line (e.g. the "Frame Time" header).
            if (trimmed.len == 0 or !isDigit(trimmed[0])) continue;
        }
        if (trimmed.len == 0) continue;
        const v = parseGoFloat(trimmed) orelse continue;
        if (v <= 0 or std.math.isNan(v) or std.math.isInf(v)) continue;
        vals.append(v) catch return null; // microseconds
    }
    const n = vals.items.len;
    if (n < 10) return null;

    var sum: f64 = 0;
    for (vals.items) |v| sum += v;
    const mean = sum / @as(f64, @floatFromInt(n));
    std.mem.sort(f64, vals.items, {}, std.sort.asc(f64));

    const p99 = vals.items[percentileIndex(0.99, n)];
    const p999 = vals.items[percentileIndex(0.999, n)];
    return .{
        .fps_avg_frames = 1e6 / mean,
        .fps1_low = 1e6 / p99,
        .fps01_low = 1e6 / p999,
        .frame_p99_ms = p99 / 1000.0,
        .frame_p999_ms = p999 / 1000.0,
        .frame_count = @floatFromInt(n),
    };
}

// ---------------------------------------------------------------------------
// Directory helpers
// ---------------------------------------------------------------------------

const DirEntryInfo = struct {
    name: []const u8,
    is_dir: bool,
};

fn readDirSorted(allocator: std.mem.Allocator, path: []const u8) ![]DirEntryInfo {
    var dir = try std.fs.cwd().openDir(path, .{ .iterate = true });
    defer dir.close();

    var list = std.ArrayList(DirEntryInfo).init(allocator);
    var it = dir.iterate();
    while (try it.next()) |e| {
        // Entry names are only valid until the next iteration step.
        try list.append(.{
            .name = try allocator.dupe(u8, e.name),
            .is_dir = e.kind == .directory,
        });
    }
    const items = try list.toOwnedSlice();
    // os.ReadDir sorts by file name.
    std.mem.sort(DirEntryInfo, items, {}, struct {
        fn lt(_: void, a: DirEntryInfo, b: DirEntryInfo) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);
    return items;
}

fn findFrameTimeFile(allocator: std.mem.Allocator, dir_path: []const u8, hw_ts: []const u8) ?[]const u8 {
    const hw_t = parseCompactLocal(hw_ts) orelse return null;
    const entries = readDirSorted(allocator, dir_path) catch return null;

    var best: ?[]const u8 = null;
    var best_diff: i64 = frametime_max_diff;
    for (entries) |e| {
        if (e.is_dir) continue;
        if (!endsWithIgnoreCase(e.name, ".frametime")) continue;
        const base = stripExt(e.name);
        const t = parseCompactLocal(base) orelse continue;
        var d = t - hw_t;
        if (d < 0) d = -d;
        if (d <= best_diff) {
            best_diff = d;
            best = std.fs.path.join(allocator, &.{ dir_path, e.name }) catch return null;
        }
    }
    return best;
}

// ---------------------------------------------------------------------------
// Column specs (order/labels/units/decimals/chart/color from hub/amd.go)
// ---------------------------------------------------------------------------

const ColSpec = struct {
    header: []const u8,
    key: []const u8,
    label: []const u8,
    unit: []const u8,
    decimals: i32,
    chart: []const u8,
    color: []const u8,
};

const col_specs = [_]ColSpec{
    .{ .header = "FPS", .key = "fps", .label = "FPS", .unit = "FPS", .decimals = 1, .chart = "Framerate", .color = "#5ec8ff" },
    .{ .header = "99TH% FPS", .key = "fps99", .label = "99th% FPS", .unit = "FPS", .decimals = 1, .chart = "Framerate", .color = "#ffd166" },
    .{ .header = "AVG FRAME TIME", .key = "frametime", .label = "Avg frame time", .unit = "ms", .decimals = 2, .chart = "Frame time", .color = "#ff6b5e" },
    .{ .header = "GPU 1 UTIL", .key = "gpu_usage", .label = "GPU utilization", .unit = "%", .decimals = 1, .chart = "GPU utilization", .color = "#ff6b5e" },
    .{ .header = "GPU 1 TEMP", .key = "gpu_temp", .label = "GPU temp", .unit = "°C", .decimals = 1, .chart = "GPU temperatures", .color = "#ff9f43" },
    .{ .header = "GPU 1 HOTSPOT TEMP", .key = "gpu_hotspot", .label = "GPU hotspot", .unit = "°C", .decimals = 1, .chart = "GPU temperatures", .color = "#ff5c4d" },
    .{ .header = "GPU 1 PWR", .key = "gpu_power", .label = "GPU power", .unit = "W", .decimals = 0, .chart = "GPU power", .color = "#ffd166" },
    .{ .header = "GPU 1 SCLK", .key = "gpu_sclk", .label = "GPU core clock", .unit = "MHz", .decimals = 0, .chart = "GPU clocks", .color = "#5ec8ff" },
    .{ .header = "GPU 1 MCLK", .key = "gpu_mclk", .label = "GPU memory clock", .unit = "MHz", .decimals = 0, .chart = "GPU clocks", .color = "#8dff9e" },
    .{ .header = "GPU 1 FAN", .key = "gpu_fan", .label = "GPU fan", .unit = "RPM", .decimals = 0, .chart = "GPU fan", .color = "#c792ea" },
    .{ .header = "GPU 1 VOLTAGE", .key = "gpu_voltage", .label = "GPU voltage", .unit = "mV", .decimals = 0, .chart = "GPU voltage", .color = "#93c5fd" },
    .{ .header = "GPU MEM 1 UTIL", .key = "gpu_vram", .label = "VRAM used", .unit = "MB", .decimals = 0, .chart = "Memory", .color = "#4dd0e1" },
    .{ .header = "SYSTEM MEM UTIL", .key = "ram_pct", .label = "System RAM", .unit = "%", .decimals = 1, .chart = "System RAM", .color = "#ff6b5e" },
    .{ .header = "CPU UTIL", .key = "cpu_usage", .label = "CPU utilization", .unit = "%", .decimals = 1, .chart = "CPU utilization", .color = "#a3e635" },
    .{ .header = "CPU TEMPERATURE", .key = "cpu_temp", .label = "CPU temp", .unit = "°C", .decimals = 1, .chart = "CPU temperatures", .color = "#f472b6" },
    .{ .header = "CPU POWER", .key = "cpu_power", .label = "CPU package power", .unit = "W", .decimals = 0, .chart = "CPU power", .color = "#facc15" },
    .{ .header = "CPU FREQUENCY", .key = "cpu_freq", .label = "CPU frequency", .unit = "GHz", .decimals = 2, .chart = "CPU clock", .color = "#2dd4bf" },
    .{ .header = "MICRO STUTTER", .key = "micro_stutter", .label = "Micro stutter", .unit = "", .decimals = 2, .chart = "Stutter", .color = "#c792ea" },
    .{ .header = "HEAVY STUTTER RATE", .key = "heavy_stutter", .label = "Heavy stutter rate", .unit = "", .decimals = 2, .chart = "Stutter", .color = "#f472b6" },
};

fn isFpsKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "fps") or
        std.mem.eql(u8, key, "fps99") or
        std.mem.eql(u8, key, "frametime") or
        std.mem.eql(u8, key, "micro_stutter") or
        std.mem.eql(u8, key, "heavy_stutter");
}

fn fpsValue(fr: FpsRow, key: []const u8) f64 {
    if (std.mem.eql(u8, key, "fps")) return fr.fps;
    if (std.mem.eql(u8, key, "fps99")) return fr.fps99;
    if (std.mem.eql(u8, key, "frametime")) return fr.frame_time;
    if (std.mem.eql(u8, key, "micro_stutter")) return fr.micro_stutter;
    return fr.heavy_stutter;
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// %LOCALAPPDATA%\AMD\CN, else %USERPROFILE%\AppData\Local\AMD\CN,
/// else C:\Users\Public\AMD\CN.
pub fn latestAmdDir(allocator: std.mem.Allocator) ![]u8 {
    if (win.getEnvUtf8(allocator, "LOCALAPPDATA")) |lad| {
        if (lad.len != 0) return std.fs.path.join(allocator, &.{ lad, "AMD", "CN" });
    }
    if (win.getEnvUtf8(allocator, "USERPROFILE")) |up| {
        if (up.len != 0) return std.fs.path.join(allocator, &.{ up, "AppData", "Local", "AMD", "CN" });
    }
    return allocator.dupe(u8, "C:\\Users\\Public\\AMD\\CN");
}

pub fn importAmdFolder(allocator: std.mem.Allocator, dir_path: []const u8) !ImportResult {
    const entries = readDirSorted(allocator, dir_path) catch return error.CannotReadDir;

    var hw_files = std.StringHashMap([]const u8).init(allocator);
    var fps_files = std.StringHashMap([]const u8).init(allocator);
    for (entries) |e| {
        if (e.is_dir) continue;
        const name = e.name;
        if (startsWithIgnoreCase(name, "hardware.") and endsWithIgnoreCase(name, ".csv")) {
            const ts = stripExt(name["hardware.".len..]);
            try hw_files.put(ts, try std.fs.path.join(allocator, &.{ dir_path, name }));
        } else if (startsWithIgnoreCase(name, "fps.latency.") and endsWithIgnoreCase(name, ".csv")) {
            const ts = stripExt(name["fps.latency.".len..]);
            try fps_files.put(ts, try std.fs.path.join(allocator, &.{ dir_path, name }));
        }
    }
    if (hw_files.count() == 0) return error.NoHardwareCsv;

    // Timestamps, sorted descending (lexicographic).
    var key_list = std.ArrayList([]const u8).init(allocator);
    var kit = hw_files.keyIterator();
    while (kit.next()) |k| try key_list.append(k.*);
    const keys = try key_list.toOwnedSlice();
    std.mem.sort([]const u8, keys, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, b, a);
        }
    }.lt);

    // Newest hardware log by default; prefer the newest one with an FPS log.
    var hw_ts = keys[0];
    for (keys) |k| {
        if (fps_files.contains(k)) {
            hw_ts = k;
            break;
        }
    }

    const hw = try parseHardwareCsv(allocator, hw_files.get(hw_ts).?);
    var upper = std.StringHashMap(void).init(allocator);
    for (hw.upper) |h| try upper.put(h, {});

    var fps_rows: []const FpsRow = &.{};
    if (fps_files.get(hw_ts)) |p| {
        fps_rows = parseFpsLatencyCsv(allocator, p) catch &[_]FpsRow{};
    }

    var process: []const u8 = "";
    var api: []const u8 = "";
    for (fps_rows) |r| {
        if (r.process.len != 0 and !std.ascii.eqlIgnoreCase(r.process, "N/A")) {
            process = r.process;
            api = r.api;
            break;
        }
    }

    // Columns that exist in the hardware log (or FPS log).
    var cols = std.ArrayList(format.Column).init(allocator);
    var col_index = std.StringHashMap(usize).init(allocator);
    for (col_specs) |sp| {
        if (isFpsKey(sp.key)) {
            if (fps_rows.len == 0) continue;
        } else if (!upper.contains(sp.header)) {
            continue;
        }
        try col_index.put(sp.key, cols.items.len);
        try cols.append(.{
            .key = sp.key,
            .label = sp.label,
            .unit = sp.unit,
            .decimals = sp.decimals,
            .chart = sp.chart,
            .color = sp.color,
        });
    }
    if (cols.items.len == 0) return error.NoRecognizedColumns;
    const columns = try cols.toOwnedSlice();

    const start = hw.rows[0].t;
    const samples = try allocator.alloc(format.SampleRow, hw.rows.len);
    for (hw.rows, 0..) |r, si| {
        const vals = try allocator.alloc(f32, columns.len);
        @memset(vals, std.math.nan(f32));

        for (col_specs) |sp| {
            const ci = col_index.get(sp.key) orelse continue;
            if (isFpsKey(sp.key)) {
                // Nearest FPS.Latency row within 1.5s.
                var best: ?usize = null;
                var best_diff: i64 = 0;
                for (fps_rows, 0..) |fr, j| {
                    var d = fr.t - r.t;
                    if (d < 0) d = -d;
                    if (best == null or d < best_diff) {
                        best = j;
                        best_diff = d;
                    }
                }
                if (best) |bj| {
                    if (best_diff <= fps_match_max_diff) {
                        vals[ci] = @floatCast(fpsValue(fps_rows[bj], sp.key));
                    }
                }
            } else {
                // Missing map entries are zero in Go.
                vals[ci] = @floatCast(r.vals.get(sp.header) orelse 0);
            }
        }

        var tms: i64 = @divTrunc(r.t - start, ticks_per_ms);
        if (tms < 0) tms = 0;
        samples[si] = .{ .t = @truncate(@as(u64, @bitCast(tms))), .v = vals };
    }

    const dur_ms = @divTrunc(hw.rows[hw.rows.len - 1].t - start, ticks_per_ms);

    var label: []const u8 = try std.fmt.allocPrint(allocator, "Adrenalin log {s}", .{hw_ts});
    if (process.len != 0) {
        label = try std.fmt.allocPrint(allocator, "{s} · Adrenalin log", .{trimSuffix(process, ".exe")});
    }

    var notes_buf = std.ArrayList(u8).init(allocator);
    const nw = notes_buf.writer();
    if (process.len != 0) {
        try nw.writeAll(process);
        if (api.len != 0) {
            try nw.writeAll(" · ");
            try nw.writeAll(api);
        }
    }

    var stats_entries: []format.StatsEntry = &.{};
    if (findFrameTimeFile(allocator, dir_path, hw_ts)) |ft| {
        if (frameTimeStats(allocator, ft)) |st| {
            var se = std.ArrayList(format.StatsEntry).init(allocator);
            try se.append(.{ .key = "fpsAvgFrames", .value = st.fps_avg_frames });
            try se.append(.{ .key = "fps1Low", .value = st.fps1_low });
            try se.append(.{ .key = "fps01Low", .value = st.fps01_low });
            try se.append(.{ .key = "frameP99Ms", .value = st.frame_p99_ms });
            try se.append(.{ .key = "frameP999Ms", .value = st.frame_p999_ms });
            try se.append(.{ .key = "frameCount", .value = st.frame_count });
            const entries_slice = try se.toOwnedSlice();
            std.mem.sort(format.StatsEntry, entries_slice, {}, struct {
                fn lt(_: void, a: format.StatsEntry, b: format.StatsEntry) bool {
                    return std.mem.lessThan(u8, a.key, b.key);
                }
            }.lt);
            stats_entries = entries_slice;

            if (notes_buf.items.len != 0) try nw.writeAll(" · ");
            try nw.print("{d} hardware samples @ 1 Hz, {d} frame times from {s}", .{
                samples.len,
                @as(i64, @intFromFloat(st.frame_count)),
                std.fs.path.basename(ft),
            });
        }
    }

    const started_buf = try allocator.alloc(u8, 64);
    const started_at = win.formatRfc3339Local(hw.rows[0].st, started_buf);

    const header = format.Header{
        .id = try std.fmt.allocPrint(allocator, "amd-{s}", .{hw_ts}),
        .label = label,
        .started_at = started_at,
        .source = "amd-adrenalin",
        .gpu = "",
        .gpu_vram_total_mb = 0,
        .duration_ms = @floatFromInt(dur_ms),
        .notes = notes_buf.items,
        .sampler = .{
            .interval_ms = 1000,
            .samples = @intCast(samples.len),
            .rate_hz = 1,
        },
        .columns = columns,
        .stats = stats_entries,
    };
    return .{ .header = header, .samples = samples };
}
