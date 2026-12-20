// Win32 bindings and small helpers (no libc dependency; links system DLLs only).
const std = @import("std");
const windows = std.os.windows;

pub const BOOL = c_int;
pub const DWORD = u32;
pub const UINT = u32;
pub const HANDLE = *anyopaque;
pub const HMODULE = *anyopaque;
pub const HINTERNET = *anyopaque;

pub const FILETIME = extern struct {
    dwLowDateTime: u32,
    dwHighDateTime: u32,
};

pub const SYSTEMTIME = extern struct {
    wYear: u16,
    wMonth: u16,
    wDayOfWeek: u16,
    wDay: u16,
    wHour: u16,
    wMinute: u16,
    wSecond: u16,
    wMilliseconds: u16,
};

pub const SYSTEM_INFO = extern struct {
    dwOemId: u32 = 0,
    dwPageSize: u32 = 0,
    lpMinimumApplicationAddress: ?*anyopaque = null,
    lpMaximumApplicationAddress: ?*anyopaque = null,
    dwActiveProcessorMask: usize = 0,
    dwNumberOfProcessors: u32 = 0,
    dwProcessorType: u32 = 0,
    dwAllocationGranularity: u32 = 0,
    wProcessorLevel: u16 = 0,
    wProcessorRevision: u16 = 0,
};

pub const MEMORYSTATUSEX = extern struct {
    dwLength: u32,
    dwMemoryLoad: u32,
    ullTotalPhys: u64,
    ullAvailPhys: u64,
    ullTotalPageFile: u64,
    ullAvailPageFile: u64,
    ullTotalVirtual: u64,
    ullAvailVirtual: u64,
    ullAvailExtendedVirtual: u64,
};

pub const PROCESSENTRY32W = extern struct {
    dwSize: u32,
    cntUsage: u32,
    th32ProcessID: u32,
    th32DefaultHeapID: usize,
    th32ModuleID: u32,
    cntThreads: u32,
    th32ParentProcessID: u32,
    pcPriClassBase: i32,
    dwFlags: u32,
    szExeFile: [260]u16,
};

pub const POINT = extern struct {
    x: i32,
    y: i32,
};

pub const MSG = extern struct {
    hwnd: ?*anyopaque,
    message: u32,
    wParam: usize,
    lParam: isize,
    time: u32,
    pt: POINT,
    lPrivate: u32,
};

pub const STARTUPINFOW = extern struct {
    cb: u32 = 0,
    lpReserved: ?[*:0]u16 = null,
    lpDesktop: ?[*:0]u16 = null,
    lpTitle: ?[*:0]u16 = null,
    dwX: u32 = 0,
    dwY: u32 = 0,
    dwXSize: u32 = 0,
    dwYSize: u32 = 0,
    dwXCountChars: u32 = 0,
    dwYCountChars: u32 = 0,
    dwFillAttribute: u32 = 0,
    dwFlags: u32 = 0,
    wShowWindow: u16 = 0,
    cbReserved2: u16 = 0,
    lpReserved2: ?*anyopaque = null,
    hStdInput: ?HANDLE = null,
    hStdOutput: ?HANDLE = null,
    hStdError: ?HANDLE = null,
};

pub const PROCESS_INFORMATION = extern struct {
    hProcess: ?HANDLE = null,
    hThread: ?HANDLE = null,
    dwProcessId: u32 = 0,
    dwThreadId: u32 = 0,
};

pub const ProcPowerInfo = extern struct {
    Number: u32,
    MaxMhz: u32,
    CurrentMhz: u32,
    MhzLimit: u32,
    MaxIdleState: u32,
    CurrentIdleState: u32,
};

const TH32CS_SNAPPROCESS: u32 = 0x00000002;
const INVALID_HANDLE_VALUE: usize = ~@as(usize, 0);
const PM_REMOVE: u32 = 0x0001;
const WM_HOTKEY: u32 = 0x0312;
const LOAD_LIBRARY_SEARCH_SYSTEM32: u32 = 0x00000800;
const LOAD_LIBRARY_SEARCH_DEFAULT_DIRS: u32 = 0x00001000;
const PROCESSOR_INFORMATION: u32 = 11;
pub const CREATE_NO_WINDOW: u32 = 0x08000000;
pub const WAIT_OBJECT_0: u32 = 0;
pub const WAIT_TIMEOUT: u32 = 0x00000102;
pub const INFINITE: u32 = 0xFFFFFFFF;
const EVENT_MODIFY_STATE: u32 = 0x0002;
const SYNCHRONIZE: u32 = 0x00100000;

