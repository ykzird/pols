// Pols hub — HTTP server, dashboard, reports, upload/download/delete, AMD import (ported from hub/main.go).
const std = @import("std");
const http = std.http;
const win = @import("win.zig");
const format = @import("format.zig");
const amd = @import("amd.zig");

const index_html: []const u8 = @embedFile("index.html");

pub const Hub = struct {
    runs_dir: []const u8,
};

const Resp = struct {
    status: http.Status = .ok,
    content_type: []const u8 = "application/json",
    body: []const u8 = "",
    content_disposition: ?[]const u8 = null,
    cache_control: ?[]const u8 = null,
};

const Err = error{
    BadId,
    NotFound,
    Io,
    Corrupt,
    OutOfMemory,
};

fn respond(req: *http.Server.Request, r: Resp) void {
    var headers: [4]http.Header = undefined;
    var n: usize = 0;
    headers[n] = .{ .name = "Content-Type", .value = r.content_type };
    n += 1;
    if (r.content_disposition) |cd| {
        headers[n] = .{ .name = "Content-Disposition", .value = cd };
        n += 1;
    }
    if (r.cache_control) |cc| {
        headers[n] = .{ .name = "Cache-Control", .value = cc };
        n += 1;
    }
    req.respond(r.body, .{
        .status = r.status,
        .keep_alive = false,
        .extra_headers = headers[0..n],
    }) catch {};
}

fn jsonError(alloc: std.mem.Allocator, status: http.Status, msg: []const u8) Resp {
    var out = std.ArrayList(u8).init(alloc);
    const w = out.writer();
    w.writeAll("{\"error\":") catch {};
    format.writeJsonString(w, msg) catch {};
    w.writeAll("}\n") catch {};
    const body = out.toOwnedSlice() catch "";
    return .{ .status = status, .content_type = "application/json", .body = body };
}

fn notFoundPlain() Resp {
    return .{ .status = .not_found, .content_type = "text/plain; charset=utf-8", .body = "404 page not found\n" };
}

fn parseErrMsg(e: anyerror) []const u8 {
    return switch (e) {
        error.NotPols => "not a Pols recording",
        error.UnsupportedVersion => "unsupported recording version",
        error.Corrupt => "corrupt recording",
        else => @errorName(e),
    };
}

fn nowStamp(alloc: std.mem.Allocator) []const u8 {
    const st = win.getLocalTime();
    return std.fmt.allocPrint(alloc, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{ st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond }) catch "";
}

fn logInfo(comptime fmt: []const u8, args: anytype) void {
    const st = win.getLocalTime();
    win.print("{d:0>2}:{d:0>2}:{d:0>2} ", .{ st.wHour, st.wMinute, st.wSecond });
    win.print(fmt, args);
    win.print("\n", .{});
}

fn logRequest(method: []const u8, path: []const u8, elapsed_s: f64) void {
    const st = win.getLocalTime();
    var ms: i64 = 0;
    if (elapsed_s > 0 and elapsed_s < 1e9) ms = @intFromFloat(elapsed_s * 1000.0 + 0.5);
    if (ms < 0) ms = 0;
    // Single write so concurrent requests don't interleave inside a log line.
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{d:0>2}:{d:0>2}:{d:0>2} {s} {s} ({d}ms)\n", .{ st.wHour, st.wMinute, st.wSecond, method, path, ms }) catch return;
    win.print("{s}", .{line});
}

fn sanitizeId(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    if (s.len == 0) return alloc.dupe(u8, "");
    var out = std.ArrayList(u8).init(alloc);
    errdefer out.deinit();
    for (s) |c| {
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.') {
            try out.append(c);
        }
    }
    var slice = out.items;
    while (slice.len > 0 and slice[0] == '.') slice = slice[1..];
    while (slice.len > 0 and slice[slice.len - 1] == '.') slice = slice[0 .. slice.len - 1];
    if (slice.len > 80) slice = slice[0..80];
    return alloc.dupe(u8, slice);
}

