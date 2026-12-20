// System tray icon for `pols serve`: a hidden window with its own message loop on a background
// thread, a Shell_NotifyIconW icon (the executable's embedded app icon, with stock fallback), a right-click menu and balloon
// notifications on recording transitions. See docs/AUTO_TRACKED_GAMES.md ("Tray icon and notifications").
//
// Wiring: the hub calls `start` unless `--no-tray` or `POLS_NO_TRAY=1` is set. `start` returns null
// when the tray cannot be created; the hub keeps running without it. `stop` deletes the icon, stops
// the thread (bounded wait) and frees the Tray, so the pointer must not be used afterwards. The
// `allocator` only allocates the Tray struct; the tray thread uses `std.heap.smp_allocator`.
const std = @import("std");
const win = @import("win.zig");
const supervisor = @import("supervisor.zig");
const settings = @import("settings.zig");

pub const Options = struct {
    port: u16,
    supervisor: *supervisor.Supervisor,
    shutdown: *std.atomic.Value(bool),
    settings: *settings.Settings,
};

const state_starting: u8 = 0;
const state_ready: u8 = 1;
const state_failed: u8 = 2;

const start_timeout_ms: u32 = 3000;
const stop_timeout_ms: u32 = 3000;
const poll_interval_ms: u32 = 500;
const timer_id: usize = 1;
const icon_id: u32 = 1;
const max_text = 256;

const IDM_OPEN: u32 = 1;
const IDM_STOP: u32 = 2;
const IDM_QUIT: u32 = 3;

const window_class = std.unicode.utf8ToUtf16LeStringLiteral("PolsHubTrayWindow");
const window_title = std.unicode.utf8ToUtf16LeStringLiteral("Pols Hub");
const open_verb = std.unicode.utf8ToUtf16LeStringLiteral("open");
const taskbar_created = std.unicode.utf8ToUtf16LeStringLiteral("TaskbarCreated");
const item_open = std.unicode.utf8ToUtf16LeStringLiteral("Open Pols Hub");
const item_stop = std.unicode.utf8ToUtf16LeStringLiteral("Stop recording");
const item_quit = std.unicode.utf8ToUtf16LeStringLiteral("Quit");
const idi_application: ?*const anyopaque = @ptrFromInt(32512);
const app_icon_resource: ?*const anyopaque = @ptrFromInt(1);

const WM_NULL: u32 = 0x0000;
const WM_DESTROY: u32 = 0x0002;
const WM_CLOSE: u32 = 0x0010;
const WM_NCCREATE: u32 = 0x0081;
const WM_TIMER: u32 = 0x0113;
const WM_LBUTTONDBLCLK: u32 = 0x0203;
const WM_RBUTTONUP: u32 = 0x0205;
const WM_TRAY: u32 = 0x8001; // WM_APP + 1
const GWLP_USERDATA: i32 = -21;
const SW_SHOWNORMAL: i32 = 1;

const NIM_ADD: u32 = 0;
const NIM_MODIFY: u32 = 1;
const NIM_DELETE: u32 = 2;
const NIF_MESSAGE: u32 = 0x1;
const NIF_ICON: u32 = 0x2;
const NIF_TIP: u32 = 0x4;
const NIF_INFO: u32 = 0x10;
const NIIF_INFO: u32 = 0x1;
const NIIF_WARNING: u32 = 0x2;

const MF_STRING: u32 = 0x0;
const MF_GRAYED: u32 = 0x1;
const MF_SEPARATOR: u32 = 0x800;
const TPM_RIGHTBUTTON: u32 = 0x0002;
const TPM_BOTTOMALIGN: u32 = 0x0020;
const TPM_RETURNCMD: u32 = 0x0100;

const WndProc = *const fn (?*anyopaque, u32, usize, isize) callconv(.winapi) isize;

const WNDCLASSEXW = extern struct {
    cbSize: u32,
    style: u32,
    lpfnWndProc: WndProc,
    cbClsExtra: i32,
    cbWndExtra: i32,
    hInstance: ?*anyopaque,
    hIcon: ?*anyopaque,
    hCursor: ?*anyopaque,
    hbrBackground: ?*anyopaque,
    lpszMenuName: ?[*:0]const u16,
    lpszClassName: [*:0]const u16,
    hIconSm: ?*anyopaque,
};

