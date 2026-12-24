//! The only process of `zig build run`: reports the kernel it runs on and
//! powers the machine off.

const std = @import("std");
const linux = std.os.linux;

pub fn main() void {
    var uts: linux.utsname = undefined;
    _ = linux.uname(&uts);
    std.debug.print("\n{s} {s} {s} {s}\ninit: hello from user space\n\n", .{
        std.mem.sliceTo(&uts.sysname, 0), std.mem.sliceTo(&uts.release, 0),
        std.mem.sliceTo(&uts.version, 0), std.mem.sliceTo(&uts.machine, 0),
    });
    _ = linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null);
}