fn findRunFile(alloc: std.mem.Allocator, hub: *const Hub, id: []const u8) !?[]u8 {
    for ([_] []const u8{ format.pols_ext, format.legacy_ext }) |ext| {
        const fname = try std.fmt.allocPrint(alloc, "{s}{s}", .{ id, ext });
        const p = try std.fs.path.join(alloc, &.{ hub.runs_dir, fname });
        std.fs.cwd().access(p, .{}) catch continue;
        return p;
    }
    return null;
}

fn uniqueId(alloc: std.mem.Allocator, hub: *const Hub, base_in: []const u8) ![]u8 {
    var base = base_in;
    if (base.len == 0) base = try std.fmt.allocPrint(alloc, "run-{s}", .{nowStamp(alloc)});
    var id = base;
    var i: usize = 2;
    while (true) : (i += 1) {
        const found = try findRunFile(alloc, hub, id);
        if (found == null) return alloc.dupe(u8, id);
        id = try std.fmt.allocPrint(alloc, "{s}-{d}", .{ base, i });
    }
}

fn rewriteHeaderId(alloc: std.mem.Allocator, raw: []const u8, hdr_raw: []const u8, new_id: []const u8) ![]const u8 {
    if (raw.len < 20) return raw;
    const hdr_len: usize = std.mem.readInt(u32, raw[8..12], .little);
    if (20 + hdr_len > raw.len) return raw;
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, hdr_raw, .{ .duplicate_field_behavior = .use_last }) catch return raw;
    switch (parsed) {
        .object => |*o| o.put("id", .{ .string = new_id }) catch return raw,
        else => return raw,
    }
    var b = std.ArrayList(u8).init(alloc);
    format.writeJsonValueGo(b.writer(), parsed, alloc) catch return raw;
    const nb = b.toOwnedSlice() catch return raw;
    var out = std.ArrayList(u8).init(alloc);
    errdefer out.deinit();
    try out.appendSlice(raw[0..8]);
    try out.writer().writeInt(u32, @intCast(nb.len), .little);
    try out.appendSlice(raw[12..20]);
    try out.appendSlice(nb);
    try out.appendSlice(raw[20 + hdr_len ..]);
    return out.toOwnedSlice();
}

fn makeRunInfo(alloc: std.mem.Allocator, n: *const format.NPF, url_id: []const u8) !format.RunInfo {
    const url = try std.fmt.allocPrint(alloc, "/run/{s}", .{url_id});
    return .{
        .id = n.header.id,
        .label = n.header.label,
        .source = n.header.source,
        .started_at = n.header.started_at,
        .duration_ms = n.header.duration_ms,
        .sample_count = n.count,
        .gpu = n.header.gpu,
        .summary = format.summarize(alloc, n),
        .url = url,
    };
}

fn runInfoJson(alloc: std.mem.Allocator, info: format.RunInfo) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    errdefer out.deinit();
    try format.writeRunInfoJson(out.writer(), info);
    try out.append('\n');
    return out.toOwnedSlice();
}

pub const SaveResult = struct {
    info: format.RunInfo,
    path: []const u8,
};

pub fn saveNpf(alloc: std.mem.Allocator, hub: *const Hub, npf: *const format.NPF, raw_in: []const u8) !SaveResult {
    const base = try sanitizeId(alloc, npf.header.id);
    const id = try uniqueId(alloc, hub, base);
    var raw: []const u8 = raw_in;
    if (!std.mem.eql(u8, id, npf.header.id)) {
        raw = try rewriteHeaderId(alloc, raw_in, npf.header_raw, id);
    }
    std.fs.cwd().makePath(hub.runs_dir) catch return error.Io;
    const ext = if (raw.len >= 4 and std.mem.eql(u8, raw[0..4], format.legacy_magic)) format.legacy_ext else format.pols_ext;
    const fname = try std.fmt.allocPrint(alloc, "{s}{s}", .{ id, ext });
    const path = try std.fs.path.join(alloc, &.{ hub.runs_dir, fname });
    const tmp = try std.fmt.allocPrint(alloc, "{s}.tmp", .{path});
    {
        const f = std.fs.cwd().createFile(tmp, .{}) catch return error.Io;
        defer f.close();
        f.writeAll(raw) catch return error.Io;
    }
    std.fs.cwd().rename(tmp, path) catch return error.Io;
    var n2 = format.parseNpf(alloc, raw) catch npf.*;
    n2.header.id = id;
    return .{
        .info = try makeRunInfo(alloc, &n2, id),
        .path = path,
    };
}

