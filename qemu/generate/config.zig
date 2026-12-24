//! Headers with the configuration in config.zon.

const std = @import("std");
const mem = std.mem;
const common = @import("common.zig");
const Text = common.Text;

const List = []const []const u8;

/// What to define, as "NAME" or "NAME VALUE".
pub const data: struct {
    /// Of the system that QEMU runs on, and its optional parts.
    host: List,
    /// Of the emulated machine.
    target: List,
    /// Emulated devices, without "CONFIG_".
    devices: List,
    glib: List,
} = @import("config.zon");

pub fn generate(source: []const u8) void {
    const version = mem.trim(u8, common.read(&.{ source, "VERSION" }), "\n");
    var parts = mem.splitScalar(u8, version, '.');
    const host = data.host ++ .{
        common.format("QEMU_VERSION \"{s}\"", .{version}),
        common.format("QEMU_VERSION_MAJOR {s}", .{parts.next().?}),
        common.format("QEMU_VERSION_MINOR {s}", .{parts.next().?}),
        common.format("QEMU_VERSION_MICRO {s}", .{parts.next().?}),
    };
    write("config-host.h", host, "");
    write("x86_64-softmmu-config-target.h", data.target, "");
    const devices = common.arena.alloc([]const u8, data.devices.len) catch @panic("OOM");
    for (devices, data.devices) |*d, name| d.* = common.concat(&.{ "CONFIG_", name });
    write("x86_64-softmmu-config-devices.h", devices, " 1");
    common.write("qemu-version.h", common.format("#define QEMU_PKGVERSION \"\"\n#define QEMU_FULL_VERSION \"{s}\"\n", .{version}));

    // Code that is not only for this machine must not depend on these.
    var poison: Text = .{};
    for ([_]List{ data.target, devices }) |list| for (list) |line| {
        const name = line[0 .. mem.indexOfScalar(u8, line, ' ') orelse line.len];
        for ([_][]const u8{ "CONFIG_TCG", "CONFIG_USER_ONLY", "CONFIG_SOFTMMU", "TARGET_NOT_USING_LEGACY" }) |exception| {
            if (mem.startsWith(u8, name, exception)) break;
        } else poison.print("#pragma GCC poison {s}\n", .{name});
    };
    common.write("config-poison.h", poison.list.items);
}

pub fn write(path: []const u8, defines: List, suffix: []const u8) void {
    var text: Text = .{};
    text.add("#pragma once\n\n");
    for (defines) |d| text.print("#define {s}{s}\n", .{ d, suffix });
    common.write(path, text.list.items);
}