const CREATESTRUCTW = extern struct {
    lpCreateParams: ?*anyopaque,
    hInstance: ?*anyopaque,
    hMenu: ?*anyopaque,
    hwndParent: ?*anyopaque,
    cy: i32,
    cx: i32,
    y: i32,
    x: i32,
    style: i32,
    lpszName: ?[*:0]const u16,
    lpszClass: ?[*:0]const u16,
    dwExStyle: u32,
};

// NOTIFYICONDATAW (Windows 2000+ layout, including balloon fields). The GUID is kept as bytes:
// it has the same size and placement as the Win32 GUID.
const NOTIFYICONDATAW = extern struct {
    cbSize: u32,
    hWnd: ?*anyopaque,
    uID: u32,
    uFlags: u32,
    uCallbackMessage: u32,
    hIcon: ?*anyopaque,
    szTip: [128]u16,
    dwState: u32,
    dwStateMask: u32,
    szInfo: [256]u16,
    uTimeoutOrVersion: u32,
    szInfoTitle: [64]u16,
    dwInfoFlags: u32,
    guidItem: [16]u8,
    hBalloonIcon: ?*anyopaque,
};

extern "user32" fn RegisterClassExW(lpwcx: *const WNDCLASSEXW) callconv(.winapi) u16;
extern "user32" fn CreateWindowExW(dwExStyle: u32, lpClassName: [*:0]const u16, lpWindowName: [*:0]const u16, dwStyle: u32, x: i32, y: i32, nWidth: i32, nHeight: i32, hWndParent: ?*anyopaque, hMenu: ?*anyopaque, hInstance: ?*anyopaque, lpParam: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "user32" fn DefWindowProcW(hWnd: ?*anyopaque, Msg: u32, wParam: usize, lParam: isize) callconv(.winapi) isize;
extern "user32" fn DestroyWindow(hWnd: ?*anyopaque) callconv(.winapi) c_int;
extern "user32" fn GetMessageW(lpMsg: *win.MSG, hWnd: ?*anyopaque, wMsgFilterMin: u32, wMsgFilterMax: u32) callconv(.winapi) c_int;
extern "user32" fn TranslateMessage(lpMsg: *const win.MSG) callconv(.winapi) c_int;
extern "user32" fn DispatchMessageW(lpMsg: *const win.MSG) callconv(.winapi) isize;
extern "user32" fn PostMessageW(hWnd: ?*anyopaque, Msg: u32, wParam: usize, lParam: isize) callconv(.winapi) c_int;
extern "user32" fn PostQuitMessage(nExitCode: i32) callconv(.winapi) void;
extern "user32" fn SetTimer(hWnd: ?*anyopaque, nIDEvent: usize, uElapse: u32, lpTimerFunc: ?*anyopaque) callconv(.winapi) usize;
extern "user32" fn KillTimer(hWnd: ?*anyopaque, uIDEvent: usize) callconv(.winapi) c_int;
extern "user32" fn LoadIconW(hInstance: ?*anyopaque, lpIconName: ?*const anyopaque) callconv(.winapi) ?*anyopaque;
extern "user32" fn CreatePopupMenu() callconv(.winapi) ?*anyopaque;
extern "user32" fn AppendMenuW(hMenu: ?*anyopaque, uFlags: u32, uIDNewItem: usize, lpNewItem: ?[*:0]const u16) callconv(.winapi) c_int;
extern "user32" fn TrackPopupMenu(hMenu: ?*anyopaque, uFlags: u32, x: i32, y: i32, nReserved: i32, hWnd: ?*anyopaque, prcRect: ?*anyopaque) callconv(.winapi) u32;
extern "user32" fn DestroyMenu(hMenu: ?*anyopaque) callconv(.winapi) c_int;
extern "user32" fn GetCursorPos(lpPoint: *win.POINT) callconv(.winapi) c_int;
extern "user32" fn SetForegroundWindow(hWnd: ?*anyopaque) callconv(.winapi) c_int;
extern "user32" fn RegisterWindowMessageW(lpString: [*:0]const u16) callconv(.winapi) u32;
extern "user32" fn SetWindowLongPtrW(hWnd: ?*anyopaque, nIndex: i32, dwNewLong: isize) callconv(.winapi) isize;
extern "user32" fn GetWindowLongPtrW(hWnd: ?*anyopaque, nIndex: i32) callconv(.winapi) isize;
extern "shell32" fn Shell_NotifyIconW(dwMessage: u32, lpData: *NOTIFYICONDATAW) callconv(.winapi) c_int;
extern "shell32" fn ShellExecuteW(hwnd: ?*anyopaque, lpOperation: ?[*:0]const u16, lpFile: [*:0]const u16, lpParameters: ?[*:0]const u16, lpDirectory: ?[*:0]const u16, nShowCmd: i32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetModuleHandleW(lpModuleName: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;

pub const Tray = struct {
    allocator: std.mem.Allocator,
    opts: Options,
    thread: ?std.Thread = null,
    hwnd: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(state_starting),
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    quit: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // Only touched on the tray thread.
    icon_added: bool = false,
    taskbar_msg: u32 = 0,
    tip: [128]u16 = [_]u16{0} ** 128,
    recording: bool = false,
    tracker: Tracker = .{},
};

/// Creates the tray icon on a background thread. Returns null if the tray could not be created.
pub fn start(allocator: std.mem.Allocator, opts: Options) ?*Tray {
    const self = allocator.create(Tray) catch return null;
    self.* = .{ .allocator = allocator, .opts = opts };
    self.thread = std.Thread.spawn(.{}, threadMain, .{self}) catch {
        allocator.destroy(self);
        return null;
    };
    var waited: u32 = 0;
    while (self.state.load(.seq_cst) == state_starting and waited < start_timeout_ms) : (waited += 5) {
        win.sleepMs(5);
    }
    if (self.state.load(.seq_cst) != state_ready) {
        stop(self);
        return null;
    }
    return self;
}

/// Removes the icon, stops the tray thread (bounded wait) and frees `self`.
/// If the thread does not exit in time it is detached and `self` is intentionally kept alive.
pub fn stop(self: *Tray) void {
    self.quit.store(true, .seq_cst);
    if (windowHandle(self)) |h| _ = PostMessageW(h, WM_CLOSE, 0, 0);
    var waited: u32 = 0;
    while (!self.done.load(.seq_cst) and waited < stop_timeout_ms) : (waited += 10) {
        win.sleepMs(10);
    }
    const finished = self.done.load(.seq_cst);
    if (self.thread) |t| {
        if (finished) t.join() else t.detach();
    }
    if (!finished) return;
    self.allocator.destroy(self);
}

fn windowHandle(self: *Tray) ?*anyopaque {
    const v = self.hwnd.load(.seq_cst);
    return if (v == 0) null else @ptrFromInt(v);
}

fn threadMain(self: *Tray) void {
    defer self.done.store(true, .seq_cst);
    const hinst = GetModuleHandleW(null);
    const wc = WNDCLASSEXW{
        .cbSize = @sizeOf(WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = wndProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = hinst,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = window_class.ptr,
        .hIconSm = null,
    };
    // Returns 0 when an earlier tray in this process already registered the class; that is fine.
    _ = RegisterClassExW(&wc);
    // A plain hidden top-level window (not message-only) so it receives the TaskbarCreated broadcast.
    const hwnd = CreateWindowExW(0, window_class.ptr, window_title.ptr, 0, 0, 0, 0, 0, null, null, hinst, self) orelse {
        self.state.store(state_failed, .seq_cst);
        return;
    };
    self.hwnd.store(@intFromPtr(hwnd), .seq_cst);
    // stop() may have run before the handle was published; in that case skip setup and exit.
    if (!self.quit.load(.seq_cst)) setup(self);
    self.state.store(state_ready, .seq_cst);
    if (self.quit.load(.seq_cst)) _ = DestroyWindow(hwnd);

    var msg: win.MSG = undefined;
    while (GetMessageW(&msg, null, 0, 0) > 0) {
        _ = TranslateMessage(&msg);
        _ = DispatchMessageW(&msg);
    }
}

fn setup(self: *Tray) void {
    self.taskbar_msg = RegisterWindowMessageW(taskbar_created.ptr);
    _ = SetTimer(windowHandle(self), timer_id, poll_interval_ms, null);
    onTick(self);
}

fn wndProc(hwnd: ?*anyopaque, msg: u32, wparam: usize, lparam: isize) callconv(.winapi) isize {
    if (msg == WM_NCCREATE) {
        const cs: *const CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lparam)));
        _ = SetWindowLongPtrW(hwnd, GWLP_USERDATA, @bitCast(@intFromPtr(cs.lpCreateParams)));
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    }
    const data = GetWindowLongPtrW(hwnd, GWLP_USERDATA);
    if (data == 0) return DefWindowProcW(hwnd, msg, wparam, lparam);
    const self: *Tray = @ptrFromInt(@as(usize, @bitCast(data)));

    if (msg != 0 and msg == self.taskbar_msg) {
        // Explorer restarted and dropped the icon: add it again when enabled.
        self.icon_added = false;
        if (self.opts.settings.snapshot().show_tray_icon) addIcon(self);
        return 0;
    }
    switch (msg) {
        WM_TIMER => {
            if (wparam == timer_id) onTick(self);
            return 0;
        },
        WM_TRAY => {
            const mouse: u32 = @truncate(@as(usize, @bitCast(lparam)));
            switch (mouse) {
                WM_LBUTTONDBLCLK => openDashboard(self),
                WM_RBUTTONUP => showMenu(self, hwnd),
                else => {},
            }
            return 0;
        },
        WM_DESTROY => {
            removeIcon(self);
            _ = KillTimer(hwnd, timer_id);
            self.hwnd.store(0, .seq_cst);
            PostQuitMessage(0);
            return 0;
        },
        else => return DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

fn onTick(self: *Tray) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = self.opts.settings.snapshot();
    if (!cfg.show_tray_icon) {
        removeIcon(self);
    } else if (!self.icon_added) {
        addIcon(self);
    }
    const json = supervisor.statusJson(self.opts.supervisor, a) catch return;
    const snap = parseStatus(a, json) catch return;
    self.recording = snap.recording;
    refreshTooltip(self, snap);
    const events = self.tracker.update(snap);
    if (!cfg.show_tray_icon) return;
    for (events.slice()) |ev| {
        if (notifyEnabled(ev.kind, cfg)) balloon(self, ev);
    }
}

/// Maps recording transition events to the matching notification setting.
pub fn notifyEnabled(kind: Kind, cfg: settings.Data) bool {
    return switch (kind) {
        .started => cfg.notify_started,
        .saved => cfg.notify_finished,
        .failed => cfg.notify_errors,
    };
}

fn refreshTooltip(self: *Tray, snap: Snapshot) void {
    var buf: [512]u8 = undefined;
    var wide: [128]u16 = undefined;
    toWideTrunc(&wide, tooltipText(&buf, snap));
    if (std.mem.eql(u16, &wide, &self.tip)) return;
    self.tip = wide;
    if (self.icon_added) modifyIcon(self, NIF_TIP);
}

fn baseNid(self: *Tray) NOTIFYICONDATAW {
    var nid = std.mem.zeroes(NOTIFYICONDATAW);
    nid.cbSize = @sizeOf(NOTIFYICONDATAW);
    nid.hWnd = windowHandle(self);
    nid.uID = icon_id;
    return nid;
}

fn addIcon(self: *Tray) void {
    var nid = baseNid(self);
    nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    nid.uCallbackMessage = WM_TRAY;
    nid.hIcon = LoadIconW(GetModuleHandleW(null), app_icon_resource) orelse LoadIconW(null, idi_application);
    nid.szTip = self.tip;
    self.icon_added = Shell_NotifyIconW(NIM_ADD, &nid) != 0;
}

fn modifyIcon(self: *Tray, flags: u32) void {
    var nid = baseNid(self);
    nid.uFlags = flags;
    nid.szTip = self.tip;
    _ = Shell_NotifyIconW(NIM_MODIFY, &nid);
}

fn removeIcon(self: *Tray) void {
    if (!self.icon_added) return;
    var nid = baseNid(self);
    _ = Shell_NotifyIconW(NIM_DELETE, &nid);
    self.icon_added = false;
}

fn balloon(self: *Tray, ev: Event) void {
    if (!self.icon_added) return;
    var nid = baseNid(self);
    nid.uFlags = NIF_INFO;
    nid.dwInfoFlags = if (ev.kind == .failed) NIIF_WARNING else NIIF_INFO;
    toWideTrunc(&nid.szInfoTitle, balloonTitle(ev.kind));
    toWideTrunc(&nid.szInfo, ev.text.slice());
    _ = Shell_NotifyIconW(NIM_MODIFY, &nid);
}

fn showMenu(self: *Tray, hwnd: ?*anyopaque) void {
    const menu = CreatePopupMenu() orelse return;
    defer _ = DestroyMenu(menu);
    _ = AppendMenuW(menu, MF_STRING, IDM_OPEN, item_open.ptr);
    _ = AppendMenuW(menu, MF_STRING | (if (self.recording) @as(u32, 0) else MF_GRAYED), IDM_STOP, item_stop.ptr);
    _ = AppendMenuW(menu, MF_SEPARATOR, 0, null);
    _ = AppendMenuW(menu, MF_STRING, IDM_QUIT, item_quit.ptr);

    var pt: win.POINT = .{ .x = 0, .y = 0 };
    _ = GetCursorPos(&pt);
    // Required so the menu dismisses when the user clicks elsewhere.
    _ = SetForegroundWindow(hwnd);
    const cmd = TrackPopupMenu(menu, TPM_BOTTOMALIGN | TPM_RIGHTBUTTON | TPM_RETURNCMD, pt.x, pt.y, 0, hwnd, null);
    _ = PostMessageW(hwnd, WM_NULL, 0, 0);
    switch (cmd) {
        IDM_OPEN => openDashboard(self),
        IDM_STOP => stopRecording(self),
        IDM_QUIT => self.opts.shutdown.store(true, .seq_cst),
        else => {},
    }
}

fn openDashboard(self: *Tray) void {
    var url_buf: [64]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{self.opts.port}) catch return;
    var wide: [96]u16 = undefined;
    toWideTrunc(&wide, url);
    _ = ShellExecuteW(null, open_verb.ptr, @ptrCast(&wide), null, null, SW_SHOWNORMAL);
}

fn stopRecording(self: *Tray) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    _ = supervisor.stopRecordingJson(self.opts.supervisor, arena.allocator()) catch return;
}