extern "kernel32" fn LoadLibraryExW(lpLibFileName: [*:0]const u16, hFile: ?HANDLE, dwFlags: u32) callconv(.winapi) ?HMODULE;
extern "kernel32" fn GetProcAddress(hModule: HMODULE, lpProcName: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "kernel32" fn FreeLibrary(hLibModule: HMODULE) callconv(.winapi) BOOL;
extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) BOOL;
extern "kernel32" fn QueryPerformanceFrequency(lpFrequency: *i64) callconv(.winapi) BOOL;
extern "kernel32" fn GetSystemTimes(lpIdleTime: *FILETIME, lpKernelTime: *FILETIME, lpUserTime: *FILETIME) callconv(.winapi) BOOL;
extern "kernel32" fn GetSystemInfo(lpSystemInfo: *SYSTEM_INFO) callconv(.winapi) void;
extern "powrprof" fn CallNtPowerInformation(InformationLevel: u32, lpInputBuffer: ?*anyopaque, nInputBufferSize: u32, lpOutputBuffer: ?*anyopaque, nOutputBufferSize: u32) callconv(.winapi) c_long;
extern "kernel32" fn GlobalMemoryStatusEx(lpBuffer: *MEMORYSTATUSEX) callconv(.winapi) BOOL;
extern "kernel32" fn CreateToolhelp32Snapshot(dwFlags: u32, th32ProcessID: u32) callconv(.winapi) HANDLE;
extern "kernel32" fn Process32FirstW(hSnapshot: HANDLE, lppe: *PROCESSENTRY32W) callconv(.winapi) BOOL;
extern "kernel32" fn Process32NextW(hSnapshot: HANDLE, lppe: *PROCESSENTRY32W) callconv(.winapi) BOOL;
extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn GetLocalTime(lpSystemTime: *SYSTEMTIME) callconv(.winapi) void;
extern "kernel32" fn GetSystemTime(lpSystemTime: *SYSTEMTIME) callconv(.winapi) void;
extern "kernel32" fn SystemTimeToFileTime(lpSystemTime: *const SYSTEMTIME, lpFileTime: *FILETIME) callconv(.winapi) BOOL;
extern "kernel32" fn FileTimeToSystemTime(lpFileTime: *const FILETIME, lpSystemTime: *SYSTEMTIME) callconv(.winapi) BOOL;
extern "kernel32" fn TzSpecificLocalTimeToSystemTime(lpTimeZoneInformation: ?*anyopaque, lpLocalTime: *const SYSTEMTIME, lpUniversalTime: *SYSTEMTIME) callconv(.winapi) BOOL;
extern "kernel32" fn SetConsoleOutputCP(wCodePageID: u32) callconv(.winapi) BOOL;
extern "kernel32" fn SetConsoleCtrlHandler(HandlerRoutine: ?*const fn (dwCtrlType: u32) callconv(.winapi) BOOL, Add: BOOL) callconv(.winapi) BOOL;
extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
extern "kernel32" fn SwitchToThread() callconv(.winapi) BOOL;
extern "kernel32" fn GetEnvironmentVariableW(lpName: [*:0]const u16, lpBuffer: [*]u16, nSize: u32) callconv(.winapi) u32;
extern "kernel32" fn GetFileAttributesW(lpFileName: [*:0]const u16) callconv(.winapi) u32;
extern "kernel32" fn GetModuleFileNameW(hModule: ?HMODULE, lpFilename: [*]u16, nSize: u32) callconv(.winapi) u32;
extern "kernel32" fn CompareStringOrdinal(lpString1: [*]const u16, cchCount1: c_int, lpString2: [*]const u16, cchCount2: c_int, bIgnoreCase: BOOL) callconv(.winapi) c_int;
extern "kernel32" fn CreateEventW(lpEventAttributes: ?*anyopaque, bManualReset: BOOL, bInitialState: BOOL, lpName: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn OpenEventW(dwDesiredAccess: u32, bInheritHandle: BOOL, lpName: [*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetEvent(hEvent: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: u32) callconv(.winapi) u32;
extern "kernel32" fn GetExitCodeProcess(hProcess: HANDLE, lpExitCode: *u32) callconv(.winapi) BOOL;
extern "kernel32" fn CreateProcessW(
    lpApplicationName: ?[*:0]const u16,
    lpCommandLine: [*:0]u16,
    lpProcessAttributes: ?*anyopaque,
    lpThreadAttributes: ?*anyopaque,
    bInheritHandles: BOOL,
    dwCreationFlags: u32,
    lpEnvironment: ?*anyopaque,
    lpCurrentDirectory: ?[*:0]const u16,
    lpStartupInfo: *STARTUPINFOW,
    lpProcessInformation: *PROCESS_INFORMATION,
) callconv(.winapi) BOOL;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

extern "winmm" fn timeBeginPeriod(uPeriod: u32) callconv(.winapi) u32;
extern "winmm" fn timeEndPeriod(uPeriod: u32) callconv(.winapi) u32;

extern "user32" fn RegisterHotKey(hWnd: ?*anyopaque, id: c_int, fsModifiers: u32, vk: u32) callconv(.winapi) BOOL;
extern "user32" fn UnregisterHotKey(hWnd: ?*anyopaque, id: c_int) callconv(.winapi) BOOL;
extern "user32" fn PeekMessageW(lpMsg: *MSG, hWnd: ?*anyopaque, wMsgFilterMin: u32, wMsgFilterMax: u32, wRemoveMsg: u32) callconv(.winapi) BOOL;

extern "winhttp" fn WinHttpOpen(pszAgent: [*:0]const u16, dwAccessType: u32, pszProxyW: ?[*:0]const u16, pszProxyBypassW: ?[*:0]const u16, dwFlags: u32) callconv(.winapi) ?HINTERNET;
extern "winhttp" fn WinHttpConnect(hSession: HINTERNET, pswzServerName: [*:0]const u16, nServerPort: u16, dwReserved: u32) callconv(.winapi) ?HINTERNET;
extern "winhttp" fn WinHttpOpenRequest(hConnect: HINTERNET, pwszVerb: [*:0]const u16, pwszObjectName: [*:0]const u16, pwszVersion: ?[*:0]const u16, pwszReferrer: ?[*:0]const u16, ppwszAcceptTypes: ?*const ?[*:0]const u16, dwFlags: u32) callconv(.winapi) ?HINTERNET;
extern "winhttp" fn WinHttpSetTimeouts(hInternet: HINTERNET, nResolveTimeout: i32, nConnectTimeout: i32, nSendTimeout: i32, nReceiveTimeout: i32) callconv(.winapi) BOOL;
extern "winhttp" fn WinHttpSendRequest(hRequest: HINTERNET, lpszHeaders: ?[*]const u16, dwHeadersLength: u32, lpOptional: ?*const anyopaque, dwOptionalLength: u32, dwTotalLength: u32, dwContext: usize) callconv(.winapi) BOOL;
extern "winhttp" fn WinHttpReceiveResponse(hRequest: HINTERNET, lpReserved: ?*anyopaque) callconv(.winapi) BOOL;
extern "winhttp" fn WinHttpQueryHeaders(hRequest: HINTERNET, dwInfoLevel: u32, pwszName: ?[*:0]const u16, lpBuffer: ?*anyopaque, lpdwBufferLength: *u32, lpdwIndex: ?*u32) callconv(.winapi) BOOL;
extern "winhttp" fn WinHttpQueryDataAvailable(hRequest: HINTERNET, lpdwNumberOfBytesAvailable: *u32) callconv(.winapi) BOOL;
extern "winhttp" fn WinHttpReadData(hRequest: HINTERNET, lpBuffer: *anyopaque, dwNumberOfBytesToRead: u32, lpdwNumberOfBytesRead: *u32) callconv(.winapi) BOOL;
extern "winhttp" fn WinHttpCloseHandle(hInternet: HINTERNET) callconv(.winapi) BOOL;

extern "kernel32" fn GetConsoleWindow() callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetEnvironmentVariableW(lpName: [*:0]const u16, lpValue: ?[*:0]const u16) callconv(.winapi) BOOL;
extern "user32" fn ShowWindow(hWnd: ?HANDLE, nCmdShow: c_int) callconv(.winapi) BOOL;

extern "shell32" fn ShellExecuteW(hwnd: ?*anyopaque, lpOperation: ?[*:0]const u16, lpFile: [*:0]const u16, lpParameters: ?[*:0]const u16, lpDirectory: ?[*:0]const u16, nShowCmd: i32) callconv(.winapi) ?*anyopaque;

extern "advapi32" fn RegOpenKeyExW(hKey: HKEY, lpSubKey: [*:0]const u16, ulOptions: u32, samDesired: u32, phkResult: *HKEY) callconv(.winapi) i32;
extern "advapi32" fn RegCreateKeyExW(hKey: HKEY, lpSubKey: [*:0]const u16, Reserved: u32, lpClass: ?[*:0]u16, dwOptions: u32, samDesired: u32, lpSecurityAttributes: ?*anyopaque, phkResult: *HKEY, lpdwDisposition: ?*u32) callconv(.winapi) i32;
extern "advapi32" fn RegQueryValueExW(hKey: HKEY, lpValueName: [*:0]const u16, lpReserved: ?*u32, lpType: ?*u32, lpData: ?*anyopaque, lpcbData: ?*u32) callconv(.winapi) i32;
extern "advapi32" fn RegSetValueExW(hKey: HKEY, lpValueName: [*:0]const u16, Reserved: u32, dwType: u32, lpData: ?*const anyopaque, cbData: u32) callconv(.winapi) i32;
extern "advapi32" fn RegDeleteValueW(hKey: HKEY, lpValueName: [*:0]const u16) callconv(.winapi) i32;
extern "advapi32" fn RegDeleteKeyW(hKey: HKEY, lpSubKey: [*:0]const u16) callconv(.winapi) i32;
extern "advapi32" fn RegEnumKeyExW(hKey: HKEY, dwIndex: u32, lpName: [*]u16, lpcchName: *u32, lpReserved: ?*u32, lpClass: ?[*]u16, lpcchClass: ?*u32, lpftLastWriteTime: ?*FILETIME) callconv(.winapi) i32;
extern "advapi32" fn RegCloseKey(hKey: HKEY) callconv(.winapi) i32;

pub fn getStdOut() std.fs.File {
    return std.io.getStdOut();
}

pub fn print(comptime fmt: []const u8, args: anytype) void {
    std.io.getStdOut().writer().print(fmt, args) catch {};
}

pub fn eprint(comptime fmt: []const u8, args: anytype) void {
    std.io.getStdErr().writer().print(fmt, args) catch {};
}

pub fn setConsoleUtf8() void {
    _ = SetConsoleOutputCP(65001);
}

pub fn loadLibrarySystem32(comptime name: []const u8) ?HMODULE {
    const w = std.unicode.utf8ToUtf16LeStringLiteral(name);
    return LoadLibraryExW(w.ptr, null, LOAD_LIBRARY_SEARCH_SYSTEM32 | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
}

pub fn freeLibrary(h: HMODULE) void {
    _ = FreeLibrary(h);
}

pub fn getProc(comptime T: type, h: HMODULE, comptime name: [:0]const u8) ?T {
    const p = GetProcAddress(h, name.ptr) orelse return null;
    return @ptrCast(@alignCast(p));
}

// ---------------------------------------------------------------------------
// Timing
// ---------------------------------------------------------------------------
var g_qpc_freq: f64 = 0;

pub fn initQpc() void {
    var f: i64 = 0;
    _ = QueryPerformanceFrequency(&f);
    g_qpc_freq = @floatFromInt(f);
}

pub fn nowSec() f64 {
    var c: i64 = 0;
    _ = QueryPerformanceCounter(&c);
    return @as(f64, @floatFromInt(c)) / g_qpc_freq;
}

pub fn timeBeginPeriod1() void {
    _ = timeBeginPeriod(1);
}

pub fn timeEndPeriod1() void {
    _ = timeEndPeriod(1);
}

pub fn sleepMs(ms: u32) void {
    Sleep(ms);
}

pub fn switchToThread() void {
    _ = SwitchToThread();
}

pub fn ftToTicks(ft: FILETIME) u64 {
    return (@as(u64, ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
}

pub fn ticksToFt(ticks: u64) FILETIME {
    return .{ .dwLowDateTime = @truncate(ticks), .dwHighDateTime = @truncate(ticks >> 32) };
}

pub fn sysTimeToFileTime(st: *const SYSTEMTIME) ?u64 {
    var ft: FILETIME = undefined;
    if (SystemTimeToFileTime(st, &ft) == 0) return null;
    return ftToTicks(ft);
}

pub fn fileTimeToSysTime(ticks: u64) ?SYSTEMTIME {
    const ft = ticksToFt(ticks);
    var st: SYSTEMTIME = undefined;
    if (FileTimeToSystemTime(&ft, &st) == 0) return null;
    return st;
}

/// Convert a local civil time to UTC 100ns ticks since 1601.
pub fn localToUtcTicks(st: *const SYSTEMTIME) ?u64 {
    var utc: SYSTEMTIME = undefined;
    if (TzSpecificLocalTimeToSystemTime(null, st, &utc) == 0) return null;
    return sysTimeToFileTime(&utc);
}

/// Offset (local - UTC) in minutes for the given local civil time.
pub fn localOffsetMinutes(st: *const SYSTEMTIME) i32 {
    const as_utc = sysTimeToFileTime(st) orelse return 0;
    const utc = localToUtcTicks(st) orelse return 0;
    const diff: i128 = @as(i128, @intCast(as_utc)) - @as(i128, @intCast(utc));
    return @intCast(@divTrunc(diff, 600_000_000));
}

pub fn getLocalTime() SYSTEMTIME {
    var st: SYSTEMTIME = undefined;
    GetLocalTime(&st);
    return st;
}

pub fn getSystemTime() SYSTEMTIME {
    var st: SYSTEMTIME = undefined;
    GetSystemTime(&st);
    return st;
}

pub fn formatDateId(st: SYSTEMTIME, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{ st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond }) catch "";
}

pub fn formatStartedAtUtc(st: SYSTEMTIME, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond }) catch "";
}

pub fn formatRfc3339Local(st: SYSTEMTIME, buf: []u8) []const u8 {
    const off = localOffsetMinutes(&st);
    if (off == 0) {
        return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond }) catch "";
    }
    const sign: u8 = if (off < 0) '-' else '+';
    const a: u32 = @intCast(if (off < 0) -off else off);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}{c}{d:0>2}:{d:0>2}", .{ st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond, sign, a / 60, a % 60 }) catch "";
}