fn listRuns(alloc: std.mem.Allocator, hub: *const Hub) ![]format.RunInfo {
    var list = std.ArrayList(format.RunInfo).init(alloc);
    errdefer list.deinit();
    var dir = std.fs.cwd().openDir(hub.runs_dir, .{ .iterate = true }) catch |e| {
        if (e == error.FileNotFound) return list.toOwnedSlice();
        return e;
    };
    defer dir.close();
    var it = dir.iterate();
    while (it.next() catch null) |entry| {
        if (entry.kind == .directory) continue;
        const name = entry.name;
        var id_slice: []const u8 = "";
        if (std.mem.endsWith(u8, name, format.pols_ext)) {
            id_slice = name[0 .. name.len - format.pols_ext.len];
        } else if (std.mem.endsWith(u8, name, format.legacy_ext)) {
            id_slice = name[0 .. name.len - format.legacy_ext.len];
        } else {
            continue;
        }
        // Dir iterator reuses its name buffer; copy the id before advancing.
        const id = alloc.dupe(u8, id_slice) catch continue;
        const path = std.fs.path.join(alloc, &.{ hub.runs_dir, name }) catch continue;
        const data = std.fs.cwd().readFileAlloc(alloc, path, 512 << 20) catch continue;
        var n = format.parseNpf(alloc, data) catch continue;
        n.header.id = id;
        const info = makeRunInfo(alloc, &n, id) catch continue;
        list.append(info) catch continue;
    }
    const items = try list.toOwnedSlice();
    std.mem.sort(format.RunInfo, items, {}, struct {
        fn lt(_: void, a: format.RunInfo, b: format.RunInfo) bool {
            return std.mem.order(u8, a.started_at, b.started_at) == .gt;
        }
    }.lt);
    return items;
}

const ReadRunResult = struct {
    npf: format.NPF,
    data: []const u8,
};

fn readRun(alloc: std.mem.Allocator, hub: *const Hub, id_in: []const u8) !ReadRunResult {
    const id = try sanitizeId(alloc, id_in);
    if (id.len == 0) return error.BadId;
    const path = (try findRunFile(alloc, hub, id)) orelse return error.NotFound;
    const data = std.fs.cwd().readFileAlloc(alloc, path, 512 << 20) catch return error.Io;
    var n = format.parseNpf(alloc, data) catch return error.Corrupt;
    n.header.id = id;
    return .{ .npf = n, .data = data };
}

fn percentDecode(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '+') {
            try out.append(' ');
            i += 1;
        } else if (c == '%' and i + 2 < s.len) {
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch {
                try out.append(c);
                i += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch {
                try out.append(c);
                i += 1;
                continue;
            };
            try out.append(@intCast(hi * 16 + lo));
            i += 3;
        } else {
            try out.append(c);
            i += 1;
        }
    }
    return out.toOwnedSlice();
}

fn queryParam(alloc: std.mem.Allocator, query: []const u8, key: []const u8) !?[]u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        var k = pair;
        var v: []const u8 = "";
        if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
            k = pair[0..eq];
            v = pair[eq + 1 ..];
        }
        const dk = try percentDecode(alloc, k);
        if (std.mem.eql(u8, dk, key)) return try percentDecode(alloc, v);
    }
    return null;
}

fn readBody(alloc: std.mem.Allocator, req: *http.Server.Request) ![]u8 {
    const rdr = try req.reader();
    return try rdr.readAllAlloc(alloc, 256 << 20);
}

