// Importers for existing hardware/FPS logs (Afterburner/RivaTuner, HWiNFO,
// PresentMon, CapFrameX) and sanitized export for sharing.
const std = @import("std");
const format = @import("format.zig");
const win = @import("win.zig");
const hub = @import("hub.zig");

pub const ImportResult = struct {
    header: format.Header,
    samples: []format.SampleRow,
};

pub const Format = enum { auto, afterburner, hwinfo, presentmon, capframex };

pub fn parseFormat(s_in: []const u8) ?Format {
    const s = std.mem.trim(u8, s_in, &std.ascii.whitespace);
    if (std.ascii.eqlIgnoreCase(s, "auto")) return .auto;
    if (std.ascii.eqlIgnoreCase(s, "afterburner") or std.ascii.eqlIgnoreCase(s, "msi-afterburner") or std.ascii.eqlIgnoreCase(s, "rtss") or std.ascii.eqlIgnoreCase(s, "rivatuner")) return .afterburner;
    if (std.ascii.eqlIgnoreCase(s, "hwinfo")) return .hwinfo;
    if (std.ascii.eqlIgnoreCase(s, "presentmon")) return .presentmon;
    if (std.ascii.eqlIgnoreCase(s, "capframex")) return .capframex;
    return null;
}

const max_file_bytes: usize = 512 * 1024 * 1024;
const ticks_per_ms: i64 = 10_000; // 100ns ticks per millisecond
const frame_bin_ms: f64 = 100.0; // deterministic aggregation bin (10 Hz)
const frame_bin_ms_int: i64 = 100;

// ---------------------------------------------------------------------------
// Small string helpers
// ---------------------------------------------------------------------------

fn trimSpace(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, &std.ascii.whitespace);
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn containsIgnoreCase(hay_in: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (hay_in.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay_in.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay_in[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn lowerDup(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try alloc.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = if (c < 0x80) std.ascii.toLower(c) else c;
    return out;
}

fn fileLeaf(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfAny(u8, path, "\\/")) |p| return path[p + 1 ..];
    return path;
}

fn fileStem(path: []const u8) []const u8 {
    const leaf = fileLeaf(path);
    var i: usize = leaf.len;
    while (i > 0) {
        i -= 1;
        if (leaf[i] == '.') {
            if (i > 0) return leaf[0..i];
            break;
        }
    }
    return leaf;
}

fn pathMentions(path: []const u8, needle: []const u8) bool {
    return containsIgnoreCase(fileLeaf(path), needle);
}

fn displayProcessName(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var s = trimSpace(raw);
    if (std.mem.lastIndexOfAny(u8, s, "\\/")) |p| s = s[p + 1 ..];
    if (s.len > 4 and std.ascii.eqlIgnoreCase(s[s.len - 4 ..], ".exe")) s = s[0 .. s.len - 4];
    return alloc.dupe(u8, s);
}

fn hexEncode(alloc: std.mem.Allocator, bytes: []const u8, out_len: usize) ![]u8 {
    const hexchars = "0123456789abcdef";
    const out = try alloc.alloc(u8, out_len);
    var i: usize = 0;
    while (i < out_len) : (i += 1) {
        const b = bytes[(i / 2) % bytes.len];
        out[i] = if ((i & 1) == 0) hexchars[b >> 4] else hexchars[b & 0x0f];
    }
    return out;
}

fn contentHashHex(alloc: std.mem.Allocator, data: []const u8, out_len: usize) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return hexEncode(alloc, digest[0..], out_len);
}

// ---------------------------------------------------------------------------
// Generic CSV parsing (BOM, CRLF/LF, quotes, delimiter auto-detect)
// ---------------------------------------------------------------------------

const Record = []const []const u8;

const CsvTable = struct {
    records: []const Record,
    delimiter: u8,
};

fn detectDelimiter(data: []const u8) u8 {
    const cands = [_]u8{ ',', ';', '\t' };
    var counts: [3][48]usize = [_][48]usize{[_]usize{0} ** 48} ** 3;
    var nlines: usize = 0;
    var cur = [_]usize{0} ** 3;
    var line_nonempty = false;
    var in_q = false;
    var i: usize = 0;
    while (i < data.len and nlines < 48) : (i += 1) {
        const c = data[i];
        if (c == '"') {
            if (in_q and i + 1 < data.len and data[i + 1] == '"') {
                i += 1;
                line_nonempty = true;
                continue;
            }
            in_q = !in_q;
            line_nonempty = true;
            continue;
        }
        if (!in_q) {
            if (c == '\n' or c == '\r') {
                if (c == '\r' and i + 1 < data.len and data[i + 1] == '\n') i += 1;
                if (line_nonempty or cur[0] + cur[1] + cur[2] > 0) {
                    for (0..3) |k| counts[k][nlines] = cur[k];
                    nlines += 1;
                    if (nlines >= 48) break;
                }
                cur = .{ 0, 0, 0 };
                line_nonempty = false;
                continue;
            }
            if (c != ' ' and c != '\t') line_nonempty = true;
            for (cands, 0..) |d, k| {
                if (c == d) cur[k] += 1;
            }
        } else {
            line_nonempty = true;
        }
    }
    if (nlines < 48 and (line_nonempty or cur[0] + cur[1] + cur[2] > 0)) {
        for (0..3) |k| counts[k][nlines] = cur[k];
        nlines += 1;
    }
    var best_d: u8 = ',';
    var best_freq: usize = 0;
    var best_mode: usize = 0;
    for (cands, 0..) |d, k| {
        var mode: usize = 0;
        var freq: usize = 0;
        for (0..nlines) |li| {
            const v = counts[k][li];
            if (v == 0) continue;
            var f: usize = 0;
            for (0..nlines) |lj| {
                if (counts[k][lj] == v) f += 1;
            }
            if (f > freq or (f == freq and v > mode)) {
                freq = f;
                mode = v;
            }
        }
        if (freq > best_freq or (freq == best_freq and mode > best_mode)) {
            best_freq = freq;
            best_mode = mode;
            best_d = d;
        }
    }
    return best_d;
}

fn nextCsvRecord(alloc: std.mem.Allocator, data: []const u8, pos: *usize, delim: u8) !?Record {
    // Skip empty lines.
    while (pos.* < data.len) {
        const c = data[pos.*];
        if (c == '\n') {
            pos.* += 1;
            continue;
        }
        if (c == '\r') {
            pos.* += 1;
            if (pos.* < data.len and data[pos.*] == '\n') pos.* += 1;
            continue;
        }
        break;
    }
    if (pos.* >= data.len) return null;

    var buf = std.ArrayList(u8).init(alloc);
    var ends = std.ArrayList(usize).init(alloc);
    var p = pos.*;
    var done = false;
    while (!done) {
        if (p < data.len and data[p] == '"') {
            p += 1;
            while (p < data.len) {
                if (data[p] == '"') {
                    if (p + 1 < data.len and data[p + 1] == '"') {
                        try buf.append('"');
                        p += 2;
                        continue;
                    }
                    p += 1;
                    break;
                }
                try buf.append(data[p]);
                p += 1;
            }
            while (p < data.len and (data[p] == ' ' or data[p] == '\t')) p += 1;
            try ends.append(buf.items.len);
            if (p < data.len and data[p] == delim) {
                p += 1;
                continue;
            }
            if (p < data.len and data[p] == '\r') {
                p += 1;
                if (p < data.len and data[p] == '\n') p += 1;
            } else if (p < data.len and data[p] == '\n') {
                p += 1;
            }
            done = true;
        } else {
            while (p < data.len and data[p] != delim and data[p] != '\n' and data[p] != '\r') {
                try buf.append(data[p]);
                p += 1;
            }
            try ends.append(buf.items.len);
            if (p < data.len and data[p] == delim) {
                p += 1;
                continue;
            }
            if (p < data.len and data[p] == '\r') {
                p += 1;
                if (p < data.len and data[p] == '\n') p += 1;
            } else if (p < data.len and data[p] == '\n') {
                p += 1;
            }
            done = true;
        }
    }
    pos.* = p;
    const field_ends = try ends.toOwnedSlice();
    const bytes = try buf.toOwnedSlice();
    const fields = try alloc.alloc([]const u8, field_ends.len);
    var prev: usize = 0;
    for (field_ends, 0..) |e, i| {
        fields[i] = bytes[prev..e];
        prev = e;
    }
    return fields;
}

fn parseCsv(alloc: std.mem.Allocator, data_in: []const u8) !CsvTable {
    var data = data_in;
    if (data.len >= 3 and data[0] == 0xEF and data[1] == 0xBB and data[2] == 0xBF) data = data[3..];
    const delim = detectDelimiter(data);
    var records = std.ArrayList(Record).init(alloc);
    var pos: usize = 0;
    while (try nextCsvRecord(alloc, data, &pos, delim)) |rec| {
        try records.append(rec);
    }
    return .{ .records = try records.toOwnedSlice(), .delimiter = delim };
}

// ---------------------------------------------------------------------------
// Number parsing (locale decimal comma, N/A / special floats -> NaN)
// ---------------------------------------------------------------------------

fn isSpecialOrMissing(s: []const u8) bool {
    if (s.len == 0) return true;
    const miss = [_][]const u8{
        "n/a",     "na",       "n.a.",     "nan",      "+nan",    "-nan",
        "inf",     "+inf",     "-inf",     "infinity", "+infinity", "-infinity",
        "--",      "-",        "—",        "null",     "none",    "nil",
    };
    for (miss) |m| {
        if (std.ascii.eqlIgnoreCase(s, m)) return true;
    }
    return false;
}

fn parseCsvNumber(raw: []const u8) f64 {
    var s = trimSpace(raw);
    if (s.len == 0) return std.math.nan(f64);
    if (s[s.len - 1] == '%') s = trimSpace(s[0 .. s.len - 1]);
    if (s.len == 0 or isSpecialOrMissing(s)) return std.math.nan(f64);

    var buf: [128]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == ' ' or c == '\t') continue;
        if (c == 0xC2 and i + 1 < s.len and s[i + 1] == 0xA0) {
            i += 1;
            continue;
        }
        if (c == '\'') continue;
        const ok = (c >= '0' and c <= '9') or c == '+' or c == '-' or c == '.' or c == ',' or c == 'e' or c == 'E';
        if (!ok) return std.math.nan(f64);
        if (n >= buf.len - 1) return std.math.nan(f64);
        buf[n] = c;
        n += 1;
    }
    if (n == 0) return std.math.nan(f64);
    var val: []u8 = buf[0..n];

    var dot_pos: ?usize = null;
    var comma_pos: ?usize = null;
    var dot_count: usize = 0;
    var comma_count: usize = 0;
    for (val, 0..) |c, idx| {
        if (c == '.') {
            dot_pos = idx;
            dot_count += 1;
        } else if (c == ',') {
            comma_pos = idx;
            comma_count += 1;
        }
    }
    var out_buf: [128]u8 = undefined;
    if (comma_count > 0) {
        var m: usize = 0;
        if (dot_count > 0) {
            const comma_is_decimal = comma_pos.? > dot_pos.?;
            for (val) |c| {
                if (comma_is_decimal) {
                    if (c == '.') continue;
                    out_buf[m] = if (c == ',') '.' else c;
                    m += 1;
                } else {
                    if (c == ',') continue;
                    out_buf[m] = c;
                    m += 1;
                }
            }
        } else if (comma_count == 1) {
            for (val) |c| {
                out_buf[m] = if (c == ',') '.' else c;
                m += 1;
            }
        } else {
            for (val) |c| {
                if (c == ',') continue;
                out_buf[m] = c;
                m += 1;
            }
        }
        val = out_buf[0..m];
    }
    if (val.len == 0) return std.math.nan(f64);
    const v = std.fmt.parseFloat(f64, val) catch return std.math.nan(f64);
    if (!std.math.isFinite(v)) return std.math.nan(f64);
    return v;
}

