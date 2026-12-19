// Minimal ADLX dynamic binding (COM-style vtables matching poller/adlxinclude).
const std = @import("std");
const win = @import("win.zig");

pub const AdlxResult = c_int;
const ADLX_FULL_VERSION: u64 = (@as(u64, 2) << 48) | (@as(u64, 0) << 32) | (@as(u64, 0) << 16) | 125;

fn succeeded(r: AdlxResult) bool {
    return r == 0 or r == 1 or r == 2; // ADLX_OK, ADLX_ALREADY_ENABLED, ADLX_ALREADY_INITIALIZED
}

const IAdlxSystem = extern struct { vtbl: *const IAdlxSystemVtbl };
const IAdlxSystemVtbl = extern struct {
    GetHybridGraphicsType: *const fn (*IAdlxSystem, *c_int) callconv(.winapi) AdlxResult,
    GetGPUs: *const fn (*IAdlxSystem, *?*IAdlxGpuList) callconv(.winapi) AdlxResult,
    QueryInterface: *const fn (*IAdlxSystem, *const u16, *?*anyopaque) callconv(.winapi) AdlxResult,
    GetDisplaysServices: *const fn (*IAdlxSystem, *?*anyopaque) callconv(.winapi) AdlxResult,
    GetDesktopsServices: *const fn (*IAdlxSystem, *?*anyopaque) callconv(.winapi) AdlxResult,
    GetGPUsChangedHandling: *const fn (*IAdlxSystem, *?*anyopaque) callconv(.winapi) AdlxResult,
    EnableLog: *const fn (*IAdlxSystem, c_int, c_int, ?*anyopaque, ?[*:0]const u16) callconv(.winapi) AdlxResult,
    Get3DSettingsServices: *const fn (*IAdlxSystem, *?*anyopaque) callconv(.winapi) AdlxResult,
    GetGPUTuningServices: *const fn (*IAdlxSystem, *?*anyopaque) callconv(.winapi) AdlxResult,
    GetPerformanceMonitoringServices: *const fn (*IAdlxSystem, *?*IAdlxPmServices) callconv(.winapi) AdlxResult,
    TotalSystemRAM: *const fn (*IAdlxSystem, *u32) callconv(.winapi) AdlxResult,
    GetI2C: *const fn (*IAdlxSystem, *IAdlxGpu, *?*anyopaque) callconv(.winapi) AdlxResult,
};

const IAdlxGpuList = extern struct { vtbl: *const IAdlxGpuListVtbl };
const IAdlxGpuListVtbl = extern struct {
    Acquire: *const fn (*IAdlxGpuList) callconv(.winapi) c_long,
    Release: *const fn (*IAdlxGpuList) callconv(.winapi) c_long,
    QueryInterface: *const fn (*IAdlxGpuList, *const u16, *?*anyopaque) callconv(.winapi) AdlxResult,
    Size: *const fn (*IAdlxGpuList) callconv(.winapi) u32,
    Empty: *const fn (*IAdlxGpuList) callconv(.winapi) u8,
    Begin: *const fn (*IAdlxGpuList) callconv(.winapi) u32,
    End: *const fn (*IAdlxGpuList) callconv(.winapi) u32,
    At: *const fn (*IAdlxGpuList, u32, *?*anyopaque) callconv(.winapi) AdlxResult,
    Clear: *const fn (*IAdlxGpuList) callconv(.winapi) AdlxResult,
    Remove_Back: *const fn (*IAdlxGpuList) callconv(.winapi) AdlxResult,
    Add_Back: *const fn (*IAdlxGpuList, *anyopaque) callconv(.winapi) AdlxResult,
    At_GPUList: *const fn (*IAdlxGpuList, u32, *?*IAdlxGpu) callconv(.winapi) AdlxResult,
    Add_Back_GPUList: *const fn (*IAdlxGpuList, *IAdlxGpu) callconv(.winapi) AdlxResult,
};