fn buildAnomalyCoreJs(alloc: std.mem.Allocator) ![]u8 {
    const tpl = format.report_template;
    const start_marker = "  function anFmtVal";
    const end_marker = "  const rgba =";
    const s = std.mem.indexOf(u8, tpl, start_marker) orelse return error.Corrupt;
    const rel = std.mem.indexOf(u8, tpl[s..], end_marker) orelse return error.Corrupt;
    const e = s + rel;
    if (e <= s) return error.Corrupt;
    var out = std.ArrayList(u8).init(alloc);
    errdefer out.deinit();
    try out.appendSlice("(function(){\n");
    try out.appendSlice(tpl[s..e]);
    try out.appendSlice("\nwindow.PolsAnomaly = { detectAnomalies: detectAnomalies, anScoreEvents: anScoreEvents, anBuildEpisodes: anBuildEpisodes, anCauseLabel: anCauseLabel };\n})();\n");
    return out.toOwnedSlice();
}

fn dispatch(alloc: std.mem.Allocator, hub: *const Hub, req: *http.Server.Request) Resp {
    const target = req.head.target;
    var path = target;
    var query: []const u8 = "";
    if (std.mem.indexOfScalar(u8, target, '?')) |q| {
        path = target[0..q];
        query = target[q + 1 ..];
    }
    const method = req.head.method;

    // GET / — dashboard (server for any method on "/" like Go mux)
    if (std.mem.eql(u8, path, "/")) {
        return .{ .status = .ok, .content_type = "text/html; charset=utf-8", .body = index_html };
    }

    // Shared anomaly detector core, extracted from the report template at runtime so the
    // report, hub dashboard and CLI harness all run exactly the same deterministic code.
    if (std.mem.eql(u8, path, "/anomaly-core.js")) {
        if (method != .GET) return jsonError(alloc, .method_not_allowed, "method not allowed");
        const body = buildAnomalyCoreJs(alloc) catch |e| return jsonError(alloc, .internal_server_error, @errorName(e));
        return .{
            .status = .ok,
            .content_type = "application/javascript; charset=utf-8",
            .body = body,
            .cache_control = "no-store",
        };
    }

    if (std.mem.eql(u8, path, "/api/runs")) {
        if (method == .GET) {
            const runs = listRuns(alloc, hub) catch |e| return jsonError(alloc, .internal_server_error, @errorName(e));
            var out = std.ArrayList(u8).init(alloc);
            const w = out.writer();
            w.writeAll("{\"runs\":[") catch {};
            for (runs, 0..) |r, i| {
                if (i > 0) w.writeByte(',') catch {};
                format.writeRunInfoJson(w, r) catch {};
            }
            w.writeAll("]}\n") catch {};
            const body = out.toOwnedSlice() catch "";
            return .{ .status = .ok, .content_type = "application/json", .body = body };
        } else if (method == .POST) {
            const body = readBody(alloc, req) catch |e| return jsonError(alloc, .bad_request, @errorName(e));
            var n = format.parseNpf(alloc, body) catch |e| return jsonError(alloc, .bad_request, parseErrMsg(e));
            var save_raw: []const u8 = body;
            const san_id = sanitizeId(alloc, n.header.id) catch return jsonError(alloc, .internal_server_error, "OutOfMemory");
            if (san_id.len == 0) {
                const new_id = std.fmt.allocPrint(alloc, "run-{s}", .{nowStamp(alloc)}) catch return jsonError(alloc, .internal_server_error, "OutOfMemory");
                save_raw = rewriteHeaderId(alloc, body, n.header_raw, new_id) catch body;
                n.header.id = new_id;
            }
            const res = saveNpf(alloc, hub, &n, save_raw) catch |e| return jsonError(alloc, .internal_server_error, @errorName(e));
            const out = runInfoJson(alloc, res.info) catch "";
            return .{ .status = .ok, .content_type = "application/json", .body = out };
        } else {
            return jsonError(alloc, .method_not_allowed, "method not allowed");
        }
    }

    if (std.mem.startsWith(u8, path, "/api/runs/")) {
        const rest = path["/api/runs/".len..];
        var it = std.mem.splitScalar(u8, rest, '/');
        const p0 = it.next() orelse "";
        const p1 = it.next();
        const p2 = it.next();
        const nparts: usize = if (p2 != null) 3 else if (p1 != null) 2 else 1;
        const id = sanitizeId(alloc, p0) catch return jsonError(alloc, .internal_server_error, "OutOfMemory");

        if (nparts == 2 and (std.mem.eql(u8, p1.?, "pols") or std.mem.eql(u8, p1.?, "npf")) and method == .GET) {
            const rr = readRun(alloc, hub, p0) catch return notFoundPlain();
            const ext = if (rr.data.len >= 4 and std.mem.eql(u8, rr.data[0..4], format.legacy_magic)) format.legacy_ext else format.pols_ext;
            const cd = std.fmt.allocPrint(alloc, "attachment; filename=\"{s}{s}\"", .{ id, ext }) catch "";
            return .{
                .status = .ok,
                .content_type = "application/octet-stream",
                .body = rr.data,
                .content_disposition = cd,
            };
        }
        if (nparts == 1 and method == .DELETE) {
            const path_opt = findRunFile(alloc, hub, id) catch null;
            if (path_opt == null) return jsonError(alloc, .not_found, "run not found");
            std.fs.cwd().deleteFile(path_opt.?) catch return jsonError(alloc, .not_found, "run not found");
            const body = std.fmt.allocPrint(alloc, "{{\"deleted\":{s}}}\n", .{jsonStrAlloc(alloc, id)}) catch "";
            return .{ .status = .ok, .content_type = "application/json", .body = body };
        }
        if (nparts == 1 and method == .GET) {
            const rr = readRun(alloc, hub, p0) catch return jsonError(alloc, .not_found, "run not found");
            const info = makeRunInfo(alloc, &rr.npf, id) catch |e| return jsonError(alloc, .internal_server_error, @errorName(e));
            const out = runInfoJson(alloc, info) catch "";
            return .{ .status = .ok, .content_type = "application/json", .body = out };
        }
        return jsonError(alloc, .method_not_allowed, "method not allowed");
    }

    if (std.mem.startsWith(u8, path, "/run/")) {
        var rest = path["/run/".len..];
        if (std.mem.endsWith(u8, rest, "/report.html")) rest = rest[0 .. rest.len - "/report.html".len];
        const id = sanitizeId(alloc, rest) catch return jsonError(alloc, .internal_server_error, "OutOfMemory");
        const rr = readRun(alloc, hub, id) catch return notFoundPlain();
        const html = format.buildReportHtml(alloc, &rr.npf) catch return jsonError(alloc, .internal_server_error, "OutOfMemory");
        return .{
            .status = .ok,
            .content_type = "text/html; charset=utf-8",
            .body = html,
            .cache_control = "no-store",
        };
    }

    if (std.mem.eql(u8, path, "/api/import-amd")) {
        if (method != .POST) return jsonError(alloc, .method_not_allowed, "method not allowed");
        var dir: []const u8 = "";
        if (queryParam(alloc, query, "dir") catch null) |d| {
            if (d.len > 0) dir = d;
        }
        if (dir.len == 0) dir = amd.latestAmdDir(alloc) catch return jsonError(alloc, .internal_server_error, "OutOfMemory");
        const res = amd.importAmdFolder(alloc, dir) catch |e| return jsonError(alloc, .bad_request, @errorName(e));
        const raw = format.encodeNpf(alloc, res.header, res.samples) catch return jsonError(alloc, .internal_server_error, "OutOfMemory");
        const n = format.parseNpf(alloc, raw) catch return jsonError(alloc, .internal_server_error, "Corrupt");
        const saved = saveNpf(alloc, hub, &n, raw) catch return jsonError(alloc, .internal_server_error, "Io");
        const out = runInfoJson(alloc, saved.info) catch "";
        return .{ .status = .ok, .content_type = "application/json", .body = out };
    }

    return notFoundPlain();
}