// ---------------------------------------------------------------------------
// Label / unit classification for hardware-sensor logs
// ---------------------------------------------------------------------------

const UnitKind = enum {
    none,
    temp_c,
    temp_f,
    percent,
    watt,
    kw,
    milliwatt,
    mhz,
    ghz,
    khz,
    hz,
    volt,
    millivolt,
    rpm,
    mb,
    gb,
    kb,
    tb,
    byte,
    fps,
    ms,
    sec,
    us,
    other,
};

const Target = enum {
    fps,
    frametime,
    gpu_usage,
    gpu_temp,
    gpu_hotspot,
    gpu_power,
    gpu_sclk,
    gpu_mclk,
    gpu_fan,
    gpu_voltage,
    gpu_vram,
    gpu_vram_pct,
    ram_pct,
    ram_used,
    cpu_usage,
    cpu_temp,
    cpu_power,
    cpu_freq,
};

const LabelInfo = struct {
    base: []const u8,
    unit: []const u8,
    uk: UnitKind,
};

const TargetSpec = struct {
    target: Target,
    key: []const u8,
    label: []const u8,
    unit: []const u8,
    decimals: i32,
    chart: []const u8,
    color: []const u8,
};

// Order/labels/units/decimals/chart/colors follow src/amd.zig (+ poller keys
// ram_used / gpu_vram_pct where the hardware log exposes them).
const target_specs = [_]TargetSpec{
    .{ .target = .fps, .key = "fps", .label = "FPS", .unit = "FPS", .decimals = 1, .chart = "Framerate", .color = "#5ec8ff" },
    .{ .target = .frametime, .key = "frametime", .label = "Avg frame time", .unit = "ms", .decimals = 2, .chart = "Frame time", .color = "#ff6b5e" },
    .{ .target = .gpu_usage, .key = "gpu_usage", .label = "GPU utilization", .unit = "%", .decimals = 1, .chart = "GPU utilization", .color = "#ff6b5e" },
    .{ .target = .gpu_temp, .key = "gpu_temp", .label = "GPU temp", .unit = "°C", .decimals = 1, .chart = "GPU temperatures", .color = "#ff9f43" },
    .{ .target = .gpu_hotspot, .key = "gpu_hotspot", .label = "GPU hotspot", .unit = "°C", .decimals = 1, .chart = "GPU temperatures", .color = "#ff5c4d" },
    .{ .target = .gpu_power, .key = "gpu_power", .label = "GPU power", .unit = "W", .decimals = 0, .chart = "GPU power", .color = "#ffd166" },
    .{ .target = .gpu_sclk, .key = "gpu_sclk", .label = "GPU core clock", .unit = "MHz", .decimals = 0, .chart = "GPU clocks", .color = "#5ec8ff" },
    .{ .target = .gpu_mclk, .key = "gpu_mclk", .label = "GPU memory clock", .unit = "MHz", .decimals = 0, .chart = "GPU clocks", .color = "#8dff9e" },
    .{ .target = .gpu_fan, .key = "gpu_fan", .label = "GPU fan", .unit = "RPM", .decimals = 0, .chart = "GPU fan", .color = "#c792ea" },
    .{ .target = .gpu_voltage, .key = "gpu_voltage", .label = "GPU voltage", .unit = "mV", .decimals = 0, .chart = "GPU voltage", .color = "#93c5fd" },
    .{ .target = .gpu_vram, .key = "gpu_vram", .label = "VRAM used", .unit = "MB", .decimals = 0, .chart = "Memory", .color = "#4dd0e1" },
    .{ .target = .gpu_vram_pct, .key = "gpu_vram_pct", .label = "VRAM utilization", .unit = "%", .decimals = 1, .chart = "VRAM utilization", .color = "#4dd0e1" },
    .{ .target = .ram_pct, .key = "ram_pct", .label = "System RAM", .unit = "%", .decimals = 1, .chart = "System RAM", .color = "#ff6b5e" },
    .{ .target = .ram_used, .key = "ram_used", .label = "System RAM used", .unit = "MB", .decimals = 0, .chart = "Memory", .color = "#a3e635" },
    .{ .target = .cpu_usage, .key = "cpu_usage", .label = "CPU utilization", .unit = "%", .decimals = 1, .chart = "CPU utilization", .color = "#a3e635" },
    .{ .target = .cpu_temp, .key = "cpu_temp", .label = "CPU temp", .unit = "°C", .decimals = 1, .chart = "CPU temperatures", .color = "#f472b6" },
    .{ .target = .cpu_power, .key = "cpu_power", .label = "CPU package power", .unit = "W", .decimals = 0, .chart = "CPU power", .color = "#facc15" },
    .{ .target = .cpu_freq, .key = "cpu_freq", .label = "CPU frequency", .unit = "GHz", .decimals = 2, .chart = "CPU clock", .color = "#2dd4bf" },
};

fn hasWord(base: []const u8, word: []const u8) bool {
    var start: usize = 0;
    while (start < base.len) {
        var end = start;
        while (end < base.len and base[end] != ' ') end += 1;
        if (std.mem.eql(u8, base[start..end], word)) return true;
        start = if (end < base.len) end + 1 else base.len;
    }
    return false;
}

fn hasAny(base: []const u8, words: []const []const u8) bool {
    for (words) |w| {
        if (hasWord(base, w)) return true;
    }
    return false;
}

/// Lowercase, split letters/digits, and turn punctuation into single spaces.
fn normalizeLabel(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    var prev_kind: u8 = 0; // 0 space/none, 1 alpha, 2 digit
    for (s) |c| {
        if (c >= 0x80) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(' ');
            prev_kind = 0;
            continue;
        }
        const lc = std.ascii.toLower(c);
        if (lc >= 'a' and lc <= 'z') {
            if (prev_kind == 2) try out.append(' ');
            try out.append(lc);
            prev_kind = 1;
        } else if (lc >= '0' and lc <= '9') {
            if (prev_kind == 1) try out.append(' ');
            try out.append(lc);
            prev_kind = 2;
        } else {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(' ');
            prev_kind = 0;
        }
    }
    var len = out.items.len;
    while (len > 0 and out.items[len - 1] == ' ') len -= 1;
    return alloc.dupe(u8, out.items[0..len]);
}

fn classifyUnit(unit_in: []const u8) UnitKind {
    const u = trimSpace(unit_in);
    if (u.len == 0) return .none;
    if (std.mem.eql(u8, u, "%") or std.ascii.eqlIgnoreCase(u, "percent") or std.ascii.eqlIgnoreCase(u, "pct")) return .percent;
    if (std.ascii.eqlIgnoreCase(u, "°c") or std.ascii.eqlIgnoreCase(u, "c") or std.ascii.eqlIgnoreCase(u, "celsius") or std.ascii.eqlIgnoreCase(u, "degc") or std.ascii.eqlIgnoreCase(u, "ºc")) return .temp_c;
    if (std.ascii.eqlIgnoreCase(u, "°f") or std.ascii.eqlIgnoreCase(u, "f") or std.ascii.eqlIgnoreCase(u, "fahrenheit") or std.ascii.eqlIgnoreCase(u, "degf")) return .temp_f;
    if (std.ascii.eqlIgnoreCase(u, "w") or std.ascii.eqlIgnoreCase(u, "watt") or std.ascii.eqlIgnoreCase(u, "watts")) return .watt;
    if (std.ascii.eqlIgnoreCase(u, "kw")) return .kw;
    if (std.ascii.eqlIgnoreCase(u, "mw")) return .milliwatt;
    if (std.ascii.eqlIgnoreCase(u, "mhz")) return .mhz;
    if (std.ascii.eqlIgnoreCase(u, "ghz")) return .ghz;
    if (std.ascii.eqlIgnoreCase(u, "khz")) return .khz;
    if (std.ascii.eqlIgnoreCase(u, "hz")) return .hz;
    if (std.ascii.eqlIgnoreCase(u, "v") or std.ascii.eqlIgnoreCase(u, "volt") or std.ascii.eqlIgnoreCase(u, "volts")) return .volt;
    if (std.ascii.eqlIgnoreCase(u, "mv")) return .millivolt;
    if (std.ascii.eqlIgnoreCase(u, "rpm") or std.ascii.eqlIgnoreCase(u, "1/min")) return .rpm;
    if (std.ascii.eqlIgnoreCase(u, "mb") or std.ascii.eqlIgnoreCase(u, "mib")) return .mb;
    if (std.ascii.eqlIgnoreCase(u, "gb") or std.ascii.eqlIgnoreCase(u, "gib")) return .gb;
    if (std.ascii.eqlIgnoreCase(u, "kb") or std.ascii.eqlIgnoreCase(u, "kib")) return .kb;
    if (std.ascii.eqlIgnoreCase(u, "tb") or std.ascii.eqlIgnoreCase(u, "tib")) return .tb;
    if (std.ascii.eqlIgnoreCase(u, "b") or std.ascii.eqlIgnoreCase(u, "byte") or std.ascii.eqlIgnoreCase(u, "bytes")) return .byte;
    if (std.ascii.eqlIgnoreCase(u, "fps")) return .fps;
    if (std.ascii.eqlIgnoreCase(u, "ms")) return .ms;
    if (std.ascii.eqlIgnoreCase(u, "s") or std.ascii.eqlIgnoreCase(u, "sec") or std.ascii.eqlIgnoreCase(u, "secs") or std.ascii.eqlIgnoreCase(u, "seconds")) return .sec;
    if (std.ascii.eqlIgnoreCase(u, "us") or std.ascii.eqlIgnoreCase(u, "µs") or std.ascii.eqlIgnoreCase(u, "usec")) return .us;
    if (std.mem.indexOfScalar(u8, u, '%') != null) return .percent;
    if (std.mem.indexOf(u8, u, "°c") != null) return .temp_c;
    if (std.mem.indexOf(u8, u, "°f") != null) return .temp_f;
    return .other;
}

fn isUnitString(u_in: []const u8) bool {
    const t = trimSpace(u_in);
    if (t.len == 0 or t.len > 24) return false;
    const uk = classifyUnit(t);
    return uk != .none and uk != .other;
}

fn parseLabel(alloc: std.mem.Allocator, raw_in: []const u8) !LabelInfo {
    const trimmed = trimSpace(raw_in);
    var base_raw = trimmed;
    var unit_raw: []const u8 = "";
    if (trimmed.len >= 3) {
        const last = trimmed[trimmed.len - 1];
        if (last == ']' or last == ')') {
            const open_char: u8 = if (last == ']') '[' else '(';
            if (std.mem.lastIndexOfScalar(u8, trimmed, open_char)) |open_idx| {
                if (open_idx > 0) {
                    const inside = trimSpace(trimmed[open_idx + 1 .. trimmed.len - 1]);
                    if (isUnitString(inside)) {
                        base_raw = trimSpace(trimmed[0..open_idx]);
                        unit_raw = inside;
                    }
                }
            }
        }
    }
    const base = try normalizeLabel(alloc, base_raw);
    const unit = try lowerDup(alloc, unit_raw);
    return .{ .base = base, .unit = unit, .uk = classifyUnit(unit) };
}

