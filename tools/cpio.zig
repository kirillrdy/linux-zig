//! Packs a directory tree into a deterministic gzip-compressed newc cpio
//! initramfs archive, and concatenates initramfs archives.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const flate = std.compress.flate;

var io: Io = undefined;
var arena: mem.Allocator = undefined;

pub fn main(init: std.process.Init) !void {
    io = init.io;
    arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4) fatal("usage: cpio <zig|adwaita|concat> out args...", .{});

    if (mem.eql(u8, args[1], "zig")) {
        try packZig(args[2], args[3]);
    } else if (mem.eql(u8, args[1], "adwaita")) {
        try packAdwaita(args[2], args[3]);
    } else if (mem.eql(u8, args[1], "concat")) {
        try concat(args[2], args[3..]);
    } else {
        fatal("unknown command {s}", .{args[1]});
    }
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("cpio: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

const CpioWriter = struct {
    w: *Io.Writer,
    ino: u32 = 1,
    written: usize = 0,

    fn writeBytes(self: *CpioWriter, data: []const u8) !void {
        try self.w.writeAll(data);
        self.written += data.len;
    }

    fn pad4(self: *CpioWriter) !void {
        const rem = self.written & 3;
        if (rem != 0) try self.writeBytes("\x00\x00\x00"[0 .. 4 - rem]);
    }

    fn writeHeader(self: *CpioWriter, name: []const u8, mode: u32, nlink: u32, filesize: usize) !void {
        var hdr: [110]u8 = undefined;
        _ = std.fmt.bufPrint(
            &hdr,
            "070701{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}",
            .{
                self.ino,
                mode,
                @as(u32, 0), // uid
                @as(u32, 0), // gid
                nlink,
                @as(u32, 0), // mtime
                @as(u32, @intCast(filesize)),
                @as(u32, 0), // devmajor
                @as(u32, 0), // devminor
                @as(u32, 0), // rdevmajor
                @as(u32, 0), // rdevminor
                @as(u32, @intCast(name.len + 1)),
                @as(u32, 0), // check
            },
        ) catch unreachable;
        self.ino += 1;
        try self.writeBytes(&hdr);
        try self.writeBytes(name);
        try self.writeBytes("\x00");
        try self.pad4();
    }

    fn writeDir(self: *CpioWriter, path: []const u8, mode: u32) !void {
        try self.writeHeader(path, 0o040000 | mode, 2, 0);
    }

    fn writeSymlink(self: *CpioWriter, path: []const u8, target: []const u8) !void {
        try self.writeHeader(path, 0o120777, 1, target.len);
        try self.writeBytes(target);
        try self.pad4();
    }

    fn writeFileFromPath(self: *CpioWriter, guest_path: []const u8, host_path: []const u8, mode: u32) !void {
        var f = Io.Dir.cwd().openFile(io, host_path, .{}) catch |err| fatal("{s}: {t}", .{ host_path, err });
        defer f.close(io);
        const st = try f.stat(io);
        const size: usize = @intCast(st.size);
        try self.writeHeader(guest_path, 0o100000 | mode, 1, size);

        var buf: [1 << 16]u8 = undefined;
        var r = f.reader(io, &buf);
        var remaining = size;
        while (remaining > 0) {
            const chunk = try r.interface.take(@min(remaining, 1 << 15));
            try self.writeBytes(chunk);
            remaining -= chunk.len;
        }
        try self.pad4();
    }

    fn finish(self: *CpioWriter) !void {
        try self.writeHeader("TRAILER!!!", 0, 1, 0);
        // Pad archive to 512 bytes like gen_init_cpio.
        const rem = self.written & 511;
        if (rem != 0) {
            const zeros: [512]u8 = @splat(0);
            try self.writeBytes(zeros[0 .. 512 - rem]);
        }
    }
};

fn packZig(out_path: []const u8, marker_path: []const u8) !void {
    const src_root = std.fs.path.dirname(marker_path) orelse fatal("invalid path {s}", .{marker_path});
    const zig_bin = try std.fmt.allocPrint(arena, "{s}/zig", .{src_root});
    const zig_lib = try std.fmt.allocPrint(arena, "{s}/lib", .{src_root});

    var out_file = try Io.Dir.cwd().createFile(io, out_path, .{});
    defer out_file.close(io);
    var out_buf: [1 << 16]u8 = undefined;
    var out_writer = out_file.writerStreaming(io, &out_buf);
    const window = try arena.alloc(u8, flate.max_window_len);
    var comp: flate.Compress = try .init(&out_writer.interface, window, .gzip, .level_4);

    var cpio: CpioWriter = .{ .w = &comp.writer };
    try cpio.writeDir("bin", 0o755);
    try cpio.writeDir("usr", 0o755);
    try cpio.writeDir("usr/bin", 0o755);
    try cpio.writeDir("usr/lib", 0o755);
    try cpio.writeDir("usr/lib/zig", 0o755);
    try cpio.writeFileFromPath("usr/bin/zig", zig_bin, 0o755);
    try cpio.writeSymlink("bin/zig", "/usr/bin/zig");
    try walkDir(&cpio, zig_lib, "usr/lib/zig");
    try cpio.finish();

    try comp.finish();
    try out_writer.interface.flush();
}

fn packAdwaita(out_path: []const u8, index_path: []const u8) !void {
    const src_root = std.fs.path.dirname(index_path) orelse fatal("invalid path {s}", .{index_path});
    const theme_dir = try std.fmt.allocPrint(arena, "{s}/Adwaita", .{src_root});

    var out_file = try Io.Dir.cwd().createFile(io, out_path, .{});
    defer out_file.close(io);
    var out_buf: [1 << 16]u8 = undefined;
    var out_writer = out_file.writerStreaming(io, &out_buf);
    const window = try arena.alloc(u8, flate.max_window_len);
    var comp: flate.Compress = try .init(&out_writer.interface, window, .gzip, .level_4);

    var cpio: CpioWriter = .{ .w = &comp.writer };
    try cpio.writeDir("usr", 0o755);
    try cpio.writeDir("usr/share", 0o755);
    try cpio.writeDir("usr/share/icons", 0o755);
    try cpio.writeDir("usr/share/icons/Adwaita", 0o755);
    try cpio.writeFileFromPath("usr/share/icons/Adwaita/index.theme", index_path, 0o644);
    try walkDir(&cpio, theme_dir, "usr/share/icons/Adwaita");
    try cpio.finish();

    try comp.finish();
    try out_writer.interface.flush();
}

const Entry = struct {
    name: []u8,
    kind: Io.File.Kind,
};

fn walkDir(cpio: *CpioWriter, host_dir: []const u8, guest_dir: []const u8) !void {
    var dir = Io.Dir.cwd().openDir(io, host_dir, .{ .iterate = true }) catch |err| fatal("{s}: {t}", .{ host_dir, err });
    defer dir.close(io);

    var entries: std.ArrayList(Entry) = .empty;
    defer {
        for (entries.items) |e| arena.free(e.name);
        entries.deinit(arena);
    }

    var it = dir.iterate();
    while (try it.next(io)) |e| {
        try entries.append(arena, .{
            .name = try arena.dupe(u8, e.name),
            .kind = e.kind,
        });
    }
    mem.sort(Entry, entries.items, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return mem.lessThan(u8, a.name, b.name);
        }
    }.lt);

    for (entries.items) |e| {
        const sub_host = try std.fmt.allocPrint(arena, "{s}/{s}", .{ host_dir, e.name });
        const sub_guest = try std.fmt.allocPrint(arena, "{s}/{s}", .{ guest_dir, e.name });
        defer {
            arena.free(sub_host);
            arena.free(sub_guest);
        }
        switch (e.kind) {
            .directory => {
                try cpio.writeDir(sub_guest, 0o755);
                try walkDir(cpio, sub_host, sub_guest);
            },
            .file => try cpio.writeFileFromPath(sub_guest, sub_host, 0o644),
            .sym_link => {
                var link_buf: [4096]u8 = undefined;
                const n = Io.Dir.cwd().readLink(io, sub_host, &link_buf) catch |err|
                    fatal("{s}: {t}", .{ sub_host, err });
                try cpio.writeSymlink(sub_guest, link_buf[0..n]);
            },
            else => {},
        }
    }
}

