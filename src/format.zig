// Pols recording format (POLS / legacy NPF1), header JSON, summaries and report HTML.
const std = @import("std");
const json = std.json;

pub const pols_magic = "POLS";
pub const legacy_magic = "NPF1";
pub const npf_version: u16 = 1;
pub const pols_ext = ".pols";
pub const legacy_ext = ".npf";

pub const report_template: []const u8 = @embedFile("report.html");

pub const Column = struct {
    key: []const u8 = "",
    label: []const u8 = "",
    unit: []const u8 = "",
    decimals: ?i32 = null,
    chart: []const u8 = "",
    color: []const u8 = "",
};

pub const Sampler = struct {
    interval_ms: f64 = 0,
    samples: i64 = 0,
    rate_hz: f64 = 0,
};

pub const StatsEntry = struct {
    key: []const u8,
    value: f64,
};

pub const Header = struct {
    id: []const u8 = "",
    label: []const u8 = "",
    started_at: []const u8 = "",
    source: []const u8 = "",
    game_id: []const u8 = "",
    game_exe: []const u8 = "",
    gpu: []const u8 = "",
    gpu_vram_total_mb: f64 = 0,
    duration_ms: f64 = 0,
    notes: []const u8 = "",
    sampler: Sampler = .{},
    columns: []const Column = &.{},
    stats: []StatsEntry = &.{},
};

pub const SampleRow = struct {
    t: u32,
    v: []f32,
};

pub const NPF = struct {
    header: Header,
    header_raw: []u8,
    num_cols: usize,
    count: usize,
    times: []u32,
    values: []f32, // count * num_cols, NaN = missing
};

pub const SniffError = error{
    NotPols,
    UnsupportedVersion,
    Corrupt,
    OutOfMemory,
};

// ---------------------------------------------------------------------------
// Number formatting
// ---------------------------------------------------------------------------

const fformat = std.fmt.format_float;
// Full pow5 lookup tables are ~12 KB larger than the ReleaseSmall tables but
// noticeably faster for report rendering (hot path: every sample × column).
const f32_decimal_tables = &fformat.Backend64_TablesFull;

fn u32Digits(buf: *[10]u8, value: u32) []const u8 {
    var tmp: [10]u8 = undefined;
    var n: usize = 0;
    var x = value;
    while (true) {
        tmp[n] = '0' + @as(u8, @intCast(x % 10));
        n += 1;
        x /= 10;
        if (x == 0) break;
    }
    var i: usize = 0;
    while (i < n) : (i += 1) buf[i] = tmp[n - 1 - i];
    return buf[0..n];
}