fn unitAllowed(target: Target, uk: UnitKind) bool {
    if (uk == .other) return false;
    if (uk == .none) return true;
    return switch (target) {
        .fps => uk == .fps or uk == .hz,
        .frametime => uk == .ms or uk == .sec or uk == .us,
        .gpu_temp, .gpu_hotspot, .cpu_temp => uk == .temp_c or uk == .temp_f,
        .gpu_usage, .cpu_usage, .ram_pct, .gpu_vram_pct => uk == .percent,
        .gpu_power, .cpu_power => uk == .watt or uk == .kw or uk == .milliwatt,
        .gpu_sclk, .gpu_mclk, .cpu_freq => uk == .mhz or uk == .ghz or uk == .khz or uk == .hz,
        .gpu_fan => uk == .rpm,
        .gpu_voltage => uk == .volt or uk == .millivolt,
        .gpu_vram, .ram_used => uk == .mb or uk == .gb or uk == .kb or uk == .tb or uk == .byte,
    };
}

fn classifyTarget(info: LabelInfo) ?Target {
    const base = info.base;
    const uk = info.uk;
    const is_gpu = hasAny(base, &[_][]const u8{ "gpu", "graphics", "radeon", "nvidia" }) or hasWord(base, "vram");
    const is_cpu = hasAny(base, &[_][]const u8{ "cpu", "processor", "tctl", "tdie", "ryzen" });
    const has_temp_word = hasAny(base, &[_][]const u8{ "temp", "temperature", "temperatures", "temps" });
    const has_clock_word = hasAny(base, &[_][]const u8{ "clock", "clocks", "freq", "frequency", "mhz" });
    const has_usage_word = hasAny(base, &[_][]const u8{ "usage", "utilization", "util", "utilisation", "load", "activity", "busy" });
    const has_power_word = hasAny(base, &[_][]const u8{ "power", "pwr", "watt", "watts", "ppt" });
    const has_mem_word = hasAny(base, &[_][]const u8{ "memory", "mem", "vram", "vmem", "dedicated" });

    // FPS / framerate and frame time (hardware logs that sample them).
    if ((hasWord(base, "fps") or hasWord(base, "framerate") or (hasWord(base, "frame") and hasWord(base, "rate"))) and
        !hasWord(base, "time") and !hasWord(base, "low") and !hasWord(base, "min") and !hasWord(base, "max") and !hasWord(base, "frametime"))
    {
        if (unitAllowed(.fps, uk)) return .fps;
    }
    if (hasWord(base, "frametime") or (hasWord(base, "frame") and hasWord(base, "time"))) {
        if (unitAllowed(.frametime, uk)) return .frametime;
    }

    // GPU hotspot / edge temperature.
    if (!is_cpu and is_gpu) {
        if ((has_temp_word or uk == .temp_c or uk == .temp_f) and !hasAny(base, &[_][]const u8{ "memory", "vram", "mem", "vmem" })) {
            if (hasWord(base, "hotspot") or (hasWord(base, "hot") and hasWord(base, "spot")) or hasWord(base, "junction")) {
                if (unitAllowed(.gpu_hotspot, uk)) return .gpu_hotspot;
            }
            if (unitAllowed(.gpu_temp, uk)) return .gpu_temp;
        }
    }

    // CPU temperature (Tctl/Tdie, package, core, etc.).
    if (!is_gpu and (is_cpu or hasWord(base, "package") or hasWord(base, "tctl") or hasWord(base, "tdie"))) {
        if (has_temp_word or hasWord(base, "tctl") or hasWord(base, "tdie") or hasWord(base, "die") or hasWord(base, "package")) {
            if (unitAllowed(.cpu_temp, uk)) return .cpu_temp;
        }
    }

    // GPU usage / utilization.
    if (is_gpu and has_usage_word and !has_mem_word and
        !hasAny(base, &[_][]const u8{ "fan", "power", "pwr", "clock", "clocks", "voltage", "volt", "temp", "temperature", "limit" }) and !has_clock_word)
    {
        if (unitAllowed(.gpu_usage, uk)) return .gpu_usage;
    }

    // CPU total usage / utilization.
    if (is_cpu and has_usage_word and !hasWord(base, "gpu")) {
        if (unitAllowed(.cpu_usage, uk)) return .cpu_usage;
    }

    // GPU power.
    if (is_gpu and has_power_word and !hasWord(base, "limit") and !hasWord(base, "cpu")) {
        if (unitAllowed(.gpu_power, uk)) return .gpu_power;
    }

    // CPU package power.
    if (is_cpu and has_power_word and !hasWord(base, "soc") and !hasWord(base, "gpu")) {
        if (unitAllowed(.cpu_power, uk)) return .cpu_power;
    }

    // GPU memory clock ("GPU memory clock", or bare unitless Afterburner "Memory clock").
    const bare_mem_clock = has_mem_word and !is_cpu and uk == .none and
        !hasAny(base, &[_][]const u8{ "ram", "physical", "system", "host" });
    if ((is_gpu or bare_mem_clock) and (has_mem_word or hasWord(base, "mclk")) and (has_clock_word or hasWord(base, "mclk"))) {
        if (unitAllowed(.gpu_mclk, uk)) return .gpu_mclk;
    }

    // GPU core / effective clock ("GPU core clock", "GPU clock", or bare unitless Afterburner "Core clock").
    const bare_core_clock = uk == .none and (std.mem.eql(u8, base, "core clock") or std.mem.eql(u8, base, "core clocks") or
        std.mem.eql(u8, base, "core freq") or std.mem.eql(u8, base, "core frequency"));
    if ((is_gpu or bare_core_clock) and !has_mem_word and (has_clock_word or hasWord(base, "sclk")) and
        !hasAny(base, &[_][]const u8{ "fan", "power", "pwr", "voltage", "volt", "temp", "temperature" }))
    {
        if (unitAllowed(.gpu_sclk, uk)) return .gpu_sclk;
    }

    // CPU core clocks / effective clock.
    if ((is_cpu or (hasWord(base, "core") and !hasWord(base, "gpu"))) and (has_clock_word or hasWord(base, "effective")) and
        !has_mem_word and !hasWord(base, "gpu") and !hasAny(base, &[_][]const u8{ "bus", "bclk", "uncore", "fabric", "ring", "soc" }))
    {
        if (unitAllowed(.cpu_freq, uk)) return .cpu_freq;
    }

    // GPU fan (RPM; percent fan columns are skipped).
    if ((hasWord(base, "fan") or hasWord(base, "blower")) and !is_cpu and !hasAny(base, &[_][]const u8{ "system", "case", "chassis" })) {
        if (unitAllowed(.gpu_fan, uk)) return .gpu_fan;
    }

    // GPU voltage.
    if (is_gpu and hasAny(base, &[_][]const u8{ "voltage", "volt", "volts", "vcore" }) and !hasWord(base, "soc") and !has_mem_word) {
        if (unitAllowed(.gpu_voltage, uk)) return .gpu_voltage;
    }

    // GPU VRAM usage.
    {
        const vram_ctx = is_gpu or hasWord(base, "vram") or hasWord(base, "vmem") or hasWord(base, "dedicated") or
            (hasWord(base, "video") and hasWord(base, "memory")) or
            (hasWord(base, "memory") and !hasWord(base, "ram") and !hasWord(base, "physical") and !hasWord(base, "system") and !is_cpu and (hasWord(base, "usage") or hasWord(base, "used")));
        if (!is_cpu and vram_ctx and !hasWord(base, "shared") and !has_clock_word) {
            if (has_usage_word or hasWord(base, "used") or hasWord(base, "allocated") or hasWord(base, "allocation") or hasWord(base, "dedicated")) {
                if (uk == .percent) return .gpu_vram_pct;
                if (unitAllowed(.gpu_vram, uk)) return .gpu_vram;
            }
        }
    }

    // System RAM used / load.
    {
        const is_ram = !is_gpu and (hasWord(base, "ram") or ((hasWord(base, "physical") or hasWord(base, "system") or hasWord(base, "host")) and hasWord(base, "memory")));
        if (is_ram and !hasAny(base, &[_][]const u8{ "available", "free", "total", "commit", "committed" })) {
            if (has_usage_word or hasWord(base, "used") or hasWord(base, "load") or hasWord(base, "percent") or hasWord(base, "ram")) {
                if (uk == .percent) return .ram_pct;
                if (uk == .none and (hasWord(base, "load") or hasWord(base, "percent") or std.mem.eql(u8, base, "system ram"))) return .ram_pct;
                if (unitAllowed(.ram_used, uk)) return .ram_used;
            }
        }
    }
    return null;
}

fn convertValue(target: Target, uk: UnitKind, ref_mag: f64, v: f64) f64 {
    if (!std.math.isFinite(v)) return std.math.nan(f64);
    var out = v;
    switch (target) {
        .fps, .gpu_usage, .cpu_usage, .ram_pct, .gpu_vram_pct, .gpu_fan => {},
        .frametime => {
            if (uk == .sec) out = v * 1000.0 else if (uk == .us) out = v / 1000.0;
        },
        .gpu_temp, .gpu_hotspot, .cpu_temp => {
            if (uk == .temp_f) out = (v - 32.0) * 5.0 / 9.0;
        },
        .gpu_power, .cpu_power => {
            if (uk == .kw) out = v * 1000.0 else if (uk == .milliwatt) out = v / 1000.0;
        },
        .gpu_sclk, .gpu_mclk => {
            if (uk == .ghz) {
                out = v * 1000.0;
            } else if (uk == .khz) {
                out = v / 1000.0;
            } else if (uk == .hz) {
                out = v / 1_000_000.0;
            } else if (uk == .none and ref_mag > 0.0 and ref_mag < 20.0) {
                out = v * 1000.0;
            }
        },
        .cpu_freq => {
            if (uk == .mhz) {
                out = v / 1000.0;
            } else if (uk == .khz) {
                out = v / 1_000_000.0;
            } else if (uk == .hz) {
                out = v / 1_000_000_000.0;
            } else if (uk == .none and ref_mag > 100.0) {
                out = v / 1000.0;
            }
        },
        .gpu_voltage => {
            if (uk == .volt) {
                out = v * 1000.0;
            } else if (uk == .none and ref_mag > 0.0 and ref_mag < 10.0) {
                out = v * 1000.0;
            }
        },
        .gpu_vram, .ram_used => {
            if (uk == .gb) {
                out = v * 1024.0;
            } else if (uk == .kb) {
                out = v / 1024.0;
            } else if (uk == .tb) {
                out = v * 1048576.0;
            } else if (uk == .byte) {
                out = v / 1048576.0;
            }
        },
    }
    if (!std.math.isFinite(out)) return std.math.nan(f64);
    return out;
}

// ---------------------------------------------------------------------------
// Timestamp parsing (local civil time -> UTC 100ns ticks since 1601)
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
    st: win.SYSTEMTIME,
};

const DateOrder = enum { auto, dmy, mdy };