fn jsonStrAlloc(alloc: std.mem.Allocator, s: []const u8) []const u8 {
    var out = std.ArrayList(u8).init(alloc);
    format.writeJsonString(out.writer(), s) catch return "\"\"";
    return out.toOwnedSlice() catch "\"\"";
}

fn handleConnection(conn: std.net.Server.Connection, hub: Hub) void {
    defer conn.stream.close();
    var read_buf: [16 * 1024]u8 = undefined;
    var server = http.Server.init(conn, &read_buf);
    var req = server.receiveHead() catch return;
    const start = win.nowSec();
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const target = req.head.target;
    var path = target;
    if (std.mem.indexOfScalar(u8, target, '?')) |q| path = target[0..q];
    const method_name = @tagName(req.head.method);
    const r = dispatch(alloc, &hub, &req);
    respond(&req, r);
    logRequest(method_name, path, win.nowSec() - start);
}

fn parseAddr(addr: []const u8) !std.net.Address {
    const colon = std.mem.lastIndexOfScalar(u8, addr, ':') orelse return error.BadAddr;
    var host = addr[0..colon];
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host = host[1 .. host.len - 1];
    if (host.len == 0) host = "0.0.0.0";
    if (std.ascii.eqlIgnoreCase(host, "localhost")) host = "127.0.0.1";
    const port = std.fmt.parseInt(u16, addr[colon + 1 ..], 10) catch return error.BadAddr;
    return std.net.Address.parseIp(host, port) catch return error.BadAddr;
}

