// Pols hub — HTTP server, dashboard, reports, upload/download/delete, AMD import (ported from hub/main.go).
const std = @import("std");
const http = std.http;
const win = @import("win.zig");
const format = @import("format.zig");
const amd = @import("amd.zig");
const supervisor = @import("supervisor.zig");
const tray = @import("tray.zig");
const autostart = @import("autostart.zig");
const settings = @import("settings.zig");

const index_html: []const u8 = @embedFile("index.html");
const compare_html: []const u8 = @embedFile("compare.html");
const games_html: []const u8 = @embedFile("games.html");
const library_html: []const u8 = @embedFile("library.html");
const favicon_ico: []const u8 = @embedFile("pulse-app-icon.ico");
const app_icon_png: []const u8 = @embedFile("pulse-app-icon-256.png");
const wordmark_png: []const u8 = @embedFile("pols-wordmark-640.png");

// Per-connection socket I/O timeout (matches the old Go hub's 10 s header timeout).
// Detached handler threads otherwise block forever on idle/slow clients.
const conn_io_timeout_ms: u32 = 10_000;

fn setConnIoTimeouts(sock: std.posix.socket_t) void {
    // WinSock SO_RCVTIMEO / SO_SNDTIMEO take a DWORD timeout in milliseconds.
    // Best effort: if it fails, keep serving the connection as before.
    const ws = std.os.windows.ws2_32;
    const ms: u32 = conn_io_timeout_ms;
    const val = std.mem.asBytes(&ms);
    _ = ws.setsockopt(sock, ws.SOL.SOCKET, ws.SO.RCVTIMEO, val, @intCast(val.len));
    _ = ws.setsockopt(sock, ws.SOL.SOCKET, ws.SO.SNDTIMEO, val, @intCast(val.len));
}