// ---------------------------------------------------------------------------
// Pure helpers: status parsing, transitions, text
// ---------------------------------------------------------------------------

/// The fields of the supervisor status JSON that the tray needs. Strings borrow from the source.
pub const Snapshot = struct {
    recording: bool = false,
    label: []const u8 = "",
    last_error: ?[]const u8 = null,
    last_finished_at: ?[]const u8 = null,
};

pub fn parseStatus(allocator: std.mem.Allocator, json: []const u8) !Snapshot {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidStatus,
    };
    var snap: Snapshot = .{};
    if (obj.get("active")) |v| {
        switch (v) {
            .bool => |b| snap.recording = b,
            else => {},
        }
    }
    snap.label = stringField(obj, "label") orelse "";
    snap.last_error = stringField(obj, "lastError");
    snap.last_finished_at = stringField(obj, "lastFinishedAt");
    return snap;
}

fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

pub const Kind = enum { started, saved, failed };

/// Fixed-size copy of a string so events outlive the snapshot they came from.
pub const Text = struct {
    buf: [max_text]u8 = undefined,
    len: usize = 0,

    pub fn init(s: []const u8) Text {
        const v = truncUtf8(s, max_text);
        var t: Text = .{};
        @memcpy(t.buf[0..v.len], v);
        t.len = v.len;
        return t;
    }

    pub fn slice(self: *const Text) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Event = struct {
    kind: Kind,
    text: Text,
};

/// At most two events per update (a failure can coincide with a start).
pub const Events = struct {
    items: [2]Event = undefined,
    len: usize = 0,

    fn add(self: *Events, kind: Kind, text: []const u8) void {
        if (self.len >= self.items.len) return;
        self.items[self.len] = .{ .kind = kind, .text = Text.init(text) };
        self.len += 1;
    }

    pub fn slice(self: *const Events) []const Event {
        return self.items[0..self.len];
    }
};

/// Turns successive status snapshots into notification events. The first snapshot is a baseline
/// and produces nothing, so a recording already in progress at startup is not announced.
pub const Tracker = struct {
    seen: bool = false,
    recording: bool = false,
    label: Text = .{},
    last_error: ?Text = null,
    finished_at: ?Text = null,

    pub fn update(self: *Tracker, cur: Snapshot) Events {
        var out: Events = .{};
        if (!self.seen) {
            self.seen = true;
            self.remember(cur);
            return out;
        }
        var failed = false;
        if (cur.last_error) |err| {
            const same_error = if (self.last_error) |prev| std.mem.eql(u8, prev.slice(), err) else false;
            // A repeated identical error is only new when a recorder exit happened since.
            failed = !(same_error and sameOptional(self.finished_at, cur.last_finished_at));
            if (failed) out.add(.failed, err);
        }
        if (!self.recording and cur.recording) out.add(.started, cur.label);
        if (self.recording and !cur.recording and !failed) out.add(.saved, self.label.slice());
        self.remember(cur);
        return out;
    }

    fn remember(self: *Tracker, cur: Snapshot) void {
        self.recording = cur.recording;
        self.label = Text.init(cur.label);
        self.last_error = if (cur.last_error) |e| Text.init(e) else null;
        self.finished_at = if (cur.last_finished_at) |f| Text.init(f) else null;
    }
};

fn sameOptional(prev: ?Text, cur: ?[]const u8) bool {
    const c = cur orelse return prev == null;
    const p = prev orelse return false;
    return std.mem.eql(u8, p.slice(), c);
}

pub fn tooltipText(buf: []u8, snap: Snapshot) []const u8 {
    if (!snap.recording) return "Pols Hub - Idle";
    return std.fmt.bufPrint(buf, "Pols Hub - Recording: {s}", .{truncUtf8(snap.label, 200)}) catch "Pols Hub - Recording";
}

fn balloonTitle(kind: Kind) []const u8 {
    return switch (kind) {
        .started => "Recording started",
        .saved => "Recording saved",
        .failed => "Recording error",
    };
}

/// Cuts `s` to at most `max` bytes without splitting a UTF-8 sequence.
fn truncUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

/// Writes `s` into `dst` as NUL-terminated UTF-16, truncated to fit. Invalid UTF-8 yields "".
fn toWideTrunc(dst: []u16, s: []const u8) void {
    if (dst.len == 0) return;
    var out: usize = 0;
    const view = std.unicode.Utf8View.init(s) catch {
        dst[0] = 0;
        return;
    };
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x10000) {
            if (out + 1 >= dst.len) break;
            dst[out] = @intCast(cp);
            out += 1;
        } else {
            if (out + 2 >= dst.len) break;
            const c: u32 = cp - 0x10000;
            dst[out] = @intCast(0xD800 + (c >> 10));
            dst[out + 1] = @intCast(0xDC00 + (c & 0x3FF));
            out += 2;
        }
    }
    dst[out] = 0;
}