pub fn defaultDataDir(alloc: std.mem.Allocator) []const u8 {
    return std.fs.path.join(alloc, &.{ win.exeDir(alloc), "data" }) catch "data";
}

pub fn printUsage() void {
    win.print(
        \\Pols — tiny native telemetry recorder + local hub
        \\Usage:
        \\  pols record [options]              record an ADLX run (see: pols record --help)
        \\  pols serve [-addr host:port] [-data dir]   serve dashboard + reports (default 127.0.0.1:8787)
        \\  pols import-amd [dir] [-data dir]  import latest Adrenalin CSV/FrameTime logs
        \\  pols import <file> [-format auto|afterburner|hwinfo|presentmon|capframex] [-label text] [-data dir]
        \\                                     import an Afterburner/RivaTuner, HWiNFO, PresentMon or CapFrameX log
        \\  pols sanitize <file> [-out path] [-label text] [-force]
        \\                                     write a redacted .pols copy for sharing
        \\  pols list [-data dir]              list runs as JSON
        \\
    , .{});
}

pub fn serve(alloc: std.mem.Allocator, args: []const []const u8) u8 {
    win.initQpc();
    var addr: []const u8 = "127.0.0.1:8787";
    var data_dir: []const u8 = "";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            printUsage();
            return 0;
        } else if (std.mem.eql(u8, a, "-addr") or std.mem.eql(u8, a, "--addr")) {
            if (i + 1 >= args.len) {
                win.eprint("flag needs an argument: -addr\n", .{});
                return 2;
            }
            i += 1;
            addr = args[i];
        } else if (std.mem.startsWith(u8, a, "-addr=") or std.mem.startsWith(u8, a, "--addr=")) {
            addr = a[std.mem.indexOfScalar(u8, a, '=').? + 1 ..];
        } else if (std.mem.eql(u8, a, "-data") or std.mem.eql(u8, a, "--data")) {
            if (i + 1 >= args.len) {
                win.eprint("flag needs an argument: -data\n", .{});
                return 2;
            }
            i += 1;
            data_dir = args[i];
        } else if (std.mem.startsWith(u8, a, "-data=") or std.mem.startsWith(u8, a, "--data=")) {
            data_dir = a[std.mem.indexOfScalar(u8, a, '=').? + 1 ..];
        } else {
            win.eprint("flag provided but not defined: {s}\n", .{a});
            return 2;
        }
    }
    if (data_dir.len == 0) data_dir = defaultDataDir(alloc);
    const runs_dir = std.fs.path.join(alloc, &.{ data_dir, "runs" }) catch {
        win.eprint("out of memory\n", .{});
        return 1;
    };
    std.fs.cwd().makePath(runs_dir) catch |e| {
        win.eprint("cannot create data directory: {s}\n", .{@errorName(e)});
        return 1;
    };
    const address = parseAddr(addr) catch {
        win.eprint("invalid listen address: {s}\n", .{addr});
        return 1;
    };
    // No reuse_address on Windows: SO_REUSEADDR would let a second `pols serve`
    // bind the same port and silently steal/ignore requests.
    var listener = address.listen(.{}) catch |e| {
        logInfo("listen failed: {s}", .{@errorName(e)});
        return 1;
    };
    defer listener.deinit();
    logInfo("Pols Hub listening on http://{s}", .{addr});
    logInfo("data directory: {s}", .{runs_dir});
    const hub = Hub{ .runs_dir = runs_dir };
    while (true) {
        const conn = listener.accept() catch {
            win.sleepMs(5);
            continue;
        };
        const t = std.Thread.spawn(.{}, handleConnection, .{ conn, hub }) catch {
            conn.stream.close();
            continue;
        };
        t.detach();
    }
}