pub const Hub = struct {
    runs_dir: []const u8,
    supervisor: ?*supervisor.Supervisor = null,
    shutdown: ?*std.atomic.Value(bool) = null,
    settings: ?*settings.Settings = null,
    data_dir: []const u8 = "",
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

// Minimal HTTP/1.1 transport for the hub. std.http.Server reads/writes via
// std.net.Stream -> ReadFile/WriteFile on Windows, which ignores SO_RCVTIMEO and
// cannot be interrupted once blocked (shutdown/closesocket from another thread
// deadlock, CancelSynchronousIo just retries). Instead we call WinSock recv/send
// directly, waiting for readiness with WSAPoll under the 10 s connection I/O
// timeout, so an idle or partial client is dropped after ~10 s instead of
// pinning a worker thread. Request parsing still uses std.http.HeadParser and
// Head.parse; bodies (Content-Length and chunked) and responses are handled here.
const HttpConn = struct {
    stream: std.net.Stream,
    read_buf: [16 * 1024]u8 = undefined,
    read_len: usize = 0,
    body_pos: usize = 0,
    head: http.Server.Request.Head = undefined,

    /// Waits for the socket to become readable/writable, bounded by the
    /// connection I/O timeout. WSAPoll is used as the authoritative timeout:
    /// on this toolchain blocking recv/ReadFile paths did not surface
    /// SO_RCVTIMEO in practice, so we never block inside recv/send.
    fn waitIo(self: *HttpConn, events: i16) !void {
        const ws = std.os.windows.ws2_32;
        var pfd = [1]ws.WSAPOLLFD{.{ .fd = self.stream.handle, .events = events, .revents = 0 }};
        const rc = ws.WSAPoll(&pfd, 1, @intCast(conn_io_timeout_ms));
        if (rc == 0) return error.Io; // timeout
        if (rc == ws.SOCKET_ERROR) return error.Io;
    }

    fn recvSome(self: *HttpConn, buf: []u8) !usize {
        try self.waitIo(std.os.windows.ws2_32.POLL.RDNORM);
        const ws = std.os.windows.ws2_32;
        const want: i32 = @intCast(@min(buf.len, @as(usize, std.math.maxInt(i32))));
        const rc = ws.recv(self.stream.handle, buf.ptr, want, 0);
        if (rc == ws.SOCKET_ERROR) return error.Io;
        return @intCast(rc);
    }

    fn sendAll(self: *HttpConn, bytes: []const u8) !void {
        const ws = std.os.windows.ws2_32;
        var off: usize = 0;
        while (off < bytes.len) {
            try self.waitIo(ws.POLL.WRNORM);
            const want: i32 = @intCast(@min(bytes.len - off, @as(usize, std.math.maxInt(i32))));
            const rc = ws.send(self.stream.handle, bytes[off..].ptr, want, 0);
            if (rc == ws.SOCKET_ERROR or rc == 0) return error.Io;
            off += @intCast(rc);
        }
    }

    fn receiveHead(self: *HttpConn) !void {
        var hp: http.HeadParser = .{};
        var head_end: usize = 0;
        while (true) {
            if (self.read_len >= self.read_buf.len) return error.HeadersOversize;
            const prev_len = self.read_len;
            const n = try self.recvSome(self.read_buf[prev_len..]);
            if (n == 0) return error.ConnectionClosed;
            self.read_len += n;
            const end = hp.feed(self.read_buf[prev_len..self.read_len]);
            if (hp.state == .finished) {
                head_end = prev_len + end;
                break;
            }
        }
        const head = http.Server.Request.Head.parse(self.read_buf[0..head_end]) catch return error.BadRequest;
        if (head.expect) |expect| {
            if (std.ascii.eqlIgnoreCase(expect, "100-continue")) {
                try self.sendAll("HTTP/1.1 100 Continue\r\n\r\n");
            } else {
                return error.ExpectationFailed;
            }
        }
        self.head = head;
        self.body_pos = head_end;
    }

    /// Returns the next non-empty slice of buffered body bytes, reading more from
    /// the socket (with the connection read timeout) when the buffer is drained.
    fn moreBody(self: *HttpConn) ![]const u8 {
        if (self.body_pos < self.read_len) return self.read_buf[self.body_pos..self.read_len];
        self.body_pos = 0;
        self.read_len = 0;
        const n = try self.recvSome(&self.read_buf);
        if (n == 0) return error.ConnectionClosed;
        self.read_len = n;
        return self.read_buf[0..n];
    }

    fn readByte(self: *HttpConn) !u8 {
        if (self.body_pos >= self.read_len) {
            self.body_pos = 0;
            self.read_len = 0;
            const n = try self.recvSome(&self.read_buf);
            if (n == 0) return error.ConnectionClosed;
            self.read_len = n;
        }
        const b = self.read_buf[self.body_pos];
        self.body_pos += 1;
        return b;
    }

    fn readChunkedBody(self: *HttpConn, alloc: std.mem.Allocator, max: usize) ![]u8 {
        var out = std.ArrayList(u8).init(alloc);
        errdefer out.deinit();
        while (true) {
            var line_buf: [128]u8 = undefined;
            var line_len: usize = 0;
            while (true) {
                const c = try self.readByte();
                if (c == '\n') break;
                if (c == '\r') continue;
                if (line_len >= line_buf.len) return error.BadChunk;
                line_buf[line_len] = c;
                line_len += 1;
            }
            var size_str: []const u8 = line_buf[0..line_len];
            if (std.mem.indexOfScalar(u8, size_str, ';')) |semi| size_str = size_str[0..semi];
            size_str = std.mem.trim(u8, size_str, " \t");
            if (size_str.len == 0) return error.BadChunk;
            const chunk_len = std.fmt.parseInt(usize, size_str, 16) catch return error.BadChunk;
            if (chunk_len == 0) {
                // Consume optional trailers up to the terminating blank line.
                while (true) {
                    var tl: usize = 0;
                    while (true) {
                        const c = try self.readByte();
                        if (c == '\n') break;
                        if (c != '\r') tl += 1;
                    }
                    if (tl == 0) break;
                }
                break;
            }
            if (chunk_len > max or out.items.len > max - chunk_len) return error.StreamTooLong;
            const base = out.items.len;
            try out.resize(base + chunk_len);
            var got: usize = 0;
            while (got < chunk_len) {
                const chunk = try self.moreBody();
                const take = @min(chunk.len, chunk_len - got);
                @memcpy(out.items[base + got .. base + got + take], chunk[0..take]);
                self.body_pos += take;
                got += take;
            }
            const cr = try self.readByte();
            if (cr == '\r') {
                if (try self.readByte() != '\n') return error.BadChunk;
            } else if (cr != '\n') return error.BadChunk;
        }
        return out.toOwnedSlice();
    }

    fn readBodyAlloc(self: *HttpConn, alloc: std.mem.Allocator, max: usize) ![]u8 {
        if (self.head.transfer_encoding == .chunked) return self.readChunkedBody(alloc, max);
        const total_u64 = self.head.content_length orelse 0;
        if (total_u64 > max) return error.StreamTooLong;
        const total: usize = @intCast(total_u64);
        const out = try alloc.alloc(u8, total);
        var got: usize = 0;
        while (got < total) {
            const chunk = try self.moreBody();
            const take = @min(chunk.len, total - got);
            @memcpy(out[got .. got + take], chunk[0..take]);
            self.body_pos += take;
            got += take;
        }
        return out;
    }
};

fn respond(req: *HttpConn, r: Resp) void {
    const phrase = r.status.phrase() orelse "";
    var hdr = std.ArrayList(u8).init(std.heap.page_allocator);
    defer hdr.deinit();
    const w = hdr.writer();
    w.print("HTTP/1.1 {d} {s}\r\n", .{ @intFromEnum(r.status), phrase }) catch return;
    // Keep the hub's historical one-request-per-connection behavior.
    w.writeAll("connection: close\r\n") catch return;
    w.print("content-length: {d}\r\n", .{r.body.len}) catch return;
    w.print("content-type: {s}\r\n", .{r.content_type}) catch return;
    if (r.content_disposition) |cd| w.print("content-disposition: {s}\r\n", .{cd}) catch return;
    if (r.cache_control) |cc| w.print("cache-control: {s}\r\n", .{cc}) catch return;
    w.writeAll("\r\n") catch return;
    req.sendAll(hdr.items) catch return;
    // Match std.http.Server: HEAD responses carry headers but no body.
    if (req.head.method != .HEAD) req.sendAll(r.body) catch return;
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

fn isJsonRequest(req: *const HttpConn) bool {
    const ct = req.head.content_type orelse return false;
    const semi = std.mem.indexOfScalar(u8, ct, ';') orelse ct.len;
    const media = std.mem.trim(u8, ct[0..semi], " \t");
    return std.ascii.eqlIgnoreCase(media, "application/json");
}

fn supervisorError(alloc: std.mem.Allocator, e: anyerror, invalid_msg: []const u8) Resp {
    return switch (e) {
        error.NotFound => jsonError(alloc, .not_found, "game not found"),
        error.InvalidInput => jsonError(alloc, .bad_request, invalid_msg),
        error.AlreadyActive => jsonError(alloc, .conflict, "recording already active"),
        error.InvalidConfig => jsonError(alloc, .bad_request, "invalid game configuration"),
        error.OutOfMemory => jsonError(alloc, .internal_server_error, "OutOfMemory"),
        else => jsonError(alloc, .internal_server_error, @errorName(e)),
    };
}

fn supervisorUnavailable(alloc: std.mem.Allocator) Resp {
    return jsonError(alloc, .internal_server_error, "auto-tracking supervisor unavailable");
}

/// True for IPv4 127.0.0.0/8, IPv6 ::1, and IPv4-mapped loopback (::ffff:127.0.0.0/104).
fn isLoopback(addr: std.net.Address) bool {
    return switch (addr.any.family) {
        std.posix.AF.INET => blk: {
            const b: *const [4]u8 = @ptrCast(&addr.in.sa.addr);
            break :blk b[0] == 127;
        },
        std.posix.AF.INET6 => blk: {
            const b = addr.in6.sa.addr;
            const zero15 = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
            if (std.mem.eql(u8, b[0..15], &zero15) and b[15] == 1) break :blk true;
            const v4mapped = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
            break :blk std.mem.eql(u8, b[0..12], &v4mapped) and b[12] == 127;
        },
        else => false,
    };
}

fn parseJsonObject(alloc: std.mem.Allocator, body: []const u8) !std.json.ObjectMap {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{ .duplicate_field_behavior = .use_last }) catch return error.InvalidJson;
    return switch (parsed) {
        .object => |o| o,
        else => error.InvalidJson,
    };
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
        .game_id = n.header.game_id,
        .game_exe = n.header.game_exe,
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

fn readBody(alloc: std.mem.Allocator, req: *HttpConn) ![]u8 {
    return try req.readBodyAlloc(alloc, 256 << 20);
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

fn dispatch(alloc: std.mem.Allocator, hub: *const Hub, req: *HttpConn, peer_loopback: bool) Resp {
    const target = req.head.target;
    var path = target;
    var query: []const u8 = "";
    if (std.mem.indexOfScalar(u8, target, '?')) |q| {
        path = target[0..q];
        query = target[q + 1 ..];
    }
    const method = req.head.method;

    // Auto-tracking control endpoints are loopback-only (no CORS headers are added).
    if (std.mem.startsWith(u8, path, "/api/games") or
        std.mem.startsWith(u8, path, "/api/recording") or
        std.mem.startsWith(u8, path, "/api/settings") or
        std.mem.eql(u8, path, "/api/autostart") or
        std.mem.eql(u8, path, "/api/shutdown"))
    {
        if (!peer_loopback) return jsonError(alloc, .forbidden, "local requests only");
    }

    // GET / — dashboard (server for any method on "/" like Go mux)
    if (std.mem.eql(u8, path, "/")) {
        return .{ .status = .ok, .content_type = "text/html; charset=utf-8", .body = index_html };
    }

    // GET /games — embedded auto-tracked games UI.
    if (std.mem.eql(u8, path, "/games") or std.mem.eql(u8, path, "/games/")) {
        if (method != .GET) return jsonError(alloc, .method_not_allowed, "method not allowed");
        return .{
            .status = .ok,
            .content_type = "text/html; charset=utf-8",
            .body = games_html,
            .cache_control = "no-store",
        };
    }

    // GET /library — embedded game-centric Library UI.
    if (std.mem.eql(u8, path, "/library") or std.mem.eql(u8, path, "/library/")) {
        if (method != .GET) return jsonError(alloc, .method_not_allowed, "method not allowed");
        return .{
            .status = .ok,
            .content_type = "text/html; charset=utf-8",
            .body = library_html,
            .cache_control = "no-store",
        };
    }

    // GET /compare?a=<id>&b=<id> — side-by-side run comparison page (query is read client-side).
    if (std.mem.eql(u8, path, "/compare")) {
        if (method != .GET) return jsonError(alloc, .method_not_allowed, "method not allowed");
        return .{
            .status = .ok,
            .content_type = "text/html; charset=utf-8",
            .body = compare_html,
            .cache_control = "no-store",
        };
    }

    // Embedded brand assets shared by the hub UI pages.
    if (std.mem.eql(u8, path, "/favicon.ico")) {
        if (method != .GET) return jsonError(alloc, .method_not_allowed, "method not allowed");
        return .{
            .status = .ok,
            .content_type = "image/x-icon",
            .body = favicon_ico,
            .cache_control = "public, max-age=86400",
        };
    }
    if (std.mem.eql(u8, path, "/icon.png")) {
        if (method != .GET) return jsonError(alloc, .method_not_allowed, "method not allowed");
        return .{
            .status = .ok,
            .content_type = "image/png",
            .body = app_icon_png,
            .cache_control = "public, max-age=86400",
        };
    }
    if (std.mem.eql(u8, path, "/wordmark.png")) {
        if (method != .GET) return jsonError(alloc, .method_not_allowed, "method not allowed");
        return .{
            .status = .ok,
            .content_type = "image/png",
            .body = wordmark_png,
            .cache_control = "public, max-age=86400",
        };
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

    // Auto-tracked games API: list/add/scan/patch/delete.
    if (std.mem.eql(u8, path, "/api/games")) {
        if (method == .GET) {
            const sup = hub.supervisor orelse return supervisorUnavailable(alloc);
            const body = supervisor.listGamesJson(sup, alloc) catch |e| return supervisorError(alloc, e, "invalid game request");
            return .{ .status = .ok, .content_type = "application/json", .body = body };
        } else if (method == .POST) {
            if (!isJsonRequest(req)) return jsonError(alloc, .unsupported_media_type, "Content-Type must be application/json");
            const sup = hub.supervisor orelse return supervisorUnavailable(alloc);
            const body = req.readBodyAlloc(alloc, 1 << 20) catch |e| return jsonError(alloc, .bad_request, @errorName(e));
            const obj = parseJsonObject(alloc, body) catch return jsonError(alloc, .bad_request, "invalid JSON object");
            var label: []const u8 = "";
            var exe: []const u8 = "";
            if (obj.get("exe")) |v| {
                switch (v) {
                    .string => |s| exe = s,
                    else => return jsonError(alloc, .bad_request, "exe must be a string"),
                }
            } else return jsonError(alloc, .bad_request, "exe is required");
            if (obj.get("label")) |v| {
                switch (v) {
                    .string => |s| label = s,
                    .null => {},
                    else => return jsonError(alloc, .bad_request, "label must be a string"),
                }
            }
            if (exe.len == 0) return jsonError(alloc, .bad_request, "exe is required");
            const resp_body = supervisor.addGameJson(sup, alloc, label, exe) catch |e|
                return supervisorError(alloc, e, "invalid game: exe must be a .exe file name or path");
            return .{ .status = .ok, .content_type = "application/json", .body = resp_body };
        } else {
            return jsonError(alloc, .method_not_allowed, "method not allowed");
        }
    }

    // POST /api/games/scan — discover installed Steam/Epic games (must match before /api/games/<id>).
    if (std.mem.eql(u8, path, "/api/games/scan")) {
        if (method != .POST) return jsonError(alloc, .method_not_allowed, "method not allowed");
        if (!isJsonRequest(req)) return jsonError(alloc, .unsupported_media_type, "Content-Type must be application/json");
        const sup = hub.supervisor orelse return supervisorUnavailable(alloc);
        const body = req.readBodyAlloc(alloc, 1 << 20) catch |e| return jsonError(alloc, .bad_request, @errorName(e));
        const trimmed = std.mem.trim(u8, body, " \t\r\n");
        if (trimmed.len > 0) {
            _ = parseJsonObject(alloc, trimmed) catch return jsonError(alloc, .bad_request, "invalid JSON object");
        }
        const resp_body = supervisor.scanGamesJson(sup, alloc) catch |e| return supervisorError(alloc, e, "invalid scan request");
        return .{ .status = .ok, .content_type = "application/json", .body = resp_body };
    }

    // PATCH/DELETE /api/games/<id>.
    if (std.mem.startsWith(u8, path, "/api/games/")) {
        const raw_rest = path["/api/games/".len..];
        if (raw_rest.len == 0 or std.mem.indexOfScalar(u8, raw_rest, '/') != null) return jsonError(alloc, .not_found, "not found");
        if (method != .PATCH and method != .DELETE) return jsonError(alloc, .method_not_allowed, "method not allowed");
        const decoded = percentDecode(alloc, raw_rest) catch return jsonError(alloc, .internal_server_error, "OutOfMemory");
        const id = sanitizeId(alloc, decoded) catch return jsonError(alloc, .internal_server_error, "OutOfMemory");
        if (id.len == 0) return jsonError(alloc, .not_found, "game not found");
        const sup = hub.supervisor orelse return supervisorUnavailable(alloc);
        if (method == .PATCH) {
            if (!isJsonRequest(req)) return jsonError(alloc, .unsupported_media_type, "Content-Type must be application/json");
            const body = req.readBodyAlloc(alloc, 1 << 20) catch |e| return jsonError(alloc, .bad_request, @errorName(e));
            const obj = parseJsonObject(alloc, body) catch return jsonError(alloc, .bad_request, "invalid JSON object");
            const enabled_val = obj.get("enabled") orelse return jsonError(alloc, .bad_request, "enabled must be a boolean");
            switch (enabled_val) {
                .bool => {},
                else => return jsonError(alloc, .bad_request, "enabled must be a boolean"),
            }
            const resp_body = supervisor.patchGameJson(sup, alloc, id, body) catch |e|
                return supervisorError(alloc, e, "enabled must be a boolean");
            return .{ .status = .ok, .content_type = "application/json", .body = resp_body };
        } else {
            const resp_body = supervisor.deleteGameJson(sup, alloc, id) catch |e| return supervisorError(alloc, e, "invalid game id");
            return .{ .status = .ok, .content_type = "application/json", .body = resp_body };
        }
    }

    // GET /api/recording and POST /api/recording/stop.
    if (std.mem.eql(u8, path, "/api/recording")) {
        if (method != .GET) return jsonError(alloc, .method_not_allowed, "method not allowed");
        const sup = hub.supervisor orelse return supervisorUnavailable(alloc);
        const body = supervisor.statusJson(sup, alloc) catch |e| return supervisorError(alloc, e, "invalid recording request");
        return .{ .status = .ok, .content_type = "application/json", .body = body };
    }
    if (std.mem.eql(u8, path, "/api/recording/stop")) {
        if (method != .POST) return jsonError(alloc, .method_not_allowed, "method not allowed");
        if (!isJsonRequest(req)) return jsonError(alloc, .unsupported_media_type, "Content-Type must be application/json");
        const sup = hub.supervisor orelse return supervisorUnavailable(alloc);
        _ = req.readBodyAlloc(alloc, 1 << 20) catch |e| return jsonError(alloc, .bad_request, @errorName(e));
        const body = supervisor.stopRecordingJson(sup, alloc) catch |e| return supervisorError(alloc, e, "invalid stop request");
        return .{ .status = .ok, .content_type = "application/json", .body = body };
    }
    if (std.mem.eql(u8, path, "/api/recording/start")) {
        if (method != .POST) return jsonError(alloc, .method_not_allowed, "method not allowed");
        if (!isJsonRequest(req)) return jsonError(alloc, .unsupported_media_type, "Content-Type must be application/json");
        const sup = hub.supervisor orelse return supervisorUnavailable(alloc);
        const body = req.readBodyAlloc(alloc, 1 << 20) catch |e| return jsonError(alloc, .bad_request, @errorName(e));
        const resp_body = supervisor.startRecordingJson(sup, alloc, body) catch |e| return supervisorError(alloc, e, "invalid recording start request");
        return .{ .status = .ok, .content_type = "application/json", .body = resp_body };
    }

    // POST /api/shutdown — graceful hub shutdown (body may be empty or a JSON object).
    if (std.mem.eql(u8, path, "/api/shutdown")) {
        if (method != .POST) return jsonError(alloc, .method_not_allowed, "method not allowed");
        if (!isJsonRequest(req)) return jsonError(alloc, .unsupported_media_type, "Content-Type must be application/json");
        const body = req.readBodyAlloc(alloc, 1 << 20) catch |e| return jsonError(alloc, .bad_request, @errorName(e));
        const trimmed = std.mem.trim(u8, body, " \t\r\n");
        if (trimmed.len > 0) {
            _ = parseJsonObject(alloc, trimmed) catch return jsonError(alloc, .bad_request, "invalid JSON object");
        }
        if (hub.shutdown) |flag| flag.store(true, .seq_cst);
        return .{ .status = .ok, .content_type = "application/json", .body = "{\"shuttingDown\":true}\n" };
    }

    // GET/PUT /api/autostart — Windows-login autostart setting (HKCU Run value).
    // The command line's --hidden flag follows the persisted startMinimized setting.
    if (std.mem.eql(u8, path, "/api/autostart")) {
        const hidden = if (hub.settings) |s| s.snapshot().start_minimized else true;
        if (method == .GET) {
            const resp_body = autostart.statusJsonWith(alloc, hidden) catch |e|
                return jsonError(alloc, .internal_server_error, @errorName(e));
            return .{ .status = .ok, .content_type = "application/json", .body = resp_body };
        } else if (method == .PUT) {
            if (!isJsonRequest(req)) return jsonError(alloc, .unsupported_media_type, "Content-Type must be application/json");
            const body = req.readBodyAlloc(alloc, 1 << 20) catch |e| return jsonError(alloc, .bad_request, @errorName(e));
            const obj = parseJsonObject(alloc, body) catch return jsonError(alloc, .bad_request, "invalid JSON object");
            const enabled_val = obj.get("enabled") orelse return jsonError(alloc, .bad_request, "enabled must be a boolean");
            const enabled = switch (enabled_val) {
                .bool => |b| b,
                else => return jsonError(alloc, .bad_request, "enabled must be a boolean"),
            };
            const resp_body = autostart.setEnabledWith(alloc, enabled, hidden) catch |e|
                return jsonError(alloc, .internal_server_error, @errorName(e));
            return .{ .status = .ok, .content_type = "application/json", .body = resp_body };
        } else {
            return jsonError(alloc, .method_not_allowed, "method not allowed");
        }
    }

    // GET/PUT /api/settings — persisted hub settings (settings.json).
    if (std.mem.eql(u8, path, "/api/settings")) {
        const st = hub.settings orelse return jsonError(alloc, .internal_server_error, "settings unavailable");
        if (method == .GET) {
            const resp_body = st.statusJson(alloc) catch |e|
                return jsonError(alloc, .internal_server_error, @errorName(e));
            return .{ .status = .ok, .content_type = "application/json", .body = resp_body };
        } else if (method == .PUT) {
            if (!isJsonRequest(req)) return jsonError(alloc, .unsupported_media_type, "Content-Type must be application/json");
            const body = req.readBodyAlloc(alloc, 1 << 20) catch |e| return jsonError(alloc, .bad_request, @errorName(e));
            const before = st.snapshot();
            const after = st.updateJson(body) catch |e| switch (e) {
                error.InvalidInput => return jsonError(alloc, .bad_request, "invalid settings"),
                error.OutOfMemory => return jsonError(alloc, .internal_server_error, "OutOfMemory"),
                error.Io => return jsonError(alloc, .internal_server_error, "Io"),
            };
            if (before.start_minimized != after.start_minimized) {
                const enabled = autostart.isEnabled(alloc) catch |e|
                    return jsonError(alloc, .internal_server_error, @errorName(e));
                if (enabled) {
                    const rewritten = autostart.setEnabledWith(alloc, true, after.start_minimized) catch |e|
                        return jsonError(alloc, .internal_server_error, @errorName(e));
                    _ = rewritten;
                }
            }
            const resp_body = st.statusJson(alloc) catch |e|
                return jsonError(alloc, .internal_server_error, @errorName(e));
            return .{ .status = .ok, .content_type = "application/json", .body = resp_body };
        } else {
            return jsonError(alloc, .method_not_allowed, "method not allowed");
        }
    }

    // POST /api/settings/open-data — open the data directory in Explorer.
    // Test seam: non-empty POLS_NO_OPEN skips the Explorer spawn and still succeeds.
    if (std.mem.eql(u8, path, "/api/settings/open-data")) {
        if (method != .POST) return jsonError(alloc, .method_not_allowed, "method not allowed");
        if (!isJsonRequest(req)) return jsonError(alloc, .unsupported_media_type, "Content-Type must be application/json");
        const body = req.readBodyAlloc(alloc, 1 << 20) catch |e| return jsonError(alloc, .bad_request, @errorName(e));
        const trimmed = std.mem.trim(u8, body, " \t\r\n");
        if (trimmed.len > 0) {
            _ = parseJsonObject(alloc, trimmed) catch return jsonError(alloc, .bad_request, "invalid JSON object");
        }
        const skip_open = if (win.getEnvUtf8(alloc, "POLS_NO_OPEN")) |v| v.len > 0 else false;
        if (!skip_open) {
            const dir = if (hub.data_dir.len > 0) hub.data_dir else if (hub.settings) |s| s.dataDir() else "";
            if (dir.len == 0 or !win.openFolderPath(dir)) {
                return jsonError(alloc, .internal_server_error, "failed to open data folder");
            }
        }
        return .{ .status = .ok, .content_type = "application/json", .body = "{\"opened\":true}\n" };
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
    const peer_loopback = isLoopback(conn.address);
    // Apply socket read/write timeouts before receiveHead()/body reads so idle
    // or partial HTTP requests cannot pin a worker thread forever.
    setConnIoTimeouts(conn.stream.handle);
    var req = HttpConn{ .stream = conn.stream };
    req.receiveHead() catch return;
    const start = win.nowSec();
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const target = req.head.target;
    var path = target;
    if (std.mem.indexOfScalar(u8, target, '?')) |q| path = target[0..q];
    const method_name = @tagName(req.head.method);
    const r = dispatch(alloc, &hub, &req, peer_loopback);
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
        \\  pols serve [-addr host:port] [-data dir] [--hidden] [--no-tray]
        \\                                             serve dashboard + reports (default 127.0.0.1:8787)
        \\  pols import-amd [dir] [-data dir]  import latest Adrenalin CSV/FrameTime logs
        \\  pols import <file> [-format auto|afterburner|hwinfo|presentmon|capframex] [-label text] [-data dir]
        \\                                     import an Afterburner/RivaTuner, HWiNFO, PresentMon or CapFrameX log
        \\  pols sanitize <file> [-out path] [-label text] [-force]
        \\                                     write a redacted .pols copy for sharing
        \\  pols list [-data dir]              list runs as JSON
        \\
    , .{});
}

fn waitListenerReady(sock: std.posix.socket_t, timeout_ms: i32) bool {
    const ws = std.os.windows.ws2_32;
    var pfd = [1]ws.WSAPOLLFD{.{ .fd = sock, .events = ws.POLL.RDNORM, .revents = 0 }};
    const rc = ws.WSAPoll(&pfd, 1, timeout_ms);
    if (rc == ws.SOCKET_ERROR) {
        win.sleepMs(25);
        return false;
    }
    return rc > 0;
}

const SupervisorShutdown = struct {
    sup: ?*supervisor.Supervisor,
    done: std.atomic.Value(bool),
};

fn runSupervisorShutdown(ctx: *SupervisorShutdown) void {
    if (ctx.sup) |s| supervisor.shutdownGraceful(s, 10_000);
    ctx.done.store(true, .seq_cst);
}

pub fn serve(alloc: std.mem.Allocator, args: []const []const u8) u8 {
    win.initQpc();
    win.installCtrlHandler();
    var addr: []const u8 = "127.0.0.1:8787";
    var data_dir: []const u8 = "";
    var hidden = false;
    var no_tray = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            printUsage();
            return 0;
        } else if (std.mem.eql(u8, a, "--hidden") or std.mem.eql(u8, a, "-hidden")) {
            hidden = true;
        } else if (std.mem.eql(u8, a, "--no-tray") or std.mem.eql(u8, a, "-no-tray")) {
            no_tray = true;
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
    if (hidden) win.hideConsoleWindow();
    if (!no_tray) {
        if (win.getEnvUtf8(alloc, "POLS_NO_TRAY")) |v| {
            defer alloc.free(v);
            if (v.len > 0) no_tray = true;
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
    const settings_ptr = settings.create(alloc, data_dir) catch |e| {
        win.eprint("cannot load settings: {s}\n", .{@errorName(e)});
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

    // Auto-tracking supervisor: always uploads back to this hub on 127.0.0.1 even
    // when the listener is bound to 0.0.0.0/localhost.
    var listen_port = address.getPort();
    if (listen_port == 0) listen_port = listener.listen_address.getPort();
    const upload_url = std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/api/runs", .{listen_port}) catch "";
    var sup: ?*supervisor.Supervisor = null;
    if (upload_url.len > 0) {
        if (supervisor.create(alloc, data_dir, runs_dir, upload_url)) |s| {
            supervisor.start(s);
            sup = s;
            logInfo("auto-tracked games: {s}", .{upload_url});
        } else |e| {
            logInfo("auto-tracked games unavailable: {s}", .{@errorName(e)});
        }
    } else {
        logInfo("auto-tracked games unavailable: out of memory", .{});
    }
    const shutdown_flag: ?*std.atomic.Value(bool) = blk: {
        const p = alloc.create(std.atomic.Value(bool)) catch break :blk null;
        p.* = std.atomic.Value(bool).init(false);
        break :blk p;
    };
    const hub = Hub{ .runs_dir = runs_dir, .supervisor = sup, .shutdown = shutdown_flag, .settings = settings_ptr, .data_dir = data_dir };

    var tray_handle: ?*tray.Tray = null;
    if (!no_tray) {
        if (sup) |s| {
            if (shutdown_flag) |flag| {
                tray_handle = tray.start(alloc, .{ .port = listen_port, .supervisor = s, .shutdown = flag, .settings = settings_ptr });
                if (tray_handle != null) {
                    logInfo("tray icon active (use --no-tray to disable)", .{});
                } else {
                    logInfo("tray icon unavailable", .{});
                }
            }
        }
    }

    var shutting_down = false;
    var inline_shutdown = false;
    var shutdown_run = SupervisorShutdown{ .sup = sup, .done = std.atomic.Value(bool).init(false) };
    var shutdown_thread: ?std.Thread = null;
    while (true) {
        const flag_requested = if (shutdown_flag) |f| f.load(.seq_cst) else false;
        if (!shutting_down and (flag_requested or win.stopRequested())) {
            shutting_down = true;
            logInfo("shutdown requested: stopping active recording and waiting for recorder to finalize", .{});
            if (sup != null) {
                shutdown_thread = std.Thread.spawn(.{}, runSupervisorShutdown, .{&shutdown_run}) catch blk: {
                    inline_shutdown = true;
                    break :blk null;
                };
            }
        }
        if (shutting_down) {
            if (shutdown_thread == null or shutdown_run.done.load(.seq_cst)) break;
        }
        if (!waitListenerReady(listener.stream.handle, 250)) continue;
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

    if (shutting_down) {
        if (shutdown_thread) |t| {
            t.join();
        } else if (inline_shutdown) {
            if (sup) |s| supervisor.shutdownGraceful(s, 10_000);
        }
        logInfo("shutdown complete", .{});
    }
    if (tray_handle) |t| tray.stop(t);
    return 0;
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