const IAdlxGpu = extern struct { vtbl: *const IAdlxGpuVtbl };
const IAdlxGpuVtbl = extern struct {
    Acquire: *const fn (*IAdlxGpu) callconv(.winapi) c_long,
    Release: *const fn (*IAdlxGpu) callconv(.winapi) c_long,
    QueryInterface: *const fn (*IAdlxGpu, *const u16, *?*anyopaque) callconv(.winapi) AdlxResult,
    VendorId: *const fn (*IAdlxGpu, *?[*:0]const u8) callconv(.winapi) AdlxResult,
    ASICFamilyType: *const fn (*IAdlxGpu, *c_int) callconv(.winapi) AdlxResult,
    Type: *const fn (*IAdlxGpu, *c_int) callconv(.winapi) AdlxResult,
    IsExternal: *const fn (*IAdlxGpu, *u8) callconv(.winapi) AdlxResult,
    Name: *const fn (*IAdlxGpu, *?[*:0]const u8) callconv(.winapi) AdlxResult,
    DriverPath: *const fn (*IAdlxGpu, *?[*:0]const u8) callconv(.winapi) AdlxResult,
    PNPString: *const fn (*IAdlxGpu, *?[*:0]const u8) callconv(.winapi) AdlxResult,
    HasDesktops: *const fn (*IAdlxGpu, *u8) callconv(.winapi) AdlxResult,
    TotalVRAM: *const fn (*IAdlxGpu, *u32) callconv(.winapi) AdlxResult,
    VRAMType: *const fn (*IAdlxGpu, *?[*:0]const u8) callconv(.winapi) AdlxResult,
    BIOSInfo: *const fn (*IAdlxGpu, *?[*:0]const u8, *?[*:0]const u8, *?[*:0]const u8) callconv(.winapi) AdlxResult,
    DeviceId: *const fn (*IAdlxGpu, *?[*:0]const u8) callconv(.winapi) AdlxResult,
    RevisionId: *const fn (*IAdlxGpu, *?[*:0]const u8) callconv(.winapi) AdlxResult,
    SubSystemId: *const fn (*IAdlxGpu, *?[*:0]const u8) callconv(.winapi) AdlxResult,
    SubSystemVendorId: *const fn (*IAdlxGpu, *?[*:0]const u8) callconv(.winapi) AdlxResult,
    UniqueId: *const fn (*IAdlxGpu, *c_int) callconv(.winapi) AdlxResult,
};

const IAdlxPmServices = extern struct { vtbl: *const IAdlxPmServicesVtbl };
const IAdlxPmServicesVtbl = extern struct {
    Acquire: *const fn (*IAdlxPmServices) callconv(.winapi) c_long,
    Release: *const fn (*IAdlxPmServices) callconv(.winapi) c_long,
    QueryInterface: *const fn (*IAdlxPmServices, *const u16, *?*anyopaque) callconv(.winapi) AdlxResult,
    GetSamplingIntervalRange: *const fn (*IAdlxPmServices, *anyopaque) callconv(.winapi) AdlxResult,
    SetSamplingInterval: *const fn (*IAdlxPmServices, c_int) callconv(.winapi) AdlxResult,
    GetSamplingInterval: *const fn (*IAdlxPmServices, *c_int) callconv(.winapi) AdlxResult,
    GetMaxPerformanceMetricsHistorySizeRange: *const fn (*IAdlxPmServices, *anyopaque) callconv(.winapi) AdlxResult,
    SetMaxPerformanceMetricsHistorySize: *const fn (*IAdlxPmServices, c_int) callconv(.winapi) AdlxResult,
    GetMaxPerformanceMetricsHistorySize: *const fn (*IAdlxPmServices, *c_int) callconv(.winapi) AdlxResult,
    ClearPerformanceMetricsHistory: *const fn (*IAdlxPmServices) callconv(.winapi) AdlxResult,
    GetCurrentPerformanceMetricsHistorySize: *const fn (*IAdlxPmServices, *c_int) callconv(.winapi) AdlxResult,
    StartPerformanceMetricsTracking: *const fn (*IAdlxPmServices) callconv(.winapi) AdlxResult,
    StopPerformanceMetricsTracking: *const fn (*IAdlxPmServices) callconv(.winapi) AdlxResult,
    GetAllMetricsHistory: *const fn (*IAdlxPmServices, c_int, c_int, *?*anyopaque) callconv(.winapi) AdlxResult,
    GetGPUMetricsHistory: *const fn (*IAdlxPmServices, *IAdlxGpu, c_int, c_int, *?*anyopaque) callconv(.winapi) AdlxResult,
    GetSystemMetricsHistory: *const fn (*IAdlxPmServices, c_int, c_int, *?*anyopaque) callconv(.winapi) AdlxResult,
    GetFPSHistory: *const fn (*IAdlxPmServices, c_int, c_int, *?*anyopaque) callconv(.winapi) AdlxResult,
    GetCurrentAllMetrics: *const fn (*IAdlxPmServices, *?*IAdlxAllMetrics) callconv(.winapi) AdlxResult,
    GetCurrentGPUMetrics: *const fn (*IAdlxPmServices, *IAdlxGpu, *?*IAdlxGpuMetrics) callconv(.winapi) AdlxResult,
    GetCurrentSystemMetrics: *const fn (*IAdlxPmServices, *?*anyopaque) callconv(.winapi) AdlxResult,
    GetCurrentFPS: *const fn (*IAdlxPmServices, *?*anyopaque) callconv(.winapi) AdlxResult,
    GetSupportedGPUMetrics: *const fn (*IAdlxPmServices, *IAdlxGpu, *?*anyopaque) callconv(.winapi) AdlxResult,
    GetSupportedSystemMetrics: *const fn (*IAdlxPmServices, *?*anyopaque) callconv(.winapi) AdlxResult,
};