/// Concatenates initramfs parts, gzip-compressing uncompressed cpio parts and
/// padding each part to a 4-byte boundary so Linux unpacks all of them.
fn concat(out_path: []const u8, inputs: []const []const u8) !void {
    var out_file = try Io.Dir.cwd().createFile(io, out_path, .{});
    defer out_file.close(io);
    var out_buf: [1 << 16]u8 = undefined;
    var out_writer = out_file.writerStreaming(io, &out_buf);
    const window = try arena.alloc(u8, flate.max_window_len);

    var total: usize = 0;
    for (inputs) |in_path| {
        const data = Io.Dir.cwd().readFileAlloc(io, in_path, arena, .unlimited) catch |err|
            fatal("{s}: {t}", .{ in_path, err });
        const is_gzip = data.len >= 2 and data[0] == 0x1f and data[1] == 0x8b;
        if (is_gzip) {
            try out_writer.interface.writeAll(data);
            total += data.len;
        } else {
            var gz_buf: Io.Writer.Allocating = .init(arena);
            var comp: flate.Compress = try .init(&gz_buf.writer, window, .gzip, .level_4);
            try comp.writer.writeAll(data);
            try comp.finish();
            const compressed = gz_buf.written();
            try out_writer.interface.writeAll(compressed);
            total += compressed.len;
        }
        const rem = total & 3;
        if (rem != 0) {
            const pad = 4 - rem;
            try out_writer.interface.writeAll("\x00\x00\x00"[0..pad]);
            total += pad;
        }
    }
    try out_writer.interface.flush();
}