const DateParts = struct { year: u32, month: u32, day: u32 };

fn parseU32Digits(s: []const u8) ?u32 {
    if (s.len == 0 or s.len > 6) return null;
    var v: u32 = 0;
    for (s) |c| {
        if (!isDigit(c)) return null;
        v = v * 10 + (c - '0');
    }
    return v;
}

fn parseDatePart(s_in: []const u8, order: DateOrder) ?DateParts {
    var s = trimSpace(s_in);
    while (s.len > 0 and (s[s.len - 1] == ',' or s[s.len - 1] == ';')) s = trimSpace(s[0 .. s.len - 1]);
    if (s.len == 0) return null;
    if (s.len == 8) {
        var alldig = true;
        for (s) |c| {
            if (!isDigit(c)) {
                alldig = false;
                break;
            }
        }
        if (alldig) {
            const y = parseU32Digits(s[0..4]) orelse return null;
            const m = parseU32Digits(s[4..6]) orelse return null;
            const d = parseU32Digits(s[6..8]) orelse return null;
            if (m < 1 or m > 12 or d < 1 or d > daysInMonth(m, y)) return null;
            return .{ .year = y, .month = m, .day = d };
        }
    }
    var sep: u8 = 0;
    for (s) |c| {
        if (c == '-' or c == '/' or c == '.') {
            sep = c;
            break;
        }
    }
    if (sep == 0) return null;
    var parts: [3][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, s, sep);
    while (it.next()) |p| {
        if (count >= 3) return null;
        parts[count] = p;
        count += 1;
    }
    if (count != 3) return null;
    const n0 = parseU32Digits(parts[0]) orelse return null;
    const n1 = parseU32Digits(parts[1]) orelse return null;
    var n2 = parseU32Digits(parts[2]) orelse return null;

    var year: u32 = 0;
    var month: u32 = 0;
    var day: u32 = 0;
    if (parts[0].len >= 4 or n0 > 31) {
        year = n0;
        month = n1;
        day = n2;
    } else {
        if (parts[2].len == 2 and n2 < 100) n2 += 2000;
        year = n2;
        const use_dmy = if (n0 > 12) true else if (n1 > 12) false else switch (order) {
            .dmy => true,
            .mdy => false,
            .auto => sep != '/',
        };
        if (use_dmy) {
            day = n0;
            month = n1;
        } else {
            month = n0;
            day = n1;
        }
    }
    if (year < 1970 or year > 9999) return null;
    if (month < 1 or month > 12) return null;
    if (day < 1 or day > daysInMonth(month, year)) return null;
    return .{ .year = year, .month = month, .day = day };
}

fn dateOrderHint(s_in: []const u8) u8 {
    var s = trimSpace(s_in);
    while (s.len > 0 and (s[s.len - 1] == ',' or s[s.len - 1] == ';')) s = trimSpace(s[0 .. s.len - 1]);
    if (s.len == 0) return 0;
    var sep: u8 = 0;
    for (s) |c| {
        if (c == '-' or c == '/' or c == '.') {
            sep = c;
            break;
        }
    }
    if (sep == 0) return 0;
    var parts: [3][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, s, sep);
    while (it.next()) |p| {
        if (count >= 3) return 0;
        parts[count] = p;
        count += 1;
    }
    if (count != 3) return 0;
    if (parts[0].len >= 4) return 0; // YMD
    const a = parseU32Digits(parts[0]) orelse return 0;
    const b = parseU32Digits(parts[1]) orelse return 0;
    if (a > 12 and a <= 31) return 1; // dmy
    if (b > 12 and b <= 31) return 2; // mdy
    return 0;
}

const TimeParts = struct { h: u32, m: u32, s: u32, frac7: u64 };

fn parseTimePart(s_in: []const u8) ?TimeParts {
    var s = trimSpace(s_in);
    while (s.len > 0 and (s[s.len - 1] == ',' or s[s.len - 1] == ';')) s = trimSpace(s[0 .. s.len - 1]);
    if (s.len == 0) return null;
    // Drop trailing timezone designators if present.
    if (s[s.len - 1] == 'Z' or s[s.len - 1] == 'z') s = trimSpace(s[0 .. s.len - 1]);
    if (std.mem.indexOfAny(u8, s, "+-")) |zp| {
        if (zp > 0) s = trimSpace(s[0..zp]);
    }
    var frac7: u64 = 0;
    var hms = s;
    if (std.mem.indexOfAny(u8, s, ".,")) |fp| {
        const frac = s[fp + 1 ..];
        if (frac.len == 0) return null;
        for (frac) |c| {
            if (!isDigit(c)) return null;
        }
        var k: usize = 0;
        while (k < frac.len and k < 7) : (k += 1) frac7 = frac7 * 10 + (frac[k] - '0');
        while (k < 7) : (k += 1) frac7 *= 10;
        hms = s[0..fp];
    }
    var parts: [3][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, hms, ':');
    while (it.next()) |p| {
        if (count >= 3) return null;
        parts[count] = p;
        count += 1;
    }
    if (count < 2) return null;
    const h = parseU32Digits(parts[0]) orelse return null;
    const m = parseU32Digits(parts[1]) orelse return null;
    const sec = if (count >= 3) (parseU32Digits(parts[2]) orelse return null) else 0;
    if (h > 23 or m > 59 or sec > 59) return null;
    return .{ .h = h, .m = m, .s = sec, .frac7 = frac7 };
}

fn parseDateTimeWithOrder(s_in: []const u8, order: DateOrder) ?ParsedTime {
    const s = trimSpace(s_in);
    if (s.len < 8) return null;
    var date_part = s;
    var time_part: []const u8 = "";
    var split_idx: ?usize = null;
    for (s, 0..) |c, i| {
        if (c == ' ' or c == '\t' or c == 'T' or c == 't') {
            split_idx = i;
            break;
        }
    }
    if (split_idx) |si| {
        date_part = trimSpace(s[0..si]);
        time_part = trimSpace(s[si + 1 ..]);
    }
    const dp = parseDatePart(date_part, order) orelse return null;
    var tp = TimeParts{ .h = 0, .m = 0, .s = 0, .frac7 = 0 };
    if (time_part.len > 0) {
        tp = parseTimePart(time_part) orelse return null;
    }
    const st = win.SYSTEMTIME{
        .wYear = @intCast(dp.year),
        .wMonth = @intCast(dp.month),
        .wDayOfWeek = 0,
        .wDay = @intCast(dp.day),
        .wHour = @intCast(tp.h),
        .wMinute = @intCast(tp.m),
        .wSecond = @intCast(tp.s),
        .wMilliseconds = @intCast(tp.frac7 / 10_000),
    };
    const base = win.localToUtcTicks(&st) orelse return null;
    return .{ .ticks = @as(i64, @intCast(base)) + @as(i64, @intCast(tp.frac7 % 10_000)), .st = st };
}

// ---------------------------------------------------------------------------
// Hardware log header detection / column picking
// ---------------------------------------------------------------------------

fn fieldAt(rec: Record, idx: usize) []const u8 {
    if (idx >= rec.len) return "";
    return trimSpace(rec[idx]);
}

fn findHardwareHeader(alloc: std.mem.Allocator, records: []const Record) !?usize {
    const limit = @min(records.len, 80);
    var r: usize = 0;
    while (r < limit) : (r += 1) {
        const rec = records[r];
        if (rec.len < 2) continue;
        var metrics: usize = 0;
        for (rec) |cell| {
            const info = try parseLabel(alloc, trimSpace(cell));
            if (classifyTarget(info) != null) metrics += 1;
        }
        if (metrics >= 1) return r;
    }
    return null;
}

fn columnHasData(records: []const Record, start: usize, col_idx: usize) bool {
    var r = start;
    while (r < records.len) : (r += 1) {
        const rec = records[r];
        if (col_idx >= rec.len) continue;
        const v = parseCsvNumber(rec[col_idx]);
        if (std.math.isFinite(v)) return true;
    }
    return false;
}

const TimeCols = struct {
    date: ?usize = null,
    time: ?usize = null,
    dt: ?usize = null,
};

fn detectTimeCols(alloc: std.mem.Allocator, header_rec: Record) !TimeCols {
    const bases = try alloc.alloc([]const u8, header_rec.len);
    for (header_rec, 0..) |cell, i| bases[i] = try normalizeLabel(alloc, trimSpace(cell));
    var tc = TimeCols{};
    // Exact names first so sensor labels like "Frame Time" cannot shadow the real Time column.
    for (bases, 0..) |base, i| {
        if (std.mem.eql(u8, base, "date")) {
            if (tc.date == null) tc.date = i;
        } else if (std.mem.eql(u8, base, "time")) {
            if (tc.time == null) tc.time = i;
        } else if (std.mem.eql(u8, base, "timestamp") or std.mem.eql(u8, base, "datetime") or std.mem.eql(u8, base, "date time")) {
            if (tc.dt == null) tc.dt = i;
        }
    }
    if (tc.date != null or tc.time != null or tc.dt != null) return tc;
    // Fallback: combined/labelled timestamp headers.
    for (bases, 0..) |base, i| {
        if ((hasWord(base, "date") and hasWord(base, "time")) or hasWord(base, "timestamp") or hasWord(base, "datetime")) {
            if (tc.dt == null) tc.dt = i;
        } else if (hasWord(base, "date")) {
            if (tc.date == null) tc.date = i;
        } else if (hasWord(base, "time")) {
            if (tc.time == null) tc.time = i;
        }
    }
    return tc;
}

fn detectHardwareDateOrder(records: []const Record, start: usize, tc: *const TimeCols) DateOrder {
    var saw_dmy = false;
    var saw_mdy = false;
    var consumed: usize = 0;
    var r = start;
    while (r < records.len and consumed < 500) : (r += 1) {
        const rec = records[r];
        if (rec.len == 0) continue;
        consumed += 1;
        var date_cell: []const u8 = "";
        if (tc.date) |di| {
            date_cell = fieldAt(rec, di);
        } else if (tc.dt) |di| {
            const full = fieldAt(rec, di);
            if (std.mem.indexOfAny(u8, full, " Tt")) |sp| date_cell = trimSpace(full[0..sp]) else date_cell = full;
        } else if (rec.len >= 1) {
            date_cell = trimSpace(rec[0]);
        }
        const h = dateOrderHint(date_cell);
        if (h == 1) saw_dmy = true else if (h == 2) saw_mdy = true;
        if (saw_dmy and saw_mdy) break;
    }
    if (saw_dmy and !saw_mdy) return .dmy;
    if (saw_mdy and !saw_dmy) return .mdy;
    return .auto;
}