pub fn importAmdCmd(alloc: std.mem.Allocator, args: []const []const u8) u8 {
    var data_dir: []const u8 = "";
    var dir: []const u8 = "";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-data") or std.mem.eql(u8, a, "--data")) {
            if (i + 1 >= args.len) {
                win.eprint("flag needs an argument: -data\n", .{});
                return 2;
            }
            i += 1;
            data_dir = args[i];
        } else if (std.mem.startsWith(u8, a, "-data=") or std.mem.startsWith(u8, a, "--data=")) {
            data_dir = a[std.mem.indexOfScalar(u8, a, '=').? + 1 ..];
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            printUsage();
            return 0;
        } else if (dir.len == 0) {
            dir = a;
        } else {
            win.eprint("unexpected argument: {s}\n", .{a});
            return 2;
        }
    }
    if (data_dir.len == 0) data_dir = defaultDataDir(alloc);
    if (dir.len == 0) dir = amd.latestAmdDir(alloc) catch {
        win.eprint("out of memory\n", .{});
        return 1;
    };
    const res = amd.importAmdFolder(alloc, dir) catch |e| {
        win.eprint("import failed: {s}\n", .{@errorName(e)});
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
    const hub = Hub{ .runs_dir = runs_dir };
    const saved = saveNpf(alloc, &hub, &n, raw) catch |e| {
        win.eprint("save failed: {s}\n", .{@errorName(e)});
        return 1;
    };
    var out = std.ArrayList(u8).init(alloc);
    format.writeRunInfoJson(out.writer(), saved.info) catch {};
    const pretty = format.prettyJson(alloc, out.items) catch out.items;
    win.print("{s}\n", .{pretty});
    win.print("run saved in {s}\n", .{saved.path});
    return 0;
}

pub fn listCmd(alloc: std.mem.Allocator, args: []const []const u8) u8 {
    var data_dir: []const u8 = "";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-data") or std.mem.eql(u8, a, "--data")) {
            if (i + 1 >= args.len) {
                win.eprint("flag needs an argument: -data\n", .{});
                return 2;
            }
            i += 1;
            data_dir = args[i];
        } else if (std.mem.startsWith(u8, a, "-data=") or std.mem.startsWith(u8, a, "--data=")) {
            data_dir = a[std.mem.indexOfScalar(u8, a, '=').? + 1 ..];
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            printUsage();
            return 0;
        } else {
            win.eprint("unexpected argument: {s}\n", .{a});
            return 2;
        }
    }
    if (data_dir.len == 0) data_dir = defaultDataDir(alloc);
    const runs_dir = std.fs.path.join(alloc, &.{ data_dir, "runs" }) catch return 1;
    const hub = Hub{ .runs_dir = runs_dir };
    const runs = listRuns(alloc, &hub) catch |e| {
        win.eprint("list failed: {s}\n", .{@errorName(e)});
        return 1;
    };
    var out = std.ArrayList(u8).init(alloc);
    const w = out.writer();
    w.writeByte('[') catch {};
    for (runs, 0..) |r, idx| {
        if (idx > 0) w.writeByte(',') catch {};
        format.writeRunInfoJson(w, r) catch {};
    }
    w.writeByte(']') catch {};
    const pretty = format.prettyJson(alloc, out.items) catch out.items;
    win.print("{s}\n", .{pretty});
    return 0;
}