// ---------------------------------------------------------------------------
// CPU / RAM
// ---------------------------------------------------------------------------
pub const CpuTimes = struct { idle: u64 = 0, kernel: u64 = 0, user: u64 = 0 };

pub fn readCpuTimes() ?CpuTimes {
    var i: FILETIME = undefined;
    var k: FILETIME = undefined;
    var u: FILETIME = undefined;
    if (GetSystemTimes(&i, &k, &u) == 0) return null;
    return .{ .idle = ftToTicks(i), .kernel = ftToTicks(k), .user = ftToTicks(u) };
}

pub fn readCpuUsage(prev: CpuTimes) ?struct { usage: f64, cur: CpuTimes } {
    const cur = readCpuTimes() orelse return null;
    const d_idle = cur.idle -% prev.idle;
    const d_kernel = cur.kernel -% prev.kernel;
    const d_user = cur.user -% prev.user;
    const total = d_kernel +% d_user;
    if (total == 0) return null;
    var usage = (1.0 - @as(f64, @floatFromInt(d_idle)) / @as(f64, @floatFromInt(total))) * 100.0;
    if (usage < 0) usage = 0;
    if (usage > 100) usage = 100;
    return .{ .usage = usage, .cur = cur };
}

pub fn readCpuFreqMHz() ?f64 {
    var si: SYSTEM_INFO = .{};
    GetSystemInfo(&si);
    var nc: u32 = si.dwNumberOfProcessors;
    if (nc == 0) return null;
    if (nc > 256) nc = 256;
    var ppi: [256]ProcPowerInfo = undefined;
    const st = CallNtPowerInformation(PROCESSOR_INFORMATION, null, 0, &ppi, nc * @sizeOf(ProcPowerInfo));
    if (st != 0) return null;
    var sum: f64 = 0;
    var cnt: u32 = 0;
    var i: u32 = 0;
    while (i < nc) : (i += 1) {
        if (ppi[i].CurrentMhz > 0) {
            sum += @floatFromInt(ppi[i].CurrentMhz);
            cnt += 1;
        }
    }
    if (cnt == 0) return null;
    return sum / @as(f64, @floatFromInt(cnt));
}