fn parseHardwareRowTime(rec: Record, tc: *const TimeCols, order: DateOrder) ?ParsedTime {
    var buf: [160]u8 = undefined;
    if (tc.date) |di| {
        const d = fieldAt(rec, di);
        if (tc.time) |ti| {
            const t = fieldAt(rec, ti);
            if (d.len > 0 and t.len > 0 and d.len + 1 + t.len <= buf.len) {
                @memcpy(buf[0..d.len], d);
                buf[d.len] = ' ';
                @memcpy(buf[d.len + 1 ..][0..t.len], t);
                return parseDateTimeWithOrder(buf[0 .. d.len + 1 + t.len], order);
            }
        }
        if (d.len > 0) return parseDateTimeWithOrder(d, order);
        return null;
    }
    if (tc.dt) |di| {
        const v = fieldAt(rec, di);
        if (v.len > 0) return parseDateTimeWithOrder(v, order);
        return null;
    }
    if (rec.len == 0) return null;
    const f0 = fieldAt(rec, 0);
    if (rec.len >= 2) {
        const f1 = fieldAt(rec, 1);
        if (f0.len > 0 and f1.len > 0 and std.mem.indexOfScalar(u8, f1, ':') != null and f0.len + 1 + f1.len <= buf.len) {
            @memcpy(buf[0..f0.len], f0);
            buf[f0.len] = ' ';
            @memcpy(buf[f0.len + 1 ..][0..f1.len], f1);
            if (parseDateTimeWithOrder(buf[0 .. f0.len + 1 + f1.len], order)) |pt| return pt;
        }
    }
    if (f0.len > 0) return parseDateTimeWithOrder(f0, order);
    return null;
}

// ---------------------------------------------------------------------------
// Statistics helpers
// ---------------------------------------------------------------------------

fn percentileIndex(p: f64, n: usize) usize {
    const c = @ceil(p * @as(f64, @floatFromInt(n)));
    var i: i64 = @as(i64, @intFromFloat(c)) - 1;
    if (i < 0) i = 0;
    const ni: i64 = @intCast(n);
    if (i >= ni) i = ni - 1;
    return @intCast(i);
}

fn medianSorted(vals: []const f64) f64 {
    if (vals.len == 0) return 0;
    const n = vals.len;
    if ((n & 1) == 1) return vals[n / 2];
    return (vals[n / 2 - 1] + vals[n / 2]) / 2.0;
}

fn medianAbsFromRecords(alloc: std.mem.Allocator, records: []const Record, start: usize, col_idx: usize) !f64 {
    var vals = std.ArrayList(f64).init(alloc);
    var r = start;
    while (r < records.len) : (r += 1) {
        const rec = records[r];
        if (col_idx >= rec.len) continue;
        const v = parseCsvNumber(rec[col_idx]);
        if (std.math.isFinite(v)) try vals.append(@abs(v));
    }
    if (vals.items.len == 0) return 0;
    std.mem.sort(f64, vals.items, {}, std.sort.asc(f64));
    return medianSorted(vals.items);
}

// ---------------------------------------------------------------------------
// Hardware log import (Afterburner/RivaTuner, HWiNFO)
// ---------------------------------------------------------------------------

const SelectedCol = struct {
    spec: *const TargetSpec,
    col_idx: usize,
    uk: UnitKind,
    ref_mag: f64,
};

const HwRowRef = struct {
    t: i64,
    st: win.SYSTEMTIME,
    rec_idx: usize,
};

