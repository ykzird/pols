// `pols record` — ADLX + Win32 poller (ported from poller/pols.cpp).
const std = @import("std");
const win = @import("win.zig");
const adlx = @import("adlx.zig");
const format = @import("format.zig");

pub const M_COUNT: usize = 16;
const M_FPS = 0;
const M_FRAMETIME = 1;
const M_GPU_USAGE = 2;
const M_GPU_TEMP = 3;
const M_GPU_HOTSPOT = 4;
const M_GPU_POWER = 5;
const M_GPU_SCLK = 6;
const M_GPU_MCLK = 7;
const M_GPU_FAN = 8;
const M_GPU_VOLTAGE = 9;
const M_GPU_VRAM = 10;
const M_RAM_USED = 11;
const M_CPU_USAGE = 12;
const M_RAM_PCT = 13;
const M_CPU_FREQ = 14;
const M_GPU_VRAM_PCT = 15;

const COLS = [M_COUNT]format.Column{
    .{ .key = "fps", .label = "FPS", .unit = "FPS", .decimals = 1, .chart = "Framerate", .color = "#5ec8ff" },
    .{ .key = "frame_ms", .label = "Frame time", .unit = "ms", .decimals = 2, .chart = "Frame time", .color = "#ff6b5e" },
    .{ .key = "gpu_usage", .label = "GPU utilization", .unit = "%", .decimals = 1, .chart = "GPU utilization", .color = "#ff6b5e" },
    .{ .key = "gpu_temp", .label = "GPU temp", .unit = "°C", .decimals = 1, .chart = "GPU temperatures", .color = "#ff9f43" },
    .{ .key = "gpu_hotspot", .label = "GPU hotspot", .unit = "°C", .decimals = 1, .chart = "GPU temperatures", .color = "#ff5c4d" },
    .{ .key = "gpu_power", .label = "GPU power", .unit = "W", .decimals = 0, .chart = "GPU power", .color = "#ffd166" },
    .{ .key = "gpu_sclk", .label = "GPU core clock", .unit = "MHz", .decimals = 0, .chart = "GPU clocks", .color = "#5ec8ff" },
    .{ .key = "gpu_mclk", .label = "GPU memory clock", .unit = "MHz", .decimals = 0, .chart = "GPU clocks", .color = "#8dff9e" },
    .{ .key = "gpu_fan", .label = "GPU fan", .unit = "RPM", .decimals = 0, .chart = "GPU fan", .color = "#c792ea" },
    .{ .key = "gpu_voltage", .label = "GPU voltage", .unit = "mV", .decimals = 0, .chart = "GPU voltage", .color = "#93c5fd" },
    .{ .key = "gpu_vram", .label = "VRAM used", .unit = "MB", .decimals = 0, .chart = "Memory", .color = "#4dd0e1" },
    .{ .key = "ram_used", .label = "System RAM used", .unit = "MB", .decimals = 0, .chart = "Memory", .color = "#a3e635" },
    .{ .key = "cpu_usage", .label = "CPU utilization", .unit = "%", .decimals = 1, .chart = "CPU & RAM utilization", .color = "#a3e635" },
    .{ .key = "ram_pct", .label = "System RAM", .unit = "%", .decimals = 1, .chart = "CPU & RAM utilization", .color = "#c792ea" },
    .{ .key = "cpu_freq", .label = "CPU frequency", .unit = "MHz", .decimals = 0, .chart = "CPU clock", .color = "#2dd4bf" },
    .{ .key = "gpu_vram_pct", .label = "VRAM utilization", .unit = "%", .decimals = 1, .chart = "VRAM utilization", .color = "#4dd0e1" },
};

const Sample = struct {
    t: u32,
    v: [M_COUNT]f32,
};

const Options = struct {
    interval_ms: i64 = 50,
    seconds: f64 = 0,
    out_root: []const u8 = "",
    label: []const u8 = "",
    upload: []const u8 = "",
    watch: []const u8 = "",
    stop_event: []const u8 = "",
    game_id: []const u8 = "",
    game_exe: []const u8 = "",
    no_report: bool = false,
    no_csv: bool = false,
    hotkey_vk: i64 = 120, // VK_F9
    bad_args: bool = false,
};