const IAdlxAllMetrics = extern struct { vtbl: *const IAdlxAllMetricsVtbl };
const IAdlxAllMetricsVtbl = extern struct {
    Acquire: *const fn (*IAdlxAllMetrics) callconv(.winapi) c_long,
    Release: *const fn (*IAdlxAllMetrics) callconv(.winapi) c_long,
    QueryInterface: *const fn (*IAdlxAllMetrics, *const u16, *?*anyopaque) callconv(.winapi) AdlxResult,
    TimeStamp: *const fn (*IAdlxAllMetrics, *i64) callconv(.winapi) AdlxResult,
    GetSystemMetrics: *const fn (*IAdlxAllMetrics, *?*anyopaque) callconv(.winapi) AdlxResult,
    GetFPS: *const fn (*IAdlxAllMetrics, *?*IAdlxFps) callconv(.winapi) AdlxResult,
    GetGPUMetrics: *const fn (*IAdlxAllMetrics, *IAdlxGpu, *?*IAdlxGpuMetrics) callconv(.winapi) AdlxResult,
};

const IAdlxGpuMetrics = extern struct { vtbl: *const IAdlxGpuMetricsVtbl };
const IAdlxGpuMetricsVtbl = extern struct {
    Acquire: *const fn (*IAdlxGpuMetrics) callconv(.winapi) c_long,
    Release: *const fn (*IAdlxGpuMetrics) callconv(.winapi) c_long,
    QueryInterface: *const fn (*IAdlxGpuMetrics, *const u16, *?*anyopaque) callconv(.winapi) AdlxResult,
    TimeStamp: *const fn (*IAdlxGpuMetrics, *i64) callconv(.winapi) AdlxResult,
    GPUUsage: *const fn (*IAdlxGpuMetrics, *f64) callconv(.winapi) AdlxResult,
    GPUClockSpeed: *const fn (*IAdlxGpuMetrics, *c_int) callconv(.winapi) AdlxResult,
    GPUVRAMClockSpeed: *const fn (*IAdlxGpuMetrics, *c_int) callconv(.winapi) AdlxResult,
    GPUTemperature: *const fn (*IAdlxGpuMetrics, *f64) callconv(.winapi) AdlxResult,
    GPUHotspotTemperature: *const fn (*IAdlxGpuMetrics, *f64) callconv(.winapi) AdlxResult,
    GPUPower: *const fn (*IAdlxGpuMetrics, *f64) callconv(.winapi) AdlxResult,
    GPUTotalBoardPower: *const fn (*IAdlxGpuMetrics, *f64) callconv(.winapi) AdlxResult,
    GPUFanSpeed: *const fn (*IAdlxGpuMetrics, *c_int) callconv(.winapi) AdlxResult,
    GPUVRAM: *const fn (*IAdlxGpuMetrics, *c_int) callconv(.winapi) AdlxResult,
    GPUVoltage: *const fn (*IAdlxGpuMetrics, *c_int) callconv(.winapi) AdlxResult,
    GPUIntakeTemperature: *const fn (*IAdlxGpuMetrics, *f64) callconv(.winapi) AdlxResult,
};

