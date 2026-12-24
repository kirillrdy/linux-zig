//! Reads a `.config` and renders what Kconfig's syncconfig would write.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

pub const Config = struct {
    /// Values as written: `y`, `m`, `42`, `0x10`, `"text"`.
    values: std.array_hash_map.String([]const u8) = .empty,

    pub fn parse(arena: Allocator, text: []const u8) Config {
        var c: Config = .{};
        var it = mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            const line = mem.trim(u8, raw, " \r");
            if (!mem.startsWith(u8, line, "CONFIG_")) continue;
            const eq = mem.indexOfScalar(u8, line, '=') orelse continue;
            c.values.put(arena, line["CONFIG_".len..eq], line[eq + 1 ..]) catch @panic("OOM");
        }
        return c;
    }

    pub fn enabled(c: Config, name: []const u8) bool {
        const v = c.values.get(name) orelse return false;
        return mem.eql(u8, v, "y");
    }

    /// A value without quotes, or empty.
    pub fn string(c: Config, arena: Allocator, name: []const u8) []const u8 {
        return unquote(arena, c.values.get(name) orelse return "");
    }

    /// include/config/auto.conf
    pub fn autoConf(c: Config, arena: Allocator) []const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (c.values.keys(), c.values.values()) |k, v|
            out.print(arena, "CONFIG_{s}={s}\n", .{ k, unquote(arena, v) }) catch @panic("OOM");
        return out.items;
    }

    /// include/generated/autoconf.h
    pub fn autoconfHeader(c: Config, arena: Allocator) []const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (c.values.keys(), c.values.values()) |k, v| {
            if (mem.eql(u8, v, "n")) continue;
            if (mem.eql(u8, v, "m")) {
                out.print(arena, "#define CONFIG_{s}_MODULE 1\n", .{k}) catch @panic("OOM");
            } else out.print(arena, "#define CONFIG_{s} {s}\n", .{ k, if (mem.eql(u8, v, "y")) "1" else v }) catch @panic("OOM");
        }
        return out.items;
    }
};

fn unquote(arena: Allocator, v: []const u8) []const u8 {
    if (v.len < 2 or v[0] != '"') return v;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < v.len - 1) : (i += 1) {
        if (v[i] == '\\' and i + 1 < v.len - 1) i += 1;
        out.append(arena, v[i]) catch @panic("OOM");
    }
    return out.items;
}