// ---------------------------------------------------------------------------
// Tests (headless: no tray icon is created)
// ---------------------------------------------------------------------------

fn mkSnap(recording: bool, label: []const u8, err: ?[]const u8, finished: ?[]const u8) Snapshot {
    return .{ .recording = recording, .label = label, .last_error = err, .last_finished_at = finished };
}

fn expectNone(events: Events) !void {
    try std.testing.expectEqual(@as(usize, 0), events.slice().len);
}

fn expectOne(events: Events, kind: Kind, text: []const u8) !void {
    const s = events.slice();
    try std.testing.expectEqual(@as(usize, 1), s.len);
    try std.testing.expectEqual(kind, s[0].kind);
    try std.testing.expectEqualStrings(text, s[0].text.slice());
}

test "status JSON maps to a snapshot" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rec = try parseStatus(a, "{\"active\":true,\"state\":\"recording\",\"gameId\":\"g1\",\"label\":\"Game A\",\"exe\":\"a.exe\",\"pid\":12,\"startedAt\":\"2026-12-20T10:00:00+01:00\",\"lastError\":null,\"lastExitCode\":null,\"lastFinishedAt\":null}\n");
    try std.testing.expect(rec.recording);
    try std.testing.expectEqualStrings("Game A", rec.label);
    try std.testing.expect(rec.last_error == null);
    try std.testing.expect(rec.last_finished_at == null);

    const idle = try parseStatus(a, "{\"active\":false,\"state\":\"idle\",\"gameId\":null,\"label\":null,\"exe\":null,\"pid\":null,\"startedAt\":null,\"lastError\":\"recorder exited with code 3\",\"lastExitCode\":3,\"lastFinishedAt\":\"2026-12-20T10:05:00+01:00\"}\n");
    try std.testing.expect(!idle.recording);
    try std.testing.expectEqualStrings("", idle.label);
    try std.testing.expectEqualStrings("recorder exited with code 3", idle.last_error.?);
    try std.testing.expectEqualStrings("2026-12-20T10:05:00+01:00", idle.last_finished_at.?);
}

