//! What the generators share.

const std = @import("std");
const mem = std.mem;
const Io = std.Io;

pub var io: Io = undefined;
/// Never freed: this is a short-lived program.
pub var arena: mem.Allocator = undefined;
pub var out_dir: Io.Dir = undefined;

pub fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("generate: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

pub fn format(comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(arena, fmt, args) catch @panic("OOM");
}

pub fn concat(parts: []const []const u8) []const u8 {
    return mem.concat(arena, u8, parts) catch @panic("OOM");
}

pub fn read(parts: []const []const u8) []const u8 {
    const path = std.fs.path.join(arena, parts) catch @panic("OOM");
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err| fatal("{s}: {t}", .{ path, err });
}

pub fn write(path: []const u8, data: []const u8) void {
    if (std.fs.path.dirname(path)) |dir| out_dir.createDirPath(io, dir) catch |err| fatal("{s}: {t}", .{ dir, err });
    out_dir.writeFile(io, .{ .sub_path = path, .data = data }) catch |err| fatal("{s}: {t}", .{ path, err });
}

pub fn upper(s: []const u8) []const u8 {
    return std.ascii.allocUpperString(arena, s) catch @panic("OOM");
}

/// Replaces everything that cannot be in a C identifier with '_'.
pub fn identifier(s: []const u8) []const u8 {
    const result = arena.dupe(u8, s) catch @panic("OOM");
    for (result) |*c| if (!std.ascii.isAlphanumeric(c.*)) {
        c.* = '_';
    };
    return result;
}

pub const Text = struct {
    list: std.ArrayList(u8) = .empty,
    /// Spaces that `emit` puts before lines, except empty and preprocessor ones.
    indent: usize = 0,

    pub fn add(t: *Text, bytes: []const u8) void {
        t.list.appendSlice(arena, bytes) catch @panic("OOM");
    }

    pub fn print(t: *Text, comptime fmt: []const u8, args: anytype) void {
        t.list.print(arena, fmt, args) catch @panic("OOM");
    }

    /// Adds whole lines, with each "$(name)" replaced by that field of `values`.
    /// No space follows a value that ends in " *", so that "$(type) x" also
    /// looks right for pointers.
    pub fn emit(t: *Text, template: []const u8, values: anytype) void {
        var i: usize = 0;
        var line_start = true;
        while (i < template.len) {
            const c = template[i];
            if (line_start and c != '\n' and c != '#') t.list.appendNTimes(arena, ' ', t.indent) catch @panic("OOM");
            line_start = c == '\n';
            if (!mem.startsWith(u8, template[i..], "$(")) {
                t.list.append(arena, c) catch @panic("OOM");
                i += 1;
                continue;
            }
            const end = mem.indexOfScalarPos(u8, template, i, ')').?;
            const name = template[i + 2 .. end];
            i = end + 1;
            const value: []const u8 = inline for (@typeInfo(@TypeOf(values)).@"struct".field_names) |field| {
                if (mem.eql(u8, field, name)) break @field(values, field);
            } else fatal("no value for $({s})", .{name});
            t.add(value);
            if (mem.endsWith(u8, value, " *")) {
                while (i < template.len and template[i] == ' ') i += 1;
            }
        }
    }
};