/// Format an f32 like Go's strconv.FormatFloat(v, 'g', -1, 32) into `buf`,
/// returning the written slice. Does one Ryu conversion and writes the digits
/// directly (no generic formatter machinery).
pub fn formatG32(buf: *[64]u8, v: f32) []const u8 {
    if (!std.math.isFinite(v)) {
        @memcpy(buf[0..4], "null");
        return buf[0..4];
    }
    if (v == 0) {
        buf[0] = '0';
        return buf[0..1];
    }
    const bits: u32 = @bitCast(v);
    const has_explicit_leading_bit = comptime std.math.floatMantissaBits(f32) - std.math.floatFractionalBits(f32) != 0;
    const d = fformat.binaryToDecimal(
        u64,
        @as(u64, bits),
        std.math.floatMantissaBits(f32),
        std.math.floatExponentBits(f32),
        has_explicit_leading_bit,
        f32_decimal_tables,
    );

    // Extract the shortest round-trip decimal digits.
    var digits: [10]u8 = undefined;
    var olength: u32 = 0;
    {
        var x = d.mantissa;
        while (true) {
            olength += 1;
            x /= 10;
            if (x == 0) break;
        }
        x = d.mantissa;
        var k: usize = olength;
        while (k > 0) {
            k -= 1;
            digits[k] = '0' + @as(u8, @intCast(x % 10));
            x /= 10;
        }
    }
    const exp: i32 = d.exponent + @as(i32, @intCast(olength)) - 1;

    var index: usize = 0;
    if (d.sign) {
        buf[0] = '-';
        index = 1;
    }

    if (exp < -4 or exp >= 6) {
        // Scientific: d[.ddd]e±XX
        buf[index] = digits[0];
        index += 1;
        if (olength > 1) {
            buf[index] = '.';
            index += 1;
            @memcpy(buf[index..][0 .. olength - 1], digits[1..olength]);
            index += olength - 1;
        }
        buf[index] = 'e';
        index += 1;
        var e = exp;
        if (e < 0) {
            buf[index] = '-';
            index += 1;
            e = -e;
        } else {
            buf[index] = '+';
            index += 1;
        }
        var ebuf: [10]u8 = undefined;
        const es = u32Digits(&ebuf, @intCast(e));
        if (es.len < 2) {
            buf[index] = '0';
            index += 1;
        }
        @memcpy(buf[index..][0..es.len], es);
        index += es.len;
    } else {
        // Fixed decimal.
        const dp_offset: i32 = d.exponent + @as(i32, @intCast(olength));
        if (dp_offset <= 0) {
            buf[index] = '0';
            buf[index + 1] = '.';
            index += 2;
            const zeros: usize = @intCast(-dp_offset);
            @memset(buf[index..][0..zeros], '0');
            index += zeros;
            @memcpy(buf[index..][0..olength], digits[0..olength]);
            index += olength;
        } else {
            const dp: usize = @intCast(dp_offset);
            if (dp >= olength) {
                @memcpy(buf[index..][0..olength], digits[0..olength]);
                index += olength;
                const zeros = dp - olength;
                if (zeros > 0) {
                    @memset(buf[index..][0..zeros], '0');
                    index += zeros;
                }
            } else {
                @memcpy(buf[index..][0..dp], digits[0..dp]);
                index += dp;
                buf[index] = '.';
                index += 1;
                @memcpy(buf[index..][0 .. olength - dp], digits[dp..olength]);
                index += olength - dp;
            }
        }
    }
    return buf[0..index];
}

/// Format an f32 like Go's strconv.FormatFloat(v, 'g', -1, 32) (used by hub report payload).
pub fn writeG32(w: anytype, v: f32) !void {
    var buf: [64]u8 = undefined;
    try w.writeAll(formatG32(&buf, v));
}

/// Format an f64 like Go's encoding/json (used for API responses).
pub fn writeJsonF64(w: anytype, v: f64) !void {
    if (!std.math.isFinite(v)) {
        try w.writeAll("null");
        return;
    }
    if (v == 0) {
        try w.writeAll("0");
        return;
    }
    const abs = @abs(v);
    if (abs < 1e-6 or abs >= 1e21) {
        var buf: [64]u8 = undefined;
        const sci = std.fmt.bufPrint(&buf, "{e}", .{v}) catch unreachable;
        const epos = std.mem.indexOfScalar(u8, sci, 'e').?;
        try w.writeAll(sci[0..epos]);
        try w.writeByte('e');
        var exp = std.fmt.parseInt(i32, sci[epos + 1 ..], 10) catch 0;
        if (exp < 0) {
            try w.writeByte('-');
            exp = -exp;
        } else {
            try w.writeByte('+');
        }
        try w.print("{d}", .{exp});
    } else {
        try w.print("{d}", .{v});
    }
}

pub fn writeSciExact(w: anytype, v: f64) !void {
    // Generic e-notation as used in JSON for header floats (Go uses shortest round-trip 'g').
    try writeJsonF64(w, v);
}

/// JSON number for header fields (Go encoding/json float64 rules).
pub fn writeHeaderNum(w: anytype, v: f64) !void {
    try writeJsonF64(w, v);
}

pub fn writeJsonString(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == 0xE2 and i + 2 < s.len and s[i + 1] == 0x80 and (s[i + 2] == 0xA8 or s[i + 2] == 0xA9)) {
            try w.writeAll(if (s[i + 2] == 0xA8) "\\u2028" else "\\u2029");
            i += 3;
            continue;
        }
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            '<' => try w.writeAll("\\u003c"),
            '>' => try w.writeAll("\\u003e"),
            '&' => try w.writeAll("\\u0026"),
            else => {
                if (c < 0x20) {
                    try w.print("\\u{x:0>4}", .{c});
                } else {
                    try w.writeByte(c);
                }
            },
        }
        i += 1;
    }
    try w.writeByte('"');
}