test "first snapshot is a baseline and notifies nothing" {
    var t: Tracker = .{};
    try expectNone(t.update(mkSnap(true, "Game A", null, null)));
    try expectNone(t.update(mkSnap(true, "Game A", null, null)));
}

test "recording start then saved" {
    var t: Tracker = .{};
    try expectNone(t.update(mkSnap(false, "", null, null)));
    try expectOne(t.update(mkSnap(true, "Game A", null, null)), .started, "Game A");
    try expectNone(t.update(mkSnap(true, "Game A", null, null)));
    try expectOne(t.update(mkSnap(false, "", null, "2026-12-20T10:05:00+01:00")), .saved, "Game A");
    try expectNone(t.update(mkSnap(false, "", null, "2026-12-20T10:05:00+01:00")));
}

test "recorder failure is reported once and not as saved" {
    var t: Tracker = .{};
    _ = t.update(mkSnap(false, "", null, null));
    _ = t.update(mkSnap(true, "Game A", null, null));
    try expectOne(t.update(mkSnap(false, "", "recorder exited with code 3", "T1")), .failed, "recorder exited with code 3");
    try expectNone(t.update(mkSnap(false, "", "recorder exited with code 3", "T1")));
}

test "spawn failure while idle is reported" {
    var t: Tracker = .{};
    _ = t.update(mkSnap(false, "", null, null));
    try expectOne(t.update(mkSnap(false, "", "failed to start recorder", null)), .failed, "failed to start recorder");
    try expectNone(t.update(mkSnap(false, "", "failed to start recorder", null)));
}

