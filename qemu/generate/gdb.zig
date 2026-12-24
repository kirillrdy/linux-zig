//! QEMU's scripts/feature_to_c.py: the register descriptions for gdb, in XML, as
//! C strings with a table of the registers.

const std = @import("std");
const mem = std.mem;
const common = @import("common.zig");
const Text = common.Text;
const fatal = common.fatal;

/// The ones of configs/targets/x86_64-softmmu.mak.
const files = [_][]const u8{ "i386-64bit.xml", "i386-64bit-apx.xml" };

pub fn generate(source: []const u8, out: []const u8) void {
    var text: Text = .{};
    text.add(
        \\#include "qemu/osdep.h"
        \\#include "exec/gdbstub.h"
        \\
        \\const GDBFeature gdb_static_features[] = {
        \\
    );
    for (files) |file| writeFeature(&text, file, common.read(&.{ source, "gdbstub/gdb-xml", file }));
    text.add(
        \\    { NULL }
        \\};
        \\
    );
    common.write(common.concat(&.{ out, "/gdbstub-xml.c" }), text.list.items);
}

fn writeFeature(text: *Text, file: []const u8, xml: []const u8) void {
    var feature: ?[]const u8 = null;
    var registers: std.ArrayList(struct { name: []const u8, number: usize }) = .empty;
    var next: usize = 0;
    var pos: usize = 0;
    while (mem.indexOfScalarPos(u8, xml, pos, '<')) |start| {
        const is_comment = mem.startsWith(u8, xml[start..], "<!--");
        pos = mem.indexOfPos(u8, xml, start, if (is_comment) "-->" else ">") orelse fatal("{s}: unfinished tag", .{file});
        if (is_comment) continue;
        const tag = xml[start + 1 .. pos];
        if (mem.startsWith(u8, tag, "feature ")) feature = attribute(tag, "name");
        if (!mem.startsWith(u8, tag, "reg ")) continue;
        if (attribute(tag, "regnum")) |n| next = std.fmt.parseInt(usize, n, 10) catch fatal("{s}: bad register number {s}", .{ file, n });
        const name = attribute(tag, "name") orelse fatal("{s}: register without a name", .{file});
        registers.append(common.arena, .{ .name = name, .number = next }) catch @panic("OOM");
        next += 1;
    }
    if (registers.items.len == 0) fatal("{s}: no registers", .{file});
    var first: usize = std.math.maxInt(usize);
    var last: usize = 0;
    for (registers.items) |r| {
        first = @min(first, r.number);
        last = @max(last, r.number);
    }

    text.add("    {\n        .xmlname = ");
    writeLiteral(text, 0, file);
    text.add(",\n        .xml = \n");
    writeLiteral(text, 12, xml);
    text.add(",\n        .name = ");
    writeLiteral(text, 0, feature orelse fatal("{s}: no name", .{file}));
    text.print(",\n        .regs = (const char * const [{d}]) {{\n", .{last - first + 1});
    for (registers.items) |r| {
        text.print("            [{d}] =\n", .{r.number - first});
        writeLiteral(text, 16, r.name);
        text.add(",\n");
    }
    text.print("        }},\n        .base_reg = {d},\n        .num_regs = {d},\n    }},\n", .{ first, last - first + 1 });
}

fn attribute(tag: []const u8, name: []const u8) ?[]const u8 {
    const key = common.format(" {s}=\"", .{name});
    const start = (mem.indexOf(u8, tag, key) orelse return null) + key.len;
    return tag[start .. mem.indexOfScalarPos(u8, tag, start, '"') orelse return null];
}

/// A C string with each line on a line of its own.
fn writeLiteral(text: *Text, indent: usize, bytes: []const u8) void {
    var rest = bytes;
    while (true) {
        const end = if (mem.indexOfScalar(u8, rest, '\n')) |i| i + 1 else rest.len;
        text.list.appendNTimes(common.arena, ' ', indent) catch @panic("OOM");
        text.add("\"");
        for (rest[0..end]) |c| switch (c) {
            '"' => text.add("\\\""),
            '\\' => text.add("\\\\"),
            '\n' => text.add("\\n"),
            ' '...'!', '#'...'[', ']'...'~' => text.add(&.{c}),
            else => text.print("\\{o:0>3}", .{c}),
        };
        text.add("\"");
        rest = rest[end..];
        if (rest.len == 0) return;
        text.add("\n");
    }
}