fn parseHardwareLog(alloc: std.mem.Allocator, path: []const u8, csv: *const CsvTable, fmt: Format, label_override: []const u8) !ImportResult {
    const header_idx = try findHardwareHeader(alloc, csv.records) orelse return error.UnsupportedFormat;
    const header_rec = csv.records[header_idx];
    const ncols = header_rec.len;
    const data_start = header_idx + 1;

    const ColClass = struct { target: ?Target, uk: UnitKind };
    var classes = try alloc.alloc(ColClass, ncols);
    for (header_rec, 0..) |cell, i| {
        const info = try parseLabel(alloc, trimSpace(cell));
        classes[i] = .{ .target = classifyTarget(info), .uk = info.uk };
    }

    var selected = std.ArrayList(SelectedCol).init(alloc);
    for (&target_specs) |*sp| {
        var ci: usize = 0;
        while (ci < ncols) : (ci += 1) {
            if (classes[ci].target == null or classes[ci].target.? != sp.target) continue;
            if (!columnHasData(csv.records, data_start, ci)) continue;
            const ref_mag = try medianAbsFromRecords(alloc, csv.records, data_start, ci);
            try selected.append(.{ .spec = sp, .col_idx = ci, .uk = classes[ci].uk, .ref_mag = ref_mag });
            break;
        }
    }
    if (selected.items.len == 0) return error.NoRecognizedColumns;

    const tc = try detectTimeCols(alloc, header_rec);
    const order = detectHardwareDateOrder(csv.records, data_start, &tc);

    var rows = std.ArrayList(HwRowRef).init(alloc);
    var skipped_rows: usize = 0;
    var ri: usize = data_start;
    while (ri < csv.records.len) : (ri += 1) {
        const rec = csv.records[ri];
        if (rec.len == 0) continue;
        const pt = parseHardwareRowTime(rec, &tc, order) orelse {
            skipped_rows += 1;
            continue;
        };
        try rows.append(.{ .t = pt.ticks, .st = pt.st, .rec_idx = ri });
    }
    if (rows.items.len == 0) return error.NoTimestampedRows;
    std.mem.sort(HwRowRef, rows.items, {}, struct {
        fn lt(_: void, a: HwRowRef, b: HwRowRef) bool {
            if (a.t != b.t) return a.t < b.t;
            return a.rec_idx < b.rec_idx;
        }
    }.lt);

    var samples_list = std.ArrayList(format.SampleRow).init(alloc);
    var tick_list = std.ArrayList(i64).init(alloc);
    var first_st: ?win.SYSTEMTIME = null;
    var tmp_vals: [32]f32 = undefined;
    for (rows.items) |row| {
        const rec = csv.records[row.rec_idx];
        var any = false;
        for (selected.items, 0..) |sel, si| {
            tmp_vals[si] = std.math.nan(f32);
            if (sel.col_idx >= rec.len) continue;
            const rawv = parseCsvNumber(rec[sel.col_idx]);
            if (!std.math.isFinite(rawv)) continue;
            const conv = convertValue(sel.spec.target, sel.uk, sel.ref_mag, rawv);
            if (!std.math.isFinite(conv)) continue;
            tmp_vals[si] = @floatCast(conv);
            any = true;
        }
        if (!any) {
            skipped_rows += 1;
            continue;
        }
        const vals = try alloc.alloc(f32, selected.items.len);
        @memcpy(vals, tmp_vals[0..selected.items.len]);
        if (first_st == null) first_st = row.st;
        try samples_list.append(.{ .t = 0, .v = vals });
        try tick_list.append(row.t);
    }
    if (samples_list.items.len == 0) return error.NoDataRows;

    const samples = try samples_list.toOwnedSlice();
    const start_ticks = tick_list.items[0];
    var i: usize = 0;
    while (i < samples.len) : (i += 1) {
        var tms: i64 = @divTrunc(tick_list.items[i] - start_ticks, ticks_per_ms);
        if (tms < 0) tms = 0;
        const tu: u32 = if (tms > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(tms);
        samples[i].t = tu;
    }
    const dur_ms = @as(f64, @floatFromInt(tick_list.items[tick_list.items.len - 1] - start_ticks)) / @as(f64, @floatFromInt(ticks_per_ms));

    // Median positive sampling interval.
    var diffs = std.ArrayList(f64).init(alloc);
    var di: usize = 1;
    while (di < tick_list.items.len) : (di += 1) {
        const d = tick_list.items[di] - tick_list.items[di - 1];
        if (d > 0) try diffs.append(@as(f64, @floatFromInt(d)) / @as(f64, @floatFromInt(ticks_per_ms)));
    }
    var interval_ms: f64 = 0;
    if (diffs.items.len > 0) {
        std.mem.sort(f64, diffs.items, {}, std.sort.asc(f64));
        interval_ms = medianSorted(diffs.items);
    }
    const rate_hz: f64 = if (interval_ms > 0) 1000.0 / interval_ms else 0;

    const columns = try alloc.alloc(format.Column, selected.items.len);
    for (selected.items, 0..) |sel, ci| {
        columns[ci] = .{
            .key = sel.spec.key,
            .label = sel.spec.label,
            .unit = sel.spec.unit,
            .decimals = sel.spec.decimals,
            .chart = sel.spec.chart,
            .color = sel.spec.color,
        };
    }

    const is_hwinfo = fmt == .hwinfo;
    const tool_display = if (is_hwinfo) "HWiNFO" else "Afterburner";
    const source = if (is_hwinfo) "hwinfo" else "msi-afterburner";
    const id_prefix = if (is_hwinfo) "hwinfo-" else "afterburner-";

    var label: []const u8 = undefined;
    if (label_override.len > 0) {
        label = try alloc.dupe(u8, label_override);
    } else {
        label = try std.fmt.allocPrint(alloc, "{s} log · {s}", .{ tool_display, fileStem(path) });
    }

    var notes_buf = std.ArrayList(u8).init(alloc);
    const nw = notes_buf.writer();
    try nw.print("{s} hardware log · {d} samples", .{ tool_display, samples.len });
    if (skipped_rows > 0) try nw.print(" · {d} rows skipped", .{skipped_rows});

    const st0 = first_st.?;
    const id_suffix = try std.fmt.allocPrint(alloc, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{ st0.wYear, st0.wMonth, st0.wDay, st0.wHour, st0.wMinute, st0.wSecond });
    const id = try std.fmt.allocPrint(alloc, "{s}{s}", .{ id_prefix, id_suffix });
    const started_buf = try alloc.alloc(u8, 64);
    const started_slice = win.formatRfc3339Local(st0, started_buf);
    const started_at = try alloc.dupe(u8, started_slice);

    const header = format.Header{
        .id = id,
        .label = label,
        .started_at = started_at,
        .source = source,
        .gpu = "",
        .gpu_vram_total_mb = 0,
        .duration_ms = dur_ms,
        .notes = notes_buf.items,
        .sampler = .{
            .interval_ms = interval_ms,
            .samples = @intCast(samples.len),
            .rate_hz = rate_hz,
        },
        .columns = columns,
        .stats = &.{},
    };
    return .{ .header = header, .samples = samples };
}

// ---------------------------------------------------------------------------
// Frame-time logs (PresentMon, CapFrameX CSV)
// ---------------------------------------------------------------------------

fn normColName(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    for (s) |c| {
        if (c < 0x80 and std.ascii.isAlphanumeric(c)) {
            try out.append(std.ascii.toLower(c));
        }
    }
    return out.toOwnedSlice();
}

fn isFrameTimeHeaderName(n: []const u8) bool {
    const names = [_][]const u8{
        "msbetweenpresents", "frametime", "frametimems", "msbetweendisplaychange",
        "frametimeavg", "avgframetime", "frametimes",
    };
    for (names) |x| {
        if (std.mem.eql(u8, n, x)) return true;
    }
    return false;
}

fn findFrameHeader(alloc: std.mem.Allocator, records: []const Record) !?usize {
    const limit = @min(records.len, 80);
    var r: usize = 0;
    while (r < limit) : (r += 1) {
        const rec = records[r];
        if (rec.len < 2) continue;
        var has_ft = false;
        for (rec) |cell| {
            const nm = try normColName(alloc, trimSpace(cell));
            if (isFrameTimeHeaderName(nm)) {
                has_ft = true;
                break;
            }
        }
        if (has_ft) return r;
    }
    return null;
}

fn frameFormatDetection(alloc: std.mem.Allocator, path: []const u8, csv: *const CsvTable, header_idx: usize) !Format {
    const header_rec = csv.records[header_idx];
    const is_capframex = pathMentions(path, "capframex") or std.mem.endsWith(u8, fileLeaf(path), ".cxcsv") or blk: {
        var found = false;
        const lim = @min(csv.records.len, 40);
        var r: usize = 0;
        while (r < lim and !found) : (r += 1) {
            for (csv.records[r]) |cell| {
                if (containsIgnoreCase(cell, "capframex")) {
                    found = true;
                    break;
                }
            }
        }
        break :blk found;
    };
    if (is_capframex) return .capframex;

    var pm_markers: usize = 0;
    for (header_rec) |cell| {
        const nm = try normColName(alloc, trimSpace(cell));
        const markers = [_][]const u8{
            "application", "processid", "swapchainaddress", "runtime", "presentruntime",
            "syncinterval", "presentflags", "allowstearing", "presentmode", "msinpresentapi",
            "msbetweenpresents", "msbetweendisplaychange", "msuntilrendercomplete",
            "msuntildisplayed", "msphotonlatency",
        };
        for (markers) |m| {
            if (std.mem.eql(u8, nm, m)) {
                pm_markers += 1;
                break;
            }
        }
    }
    if (pm_markers >= 2) return .presentmon;
    return .capframex;
}

fn findNamedCol(norms: []const []const u8, names: []const []const u8) ?usize {
    for (names) |name| {
        for (norms, 0..) |n, i| {
            if (std.mem.eql(u8, n, name)) return i;
        }
    }
    return null;
}

const TimeMode = enum { sec, ms, auto, synth };

fn frameTimeUnit(raw_cell: []const u8) UnitKind {
    const lower = trimSpace(raw_cell);
    // raw cell is small; use case-insensitive substring checks
    if (containsIgnoreCase(lower, "ms")) return .ms;
    if (containsIgnoreCase(lower, "[s]") or containsIgnoreCase(lower, "(s)") or containsIgnoreCase(lower, "sec") or containsIgnoreCase(lower, "second")) return .sec;
    if (containsIgnoreCase(lower, "us") or containsIgnoreCase(lower, "µs")) return .us;
    return .ms;
}

const Frame = struct {
    t_raw: f64,
    ft: f64,
    seq: usize,
};

const FrameMs = struct {
    t_ms: f64,
    ft: f64,
    seq: usize,
};

const FrameBin = struct {
    idx: i64,
    count: usize,
    sum_ft: f64,
    max_ft: f64,
};

fn parseFrameLog(alloc: std.mem.Allocator, path: []const u8, data: []const u8, csv: *const CsvTable, fmt: Format, label_override: []const u8) !ImportResult {
    const header_idx = try findFrameHeader(alloc, csv.records) orelse return error.UnsupportedFormat;
    const header_rec = csv.records[header_idx];
    const norms = try alloc.alloc([]const u8, header_rec.len);
    for (header_rec, 0..) |cell, i| norms[i] = try normColName(alloc, trimSpace(cell));
    const data_start = header_idx + 1;

    // Pick frame-time column: preference order, first candidate with positive data.
    const ft_names = [_][]const u8{ "msbetweenpresents", "frametime", "frametimems", "frametimes", "msbetweendisplaychange", "frametimeavg", "avgframetime" };
    var ft_idx_opt: ?usize = null;
    for (ft_names) |name| {
        for (norms, 0..) |n, i| {
            if (!std.mem.eql(u8, n, name)) continue;
            var has_pos = false;
            var r = data_start;
            while (r < csv.records.len) : (r += 1) {
                const rec = csv.records[r];
                if (i >= rec.len) continue;
                const v = parseCsvNumber(rec[i]);
                if (std.math.isFinite(v) and v > 0) {
                    has_pos = true;
                    break;
                }
            }
            if (has_pos) {
                ft_idx_opt = i;
                break;
            }
        }
        if (ft_idx_opt != null) break;
    }
    const ft_idx = ft_idx_opt orelse return error.NoFrameTimeData;
    const ft_uk = frameTimeUnit(header_rec[ft_idx]);

    const time_specs = [_]struct { names: []const []const u8, mode: TimeMode }{
        .{ .names = &[_][]const u8{ "timeinseconds", "timeinsec", "timesec", "times" }, .mode = .sec },
        .{ .names = &[_][]const u8{ "timeinms", "timems", "timemilliseconds" }, .mode = .ms },
        .{ .names = &[_][]const u8{ "time", "timestamp", "cpustarttime", "starttime", "timeinmicroseconds" }, .mode = .auto },
    };
    var time_idx: ?usize = null;
    var time_mode: TimeMode = .synth;
    for (time_specs) |ts| {
        if (findNamedCol(norms, ts.names)) |ti| {
            time_idx = ti;
            time_mode = ts.mode;
            break;
        }
    }

    const proc_names = [_][]const u8{ "application", "processname", "process", "app", "exe", "executable", "gamename" };
    const proc_idx = findNamedCol(norms, &proc_names);

    // First pass: pick dominant process by count of positive finite frame times.
    var counts = std.StringHashMap(usize).init(alloc);
    var skipped_bad_ft: usize = 0;
    var r: usize = data_start;
    while (r < csv.records.len) : (r += 1) {
        const rec = csv.records[r];
        if (rec.len == 0) continue;
        if (ft_idx >= rec.len) {
            skipped_bad_ft += 1;
            continue;
        }
        const ft = parseCsvNumber(rec[ft_idx]);
        if (!std.math.isFinite(ft) or ft <= 0) {
            skipped_bad_ft += 1;
            continue;
        }
        const app = if (proc_idx) |pi| fieldAt(rec, pi) else "";
        const gop = try counts.getOrPut(app);
        if (!gop.found_existing) gop.value_ptr.* = 1 else gop.value_ptr.* += 1;
    }
    if (counts.count() == 0) return error.NoFrameTimeData;
    var dominant: []const u8 = "";
    var dominant_count: usize = 0;
    var have_dom = false;
    var cit = counts.iterator();
    while (cit.next()) |e| {
        const app = e.key_ptr.*;
        const cnt = e.value_ptr.*;
        if (!have_dom or cnt > dominant_count or (cnt == dominant_count and std.mem.lessThan(u8, app, dominant))) {
            dominant = app;
            dominant_count = cnt;
            have_dom = true;
        }
    }

    // Second pass: collect frames for the dominant process.
    var frames = std.ArrayList(Frame).init(alloc);
    var skipped_time: usize = 0;
    var cum_ms: f64 = 0;
    var seq: usize = 0;
    r = data_start;
    while (r < csv.records.len) : (r += 1) {
        const rec = csv.records[r];
        if (rec.len == 0 or ft_idx >= rec.len) continue;
        const ft_raw = parseCsvNumber(rec[ft_idx]);
        if (!std.math.isFinite(ft_raw) or ft_raw <= 0) continue;
        const app = if (proc_idx) |pi| fieldAt(rec, pi) else "";
        if (!std.mem.eql(u8, app, dominant)) continue;
        const ft = if (ft_uk == .sec) ft_raw * 1000.0 else if (ft_uk == .us) ft_raw / 1000.0 else ft_raw;
        if (!std.math.isFinite(ft) or ft <= 0) continue;
        var t_raw: f64 = 0;
        if (time_idx) |ti| {
            if (ti >= rec.len) {
                skipped_time += 1;
                continue;
            }
            const tv = parseCsvNumber(rec[ti]);
            if (!std.math.isFinite(tv)) {
                skipped_time += 1;
                continue;
            }
            t_raw = tv;
        } else {
            t_raw = cum_ms;
            cum_ms += ft;
        }
        try frames.append(.{ .t_raw = t_raw, .ft = ft, .seq = seq });
        seq += 1;
    }
    if (frames.items.len == 0) return error.NoFrameTimeData;

    // Resolve time units (explicit header names, else compare timestamp deltas to frame times).
    var time_scale: f64 = 1.0;
    if (time_mode == .sec) {
        time_scale = 1000.0;
    } else if (time_mode == .ms or time_mode == .synth) {
        time_scale = 1.0;
    } else {
        var diffs = std.ArrayList(f64).init(alloc);
        var fi: usize = 1;
        while (fi < frames.items.len) : (fi += 1) {
            const d = frames.items[fi].t_raw - frames.items[fi - 1].t_raw;
            if (d > 0 and std.math.isFinite(d)) try diffs.append(d);
        }
        var ft_vals = std.ArrayList(f64).init(alloc);
        for (frames.items) |fr| try ft_vals.append(fr.ft);
        std.mem.sort(f64, ft_vals.items, {}, std.sort.asc(f64));
        const med_ft = medianSorted(ft_vals.items);
        if (diffs.items.len > 0) {
            std.mem.sort(f64, diffs.items, {}, std.sort.asc(f64));
            const med_diff = medianSorted(diffs.items);
            if (med_ft > 0 and med_diff > 0) {
                const ratio = med_diff / med_ft;
                if (ratio < 0.1) {
                    time_scale = 1000.0;
                } else if (ratio > 100.0) {
                    time_scale = 0.001;
                } else {
                    time_scale = 1.0;
                }
            } else if (med_diff > 0 and med_diff < 0.5) {
                time_scale = 1000.0;
            }
        }
    }

    var ms_frames = std.ArrayList(FrameMs).init(alloc);
    var t_min: f64 = std.math.inf(f64);
    for (frames.items) |fr| {
        const t_ms = fr.t_raw * time_scale;
        if (!std.math.isFinite(t_ms)) continue;
        try ms_frames.append(.{ .t_ms = t_ms, .ft = fr.ft, .seq = fr.seq });
        if (t_ms < t_min) t_min = t_ms;
    }
    if (ms_frames.items.len == 0) return error.NoFrameTimeData;
    std.mem.sort(FrameMs, ms_frames.items, {}, struct {
        fn lt(_: void, a: FrameMs, b: FrameMs) bool {
            if (a.t_ms != b.t_ms) return a.t_ms < b.t_ms;
            return a.seq < b.seq;
        }
    }.lt);

    // Aggregate into deterministic 100 ms bins.
    var bins = std.ArrayList(FrameBin).init(alloc);
    var cur_bin: i64 = -1;
    var cur_count: usize = 0;
    var cur_sum: f64 = 0;
    var cur_max: f64 = 0;
    for (ms_frames.items) |fr| {
        const rel = fr.t_ms - t_min;
        if (rel < 0) continue;
        const bf = @floor(rel / frame_bin_ms);
        if (!std.math.isFinite(bf) or bf < 0) continue;
        if (bf > 40_000_000.0) continue; // keep resulting u32 timestamps in range
        const bin: i64 = @intFromFloat(bf);
        if (bin != cur_bin) {
            if (cur_bin >= 0) {
                try bins.append(.{ .idx = cur_bin, .count = cur_count, .sum_ft = cur_sum, .max_ft = cur_max });
            }
            cur_bin = bin;
            cur_count = 0;
            cur_sum = 0;
            cur_max = 0;
        }
        cur_count += 1;
        cur_sum += fr.ft;
        if (fr.ft > cur_max) cur_max = fr.ft;
    }
    if (cur_bin >= 0) {
        try bins.append(.{ .idx = cur_bin, .count = cur_count, .sum_ft = cur_sum, .max_ft = cur_max });
    }
    if (bins.items.len == 0) return error.NoFrameTimeData;

    const frame_columns = [_]format.Column{
        .{ .key = "fps", .label = "FPS", .unit = "FPS", .decimals = 1, .chart = "Framerate", .color = "#5ec8ff" },
        .{ .key = "frame_ms", .label = "Avg frame time", .unit = "ms", .decimals = 2, .chart = "Frame time", .color = "#ffd166" },
        .{ .key = "frametime", .label = "Peak frame time", .unit = "ms", .decimals = 2, .chart = "Frame time", .color = "#ff6b5e" },
    };
    const columns = try alloc.dupe(format.Column, &frame_columns);

    const samples = try alloc.alloc(format.SampleRow, bins.items.len);
    for (bins.items, 0..) |b, bi| {
        const vals = try alloc.alloc(f32, columns.len);
        const nf: f64 = @floatFromInt(b.count);
        vals[0] = @floatCast(nf * 1000.0 / frame_bin_ms);
        vals[1] = @floatCast(b.sum_ft / nf);
        vals[2] = @floatCast(b.max_ft);
        const t64 = b.idx * frame_bin_ms_int;
        const tu: u32 = if (t64 < 0) 0 else if (t64 > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(t64);
        samples[bi] = .{ .t = tu, .v = vals };
    }
    const last_idx = bins.items[bins.items.len - 1].idx;
    const dur_ms = @as(f64, @floatFromInt(last_idx + 1)) * frame_bin_ms;

    // Frame-time statistics across all included frames.
    var ft_all = std.ArrayList(f64).init(alloc);
    var sum_ft_all: f64 = 0;
    for (ms_frames.items) |fr| {
        try ft_all.append(fr.ft);
        sum_ft_all += fr.ft;
    }
    const nframes = ft_all.items.len;
    std.mem.sort(f64, ft_all.items, {}, std.sort.asc(f64));
    const mean_ft = sum_ft_all / @as(f64, @floatFromInt(nframes));
    const p99 = ft_all.items[percentileIndex(0.99, nframes)];
    const p999 = ft_all.items[percentileIndex(0.999, nframes)];
    var stats_list = std.ArrayList(format.StatsEntry).init(alloc);
    try stats_list.append(.{ .key = "fpsAvgFrames", .value = 1000.0 / mean_ft });
    try stats_list.append(.{ .key = "fps1Low", .value = 1000.0 / p99 });
    try stats_list.append(.{ .key = "fps01Low", .value = 1000.0 / p999 });
    try stats_list.append(.{ .key = "frameP99Ms", .value = p99 });
    try stats_list.append(.{ .key = "frameP999Ms", .value = p999 });
    try stats_list.append(.{ .key = "frameCount", .value = @floatFromInt(nframes) });
    const stats_entries = try stats_list.toOwnedSlice();
    std.mem.sort(format.StatsEntry, stats_entries, {}, struct {
        fn lt(_: void, a: format.StatsEntry, b: format.StatsEntry) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    }.lt);

    const is_capframex = fmt == .capframex;
    const tool_display = if (is_capframex) "CapFrameX" else "PresentMon";
    const source = if (is_capframex) "capframex" else "presentmon";
    const id_prefix = if (is_capframex) "capframex-" else "presentmon-";

    var label: []const u8 = undefined;
    if (label_override.len > 0) {
        label = try alloc.dupe(u8, label_override);
    } else if (dominant.len > 0) {
        const pd = try displayProcessName(alloc, dominant);
        label = try std.fmt.allocPrint(alloc, "{s} · {s} log", .{ pd, tool_display });
    } else {
        label = try std.fmt.allocPrint(alloc, "{s} log · {s}", .{ tool_display, fileStem(path) });
    }

    var notes_buf = std.ArrayList(u8).init(alloc);
    const nw = notes_buf.writer();
    try nw.print("{s} frame log", .{tool_display});
    if (dominant.len > 0) try nw.print(" · process {s}", .{dominant});
    try nw.print(" · {d} frames · {d} ms bins", .{ nframes, frame_bin_ms_int });
    if (counts.count() > 1) try nw.print(" · {d} other process(es) ignored", .{counts.count() - 1});
    if (skipped_bad_ft > 0) try nw.print(" · {d} invalid frame rows skipped", .{skipped_bad_ft});
    if (skipped_time > 0) try nw.print(" · {d} invalid timestamps skipped", .{skipped_time});

    // Optional absolute epoch start timestamp (Unix seconds or milliseconds).
    var started_at: []const u8 = "";
    var epoch_st: ?win.SYSTEMTIME = null;
    if (t_min > 1.0e12 and t_min < 1.0e14) {
        const unix_sec_i: i64 = @intFromFloat(@floor(t_min / 1000.0));
        const ticks_i: i128 = (@as(i128, unix_sec_i) + 11644473600) * 10_000_000;
        if (ticks_i > 0 and ticks_i <= std.math.maxInt(u64)) {
            if (win.fileTimeToSysTime(@intCast(ticks_i))) |st_utc| {
                epoch_st = st_utc;
                const sbuf = try alloc.alloc(u8, 64);
                const ss = win.formatStartedAtUtc(st_utc, sbuf);
                started_at = try alloc.dupe(u8, ss);
            }
        }
    }

    var id_suffix: []const u8 = undefined;
    if (epoch_st) |est| {
        id_suffix = try std.fmt.allocPrint(alloc, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{ est.wYear, est.wMonth, est.wDay, est.wHour, est.wMinute, est.wSecond });
    } else {
        id_suffix = try contentHashHex(alloc, data, 12);
    }
    const id = try std.fmt.allocPrint(alloc, "{s}{s}", .{ id_prefix, id_suffix });

    const header = format.Header{
        .id = id,
        .label = label,
        .started_at = started_at,
        .source = source,
        .gpu = "",
        .gpu_vram_total_mb = 0,
        .duration_ms = dur_ms,
        .notes = notes_buf.items,
        .sampler = .{
            .interval_ms = frame_bin_ms,
            .samples = @intCast(samples.len),
            .rate_hz = 1000.0 / frame_bin_ms,
        },
        .columns = columns,
        .stats = stats_entries,
    };
    return .{ .header = header, .samples = samples };
}

// ---------------------------------------------------------------------------
// Format detection + public import entry point
// ---------------------------------------------------------------------------

fn containsCapFrameXInRecords(csv: *const CsvTable) bool {
    const lim = @min(csv.records.len, 40);
    var r: usize = 0;
    while (r < lim) : (r += 1) {
        for (csv.records[r]) |cell| {
            if (containsIgnoreCase(cell, "capframex")) return true;
        }
    }
    return false;
}

fn countNonFrameHardwareTargets(alloc: std.mem.Allocator, rec: Record) !usize {
    var count: usize = 0;
    for (rec) |cell| {
        const info = try parseLabel(alloc, trimSpace(cell));
        if (classifyTarget(info)) |target| {
            if (target != .fps and target != .frametime) count += 1;
        }
    }
    return count;
}

fn hardwareFormatFor(alloc: std.mem.Allocator, path: []const u8, header_rec: Record) !Format {
    if (pathMentions(path, "hwinfo") or pathMentions(path, "afterburner") or pathMentions(path, "rtss") or pathMentions(path, "rivatuner") or pathMentions(path, "msi")) {
        if (pathMentions(path, "hwinfo")) return .hwinfo;
        return .afterburner;
    }
    // Bracketed/parenthesised units in headers are the HWiNFO convention.
    for (header_rec) |cell| {
        const info = try parseLabel(alloc, trimSpace(cell));
        if (info.uk != .none) return .hwinfo;
    }
    return .afterburner;
}

fn detectFormat(alloc: std.mem.Allocator, path: []const u8, csv: *const CsvTable) !Format {
    const frame_idx = try findFrameHeader(alloc, csv.records);
    const hw_idx = try findHardwareHeader(alloc, csv.records);
    // Some hardware monitor logs (notably Afterburner/RivaTuner) include a
    // Framerate/Frametime column alongside GPU/CPU sensors. Only treat a file
    // as a frame-time log when its header has no non-frame hardware sensors.
    if (hw_idx) |hidx| {
        if (try countNonFrameHardwareTargets(alloc, csv.records[hidx]) > 0) {
            return try hardwareFormatFor(alloc, path, csv.records[hidx]);
        }
    }
    if (frame_idx) |hidx| return try frameFormatDetection(alloc, path, csv, hidx);
    if (hw_idx) |hidx| return try hardwareFormatFor(alloc, path, csv.records[hidx]);
    return error.UnsupportedFormat;
}

pub fn importFile(alloc: std.mem.Allocator, path: []const u8, fmt: Format, label_override: []const u8) !ImportResult {
    const data = std.fs.cwd().readFileAlloc(alloc, path, max_file_bytes) catch |e| return e;
    if (data.len == 0) return error.EmptyFile;

    var probe: []const u8 = data;
    if (probe.len >= 3 and probe[0] == 0xEF and probe[1] == 0xBB and probe[2] == 0xBF) probe = probe[3..];
    probe = std.mem.trimLeft(u8, probe, " \t\r\n");
    if (probe.len > 0 and (probe[0] == '{' or probe[0] == '[')) {
        const capfx = fmt == .capframex or (fmt == .auto and (pathMentions(path, "capframex") or containsIgnoreCase(probe[0..@min(probe.len, 4096)], "capframex")));
        if (capfx) return error.CapFrameXJsonUnsupported;
        return error.UnsupportedFormat;
    }

    const csv = try parseCsv(alloc, data);
    if (csv.records.len == 0) return error.UnsupportedFormat;
    const chosen: Format = switch (fmt) {
        .auto => try detectFormat(alloc, path, &csv),
        else => fmt,
    };
    switch (chosen) {
        .afterburner => return parseHardwareLog(alloc, path, &csv, .afterburner, label_override),
        .hwinfo => return parseHardwareLog(alloc, path, &csv, .hwinfo, label_override),
        .presentmon => return parseFrameLog(alloc, path, data, &csv, .presentmon, label_override),
        .capframex => return parseFrameLog(alloc, path, data, &csv, .capframex, label_override),
        .auto => return error.UnsupportedFormat,
    }
}

// ---------------------------------------------------------------------------
// Sanitized export
// ---------------------------------------------------------------------------

pub const SanitizeResult = struct {
    output: []const u8,
    id: []const u8,
    bytes: usize,
    samples: usize,
};

fn stripDotSlash(s_in: []const u8) []const u8 {
    var s = s_in;
    while (s.len >= 2 and s[0] == '.' and (s[1] == '\\' or s[1] == '/')) s = s[2..];
    return s;
}

fn pathsEqual(a_in: []const u8, b_in: []const u8) bool {
    const a = stripDotSlash(a_in);
    const b = stripDotSlash(b_in);
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        const na = if (ca == '/') '\\' else std.ascii.toLower(ca);
        const nb = if (cb == '/') '\\' else std.ascii.toLower(cb);
        if (na != nb) return false;
    }
    return true;
}

fn pathsReferToSameFile(alloc: std.mem.Allocator, a: []const u8, b: []const u8) bool {
    if (pathsEqual(a, b)) return true;
    // Both paths can only refer to an existing file if the output exists; input does.
    const ra = std.fs.cwd().realpathAlloc(alloc, a) catch return false;
    const rb = std.fs.cwd().realpathAlloc(alloc, b) catch return false;
    return pathsEqual(ra, rb);
}

fn defaultSharedPath(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var slash_idx: ?usize = null;
    var i: usize = input.len;
    while (i > 0) {
        i -= 1;
        if (input[i] == '\\' or input[i] == '/') {
            slash_idx = i;
            break;
        }
    }
    const dir_end: usize = if (slash_idx) |s| s + 1 else 0;
    const leaf = input[dir_end..];
    var stem_end: usize = leaf.len;
    var j: usize = leaf.len;
    while (j > 0) {
        j -= 1;
        if (leaf[j] == '.') {
            if (j > 0) stem_end = j;
            break;
        }
    }
    return std.fmt.allocPrint(alloc, "{s}{s}.shared.pols", .{ input[0..dir_end], leaf[0..stem_end] });
}

fn dirnamePart(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfAny(u8, path, "\\/")) |p| return path[0..p];
    return "";
}