const IAdlxFps = extern struct { vtbl: *const IAdlxFpsVtbl };
const IAdlxFpsVtbl = extern struct {
    Acquire: *const fn (*IAdlxFps) callconv(.winapi) c_long,
    Release: *const fn (*IAdlxFps) callconv(.winapi) c_long,
    QueryInterface: *const fn (*IAdlxFps, *const u16, *?*anyopaque) callconv(.winapi) AdlxResult,
    TimeStamp: *const fn (*IAdlxFps, *i64) callconv(.winapi) AdlxResult,
    FPS: *const fn (*IAdlxFps, *c_int) callconv(.winapi) AdlxResult,
};

const InitFn = *const fn (u64, *?*IAdlxSystem, *?*anyopaque) callconv(.c) AdlxResult;
const Init1Fn = *const fn (u64, *?*IAdlxSystem) callconv(.c) AdlxResult;
const TermFn = *const fn () callconv(.c) AdlxResult;
const VersionFn = *const fn (*?[*:0]const u8) callconv(.c) AdlxResult;

pub const Session = struct {
    dll: win.HMODULE,
    sys: *IAdlxSystem,
    pm: *IAdlxPmServices,
    gpu: *IAdlxGpu,
    term: ?TermFn,
    gpu_name: []u8,
    vram_total_mb: f64,
    version_ptr: ?[*:0]const u8,

    pub fn version(self: *const Session) []const u8 {
        if (self.version_ptr) |p| return std.mem.span(p);
        return "?";
    }

    pub fn deinit(self: *Session) void {
        _ = self.pm.vtbl.Release(self.pm);
        _ = self.gpu.vtbl.Release(self.gpu);
        if (self.term) |t| _ = t();
        win.freeLibrary(self.dll);
        self.version_ptr = null;
    }
};

pub const InitError = error{
    DllNotFound,
    MissingEntryPoints,
    InitFailed,
    NoGpu,
    NoPerfServices,
    OutOfMemory,
};

pub const InitErrorInfo = struct {
    err: InitError,
    code: c_int = 0,
};

pub fn init(allocator: std.mem.Allocator, info: *InitErrorInfo) InitError!Session {
    const dll = win.loadLibrarySystem32("amdadlx64.dll") orelse {
        info.err = error.DllNotFound;
        return error.DllNotFound;
    };
    const fn_version = win.getProc(VersionFn, dll, "ADLXQueryVersion");
    const fn_init2 = win.getProc(InitFn, dll, "ADLXInitialize2");
    const fn_init1 = win.getProc(Init1Fn, dll, "ADLXInitialize");
    const fn_term = win.getProc(TermFn, dll, "ADLXTerminate");
    if (fn_init2 == null and fn_init1 == null) {
        win.freeLibrary(dll);
        info.err = error.MissingEntryPoints;
        return error.MissingEntryPoints;
    }

    var sys_opt: ?*IAdlxSystem = null;
    var mapping: ?*anyopaque = null;
    var ar: AdlxResult = undefined;
    if (fn_init2) |f| {
        ar = f(ADLX_FULL_VERSION, &sys_opt, &mapping);
    } else {
        ar = fn_init1.?(ADLX_FULL_VERSION, &sys_opt);
    }
    var ver_ptr: ?[*:0]const u8 = null;
    if (fn_version) |fv| _ = fv(&ver_ptr);
    if (!succeeded(ar) or sys_opt == null) {
        info.err = error.InitFailed;
        info.code = ar;
        if (fn_term) |t| _ = t();
        win.freeLibrary(dll);
        return error.InitFailed;
    }
    const sys = sys_opt.?;

    // Pick discrete GPU with most VRAM.
    var gpus_opt: ?*IAdlxGpuList = null;
    var chosen: ?*IAdlxGpu = null;
    var best_vram: u32 = 0;
    var chosen_discrete = false;
    var gpu_name: []u8 = allocator.dupe(u8, "AMD Radeon GPU") catch return error.OutOfMemory;
    var total_vram_mb: f64 = 0;
    if (succeeded(sys.vtbl.GetGPUs(sys, &gpus_opt)) and gpus_opt != null) {
        const gpus = gpus_opt.?;
        const n = gpus.vtbl.Size(gpus);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            var g_opt: ?*IAdlxGpu = null;
            if (!succeeded(gpus.vtbl.At_GPUList(gpus, i, &g_opt)) or g_opt == null) continue;
            const g = g_opt.?;
            var gt: c_int = 0;
            _ = g.vtbl.Type(g, &gt);
            var vr: u32 = 0;
            _ = g.vtbl.TotalVRAM(g, &vr);
            const discrete = gt == 2; // GPUTYPE_DISCRETE
            const better = chosen == null or (discrete and (!chosen_discrete or vr > best_vram));
            if (better) {
                var nm_ptr: ?[*:0]const u8 = null;
                _ = g.vtbl.Name(g, &nm_ptr);
                if (chosen) |c| _ = c.vtbl.Release(c);
                chosen = g;
                chosen_discrete = discrete;
                best_vram = vr;
                if (nm_ptr) |np| {
                    allocator.free(gpu_name);
                    gpu_name = allocator.dupe(u8, std.mem.span(np)) catch return error.OutOfMemory;
                }
                total_vram_mb = @floatFromInt(vr);
                continue;
            }
            _ = g.vtbl.Release(g);
        }
        _ = gpus.vtbl.Release(gpus);
    }
    if (chosen == null) {
        if (fn_term) |t| _ = t();
        win.freeLibrary(dll);
        info.err = error.NoGpu;
        return error.NoGpu;
    }
    if (best_vram > 0) total_vram_mb = @floatFromInt(best_vram);

    var pm_opt: ?*IAdlxPmServices = null;
    if (!succeeded(sys.vtbl.GetPerformanceMonitoringServices(sys, &pm_opt)) or pm_opt == null) {
        _ = chosen.?.vtbl.Release(chosen.?);
        if (fn_term) |t| _ = t();
        win.freeLibrary(dll);
        info.err = error.NoPerfServices;
        return error.NoPerfServices;
    }

    return Session{
        .dll = dll,
        .sys = sys,
        .pm = pm_opt.?,
        .gpu = chosen.?,
        .term = fn_term,
        .gpu_name = gpu_name,
        .vram_total_mb = total_vram_mb,
        .version_ptr = ver_ptr,
    };
}