pub fn printUsage() void {
    win.print(
        \\Pols poller — tiny live ADLX telemetry recorder
        \\Usage: pols record [options]   (or: pols.exe [options])
        \\  --interval <ms>     sampling interval, default 50 ms (min 1)
        \\  --seconds <n>       auto-stop after n seconds (default: run until F9 / Ctrl+C)
        \\  --label <text>      run label (default: watch exe name or "Pols run")
        \\  --watch <exe>       stop when this process exits (e.g. Starfield.exe)
        \\  --stop-event <name> stop cleanly when this Windows named event is signaled
        \\  --game-id <id>      optional tracked game id stored in the recording header
        \\  --game-exe <exe>    optional game executable name stored in the recording header
        \\  --out <dir>         output root (default: %%USERPROFILE%%\Documents\pols\runs)
        \\  --upload <url>      POST metrics.pols to a Pols hub after the run
        \\  --no-report         skip report.html
        \\  --no-csv            skip metrics.csv
        \\  --hotkey <vk|0>     stop hotkey virtual-key code, default F9 (120), 0 disables
        \\  --help              show this help
        \\
    , .{});
}

fn parseArgs(allocator: std.mem.Allocator, args: []const []const u8) Options {
    var o = Options{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            printUsage();
            std.process.exit(0);
        } else if (std.mem.eql(u8, a, "--interval")) {
            const v = needValue(args, &i, "--interval", &o);
            o.interval_ms = std.fmt.parseInt(i64, v, 10) catch 0;
            if (o.interval_ms < 1) o.interval_ms = 1;
        } else if (std.mem.eql(u8, a, "--seconds")) {
            const v = needValue(args, &i, "--seconds", &o);
            o.seconds = std.fmt.parseFloat(f64, v) catch 0;
        } else if (std.mem.eql(u8, a, "--label")) {
            o.label = needValue(args, &i, "--label", &o);
        } else if (std.mem.eql(u8, a, "--watch")) {
            o.watch = needValue(args, &i, "--watch", &o);
        } else if (std.mem.eql(u8, a, "--stop-event")) {
            o.stop_event = needValue(args, &i, "--stop-event", &o);
        } else if (std.mem.eql(u8, a, "--game-id")) {
            o.game_id = needValue(args, &i, "--game-id", &o);
        } else if (std.mem.eql(u8, a, "--game-exe")) {
            o.game_exe = needValue(args, &i, "--game-exe", &o);
        } else if (std.mem.eql(u8, a, "--out")) {
            o.out_root = needValue(args, &i, "--out", &o);
        } else if (std.mem.eql(u8, a, "--upload")) {
            o.upload = needValue(args, &i, "--upload", &o);
        } else if (std.mem.eql(u8, a, "--no-report")) {
            o.no_report = true;
        } else if (std.mem.eql(u8, a, "--no-csv")) {
            o.no_csv = true;
        } else if (std.mem.eql(u8, a, "--hotkey")) {
            const v = needValue(args, &i, "--hotkey", &o);
            o.hotkey_vk = std.fmt.parseInt(i64, v, 10) catch 0;
            if (o.hotkey_vk < 0 or o.hotkey_vk > 255) o.hotkey_vk = 0; // reject out-of-range VKs (0 disables)
        } else {
            win.print("unknown option: {s}\n", .{a});
            o.bad_args = true;
        }
    }
    if (o.out_root.len == 0) o.out_root = win.defaultOutRoot(allocator);
    if (o.upload.len == 0) {
        if (win.getEnvUtf8(allocator, "POLS_UPLOAD")) |env| o.upload = env;
    }
    if (o.label.len == 0) {
        if (o.watch.len > 0) {
            var base = o.watch;
            if (std.mem.lastIndexOfAny(u8, base, "\\/")) |p| base = base[p + 1 ..];
            if (base.len > 4 and std.ascii.eqlIgnoreCase(base[base.len - 4 ..], ".exe")) base = base[0 .. base.len - 4];
            o.label = base;
        } else {
            o.label = "Pols run";
        }
    }
    return o;
}

fn needValue(args: []const []const u8, i: *usize, flag: []const u8, o: *Options) []const u8 {
    if (i.* + 1 >= args.len) {
        win.print("missing value for {s}\n", .{flag});
        o.bad_args = true;
        return "";
    }
    i.* += 1;
    return args[i.*];
}