/// Serialize a std.json.Value the way Go's json.Marshal does: sorted object
/// keys, HTML-safe escaping, and Go-compatible float formatting.
pub fn writeJsonValueGo(w: anytype, v: std.json.Value, allocator: std.mem.Allocator) !void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| try writeJsonF64(w, f),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try writeJsonString(w, s),
        .array => |a| {
            try w.writeByte('[');
            for (a.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try writeJsonValueGo(w, item, allocator);
            }
            try w.writeByte(']');
        },
        .object => |o| {
            try w.writeByte('{');
            const keys = try allocator.alloc([]const u8, o.count());
            var ki: usize = 0;
            var it = o.iterator();
            while (it.next()) |e| : (ki += 1) keys[ki] = e.key_ptr.*;
            std.mem.sort([]const u8, keys, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lt);
            for (keys, 0..) |k, i| {
                if (i > 0) try w.writeByte(',');
                try writeJsonString(w, k);
                try w.writeByte(':');
                try writeJsonValueGo(w, o.get(k).?, allocator);
            }
            try w.writeByte('}');
        },
    }
}

// ---------------------------------------------------------------------------
// JSON helpers
// ---------------------------------------------------------------------------
fn jstr(obj: json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn jf64(obj: json.ObjectMap, key: []const u8) f64 {
    const v = obj.get(key) orelse return 0;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
}

fn jf64Opt(obj: json.ObjectMap, key: []const u8) ?f64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

fn ji64(obj: json.ObjectMap, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return switch (v) {
        .integer => |i| i,
        .float => |f| std.math.lossyCast(i64, f),
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch 0,
        else => 0,
    };
}

fn jdecimals(obj: json.ObjectMap) ?i32 {
    const v = obj.get("decimals") orelse return null;
    return switch (v) {
        .integer => |i| std.math.lossyCast(i32, i),
        .float => |f| std.math.lossyCast(i32, f),
        .number_string => |s| std.fmt.parseInt(i32, s, 10) catch null,
        else => null,
    };
}

/// Copy valid UTF-8 through unchanged and replace each invalid byte/sequence
/// with U+FFFD, mirroring Go's JSON decoder leniency.
fn sanitizeUtf8(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < input.len) {
        const len = std.unicode.utf8ByteSequenceLength(input[i]) catch {
            try out.appendSlice("\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + len <= input.len) {
            if (std.unicode.utf8Decode(input[i .. i + len])) |_| {
                try out.appendSlice(input[i .. i + len]);
                i += len;
                continue;
            } else |_| {}
        }
        try out.appendSlice("\u{FFFD}");
        i += 1;
    }
    return out.toOwnedSlice();
}

/// Strip whitespace outside strings from JSON text, like Go's json.Compact.
pub fn compactJson(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    var in_str = false;
    var esc = false;
    for (input) |b| {
        if (in_str) {
            try out.append(b);
            if (esc) {
                esc = false;
            } else if (b == '\\') {
                esc = true;
            } else if (b == '"') {
                in_str = false;
            }
        } else {
            switch (b) {
                '"' => {
                    in_str = true;
                    try out.append(b);
                },
                ' ', '\t', '\n', '\r' => {},
                else => try out.append(b),
            }
        }
    }
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Parse / encode recordings
// ---------------------------------------------------------------------------
pub fn parseNpf(allocator: std.mem.Allocator, data: []const u8) SniffError!NPF {
    if (data.len < 20) return error.NotPols;
    const magic = data[0..4];
    if (!std.mem.eql(u8, magic, pols_magic) and !std.mem.eql(u8, magic, legacy_magic)) return error.NotPols;
    const ver = std.mem.readInt(u16, data[4..6], .little);
    if (ver != npf_version) return error.UnsupportedVersion;
    const header_len: usize = std.mem.readInt(u32, data[8..12], .little);
    const count: usize = std.mem.readInt(u32, data[12..16], .little);
    const num_cols: usize = std.mem.readInt(u16, data[16..18], .little);
    if (header_len == 0 or 20 + header_len > data.len) return error.Corrupt;
    const raw_slice = data[20 .. 20 + header_len];
    const src_slice = if (std.unicode.utf8ValidateSlice(raw_slice)) raw_slice else (sanitizeUtf8(allocator, raw_slice) catch return error.OutOfMemory);
    const raw = compactJson(allocator, src_slice) catch return error.OutOfMemory;

    const parsed = json.parseFromSliceLeaky(json.Value, allocator, raw, .{ .duplicate_field_behavior = .use_last }) catch return error.Corrupt;
    if (parsed != .object) return error.Corrupt;
    const obj = parsed.object;

    var header = Header{};
    header.id = jstr(obj, "id") orelse "";
    header.label = jstr(obj, "label") orelse "";
    header.started_at = jstr(obj, "startedAt") orelse "";
    header.source = jstr(obj, "source") orelse "";
    header.game_id = jstr(obj, "gameId") orelse "";
    header.game_exe = jstr(obj, "gameExe") orelse "";
    header.gpu = jstr(obj, "gpu") orelse "";
    header.gpu_vram_total_mb = jf64(obj, "gpuVramTotalMB");
    header.duration_ms = jf64(obj, "durationMs");
    header.notes = jstr(obj, "notes") orelse "";
    if (obj.get("sampler")) |sv| {
        if (sv == .object) {
            const so = sv.object;
            header.sampler = .{
                .interval_ms = jf64(so, "intervalMs"),
                .samples = ji64(so, "samples"),
                .rate_hz = jf64(so, "rateHz"),
            };
        }
    }
    if (obj.get("columns")) |cv| {
        if (cv == .array) {
            const arr = cv.array.items;
            var cols = allocator.alloc(Column, arr.len) catch return error.OutOfMemory;
            for (arr, 0..) |c, i| {
                if (c == .object) {
                    const co = c.object;
                    cols[i] = .{
                        .key = jstr(co, "key") orelse "",
                        .label = jstr(co, "label") orelse "",
                        .unit = jstr(co, "unit") orelse "",
                        .decimals = jdecimals(co),
                        .chart = jstr(co, "chart") orelse "",
                        .color = jstr(co, "color") orelse "",
                    };
                } else {
                    cols[i] = .{};
                }
            }
            header.columns = cols;
        }
    }
    if (obj.get("stats")) |sv| {
        if (sv == .object) {
            const so = sv.object;
            var stats = allocator.alloc(StatsEntry, so.count()) catch return error.OutOfMemory;
            var it = so.iterator();
            var idx: usize = 0;
            while (it.next()) |e| : (idx += 1) {
                const val: f64 = switch (e.value_ptr.*) {
                    .integer => |i| @floatFromInt(i),
                    .float => |f| f,
                    .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
                    else => 0,
                };
                stats[idx] = .{ .key = e.key_ptr.*, .value = val };
            }
            std.mem.sort(StatsEntry, stats, {}, struct {
                fn lt(_: void, a: StatsEntry, b: StatsEntry) bool {
                    return std.mem.lessThan(u8, a.key, b.key);
                }
            }.lt);
            header.stats = stats;
        }
    }

    const rec_size = 4 + 4 * num_cols;
    const off = 20 + header_len;
    if (count > 50_000_000 or rec_size > 4096) return error.Corrupt;
    if (count * rec_size > data.len - off) return error.Corrupt;

    const times = allocator.alloc(u32, count) catch return error.OutOfMemory;
    const values = allocator.alloc(f32, count * num_cols) catch return error.OutOfMemory;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const p = off + i * rec_size;
        times[i] = std.mem.readInt(u32, data[p..][0..4], .little);
        var c: usize = 0;
        while (c < num_cols) : (c += 1) {
            const bits = std.mem.readInt(u32, data[p + 4 + c * 4 ..][0..4], .little);
            values[i * num_cols + c] = @bitCast(bits);
        }
    }
    return NPF{
        .header = header,
        .header_raw = raw,
        .num_cols = num_cols,
        .count = count,
        .times = times,
        .values = values,
    };
}

pub fn encodeHeaderJson(allocator: std.mem.Allocator, h: Header) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try w.writeByte('{');
    try w.writeAll("\"id\":");
    try writeJsonString(w, h.id);
    try w.writeAll(",\"label\":");
    try writeJsonString(w, h.label);
    try w.writeAll(",\"startedAt\":");
    try writeJsonString(w, h.started_at);
    try w.writeAll(",\"source\":");
    try writeJsonString(w, h.source);
    if (h.game_id.len > 0) {
        try w.writeAll(",\"gameId\":");
        try writeJsonString(w, h.game_id);
    }
    if (h.game_exe.len > 0) {
        try w.writeAll(",\"gameExe\":");
        try writeJsonString(w, h.game_exe);
    }
    if (h.gpu.len > 0) {
        try w.writeAll(",\"gpu\":");
        try writeJsonString(w, h.gpu);
    }
    if (h.gpu_vram_total_mb != 0) {
        try w.writeAll(",\"gpuVramTotalMB\":");
        try writeHeaderNum(w, h.gpu_vram_total_mb);
    }
    try w.writeAll(",\"durationMs\":");
    try writeHeaderNum(w, h.duration_ms);
    if (h.notes.len > 0) {
        try w.writeAll(",\"notes\":");
        try writeJsonString(w, h.notes);
    }
    try w.writeAll(",\"sampler\":{");
    var first = true;
    if (h.sampler.interval_ms != 0) {
        try w.writeAll("\"intervalMs\":");
        try writeHeaderNum(w, h.sampler.interval_ms);
        first = false;
    }
    if (h.sampler.samples != 0) {
        if (!first) try w.writeByte(',');
        try w.print("\"samples\":{d}", .{h.sampler.samples});
        first = false;
    }
    if (h.sampler.rate_hz != 0) {
        if (!first) try w.writeByte(',');
        try w.writeAll("\"rateHz\":");
        try writeHeaderNum(w, h.sampler.rate_hz);
    }
    try w.writeAll("},\"columns\":[");
    for (h.columns, 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"key\":");
        try writeJsonString(w, c.key);
        try w.writeAll(",\"label\":");
        try writeJsonString(w, c.label);
        if (c.unit.len > 0) {
            try w.writeAll(",\"unit\":");
            try writeJsonString(w, c.unit);
        }
        if (c.decimals) |d| {
            try w.print(",\"decimals\":{d}", .{d});
        }
        if (c.chart.len > 0) {
            try w.writeAll(",\"chart\":");
            try writeJsonString(w, c.chart);
        }
        if (c.color.len > 0) {
            try w.writeAll(",\"color\":");
            try writeJsonString(w, c.color);
        }
        try w.writeByte('}');
    }
    try w.writeByte(']');
    if (h.stats.len > 0) {
        try w.writeAll(",\"stats\":{");
        for (h.stats, 0..) |e, i| {
            if (i > 0) try w.writeByte(',');
            try writeJsonString(w, e.key);
            try w.writeByte(':');
            try writeHeaderNum(w, e.value);
        }
        try w.writeByte('}');
    }
    try w.writeByte('}');
    return out.toOwnedSlice();
}