test "identical error after another recorder exit is reported again" {
    var t: Tracker = .{};
    _ = t.update(mkSnap(false, "", "recorder exited with code 3", "T1"));
    try expectOne(t.update(mkSnap(false, "", "recorder exited with code 3", "T2")), .failed, "recorder exited with code 3");
}

test "successful stop after a stale error does not report a failure" {
    var t: Tracker = .{};
    _ = t.update(mkSnap(false, "", "failed to start recorder", null));
    _ = t.update(mkSnap(true, "Game B", null, null));
    try expectOne(t.update(mkSnap(false, "", null, "T3")), .saved, "Game B");
}

test "long labels are truncated to the text buffer" {
    var t: Tracker = .{};
    var long: [400]u8 = undefined;
    @memset(&long, 'x');
    _ = t.update(mkSnap(false, "", null, null));
    const events = t.update(mkSnap(true, &long, null, null));
    try std.testing.expectEqual(@as(usize, max_text), events.slice()[0].text.slice().len);
}

test "UTF-8 truncation never splits a code point" {
    try std.testing.expectEqualStrings("a", truncUtf8("a\u{e9}", 2));
    try std.testing.expectEqualStrings("a\u{e9}", truncUtf8("a\u{e9}", 3));
}

test "tooltip text" {
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("Pols Hub - Idle", tooltipText(&buf, mkSnap(false, "", null, null)));
    try std.testing.expectEqualStrings("Pols Hub - Recording: Game A", tooltipText(&buf, mkSnap(true, "Game A", null, null)));
}