pub const GpuMetrics = struct {
    usage: ?f64 = null,
    temp: ?f64 = null,
    hotspot: ?f64 = null,
    power: ?f64 = null,
    sclk: ?c_int = null,
    mclk: ?c_int = null,
    fan: ?c_int = null,
    voltage: ?c_int = null,
    vram_mb: ?c_int = null,
    fps: ?c_int = null,
};

pub fn readMetrics(sess: *Session) GpuMetrics {
    var out = GpuMetrics{};
    var all_opt: ?*IAdlxAllMetrics = null;
    if (!succeeded(sess.pm.vtbl.GetCurrentAllMetrics(sess.pm, &all_opt)) or all_opt == null) return out;
    const all = all_opt.?;
    defer _ = all.vtbl.Release(all);

    var gm_opt: ?*IAdlxGpuMetrics = null;
    if (succeeded(all.vtbl.GetGPUMetrics(all, sess.gpu, &gm_opt)) and gm_opt != null) {
        const gm = gm_opt.?;
        defer _ = gm.vtbl.Release(gm);
        var d: f64 = 0;
        var iv: c_int = 0;
        if (succeeded(gm.vtbl.GPUUsage(gm, &d))) out.usage = d;
        if (succeeded(gm.vtbl.GPUTemperature(gm, &d))) out.temp = d;
        if (succeeded(gm.vtbl.GPUHotspotTemperature(gm, &d))) out.hotspot = d;
        if (succeeded(gm.vtbl.GPUPower(gm, &d))) out.power = d;
        if (succeeded(gm.vtbl.GPUClockSpeed(gm, &iv))) out.sclk = iv;
        if (succeeded(gm.vtbl.GPUVRAMClockSpeed(gm, &iv))) out.mclk = iv;
        if (succeeded(gm.vtbl.GPUFanSpeed(gm, &iv))) out.fan = iv;
        if (succeeded(gm.vtbl.GPUVoltage(gm, &iv))) out.voltage = iv;
        if (succeeded(gm.vtbl.GPUVRAM(gm, &iv))) out.vram_mb = iv;
    }
    var fps_opt: ?*IAdlxFps = null;
    if (succeeded(all.vtbl.GetFPS(all, &fps_opt)) and fps_opt != null) {
        const fps = fps_opt.?;
        defer _ = fps.vtbl.Release(fps);
        var f: c_int = 0;
        if (succeeded(fps.vtbl.FPS(fps, &f))) out.fps = f;
    }
    return out;
}