pub const MemStatus = struct { usedMB: f64, pct: f64 };

pub fn readMemory() ?MemStatus {
    var ms: MEMORYSTATUSEX = undefined;
    ms.dwLength = @sizeOf(MEMORYSTATUSEX);
    if (GlobalMemoryStatusEx(&ms) == 0 or ms.ullTotalPhys == 0) return null;
    const used = ms.ullTotalPhys - ms.ullAvailPhys;
    return .{
        .usedMB = @as(f64, @floatFromInt(used)) / (1024.0 * 1024.0),
        .pct = @as(f64, @floatFromInt(used)) / @as(f64, @floatFromInt(ms.ullTotalPhys)) * 100.0,
    };
}

// ---------------------------------------------------------------------------
// Process watch
// ---------------------------------------------------------------------------
pub fn processRunning(exeName: []const u8) bool {
    // Compare as UTF-16 code units with ordinal case folding (matches _wcsicmp).
    var want_buf: [260]u16 = undefined;
    const want_len = std.unicode.utf8ToUtf16Le(want_buf[0..259], exeName) catch return false;
    const want = want_buf[0..want_len];

    const snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (@intFromPtr(snap) == INVALID_HANDLE_VALUE) return false;
    defer _ = CloseHandle(snap);
    var pe: PROCESSENTRY32W = undefined;
    pe.dwSize = @sizeOf(PROCESSENTRY32W);
    var found = false;
    if (Process32FirstW(snap, &pe) != 0) {
        while (true) {
            const slice = std.mem.sliceTo(&pe.szExeFile, 0);
            if (CompareStringOrdinal(slice.ptr, @intCast(slice.len), want.ptr, @intCast(want.len), 1) == 2) {
                found = true;
                break;
            }
            if (Process32NextW(snap, &pe) == 0) break;
        }
    }
    return found;
}