test "notification settings filter recording events" {
    const defaults = settings.Data{};
    try std.testing.expect(notifyEnabled(.started, defaults));
    try std.testing.expect(notifyEnabled(.saved, defaults));
    try std.testing.expect(notifyEnabled(.failed, defaults));

    try std.testing.expect(!notifyEnabled(.started, settings.Data{ .notify_started = false }));
    try std.testing.expect(notifyEnabled(.saved, settings.Data{ .notify_started = false }));
    try std.testing.expect(!notifyEnabled(.saved, settings.Data{ .notify_finished = false }));
    try std.testing.expect(notifyEnabled(.failed, settings.Data{ .notify_finished = false }));
    try std.testing.expect(!notifyEnabled(.failed, settings.Data{ .notify_errors = false }));
    try std.testing.expect(notifyEnabled(.started, settings.Data{ .notify_errors = false }));
}

test "wide conversion truncates and terminates" {
    var small: [4]u16 = undefined;
    toWideTrunc(&small, "abcdef");
    try std.testing.expectEqualSlices(u16, &[_]u16{ 'a', 'b', 'c', 0 }, &small);

    var pair: [4]u16 = undefined;
    toWideTrunc(&pair, "\u{1F600}");
    try std.testing.expectEqualSlices(u16, &[_]u16{ 0xD83D, 0xDE00, 0 }, pair[0..3]);

    var tiny: [2]u16 = undefined;
    toWideTrunc(&tiny, "\u{1F600}");
    try std.testing.expectEqual(@as(u16, 0), tiny[0]);
}

test {
    std.testing.refAllDecls(@This());
}