/// ADLX sometimes returns a 9999 FPS resume sentinel for one or two samples right
/// after an FPS-unavailable gap. Treat implausible FPS as missing (both fps and
/// frame_ms stay NaN) so it doesn't become a 0.1 ms frame-time spike. Negative
/// and zero values keep their previous behaviour.
pub fn isPlausibleFps(f: c_int) bool {
    return f <= 1000;
}

/// Desktop GPU fans spin at most a few thousand RPM (consumer cards <= ~4000,
/// high-static-pressure server fans <= ~8000). ADLX has been observed to emit
/// one-frame glitch readings of 16000-34000 RPM, so anything outside
/// 0..10000 RPM is treated as missing (NaN) instead of being stored. Normal
/// readings, including 0 RPM, pass through unchanged.
pub fn isPlausibleFanRpm(v: c_int) bool {
    return v >= 0 and v <= 10000;
}

/// Round to 3 significant digits (C++ poller used printf "%.3g" for rateHz).
fn round3Sig(v: f64) f64 {
    if (v == 0 or !std.math.isFinite(v)) return v;
    const exp = std.math.floor(std.math.log10(@abs(v)));
    const scale = std.math.pow(f64, 10.0, 2.0 - exp);
    return @round(v * scale) / scale;
}

fn writeFileAll(path: []const u8, data: []const u8) bool {
    const f = std.fs.cwd().createFile(path, .{}) catch return false;
    defer f.close();
    f.writeAll(data) catch return false;
    return true;
}

fn buildCsv(allocator: std.mem.Allocator, samples: []const Sample) ![]u8 {
    var csv = std.ArrayList(u8).init(allocator);
    errdefer csv.deinit();
    const w = csv.writer();
    try w.writeAll("t_ms");
    for (COLS) |c| {
        try w.writeByte(',');
        try w.writeAll(c.key);
    }
    try w.writeAll("\r\n");
    for (samples) |s| {
        try w.print("{d}", .{s.t});
        for (s.v) |v| {
            try w.writeByte(',');
            if (!std.math.isNan(v)) try w.print("{d:.4}", .{v});
        }
        try w.writeAll("\r\n");
    }
    return csv.toOwnedSlice();
}

fn buildStandaloneReport(allocator: std.mem.Allocator, header_json: []const u8, samples: []const Sample) ![]u8 {
    var payload = std.ArrayList(u8).init(allocator);
    defer payload.deinit();
    const pw = payload.writer();
    const hr = if (header_json.len > 0 and header_json[header_json.len - 1] == '}') header_json[0 .. header_json.len - 1] else header_json;
    try pw.writeAll(hr);
    try pw.writeAll(",\"samples\":[");
    for (samples, 0..) |s, si| {
        if (si > 0) try pw.writeByte(',');
        try pw.print("[{d}", .{s.t});
        for (s.v) |v| {
            try pw.writeByte(',');
            try format.writeG32(pw, v);
        }
        try pw.writeByte(']');
    }
    try pw.writeAll("]}");

    const tok = "__POLS_DATA__";
    const tpl = format.report_template;
    const pos = std.mem.indexOf(u8, tpl, tok) orelse tpl.len;
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    try out.appendSlice(tpl[0..pos]);
    if (pos < tpl.len) {
        try out.appendSlice(payload.items);
        try out.appendSlice(tpl[pos + tok.len ..]);
    }
    return out.toOwnedSlice();
}

