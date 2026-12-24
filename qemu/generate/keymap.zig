//! keycodemapdb's tools/keymap-gen: tables from one kind of key code to another.
//! In data/keymaps.csv, each line has all codes of one key.

const std = @import("std");
const mem = std.mem;
const common = @import("common.zig");
const Text = common.Text;
const fatal = common.fatal;

const Map = enum { linux, atset1, atset2, atset3, qcode, qnum, sun, usb, win32, x11, osx, xorgkbd, xorgxquartz, xorgxwin };

/// The ones of QEMU's ui/meson.build.
const pairs = [_][2]Map{
    .{ .atset1, .linux },  .{ .linux, .qcode },       .{ .linux, .atset1 }, .{ .linux, .atset2 },
    .{ .linux, .atset3 },  .{ .qcode, .linux },       .{ .linux, .qnum },   .{ .linux, .sun },
    .{ .qnum, .linux },    .{ .usb, .linux },         .{ .win32, .linux },  .{ .x11, .linux },
    .{ .xorgkbd, .linux }, .{ .xorgxquartz, .linux }, .{ .osx, .linux },    .{ .xorgxwin, .linux },
};

const Codes = std.AutoArrayHashMapUnmanaged(u32, u32);
const Names = std.AutoArrayHashMapUnmanaged(u32, []const u8);

var from_linux: std.EnumArray(Map, Codes) = .initFill(.empty);
var to_linux: std.EnumArray(Map, Codes) = .initFill(.empty);
/// By Linux key code.
var names: std.EnumArray(Map, Names) = .initFill(.empty);
/// qcodes have only names. Several keys can have the same one, and the last wins.
var qcode_to_linux: std.StringArrayHashMapUnmanaged(u32) = .empty;

pub fn generate(csv_path: []const u8, out: []const u8) void {
    const csv = common.read(&.{csv_path});
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(csv, &digest, .{});
    load(csv);
    for (pairs) |pair| write(out, &std.fmt.bytesToHex(digest, .lower), pair[0], pair[1]);
}

fn put(map: anytype, key: anytype, value: anytype) void {
    map.put(common.arena, key, value) catch @panic("OOM");
}

fn addCode(map: Map, linux: u32, code: u32) void {
    put(from_linux.getPtr(map), linux, code);
    put(to_linux.getPtr(map), code, linux);
}

fn load(csv: []const u8) void {
    var lines = mem.tokenizeAny(u8, csv, "\r\n");
    _ = lines.next(); // Column titles
    while (lines.next()) |line| {
        if (mem.indexOfScalar(u8, line, '"') != null) fatal("keymaps.csv: quotes are not supported", .{});
        var fields: [19][]const u8 = undefined;
        var it = mem.splitScalar(u8, line, ',');
        for (&fields) |*f| f.* = it.next() orelse fatal("keymaps.csv: too few columns: {s}", .{line});

        const linux = number(fields[1]).?;
        addCode(.linux, linux, linux);
        for ([_]Map{ .osx, .atset1, .atset2, .atset3, .usb, .win32, .xorgxwin, .xorgkbd, .x11, .sun }, [_]usize{ 3, 4, 5, 6, 7, 9, 10, 11, 13, 17 }) |map, column| {
            const code = number(fields[column]) orelse continue;
            // The columns have the codes without the offset of X11.
            addCode(map, linux, if (map == .xorgxwin or map == .xorgkbd) code + 8 else code);
        }
        for ([_]Map{ .linux, .osx, .win32, .x11, .qcode }, [_]usize{ 0, 2, 8, 12, 16 }) |map, column| {
            if (fields[column].len != 0) put(names.getPtr(map), linux, fields[column]);
        }

        if (from_linux.get(.osx).get(linux)) |code| addCode(.xorgxquartz, linux, code + 8);
        if (from_linux.get(.atset1).get(linux)) |code| {
            // Codes after an 0xe0 byte have the high bit set instead.
            const qnum = if (code > 0x7f) 0x80 | (code & 0x7f) else code;
            addCode(.qnum, linux, qnum);
            // Older versions of QEMU used this for Print too.
            if (qnum == 0x54) put(to_linux.getPtr(.qnum), 0xb7, linux);
        }
        if (names.get(.qcode).get(linux)) |name| put(&qcode_to_linux, constant(name), linux);
    }
}