fn redactStartedAt(alloc: std.mem.Allocator, started: []const u8) ![]const u8 {
    // Keep date-only (YYYY-MM-DD); drop time-of-day and offset. Anything not
    // starting with an ISO date is cleared entirely.
    if (started.len >= 10 and
        isDigit(started[0]) and isDigit(started[1]) and isDigit(started[2]) and isDigit(started[3]) and
        started[4] == '-' and isDigit(started[5]) and isDigit(started[6]) and started[7] == '-' and
        isDigit(started[8]) and isDigit(started[9]))
    {
        return alloc.dupe(u8, started[0..10]);
    }
    return alloc.dupe(u8, "");
}

pub fn sanitizeFile(alloc: std.mem.Allocator, input_path: []const u8, out_opt: ?[]const u8, label_opt: ?[]const u8, force: bool) !SanitizeResult {
    const data = std.fs.cwd().readFileAlloc(alloc, input_path, max_file_bytes) catch |e| return e;
    const npf = format.parseNpf(alloc, data) catch |e| return e;

    const out_path: []const u8 = if (out_opt) |o| (if (o.len > 0) try alloc.dupe(u8, o) else try defaultSharedPath(alloc, input_path)) else try defaultSharedPath(alloc, input_path);
    if (pathsReferToSameFile(alloc, input_path, out_path)) return error.InputIsOutput;
    if (win.pathExistsW(out_path) and !force) return error.OutputExists;

    const id_hex = try contentHashHex(alloc, data, 16);
    const new_id = try std.fmt.allocPrint(alloc, "shared-{s}", .{id_hex});
    const new_label = if (label_opt) |l| try alloc.dupe(u8, l) else try alloc.dupe(u8, "Shared run");
    const new_started = try redactStartedAt(alloc, npf.header.started_at);

    var h = npf.header;
    h.id = new_id;
    h.label = new_label;
    h.notes = "";
    h.started_at = new_started;

    const nc = npf.num_cols;
    const samples = try alloc.alloc(format.SampleRow, npf.count);
    var si: usize = 0;
    while (si < npf.count) : (si += 1) {
        samples[si] = .{
            .t = npf.times[si],
            .v = npf.values[si * nc .. (si + 1) * nc],
        };
    }
    const raw = try format.encodeNpf(alloc, h, samples);

    const dp = dirnamePart(out_path);
    if (dp.len > 0) std.fs.cwd().makePath(dp) catch return error.Io;
    const tmp = try std.fmt.allocPrint(alloc, "{s}.tmp", .{out_path});
    {
        const f = std.fs.cwd().createFile(tmp, .{ .truncate = true }) catch return error.Io;
        defer f.close();
        f.writeAll(raw) catch return error.Io;
    }
    if (win.pathExistsW(out_path)) {
        std.fs.cwd().deleteFile(out_path) catch return error.Io;
    }
    std.fs.cwd().rename(tmp, out_path) catch return error.Io;

    return .{
        .output = out_path,
        .id = new_id,
        .bytes = raw.len,
        .samples = npf.count,
    };
}