// ---------------------------------------------------------------------------
// Console control + hotkey
// ---------------------------------------------------------------------------
pub var g_stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn ctrlHandler(ctrl_type: u32) callconv(.winapi) BOOL {
    // CTRL_C_EVENT=0, CTRL_BREAK_EVENT=1, CTRL_CLOSE_EVENT=2, CTRL_SHUTDOWN_EVENT=6
    if (ctrl_type == 0 or ctrl_type == 1 or ctrl_type == 2 or ctrl_type == 6) {
        g_stop_requested.store(true, .seq_cst);
        return 1;
    }
    return 0;
}

pub fn installCtrlHandler() void {
    _ = SetConsoleCtrlHandler(ctrlHandler, 1);
}

pub fn stopRequested() bool {
    return g_stop_requested.load(.seq_cst);
}

pub fn requestStop() void {
    g_stop_requested.store(true, .seq_cst);
}

const HOTKEY_ID: c_int = 0x4E50;

pub fn registerStopHotkey(vk: u32) void {
    if (vk > 0) _ = RegisterHotKey(null, HOTKEY_ID, 0, vk);
}

pub fn unregisterStopHotkey(vk: u32) void {
    if (vk > 0) _ = UnregisterHotKey(null, HOTKEY_ID);
}

pub fn pollHotkey() bool {
    var msg: MSG = undefined;
    var fired = false;
    while (PeekMessageW(&msg, null, 0, 0, PM_REMOVE) != 0) {
        if (msg.message == WM_HOTKEY and msg.wParam == @as(usize, HOTKEY_ID)) {
            fired = true;
        }
    }
    return fired;
}

// ---------------------------------------------------------------------------
// Environment / filesystem helpers
// ---------------------------------------------------------------------------
pub fn getEnvUtf8(allocator: std.mem.Allocator, comptime name: []const u8) ?[]u8 {
    const wname = std.unicode.utf8ToUtf16LeStringLiteral(name);
    var buf: [2048]u16 = undefined;
    const n = GetEnvironmentVariableW(wname.ptr, &buf, buf.len);
    if (n == 0 or n >= buf.len) return null;
    return std.unicode.utf16LeToUtf8Alloc(allocator, buf[0..n]) catch null;
}

pub fn defaultOutRoot(allocator: std.mem.Allocator) []const u8 {
    if (getEnvUtf8(allocator, "USERPROFILE")) |up| {
        defer allocator.free(up);
        return std.fmt.allocPrint(allocator, "{s}\\Documents\\pols\\runs", .{up}) catch "runs";
    }
    return std.fmt.allocPrint(allocator, "{s}\\runs", .{exeDir(allocator)}) catch "runs";
}

pub fn pathExistsW(path: []const u8) bool {
    const w = std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, path) catch return false;
    defer std.heap.page_allocator.free(w);
    const INVALID_FILE_ATTRIBUTES: u32 = 0xFFFFFFFF;
    return GetFileAttributesW(w.ptr) != INVALID_FILE_ATTRIBUTES;
}

pub fn exeDir(allocator: std.mem.Allocator) []const u8 {
    var buf: [32768]u16 = undefined;
    const n = GetModuleFileNameW(null, &buf, buf.len);
    if (n == 0 or n >= buf.len) return ".";
    const utf8 = std.unicode.utf16LeToUtf8Alloc(allocator, buf[0..n]) catch return ".";
    if (std.fs.path.dirname(utf8)) |d| {
        return allocator.dupe(u8, d) catch ".";
    }
    return ".";
}

// ---------------------------------------------------------------------------
// Named events + hidden child processes + exe path
// ---------------------------------------------------------------------------
pub fn currentProcessId() u32 {
    return GetCurrentProcessId();
}

/// Create (or open, if it already exists) a manual-reset named event, initially unsignaled.
pub fn createNamedEvent(name: []const u8) ?HANDLE {
    const w = std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, name) catch return null;
    defer std.heap.page_allocator.free(w);
    return CreateEventW(null, 1, 0, w.ptr) orelse return null;
}

/// Open an existing named event with modify + synchronize access.
pub fn openExistingEvent(name: []const u8) ?HANDLE {
    const w = std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, name) catch return null;
    defer std.heap.page_allocator.free(w);
    return OpenEventW(EVENT_MODIFY_STATE | SYNCHRONIZE, 0, w.ptr) orelse return null;
}

pub fn signalEvent(h: HANDLE) bool {
    return SetEvent(h) != 0;
}

pub fn closeHandle(h: HANDLE) void {
    _ = CloseHandle(h);
}

/// Non-blocking check whether a manual-reset event is signaled.
pub fn eventSignaled(h: HANDLE) bool {
    return WaitForSingleObject(h, 0) == WAIT_OBJECT_0;
}

pub const SpawnedProcess = struct {
    pid: u32,
    process: HANDLE,
};