fn constant(qcode: []const u8) []const u8 {
    return common.concat(&.{ "Q_KEY_CODE_", common.upper(qcode) });
}

fn number(field: []const u8) ?u32 {
    if (field.len == 0) return null;
    return std.fmt.parseInt(u32, field, 0) catch fatal("keymaps.csv: {s} is not a number", .{field});
}

fn write(out: []const u8, checksum: []const u8, from: Map, to: Map) void {
    var text: Text = .{};
    const name = common.format("qemu_input_map_{t}_to_{t}", .{ from, to });
    text.emit(
        \\/*
        \\ * This file is auto-generated from keymaps.csv
        \\ * Database checksum sha256($(checksum))
        \\ * To re-generate, run:
        \\ *   keymap-gen code-map --lang=glib2 --varname=$(name) keymaps.csv $(from) $(to)
        \\*/
        \\
    , .{ .name = name, .checksum = checksum, .from = @tagName(from), .to = @tagName(to) });
    if (from == .qcode) {
        text.print("const guint16 {s}[Q_KEY_CODE__MAX] = {{\n", .{name});
        text.add("  [0 ... Q_KEY_CODE__MAX-1] = 0x0,\n"); // KEY_RESERVED
        const keys = qcode_to_linux.keys();
        const sorted = common.arena.dupe([]const u8, keys) catch @panic("OOM");
        mem.sort([]const u8, sorted, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return mem.lessThan(u8, a, b);
            }
        }.lessThan);
        for (sorted) |key| writeEntry(&text, from, to, key, qcode_to_linux.get(key).?);
    } else {
        const map = to_linux.get(from);
        const end = mem.max(u32, map.keys()) + 1;
        text.print("const guint16 {s}[{d}] = {{\n", .{ name, end });
        for (0..end) |code| {
            const linux = map.get(@intCast(code)) orelse continue;
            writeEntry(&text, from, to, common.format("0x{x}", .{code}), linux);
        }
    }
    text.emit(
        \\};
        \\const guint $(name)_len = sizeof($(name))/sizeof($(name)[0]);
        \\
    , .{ .name = name });
    common.write(common.format("{s}/input-keymap-{t}-to-{t}.c.inc", .{ out, from, to }), text.list.items);
}

fn writeEntry(text: *Text, from: Map, to: Map, index: []const u8, linux: u32) void {
    // Codes that the target does not have become that of KEY_RESERVED, if any.
    const known = if (to == .qcode) names.get(.qcode).contains(linux) else from_linux.get(to).contains(linux);
    const source = if (known) linux else 0;
    const value = if (to == .qcode)
        constant(names.get(.qcode).get(source) orelse return)
    else
        common.format("0x{x}", .{from_linux.get(to).get(source) orelse return});
    text.print("  [{s}] = {s}, /* ", .{ index, value });
    writeLabel(text, from, index, linux);
    text.add(" -> ");
    writeLabel(text, .linux, common.format("{d}", .{linux}), linux);
    text.add(" -> ");
    writeLabel(text, to, value, linux);
    text.add(" */\n");
}

fn writeLabel(text: *Text, map: Map, code: []const u8, linux: u32) void {
    if (std.fmt.parseInt(u32, code, 0)) |n| {
        text.print("{t}:{d}", .{ map, n });
    } else |_| text.print("{t}:{s}", .{ map, code });
    if (names.get(map).count() != 0) text.print(" ({s})", .{names.get(map).get(linux) orelse "unnamed"});
}