pub fn run(allocator: std.mem.Allocator, args: []const []const u8) u8 {
    win.setConsoleUtf8();
    win.initQpc();
    const opt = parseArgs(allocator, args);
    if (opt.bad_args) {
        printUsage();
        return 2;
    }
    var stop_event_handle: ?win.HANDLE = null;
    if (opt.stop_event.len > 0) {
        stop_event_handle = win.openExistingEvent(opt.stop_event) orelse {
            win.eprint("error: cannot open stop event \"{s}\" (is Pols Hub running?)\n", .{opt.stop_event});
            return 2;
        };
    }
    defer {
        if (stop_event_handle) |h| win.closeHandle(h);
    }
    win.installCtrlHandler();
    win.g_stop_requested.store(false, .seq_cst);

    var info = adlx.InitErrorInfo{ .err = error.DllNotFound };
    var sess = adlx.init(allocator, &info) catch |e| {
        switch (e) {
            error.DllNotFound => win.print("error: amdadlx64.dll not found (AMD driver / ADLX not installed?)\n", .{}),
            error.MissingEntryPoints => win.print("error: ADLX entry points missing\n", .{}),
            error.InitFailed => win.print("error: ADLX init failed ({d})\n", .{info.code}),
            error.NoGpu => win.print("error: no AMD GPU found via ADLX\n", .{}),
            error.NoPerfServices => win.print("error: performance monitoring unavailable\n", .{}),
            error.OutOfMemory => win.print("error: out of memory\n", .{}),
        }
        return 3;
    };
    var sess_alive = true;
    defer if (sess_alive) sess.deinit();

    // timestamps for run id
    const st_local = win.getLocalTime();
    const st_utc = win.getSystemTime();
    var id_buf: [64]u8 = undefined;
    const id_buf_slice = win.formatDateId(st_local, &id_buf);
    const id_base = allocator.dupe(u8, id_buf_slice) catch return 1;
    var started_buf: [64]u8 = undefined;
    const started_at = allocator.dupe(u8, win.formatStartedAtUtc(st_utc, &started_buf)) catch return 1;

    win.print("Pols poller | ADLX {s} | {s} | {d} ms interval\n", .{ sess.version(), sess.gpu_name, opt.interval_ms });
    win.print("label: {s}\n", .{opt.label});
    const stop_txt = if (opt.hotkey_vk != 0) "F9 hotkey (or Ctrl+C)" else "Ctrl+C";
    const watch_txt = if (opt.watch.len > 0) " / watched process exit" else "";
    win.print("stop: {s}{s}\n", .{ stop_txt, watch_txt });

    win.timeBeginPeriod1();
    if (opt.hotkey_vk > 0) win.registerStopHotkey(@intCast(opt.hotkey_vk));

    var cpu_prev = win.readCpuTimes() orelse win.CpuTimes{};
    // O(1) reclaimable allocator so long recordings don't leak old growth buffers into the arena.
    var samples = std.ArrayList(Sample).init(std.heap.smp_allocator);
    defer samples.deinit();
    samples.ensureTotalCapacity(@intCast(@divTrunc(60000, @max(opt.interval_ms, 1)) * 10)) catch {};

    const start_s = win.nowSec();
    var next_tick = start_s;
    var tick: i64 = 0;
    var cached_freq: ?f64 = null;
    const watching = opt.watch.len > 0;
    var seen_watched = if (watching) win.processRunning(opt.watch) else false;
    var warned_watch = false;
    const interval_s: f64 = @as(f64, @floatFromInt(opt.interval_ms)) / 1000.0;

    while (true) {
        if (stop_event_handle) |h| {
            if (win.eventSignaled(h)) break;
        }
        if (win.stopRequested()) break;
        if (win.pollHotkey()) win.requestStop();
        if (win.stopRequested()) break;
        const elapsed = win.nowSec() - start_s;
        if (opt.seconds > 0 and elapsed >= opt.seconds) break;
        if (watching) {
            if (@mod(tick, 8) == 0) {
                const running = win.processRunning(opt.watch);
                if (running) {
                    seen_watched = true;
                } else if (seen_watched) {
                    break;
                } else if (!warned_watch and elapsed > 3.0) {
                    win.print("waiting for {s} to start...\n", .{opt.watch});
                    warned_watch = true;
                }
            }
        }
        const wait_s = next_tick - win.nowSec();
        if (wait_s > 0.0005) {
            const ms_f = wait_s * 1000.0 + 0.5;
            if (ms_f >= 1.0) win.sleepMs(@intFromFloat(ms_f)) else win.sleepMs(1);
        } else {
            win.switchToThread();
        }
        const sample_s = win.nowSec();
        next_tick += interval_s;
        if (next_tick < sample_s - interval_s) next_tick = sample_s + interval_s;

        var s = Sample{ .t = @intFromFloat((sample_s - start_s) * 1000.0 + 0.5), .v = [_]f32{std.math.nan(f32)} ** M_COUNT };

        const m = adlx.readMetrics(&sess);
        if (m.usage) |v| s.v[M_GPU_USAGE] = @floatCast(v);
        if (m.temp) |v| s.v[M_GPU_TEMP] = @floatCast(v);
        if (m.hotspot) |v| s.v[M_GPU_HOTSPOT] = @floatCast(v);
        if (m.power) |v| s.v[M_GPU_POWER] = @floatCast(v);
        if (m.sclk) |v| s.v[M_GPU_SCLK] = @floatFromInt(v);
        if (m.mclk) |v| s.v[M_GPU_MCLK] = @floatFromInt(v);
        if (m.fan) |v| {
            if (isPlausibleFanRpm(v)) s.v[M_GPU_FAN] = @floatFromInt(v);
        }
        if (m.voltage) |v| s.v[M_GPU_VOLTAGE] = @floatFromInt(v);
        if (m.vram_mb) |v| {
            s.v[M_GPU_VRAM] = @floatFromInt(v);
            if (sess.vram_total_mb > 0) s.v[M_GPU_VRAM_PCT] = @floatCast(@as(f64, @floatFromInt(v)) / sess.vram_total_mb * 100.0);
        }
        if (m.fps) |f| {
            if (isPlausibleFps(f)) {
                if (f > 0) {
                    s.v[M_FPS] = @floatFromInt(f);
                    s.v[M_FRAMETIME] = 1000.0 / @as(f32, @floatFromInt(f));
                } else {
                    s.v[M_FPS] = @floatFromInt(f);
                }
            }
        }

        // CPU / RAM
        if (win.readCpuUsage(cpu_prev)) |u| {
            s.v[M_CPU_USAGE] = @floatCast(u.usage);
            cpu_prev = u.cur;
        }
        if ((tick & 3) == 0) {
            if (win.readCpuFreqMHz()) |cf| cached_freq = cf;
        }
        if (cached_freq) |cf| s.v[M_CPU_FREQ] = @floatCast(cf);
        if (win.readMemory()) |mem| {
            s.v[M_RAM_USED] = @floatCast(mem.usedMB);
            s.v[M_RAM_PCT] = @floatCast(mem.pct);
        }
        samples.append(s) catch break;
        tick += 1;
    }

    if (opt.hotkey_vk > 0) win.unregisterStopHotkey(@intCast(opt.hotkey_vk));
    win.timeEndPeriod1();
    sess.deinit();
    sess_alive = false;

    if (samples.items.len == 0) {
        win.print("no samples recorded\n", .{});
        return 1;
    }

    // ---- finalize run ----
    const duration_ms: f64 = @floatFromInt(samples.items[samples.items.len - 1].t);
    const rate_hz: f64 = round3Sig(1000.0 / @as(f64, @floatFromInt(opt.interval_ms)));

    var root = opt.out_root;
    while (root.len > 0 and (root[root.len - 1] == '\\' or root[root.len - 1] == '/')) root = root[0 .. root.len - 1];

    // unique run dir
    var run_id: []const u8 = id_base;
    var run_dir: []const u8 = std.fmt.allocPrint(allocator, "{s}\\{s}", .{ root, run_id }) catch return 4;
    var suffix: i64 = 2;
    while (win.pathExistsW(run_dir)) : (suffix += 1) {
        run_id = std.fmt.allocPrint(allocator, "{s}-{d}", .{ id_base, suffix }) catch return 4;
        run_dir = std.fmt.allocPrint(allocator, "{s}\\{s}", .{ root, run_id }) catch return 4;
    }
    std.fs.cwd().makePath(run_dir) catch {
        win.print("error: cannot create {s}\n", .{run_dir});
        return 4;
    };

    const header = format.Header{
        .id = run_id,
        .label = opt.label,
        .started_at = started_at,
        .source = "pols",
        .game_id = opt.game_id,
        .game_exe = opt.game_exe,
        .gpu = sess.gpu_name,
        .gpu_vram_total_mb = sess.vram_total_mb,
        .duration_ms = duration_ms,
        .sampler = .{ .interval_ms = @floatFromInt(opt.interval_ms), .samples = @intCast(samples.items.len), .rate_hz = rate_hz },
        .columns = &COLS,
    };

    // binary recording (POLS container, version 1)
    const rows = allocator.alloc(format.SampleRow, samples.items.len) catch return 4;
    for (samples.items, 0..) |*s, i| {
        rows[i] = .{ .t = s.t, .v = s.v[0..] };
    }
    const npf_bytes = format.encodeNpf(allocator, header, rows) catch {
        win.print("error: cannot write metrics.pols\n", .{});
        return 4;
    };
    const npf_path = std.fmt.allocPrint(allocator, "{s}\\metrics.pols", .{run_dir}) catch return 4;
    if (!writeFileAll(npf_path, npf_bytes)) {
        win.print("error: cannot write metrics.pols\n", .{});
        return 4;
    }

    // CSV
    var csv_path: []const u8 = "";
    if (!opt.no_csv) {
        if (buildCsv(allocator, samples.items)) |csv_bytes| {
            csv_path = std.fmt.allocPrint(allocator, "{s}\\metrics.csv", .{run_dir}) catch "";
            if (csv_path.len > 0) _ = writeFileAll(csv_path, csv_bytes);
        } else |_| {}
    }

    // standalone interactive report
    var report_path: []const u8 = "";
    if (!opt.no_report) {
        const hdr_json = format.encodeHeaderJson(allocator, header) catch "";
        if (hdr_json.len > 0) {
            if (buildStandaloneReport(allocator, hdr_json, samples.items)) |html| {
                report_path = std.fmt.allocPrint(allocator, "{s}\\report.html", .{run_dir}) catch "";
                if (report_path.len > 0) _ = writeFileAll(report_path, html);
            } else |_| {}
        }
    }

    // summary
    var fps_sum: f64 = 0;
    var fps_cnt: usize = 0;
    var gu_sum: f64 = 0;
    var gu_cnt: usize = 0;
    var temp_max: ?f64 = null;
    var pwr_sum: f64 = 0;
    var pwr_cnt: usize = 0;
    for (samples.items) |s| {
        const fps_v = s.v[M_FPS];
        if (!std.math.isNan(fps_v) and fps_v > 0) {
            fps_sum += fps_v;
            fps_cnt += 1;
        }
        const gu = s.v[M_GPU_USAGE];
        if (!std.math.isNan(gu)) {
            gu_sum += gu;
            gu_cnt += 1;
        }
        const tv = s.v[M_GPU_TEMP];
        if (!std.math.isNan(tv) and (temp_max == null or tv > temp_max.?)) temp_max = tv;
        const pw = s.v[M_GPU_POWER];
        if (!std.math.isNan(pw)) {
            pwr_sum += pw;
            pwr_cnt += 1;
        }
    }
    win.print("run {s} finished: {d:.1} s, {d} samples", .{ run_id, duration_ms / 1000.0, samples.items.len });
    if (fps_cnt > 0) win.print(", avg {d:.1} FPS", .{fps_sum / @as(f64, @floatFromInt(fps_cnt))});
    if (gu_cnt > 0) win.print(", avg GPU {d:.0}%", .{gu_sum / @as(f64, @floatFromInt(gu_cnt))});
    if (temp_max) |tm| win.print(", peak {d:.0} C", .{tm});
    if (pwr_cnt > 0) win.print(", avg {d:.0} W", .{pwr_sum / @as(f64, @floatFromInt(pwr_cnt))});
    win.print("\n", .{});
    win.print("  log:    {s}\n", .{npf_path});
    if (!opt.no_csv) win.print("  csv:    {s}\n", .{csv_path});
    if (!opt.no_report) win.print("  report: {s}\n", .{report_path});

    // upload
    if (opt.upload.len > 0) {
        var resp = std.ArrayList(u8).init(allocator);
        defer resp.deinit();
        const fname = std.fmt.allocPrint(allocator, "{s}.pols", .{run_id}) catch "";
        win.print("uploading to {s} ...\n", .{opt.upload});
        const ok = win.httpUpload(allocator, opt.upload, fname, npf_bytes, &resp);
        if (ok) {
            var url: []const u8 = "";
            if (std.mem.indexOf(u8, resp.items, "\"url\":\"")) |p| {
                const start = p + 7;
                if (std.mem.indexOfScalarPos(u8, resp.items, start, '"')) |e| url = resp.items[start..e];
            }
            win.print("  uploaded: {s}{s}\n", .{ if (url.len > 0) "hub report " else "", url });
        } else {
            win.print("  upload failed (log kept locally)\n", .{});
        }
    }
    return 0;
}