/// Quote one argument per CommandLineToArgvW rules.
pub fn appendQuotedArg(out: *std.ArrayList(u8), arg: []const u8) !void {
    var need_quote = arg.len == 0;
    for (arg) |c| {
        if (c == ' ' or c == '\t' or c == '"') {
            need_quote = true;
            break;
        }
    }
    if (!need_quote) {
        try out.appendSlice(arg);
        return;
    }
    try out.append('"');
    var backslashes: usize = 0;
    for (arg) |c| {
        if (c == '\\') {
            backslashes += 1;
        } else if (c == '"') {
            var n = backslashes * 2 + 1;
            while (n > 0) : (n -= 1) try out.append('\\');
            try out.append('"');
            backslashes = 0;
        } else {
            var n = backslashes;
            while (n > 0) : (n -= 1) try out.append('\\');
            backslashes = 0;
            try out.append(c);
        }
    }
    var n = backslashes * 2;
    while (n > 0) : (n -= 1) try out.append('\\');
    try out.append('"');
}

/// Spawn `exe_path` with `args` as a hidden child (CREATE_NO_WINDOW, no inherited handles).
/// The returned process handle must be closed by the caller; the thread handle is closed here.
pub fn spawnHiddenProcess(allocator: std.mem.Allocator, exe_path: []const u8, args: []const []const u8) ?SpawnedProcess {
    var cmd = std.ArrayList(u8).init(allocator);
    defer cmd.deinit();
    appendQuotedArg(&cmd, exe_path) catch return null;
    for (args) |a| {
        cmd.append(' ') catch return null;
        appendQuotedArg(&cmd, a) catch return null;
    }
    const cmd_w = std.unicode.utf8ToUtf16LeAllocZ(allocator, cmd.items) catch return null;
    defer allocator.free(cmd_w);
    const exe_w = std.unicode.utf8ToUtf16LeAllocZ(allocator, exe_path) catch return null;
    defer allocator.free(exe_w);

    var si: STARTUPINFOW = .{};
    si.cb = @sizeOf(STARTUPINFOW);
    var pi: PROCESS_INFORMATION = .{};
    if (CreateProcessW(exe_w.ptr, cmd_w.ptr, null, null, 0, CREATE_NO_WINDOW, null, null, &si, &pi) == 0) return null;
    if (pi.hThread) |th| _ = CloseHandle(th);
    const proc = pi.hProcess orelse return null;
    return .{ .pid = pi.dwProcessId, .process = proc };
}

pub fn processExited(process: HANDLE) bool {
    return WaitForSingleObject(process, 0) == WAIT_OBJECT_0;
}

pub fn processExitCodeIfExited(process: HANDLE) ?u32 {
    if (!processExited(process)) return null;
    var code: u32 = 0;
    if (GetExitCodeProcess(process, &code) == 0) return null;
    return code;
}

/// Full path of the currently running executable.
pub fn selfExePath(allocator: std.mem.Allocator) ?[]u8 {
    var buf: [32768]u16 = undefined;
    const n = GetModuleFileNameW(null, &buf, buf.len);
    if (n == 0 or n >= buf.len) return null;
    return std.unicode.utf16LeToUtf8Alloc(allocator, buf[0..n]) catch null;
}

/// Hide the console window of this process (used by `serve --hidden`). No-op without a console.
pub fn hideConsoleWindow() void {
    const SW_HIDE: c_int = 0;
    if (GetConsoleWindow()) |h| _ = ShowWindow(h, SW_HIDE);
}

/// Open a folder in Explorer via ShellExecuteW ("explore"). Returns false on failure.
pub fn openFolderPath(path: []const u8) bool {
    if (path.len == 0) return false;
    const w = std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, path) catch return false;
    defer std.heap.page_allocator.free(w);
    const verb = std.unicode.utf8ToUtf16LeStringLiteral("explore");
    const SW_SHOWNORMAL: i32 = 1;
    const res = ShellExecuteW(null, verb.ptr, w.ptr, null, null, SW_SHOWNORMAL);
    return @intFromPtr(res) > 32;
}

/// Set (or with `null`, remove) a process environment variable.
pub fn setEnvUtf8(comptime name: []const u8, value: ?[]const u8) bool {
    const wname = std.unicode.utf8ToUtf16LeStringLiteral(name);
    const wval: ?[:0]u16 = if (value) |v| (std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, v) catch return false) else null;
    defer if (wval) |w| std.heap.page_allocator.free(w);
    return SetEnvironmentVariableW(wname.ptr, if (wval) |w| w.ptr else null) != 0;
}

// ---------------------------------------------------------------------------
// Registry (advapi32). Paths are UTF-8 relative to the root key; values are REG_SZ.
// ---------------------------------------------------------------------------
pub const HKEY = *anyopaque;

fn predefinedKey(comptime raw: u32) HKEY {
    // Predefined roots are sign-extended 32-bit values (e.g. 0xFFFFFFFF80000001 on x64).
    const signed: i32 = @bitCast(raw);
    return @ptrFromInt(@as(usize, @bitCast(@as(isize, signed))));
}

pub const HKEY_LOCAL_MACHINE: HKEY = predefinedKey(0x80000002);
pub const HKEY_CURRENT_USER: HKEY = predefinedKey(0x80000001);

pub const KEY_QUERY_VALUE: u32 = 0x0001;
pub const KEY_SET_VALUE: u32 = 0x0002;
pub const KEY_CREATE_SUB_KEY: u32 = 0x0004;
pub const KEY_ENUMERATE_SUB_KEYS: u32 = 0x0008;
pub const KEY_READ: u32 = 0x20019;
pub const KEY_WRITE: u32 = 0x20006;
pub const KEY_ALL_ACCESS: u32 = 0xF003F;