pub fn encodeNpf(allocator: std.mem.Allocator, h_in: Header, samples: []const SampleRow) ![]u8 {
    var h = h_in;
    h.sampler.samples = @intCast(samples.len);
    const header_bytes = try encodeHeaderJson(allocator, h);
    const num_cols = h.columns.len;
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    try out.ensureTotalCapacity(20 + header_bytes.len + samples.len * (4 + 4 * num_cols));
    const w = out.writer();
    try w.writeAll(pols_magic);
    try w.writeInt(u16, npf_version, .little);
    try w.writeInt(u16, 0, .little);
    try w.writeInt(u32, @intCast(header_bytes.len), .little);
    try w.writeInt(u32, @intCast(samples.len), .little);
    try w.writeInt(u16, @intCast(num_cols), .little);
    try w.writeInt(u16, 0, .little);
    try w.writeAll(header_bytes);
    const nan_bits: u32 = @bitCast(@as(f32, std.math.nan(f32)));
    for (samples) |s| {
        try w.writeInt(u32, s.t, .little);
        var c: usize = 0;
        while (c < num_cols) : (c += 1) {
            var bits: u32 = nan_bits;
            if (c < s.v.len) bits = @bitCast(s.v[c]);
            try w.writeInt(u32, bits, .little);
        }
    }
    return out.toOwnedSlice();
}

