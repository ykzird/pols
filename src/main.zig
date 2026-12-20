const std = @import("std");
const win = @import("win.zig");
const record = @import("record.zig");
const hub = @import("hub.zig");
const importers = @import("importers.zig");

pub fn main() void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const raw_args = std.process.argsAlloc(alloc) catch {
        std.process.exit(1);
    };
    const args = alloc.alloc([]const u8, raw_args.len) catch std.process.exit(1);
    for (raw_args, 0..) |a, i| args[i] = a;
    win.setConsoleUtf8();

    if (args.len <= 1) {
        hub.printUsage();
        std.process.exit(2);
    }
    const cmd = args[1];
    var code: u8 = 2;
    if (std.mem.eql(u8, cmd, "record")) {
        code = record.run(alloc, args[2..]);
    } else if (std.mem.eql(u8, cmd, "serve")) {
        code = hub.serve(alloc, args[2..]);
    } else if (std.mem.eql(u8, cmd, "import-amd")) {
        code = hub.importAmdCmd(alloc, args[2..]);
    } else if (std.mem.eql(u8, cmd, "import")) {
        code = importers.importCmd(alloc, args[2..]);
    } else if (std.mem.eql(u8, cmd, "sanitize")) {
        code = importers.sanitizeCmd(alloc, args[2..]);
    } else if (std.mem.eql(u8, cmd, "list")) {
        code = hub.listCmd(alloc, args[2..]);
    } else if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        hub.printUsage();
        code = 0;
    } else if (cmd.len > 0 and cmd[0] == '-') {
        // backwards compatibility with old `pols.exe [options]` poller invocation
        code = record.run(alloc, args[1..]);
    } else {
        win.eprint("unknown command: {s}\n", .{cmd});
        hub.printUsage();
        code = 2;
    }
    if (code != 0) std.process.exit(code);
}