const REG_SZ: u32 = 1;
const REG_EXPAND_SZ: u32 = 2;
const ERROR_FILE_NOT_FOUND: i32 = 2;
const ERROR_PATH_NOT_FOUND: i32 = 3;
const ERROR_NO_MORE_ITEMS: i32 = 259;

/// `NotFound` for a missing key/value, `Io` for any other registry or conversion failure.
pub const RegError = error{ NotFound, Io, OutOfMemory };

fn regStatus(status: i32) RegError!void {
    return switch (status) {
        0 => {},
        ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND => error.NotFound,
        else => error.Io,
    };
}

fn regToWide(allocator: std.mem.Allocator, s: []const u8) RegError![:0]u16 {
    return std.unicode.utf8ToUtf16LeAllocZ(allocator, s) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Io,
    };
}

pub fn regOpenKey(root: HKEY, subkey: []const u8, access: u32) RegError!HKEY {
    const w = try regToWide(std.heap.page_allocator, subkey);
    defer std.heap.page_allocator.free(w);
    var out: HKEY = undefined;
    try regStatus(RegOpenKeyExW(root, w.ptr, 0, access, &out));
    return out;
}

/// Opens the key, creating it (and missing parents) when absent.
pub fn regCreateKey(root: HKEY, subkey: []const u8, access: u32) RegError!HKEY {
    const w = try regToWide(std.heap.page_allocator, subkey);
    defer std.heap.page_allocator.free(w);
    var out: HKEY = undefined;
    try regStatus(RegCreateKeyExW(root, w.ptr, 0, null, 0, access, null, &out, null));
    return out;
}

pub fn regCloseKey(key: HKEY) void {
    _ = RegCloseKey(key);
}

/// Reads a REG_SZ / REG_EXPAND_SZ value as UTF-8. Caller frees the result.
pub fn regQueryString(allocator: std.mem.Allocator, key: HKEY, name: []const u8) RegError![]u8 {
    const wname = try regToWide(std.heap.page_allocator, name);
    defer std.heap.page_allocator.free(wname);
    var kind: u32 = 0;
    var size: u32 = 0;
    try regStatus(RegQueryValueExW(key, wname.ptr, null, &kind, null, &size));
    if (kind != REG_SZ and kind != REG_EXPAND_SZ) return error.Io;
    const units: usize = (@as(usize, size) + 1) / 2 + 1;
    const buf = allocator.alloc(u16, units) catch return error.OutOfMemory;
    defer allocator.free(buf);
    var bytes: u32 = @intCast(units * 2);
    try regStatus(RegQueryValueExW(key, wname.ptr, null, &kind, @ptrCast(buf.ptr), &bytes));
    const count = @min(@as(usize, bytes) / 2, buf.len);
    return std.unicode.utf16LeToUtf8Alloc(allocator, std.mem.sliceTo(buf[0..count], 0)) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Io,
    };
}

/// Writes a REG_SZ value from UTF-8.
pub fn regSetString(key: HKEY, name: []const u8, value: []const u8) RegError!void {
    const wname = try regToWide(std.heap.page_allocator, name);
    defer std.heap.page_allocator.free(wname);
    const wval = try regToWide(std.heap.page_allocator, value);
    defer std.heap.page_allocator.free(wval);
    const bytes: u32 = @intCast((wval.len + 1) * 2);
    try regStatus(RegSetValueExW(key, wname.ptr, 0, REG_SZ, @ptrCast(wval.ptr), bytes));
}

pub fn regDeleteValue(key: HKEY, name: []const u8) RegError!void {
    const wname = try regToWide(std.heap.page_allocator, name);
    defer std.heap.page_allocator.free(wname);
    try regStatus(RegDeleteValueW(key, wname.ptr));
}

/// Deletes a key that has no subkeys. `root` is the parent key (or a predefined root).
pub fn regDeleteKey(root: HKEY, subkey: []const u8) RegError!void {
    const w = try regToWide(std.heap.page_allocator, subkey);
    defer std.heap.page_allocator.free(w);
    try regStatus(RegDeleteKeyW(root, w.ptr));
}

/// Names of the immediate subkeys of an open key, in registry order. Caller frees each name and the slice.
pub fn regSubkeyNames(allocator: std.mem.Allocator, key: HKEY) RegError![][]u8 {
    var names = std.ArrayList([]u8).init(allocator);
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit();
    }
    var index: u32 = 0;
    while (true) : (index += 1) {
        var name_buf: [256]u16 = undefined;
        var name_len: u32 = name_buf.len;
        const status = RegEnumKeyExW(key, index, &name_buf, &name_len, null, null, null, null);
        if (status == ERROR_NO_MORE_ITEMS) break;
        try regStatus(status);
        const name = std.unicode.utf16LeToUtf8Alloc(allocator, name_buf[0..@min(name_len, name_buf.len)]) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Io,
        };
        names.append(name) catch {
            allocator.free(name);
            return error.OutOfMemory;
        };
    }
    return names.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// WinHTTP upload
// ---------------------------------------------------------------------------
fn toWideZ(allocator: std.mem.Allocator, s: []const u8) ?[:0]u16 {
    return std.unicode.utf8ToUtf16LeAllocZ(allocator, s) catch null;
}

const UrlParts = struct {
    host: [:0]u16,
    path: [:0]u16,
    port: u16,
    https: bool,
};