pub fn buildReportHtml(allocator: std.mem.Allocator, n: *const NPF) ![]u8 {
    var hr = n.header_raw;
    if (hr.len > 0 and hr[hr.len - 1] == '}') hr = hr[0 .. hr.len - 1];

    const tok = "__POLS_DATA__";
    const pos = std.mem.indexOf(u8, report_template, tok) orelse report_template.len;
    const suffix_len = if (pos < report_template.len) report_template.len - (pos + tok.len) else 0;

    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    // Estimate the payload capacity up front to avoid repeated growth/reallocs.
    // Every value is at most ~15 bytes; typical samples average far less, and
    // any underestimate still grows normally.
    const est_payload = hr.len + 16 + n.count * (8 + n.num_cols * 8);
    try out.ensureTotalCapacity(pos + est_payload + suffix_len);
    try out.appendSlice(report_template[0..pos]);
    if (pos < report_template.len) {
        try out.appendSlice(hr);
        try out.appendSlice(",\"samples\":[");
        var fbuf: [64]u8 = undefined;
        var tbuf: [10]u8 = undefined;
        var i: usize = 0;
        while (i < n.count) : (i += 1) {
            if (i > 0) try out.append(',');
            try out.append('[');
            try out.appendSlice(u32Digits(&tbuf, n.times[i]));
            const base = i * n.num_cols;
            var c: usize = 0;
            while (c < n.num_cols) : (c += 1) {
                try out.append(',');
                try out.appendSlice(formatG32(&fbuf, n.values[base + c]));
            }
            try out.append(']');
        }
        try out.appendSlice("]}");
        try out.appendSlice(report_template[pos + tok.len ..]);
    }
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Summary (mirrors Go hub summarize)
// ---------------------------------------------------------------------------
pub const Summary = struct {
    fps_avg: ?f64 = null,
    fps1_low: ?f64 = null,
    gpu_usage_avg: ?f64 = null,
    gpu_temp_max: ?f64 = null,
    gpu_power_avg: ?f64 = null,
    gpu_vram_max: ?f64 = null,
    cpu_usage_avg: ?f64 = null,
    ram_pct_avg: ?f64 = null,
};

fn colIndex(h: Header, key: []const u8, num_cols: usize) ?usize {
    for (h.columns, 0..) |c, i| {
        if (i >= num_cols) break;
        if (std.mem.eql(u8, c.key, key)) return i;
    }
    return null;
}

fn avgOf(n: *const NPF, ci: usize) ?f64 {
    var sum: f64 = 0;
    var cnt: usize = 0;
    var i: usize = 0;
    while (i < n.count) : (i += 1) {
        const x: f64 = n.values[i * n.num_cols + ci];
        if (!std.math.isNan(x) and !std.math.isInf(x)) {
            sum += x;
            cnt += 1;
        }
    }
    if (cnt == 0) return null;
    return sum / @as(f64, @floatFromInt(cnt));
}

fn maxOf(n: *const NPF, ci: usize) ?f64 {
    var m: f64 = std.math.nan(f64);
    var i: usize = 0;
    while (i < n.count) : (i += 1) {
        const x: f64 = n.values[i * n.num_cols + ci];
        if (std.math.isNan(x) or std.math.isInf(x)) continue;
        if (std.math.isNan(m) or x > m) m = x;
    }
    if (std.math.isNan(m)) return null;
    return m;
}

fn lowPctOf(allocator: std.mem.Allocator, n: *const NPF, ci: usize, frac: f64) ?f64 {
    var pos = std.ArrayList(f64).init(allocator);
    defer pos.deinit();
    var i: usize = 0;
    while (i < n.count) : (i += 1) {
        const x: f64 = n.values[i * n.num_cols + ci];
        if (!std.math.isNan(x) and !std.math.isInf(x) and x > 0) pos.append(x) catch return null;
    }
    if (pos.items.len == 0) return null;
    std.mem.sort(f64, pos.items, {}, std.sort.asc(f64));
    var k: usize = @intFromFloat(@as(f64, @floatFromInt(pos.items.len)) * frac);
    if (k < 1) k = 1;
    var sum: f64 = 0;
    for (pos.items[0..k]) |x| sum += x;
    return sum / @as(f64, @floatFromInt(k));
}

pub fn summarize(allocator: std.mem.Allocator, n: *const NPF) Summary {
    var s = Summary{};
    const nc = n.num_cols;
    if (colIndex(n.header, "fps", nc)) |ci| {
        s.fps_avg = avgOf(n, ci);
        s.fps1_low = lowPctOf(allocator, n, ci, 0.01);
    }
    if (colIndex(n.header, "gpu_usage", nc)) |ci| s.gpu_usage_avg = avgOf(n, ci);
    if (colIndex(n.header, "gpu_temp", nc)) |ci| s.gpu_temp_max = maxOf(n, ci);
    if (colIndex(n.header, "gpu_power", nc)) |ci| s.gpu_power_avg = avgOf(n, ci);
    if (colIndex(n.header, "gpu_vram", nc)) |ci| s.gpu_vram_max = maxOf(n, ci);
    if (colIndex(n.header, "cpu_usage", nc)) |ci| s.cpu_usage_avg = avgOf(n, ci);
    if (colIndex(n.header, "ram_pct", nc)) |ci| s.ram_pct_avg = avgOf(n, ci);
    return s;
}

pub fn writeSummaryJson(w: anytype, s: Summary) !void {
    try w.writeByte('{');
    var first = true;
    const fields = [_]struct { name: []const u8, val: ?f64 }{
        .{ .name = "fpsAvg", .val = s.fps_avg },
        .{ .name = "fps1Low", .val = s.fps1_low },
        .{ .name = "gpuUsageAvg", .val = s.gpu_usage_avg },
        .{ .name = "gpuTempMax", .val = s.gpu_temp_max },
        .{ .name = "gpuPowerAvg", .val = s.gpu_power_avg },
        .{ .name = "gpuVramMax", .val = s.gpu_vram_max },
        .{ .name = "cpuUsageAvg", .val = s.cpu_usage_avg },
        .{ .name = "ramPctAvg", .val = s.ram_pct_avg },
    };
    for (fields) |f| {
        const v = f.val orelse continue;
        if (std.math.isNan(v) or std.math.isInf(v)) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try w.print("\"{s}\":", .{f.name});
        try writeJsonF64(w, v);
    }
    try w.writeByte('}');
}

pub const RunInfo = struct {
    id: []const u8,
    label: []const u8,
    source: []const u8,
    started_at: []const u8,
    duration_ms: f64,
    sample_count: usize,
    gpu: []const u8,
    summary: Summary,
    url: []const u8,
    game_id: []const u8 = "",
    game_exe: []const u8 = "",
};

pub fn writeRunInfoJson(w: anytype, info: RunInfo) !void {
    try w.writeAll("{\"id\":");
    try writeJsonString(w, info.id);
    try w.writeAll(",\"label\":");
    try writeJsonString(w, info.label);
    try w.writeAll(",\"source\":");
    try writeJsonString(w, info.source);
    if (info.game_id.len > 0) {
        try w.writeAll(",\"gameId\":");
        try writeJsonString(w, info.game_id);
    }
    if (info.game_exe.len > 0) {
        try w.writeAll(",\"gameExe\":");
        try writeJsonString(w, info.game_exe);
    }
    try w.writeAll(",\"startedAt\":");
    try writeJsonString(w, info.started_at);
    try w.writeAll(",\"durationMs\":");
    try writeJsonF64(w, info.duration_ms);
    try w.print(",\"sampleCount\":{d}", .{info.sample_count});
    if (info.gpu.len > 0) {
        try w.writeAll(",\"gpu\":");
        try writeJsonString(w, info.gpu);
    }
    try w.writeAll(",\"summary\":");
    try writeSummaryJson(w, info.summary);
    try w.writeAll(",\"url\":");
    try writeJsonString(w, info.url);
    try w.writeByte('}');
}

/// Pretty-print compact JSON with 2-space indentation (like Go json.MarshalIndent).
pub fn prettyJson(allocator: std.mem.Allocator, compact: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    var depth: usize = 0;
    var in_str = false;
    var esc = false;
    var i: usize = 0;
    while (i < compact.len) : (i += 1) {
        const c = compact[i];
        if (in_str) {
            try w.writeByte(c);
            if (esc) {
                esc = false;
            } else if (c == '\\') {
                esc = true;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        switch (c) {
            '"' => {
                in_str = true;
                try w.writeByte(c);
            },
            '{', '[' => {
                const next = if (i + 1 < compact.len) compact[i + 1] else 0;
                const close: u8 = if (c == '{') '}' else ']';
                if (next == close) {
                    try w.writeByte(c);
                    try w.writeByte(close);
                    i += 1;
                } else {
                    depth += 1;
                    try w.writeByte(c);
                    try w.writeByte('\n');
                    var k: usize = 0;
                    while (k < depth) : (k += 1) try w.writeAll("  ");
                }
            },
            '}', ']' => {
                depth -= 1;
                try w.writeByte('\n');
                var k: usize = 0;
                while (k < depth) : (k += 1) try w.writeAll("  ");
                try w.writeByte(c);
            },
            ',' => {
                try w.writeAll(",\n");
                var k: usize = 0;
                while (k < depth) : (k += 1) try w.writeAll("  ");
            },
            ':' => try w.writeAll(": "),
            else => try w.writeByte(c),
        }
    }
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "header game metadata encode/parse roundtrip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = Header{
        .id = "run-1",
        .label = "My Game",
        .started_at = "2026-12-20T10:00:00Z",
        .source = "pols",
        .game_id = "steam:123",
        .game_exe = "MyGame.exe",
        .duration_ms = 10,
    };
    const rows = [_]SampleRow{.{ .t = 0, .v = &.{} }};
    const bytes = try encodeNpf(a, h, &rows);
    const n = try parseNpf(a, bytes);
    try std.testing.expectEqualStrings("steam:123", n.header.game_id);
    try std.testing.expectEqualStrings("MyGame.exe", n.header.game_exe);
    try std.testing.expect(std.mem.indexOf(u8, n.header_raw, "\"gameId\":\"steam:123\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, n.header_raw, "\"gameExe\":\"MyGame.exe\"") != null);
}

test "header without game metadata stays compatible" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = Header{
        .id = "run-2",
        .label = "Old Run",
        .started_at = "2026-12-20T10:00:00Z",
        .source = "pols",
        .duration_ms = 10,
    };
    const rows = [_]SampleRow{.{ .t = 0, .v = &.{} }};
    const bytes = try encodeNpf(a, h, &rows);
    const n = try parseNpf(a, bytes);
    try std.testing.expectEqualStrings("", n.header.game_id);
    try std.testing.expectEqualStrings("", n.header.game_exe);
    try std.testing.expect(std.mem.indexOf(u8, n.header_raw, "gameId") == null);
    try std.testing.expect(std.mem.indexOf(u8, n.header_raw, "gameExe") == null);
}

test "run info JSON includes game metadata only when present" {
    var out = std.ArrayList(u8).init(std.testing.allocator);
    defer out.deinit();
    const base = RunInfo{
        .id = "r1",
        .label = "Game",
        .source = "pols",
        .started_at = "2026-12-20T10:00:00Z",
        .duration_ms = 1000,
        .sample_count = 2,
        .gpu = "",
        .summary = .{},
        .url = "/run/r1",
    };
    try writeRunInfoJson(out.writer(), base);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "gameId") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "gameExe") == null);

    out.clearRetainingCapacity();
    var with_meta = base;
    with_meta.game_id = "g1";
    with_meta.game_exe = "Game.exe";
    try writeRunInfoJson(out.writer(), with_meta);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"gameId\":\"g1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"gameExe\":\"Game.exe\"") != null);
}