// ---------------------------------------------------------------------------
// CLI commands
// ---------------------------------------------------------------------------

fn errorMessage(e: anyerror) []const u8 {
    return switch (e) {
        error.UnsupportedFormat => "unsupported input format (expected Afterburner/RivaTuner, HWiNFO, PresentMon or CapFrameX CSV)",
        error.CapFrameXJsonUnsupported => "CapFrameX JSON captures are not supported; export the capture as CSV from CapFrameX",
        error.NoRecognizedColumns => "no recognized telemetry columns found in the CSV header",
        error.NoTimestampedRows => "no rows with valid timestamps found",
        error.NoFrameTimeData => "no usable positive frame times found",
        error.NoDataRows => "no data rows with numeric values found",
        error.EmptyFile => "input file is empty",
        error.NotPols => "not a Pols recording (expected POLS/NPF1 magic)",
        error.UnsupportedVersion => "unsupported recording version",
        error.Corrupt => "corrupt recording",
        error.InputIsOutput => "refusing to overwrite the input file",
        error.OutputExists => "output file already exists (use -force to overwrite)",
        error.FileNotFound => "file not found",
        error.AccessDenied => "access denied",
        error.Io => "I/O error",
        else => @errorName(e),
    };
}

pub fn importCmd(alloc: std.mem.Allocator, args: []const []const u8) u8 {
    var file: []const u8 = "";
    var data_dir: []const u8 = "";
    var format_str: []const u8 = "auto";
    var label: []const u8 = "";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            hub.printUsage();
            return 0;
        } else if (std.mem.eql(u8, a, "-data") or std.mem.eql(u8, a, "--data")) {
            if (i + 1 >= args.len) {
                win.eprint("flag needs an argument: -data\n", .{});
                return 2;
            }
            i += 1;
            data_dir = args[i];
        } else if (std.mem.startsWith(u8, a, "-data=")) {
            data_dir = a["-data=".len..];
        } else if (std.mem.startsWith(u8, a, "--data=")) {
            data_dir = a["--data=".len..];
        } else if (std.mem.eql(u8, a, "-format") or std.mem.eql(u8, a, "--format")) {
            if (i + 1 >= args.len) {
                win.eprint("flag needs an argument: -format\n", .{});
                return 2;
            }
            i += 1;
            format_str = args[i];
        } else if (std.mem.startsWith(u8, a, "-format=")) {
            format_str = a["-format=".len..];
        } else if (std.mem.startsWith(u8, a, "--format=")) {
            format_str = a["--format=".len..];
        } else if (std.mem.eql(u8, a, "-label") or std.mem.eql(u8, a, "--label")) {
            if (i + 1 >= args.len) {
                win.eprint("flag needs an argument: -label\n", .{});
                return 2;
            }
            i += 1;
            label = args[i];
        } else if (std.mem.startsWith(u8, a, "-label=")) {
            label = a["-label=".len..];
        } else if (std.mem.startsWith(u8, a, "--label=")) {
            label = a["--label=".len..];
        } else if (a.len > 0 and a[0] == '-') {
            win.eprint("flag provided but not defined: {s}\n", .{a});
            return 2;
        } else if (file.len == 0) {
            file = a;
        } else {
            win.eprint("unexpected argument: {s}\n", .{a});
            return 2;
        }
    }
    if (file.len == 0) {
        win.eprint("usage: pols import <file> [-format auto|afterburner|hwinfo|presentmon|capframex] [-label text] [-data dir]\n", .{});
        return 2;
    }
    const fmt = parseFormat(format_str) orelse {
        win.eprint("invalid -format: {s} (expected auto, afterburner, hwinfo, presentmon or capframex)\n", .{format_str});
        return 2;
    };
    if (data_dir.len == 0) data_dir = hub.defaultDataDir(alloc);

    const res = importFile(alloc, file, fmt, label) catch |e| {
        win.eprint("import failed: {s}\n", .{errorMessage(e)});
        return 1;
    };
    const raw = format.encodeNpf(alloc, res.header, res.samples) catch {
        win.eprint("encode failed\n", .{});
        return 1;
    };
    const n = format.parseNpf(alloc, raw) catch {
        win.eprint("encode failed\n", .{});
        return 1;
    };
    const runs_dir = std.fs.path.join(alloc, &.{ data_dir, "runs" }) catch return 1;
    const h = hub.Hub{ .runs_dir = runs_dir };
    const saved = hub.saveNpf(alloc, &h, &n, raw) catch |e| {
        win.eprint("save failed: {s}\n", .{errorMessage(e)});
        return 1;
    };
    var out = std.ArrayList(u8).init(alloc);
    format.writeRunInfoJson(out.writer(), saved.info) catch {};
    const pretty = format.prettyJson(alloc, out.items) catch out.items;
    win.print("{s}\n", .{pretty});
    win.print("run saved in {s}\n", .{saved.path});
    return 0;
}

pub fn sanitizeCmd(alloc: std.mem.Allocator, args: []const []const u8) u8 {
    var file: []const u8 = "";
    var out_opt: ?[]const u8 = null;
    var label_opt: ?[]const u8 = null;
    var force = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            hub.printUsage();
            return 0;
        } else if (std.mem.eql(u8, a, "-force") or std.mem.eql(u8, a, "--force")) {
            force = true;
        } else if (std.mem.eql(u8, a, "-out") or std.mem.eql(u8, a, "--out")) {
            if (i + 1 >= args.len) {
                win.eprint("flag needs an argument: -out\n", .{});
                return 2;
            }
            i += 1;
            out_opt = args[i];
        } else if (std.mem.startsWith(u8, a, "-out=")) {
            out_opt = a["-out=".len..];
        } else if (std.mem.startsWith(u8, a, "--out=")) {
            out_opt = a["--out=".len..];
        } else if (std.mem.eql(u8, a, "-label") or std.mem.eql(u8, a, "--label")) {
            if (i + 1 >= args.len) {
                win.eprint("flag needs an argument: -label\n", .{});
                return 2;
            }
            i += 1;
            label_opt = args[i];
        } else if (std.mem.startsWith(u8, a, "-label=")) {
            label_opt = a["-label=".len..];
        } else if (std.mem.startsWith(u8, a, "--label=")) {
            label_opt = a["--label=".len..];
        } else if (a.len > 0 and a[0] == '-') {
            win.eprint("flag provided but not defined: {s}\n", .{a});
            return 2;
        } else if (file.len == 0) {
            file = a;
        } else {
            win.eprint("unexpected argument: {s}\n", .{a});
            return 2;
        }
    }
    if (file.len == 0) {
        win.eprint("usage: pols sanitize <file> [-out path] [-label text] [-force]\n", .{});
        return 2;
    }
    const res = sanitizeFile(alloc, file, out_opt, label_opt, force) catch |e| {
        win.eprint("sanitize failed: {s}\n", .{errorMessage(e)});
        return 1;
    };
    var out = std.ArrayList(u8).init(alloc);
    const w = out.writer();
    w.writeByte('{') catch {};
    w.writeAll("\"output\":") catch {};
    format.writeJsonString(w, res.output) catch {};
    w.writeAll(",\"id\":") catch {};
    format.writeJsonString(w, res.id) catch {};
    w.print(",\"bytes\":{d}", .{res.bytes}) catch {};
    w.print(",\"samples\":{d}", .{res.samples}) catch {};
    w.writeAll(",\"redactions\":[\"id\",\"label\",\"notes\",\"startedAt\"]}") catch {};
    const pretty = format.prettyJson(alloc, out.items) catch out.items;
    win.print("{s}\n", .{pretty});
    return 0;
}
