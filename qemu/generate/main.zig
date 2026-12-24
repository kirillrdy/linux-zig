//! Generates the files that QEMU and glib make while they are built, for which
//! they use Python and Meson:
//! generate out qemu qemu-source keymaps.csv
//! generate out glib glib-source

const std = @import("std");
const mem = std.mem;
const common = @import("common.zig");
const Text = common.Text;
const fatal = common.fatal;

pub fn main(init: std.process.Init) !void {
    common.io = init.io;
    common.arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(common.arena);
    if (args.len < 4) fatal("usage: generate out (qemu source keymaps.csv | glib source)", .{});
    common.out_dir = try std.Io.Dir.cwd().createDirPathOpen(init.io, args[1], .{});
    if (mem.eql(u8, args[2], "glib")) return @import("glib.zig").generate(args[3]);
    if (!mem.eql(u8, args[2], "qemu") or args.len != 5) fatal("unknown arguments", .{});

    const source = args[3];
    const trace = @import("trace.zig");
    @import("config.zig").generate(source);
    @import("keymap.zig").generate(args[4], "ui");
    @import("block.zig").generate(source, "block");
    @import("gdb.zig").generate(source, "gdbstub");
    trace.generate(source, "trace");
    for (@import("qapi.zig").generate(common.concat(&.{ source, "/qapi" }), "qapi")) |events| {
        trace.write("trace", common.identifier(events.name), events.name, events.text);
    }
    for ([_][2][]const u8{
        .{ "qemu-options.hx", "qemu-options.def" },
        .{ "hmp-commands.hx", "hmp-commands.h" },
        .{ "hmp-commands-info.hx", "hmp-commands-info.h" },
    }) |names| extractCode(source, names[0], names[1]);
    // Lists the block drivers that are modules: none in a static build.
    common.write("block/module_block.h",
        \\/* AUTOMATICALLY GENERATED, DO NOT MODIFY */
        \\/*
        \\ * QEMU Block Module Infrastructure
        \\ *
        \\ * Authors:
        \\ *  Marc Mari       <markmb@redhat.com>
        \\ */
        \\
        \\#ifndef QEMU_MODULE_BLOCK_H
        \\#define QEMU_MODULE_BLOCK_H
        \\
        \\static const struct {
        \\    const char *format_name;
        \\    const char *protocol_name;
        \\    const char *library_name;
        \\} block_driver_modules[] = {
        \\};
        \\
        \\#endif
        \\
    );
}

/// QEMU's scripts/hxtool: .hx files have documentation between SRST and ERST.
fn extractCode(source: []const u8, in: []const u8, out: []const u8) void {
    var text: Text = .{};
    var lines = mem.splitScalar(u8, common.read(&.{ source, in }), '\n');
    var is_documentation = false;
    while (lines.next()) |untrimmed| {
        const line = mem.trim(u8, untrimmed, " \t");
        if (lines.peek() == null and line.len == 0) break;
        if (mem.startsWith(u8, line, "HXCOMM")) continue;
        if (mem.startsWith(u8, line, "SRST")) {
            is_documentation = true;
        } else if (mem.startsWith(u8, line, "ERST")) {
            is_documentation = false;
        } else if (!is_documentation) text.print("{s}\n", .{line});
    }
    common.write(out, text.list.items);
}