fn parseUrl(allocator: std.mem.Allocator, url: []const u8) ?UrlParts {
    var rest = url;
    var https = false;
    if (std.mem.startsWith(u8, rest, "http://")) {
        rest = rest["http://".len..];
    } else if (std.mem.startsWith(u8, rest, "https://")) {
        https = true;
        rest = rest["https://".len..];
    } else {
        return null;
    }
    var host_part = rest;
    var path_part: []const u8 = "/";
    if (std.mem.indexOfScalar(u8, rest, '/')) |p| {
        host_part = rest[0..p];
        path_part = rest[p..];
    }
    var port: u16 = if (https) 443 else 80;
    var host_only = host_part;
    if (std.mem.lastIndexOfScalar(u8, host_part, ':')) |cp| {
        const ps = host_part[cp + 1 ..];
        if (ps.len > 0) {
            const pv = std.fmt.parseInt(u16, ps, 10) catch return null;
            port = pv;
            host_only = host_part[0..cp];
        }
    }
    if (host_only.len == 0) return null;
    const host_w = toWideZ(allocator, host_only) orelse return null;
    defer allocator.free(host_w);
    const path_w = toWideZ(allocator, path_part) orelse return null;
    defer allocator.free(path_w);
    return .{
        .host = allocator.dupeZ(u16, host_w) catch return null,
        .path = allocator.dupeZ(u16, path_w) catch return null,
        .port = port,
        .https = https,
    };
}

pub fn httpUpload(allocator: std.mem.Allocator, url: []const u8, filename: []const u8, body: []const u8, response: *std.ArrayList(u8)) bool {
    const u = parseUrl(allocator, url) orelse {
        print("upload: invalid URL\n", .{});
        return false;
    };
    defer allocator.free(u.host);
    defer allocator.free(u.path);

    const agent = std.unicode.utf8ToUtf16LeStringLiteral("Pols/1.0");
    const ses = WinHttpOpen(agent.ptr, 4, null, null, 0) orelse return false;
    defer _ = WinHttpCloseHandle(ses);
    const con = WinHttpConnect(ses, u.host.ptr, u.port, 0) orelse return false;
    defer _ = WinHttpCloseHandle(con);
    const verb = std.unicode.utf8ToUtf16LeStringLiteral("POST");
    const flags: u32 = if (u.https) 0x00800000 else 0;
    const req = WinHttpOpenRequest(con, verb.ptr, u.path.ptr, null, null, null, flags) orelse return false;
    defer _ = WinHttpCloseHandle(req);
    _ = WinHttpSetTimeouts(req, 1500, 1500, 5000, 5000);

    var hdr_buf: [512]u8 = undefined;
    const hdr_text = std.fmt.bufPrint(&hdr_buf, "Content-Type: application/octet-stream\r\nX-Filename: {s}\r\n", .{filename}) catch return false;
    // convert ASCII header to UTF-16 in place buffer
    var hdr_w: [512]u16 = undefined;
    var hlen: usize = 0;
    for (hdr_text) |c| {
        if (hlen + 1 >= hdr_w.len) return false;
        hdr_w[hlen] = c;
        hlen += 1;
    }
    hdr_w[hlen] = 0;

    const opt_ptr: ?*const anyopaque = if (body.len > 0) @ptrCast(body.ptr) else null;
    const body_len: u32 = @intCast(body.len);
    if (WinHttpSendRequest(req, &hdr_w, 0xFFFFFFFF, opt_ptr, body_len, body_len, 0) == 0) {
        print("upload: request failed ({d})\n", .{std.os.windows.kernel32.GetLastError()});
        return false;
    }
    if (WinHttpReceiveResponse(req, null) == 0) {
        print("upload: request failed ({d})\n", .{std.os.windows.kernel32.GetLastError()});
        return false;
    }
    var status: u32 = 0;
    var sz: u32 = @sizeOf(u32);
    _ = WinHttpQueryHeaders(req, 19 | 0x20000000, null, &status, &sz, null);
    var avail: u32 = 0;
    while (WinHttpQueryDataAvailable(req, &avail) != 0 and avail > 0 and response.items.len < 8192) {
        var tmp: [1024]u8 = undefined;
        var got: u32 = 0;
        const want: u32 = if (avail > tmp.len) tmp.len else avail;
        if (WinHttpReadData(req, &tmp, want, &got) == 0 or got == 0) break;
        response.appendSlice(tmp[0..got]) catch break;
    }
    const ok = status >= 200 and status < 300;
    if (!ok) print("upload: HTTP {d}\n", .{status});
    return ok;
}

test "registry helpers round-trip on a unique HKCU test key" {
    const alloc = std.testing.allocator;
    var sub_buf: [96]u8 = undefined;
    const sub = try std.fmt.bufPrint(&sub_buf, "Software\\PolsWinTest-{d}", .{currentProcessId()});
    defer regDeleteKey(HKEY_CURRENT_USER, sub) catch {};
    const key = try regCreateKey(HKEY_CURRENT_USER, sub, KEY_ALL_ACCESS);
    defer regCloseKey(key);

    try regSetString(key, "Name", "Pols \u{00e9} \u{2713}");
    const got = try regQueryString(alloc, key, "Name");
    defer alloc.free(got);
    try std.testing.expectEqualStrings("Pols \u{00e9} \u{2713}", got);
    try std.testing.expectError(error.NotFound, regQueryString(alloc, key, "Missing"));

    const child_a = try regCreateKey(key, "ChildA", KEY_ALL_ACCESS);
    regCloseKey(child_a);
    const child_b = try regCreateKey(key, "ChildB", KEY_ALL_ACCESS);
    regCloseKey(child_b);
    const names = try regSubkeyNames(alloc, key);
    defer {
        for (names) |n| alloc.free(n);
        alloc.free(names);
    }
    try std.testing.expectEqual(@as(usize, 2), names.len);

    try regDeleteKey(key, "ChildA");
    try regDeleteKey(key, "ChildB");
    try regDeleteValue(key, "Name");
    try std.testing.expectError(error.NotFound, regDeleteValue(key, "Name"));
}
