//! Packs files, symlinks, device nodes and directory trees into deterministic
//! gzip-compressed newc cpio initramfs archives, and concatenates them.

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
    if (args.len < 4) fatal("usage: cpio <pack|concat> out args...", .{});

    if (mem.eql(u8, args[1], "pack")) {
        try pack(args[2], args[3..]);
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
    dirs: std.array_hash_map.String(void) = .empty,

    fn writeBytes(self: *CpioWriter, data: []const u8) !void {
        try self.w.writeAll(data);
        self.written += data.len;
    }

    fn pad4(self: *CpioWriter) !void {
        const rem = self.written & 3;
        if (rem != 0) try self.writeBytes("\x00\x00\x00"[0 .. 4 - rem]);
    }

    fn writeHeader(self: *CpioWriter, name: []const u8, mode: u32, nlink: u32, filesize: usize, rdevmajor: u32, rdevminor: u32) !void {
        var hdr: [110]u8 = undefined;
        _ = std.fmt.bufPrint(
            &hdr,
            "070701{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}{x:0>8}",
            .{
                self.ino,                 mode,                     @as(u32, 0),
                @as(u32, 0),              nlink,                    @as(u32, 0),
                @as(u32, @intCast(filesize)), @as(u32, 0),          @as(u32, 0),
                rdevmajor,                rdevminor,                @as(u32, @intCast(name.len + 1)),
                @as(u32, 0),
            },
        ) catch unreachable;
        self.ino += 1;
        try self.writeBytes(&hdr);
        try self.writeBytes(name);
        try self.writeBytes("\x00");
        try self.pad4();
    }

    fn ensureDir(self: *CpioWriter, path: []const u8) !void {
        if (path.len == 0) return;
        for (path, 0..) |c, i| {
            if (c == '/') try self.writeDirOnce(path[0..i]);
        }
        try self.writeDirOnce(path);
    }

    fn ensureParentDirs(self: *CpioWriter, path: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent| try self.ensureDir(parent);
    }

    fn writeDirOnce(self: *CpioWriter, path: []const u8) !void {
        if (path.len == 0) return;
        const gop = try self.dirs.getOrPut(arena, path);
        if (gop.found_existing) return;
        gop.key_ptr.* = try arena.dupe(u8, path);
        try self.writeHeader(path, 0o040755, 2, 0, 0, 0);
    }

    fn writeSymlink(self: *CpioWriter, path: []const u8, target: []const u8) !void {
        try self.ensureParentDirs(path);
        try self.writeHeader(path, 0o120777, 1, target.len, 0, 0);
        try self.writeBytes(target);
        try self.pad4();
    }

    fn writeCharDev(self: *CpioWriter, path: []const u8, mode: u32, major: u32, minor: u32) !void {
        try self.ensureParentDirs(path);
        try self.writeHeader(path, 0o020000 | mode, 1, 0, major, minor);
    }

    fn writeFileFromPath(self: *CpioWriter, guest_path: []const u8, host_path: []const u8, mode: u32) !void {
        try self.ensureParentDirs(guest_path);
        var f = Io.Dir.cwd().openFile(io, host_path, .{}) catch |err| fatal("{s}: {t}", .{ host_path, err });
        defer f.close(io);
        const st = try f.stat(io);
        const size: usize = @intCast(st.size);
        try self.writeHeader(guest_path, 0o100000 | mode, 1, size, 0, 0);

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
        try self.writeHeader("TRAILER!!!", 0, 1, 0, 0, 0);
        const rem = self.written & 511;
        if (rem != 0) {
            const zeros: [512]u8 = @splat(0);
            try self.writeBytes(zeros[0 .. 512 - rem]);
        }
    }
};

fn trimSlash(p: []const u8) []const u8 {
    return mem.trim(u8, p, "/");
}

fn pack(out_path: []const u8, specs: []const []const u8) !void {
    var out_file = try Io.Dir.cwd().createFile(io, out_path, .{});
    defer out_file.close(io);
    var out_buf: [1 << 16]u8 = undefined;
    var out_writer = out_file.writerStreaming(io, &out_buf);
    const window = try arena.alloc(u8, flate.max_window_len);
    var comp: flate.Compress = try .init(&out_writer.interface, window, .gzip, .level_4);

    var cpio: CpioWriter = .{ .w = &comp.writer };
    for (specs) |spec| {
        if (mem.startsWith(u8, spec, "nod:")) {
            // nod:<mode_octal>:<major>:<minor>:<guest_path>
            var it = mem.splitScalar(u8, spec["nod:".len..], ':');
            const mode = std.fmt.parseInt(u32, it.next() orelse fatal("bad nod {s}", .{spec}), 8) catch fatal("bad mode {s}", .{spec});
            const major = std.fmt.parseInt(u32, it.next() orelse fatal("bad nod {s}", .{spec}), 10) catch fatal("bad major {s}", .{spec});
            const minor = std.fmt.parseInt(u32, it.next() orelse fatal("bad nod {s}", .{spec}), 10) catch fatal("bad minor {s}", .{spec});
            const guest = trimSlash(it.rest());
            try cpio.writeCharDev(guest, mode, major, minor);
        } else if (mem.startsWith(u8, spec, "tree:")) {
            // tree:<guest_dir>=<host_dir>
            const guest, const host = mem.cutScalar(u8, spec["tree:".len..], '=') orelse fatal("bad tree {s}", .{spec});
            const g = trimSlash(guest);
            try cpio.ensureDir(g);
            try walkDir(&cpio, host, g);
        } else if (isSymlinkSpec(spec)) {
            const idx = mem.indexOf(u8, spec, "->").?;
            try cpio.writeSymlink(trimSlash(spec[0..idx]), spec[idx + 2 ..]);
        } else {
            // [mode_octal:]<guest_path>=<host_file>
            const lhs, const host = mem.cutScalar(u8, spec, '=') orelse fatal("bad spec {s}", .{spec});
            var mode: u32 = 0o755;
            var guest = lhs;
            if (guest.len > 0 and guest[0] != '/') {
                const m, const p = mem.cutScalar(u8, lhs, ':') orelse fatal("bad path {s}", .{lhs});
                mode = std.fmt.parseInt(u32, m, 8) catch fatal("bad mode {s}", .{m});
                guest = p;
            }
            try cpio.writeFileFromPath(trimSlash(guest), host, mode);
        }
    }
    try cpio.finish();
    try comp.finish();
    try out_writer.interface.flush();
}

fn isSymlinkSpec(spec: []const u8) bool {
    const arrow = mem.indexOf(u8, spec, "->") orelse return false;
    const eq = mem.indexOfScalar(u8, spec, '=') orelse return true;
    return arrow < eq;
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
        try entries.append(arena, .{ .name = try arena.dupe(u8, e.name), .kind = e.kind });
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
                try cpio.writeDirOnce(sub_guest);
                try walkDir(cpio, sub_host, sub_guest);
            },
            .file => try cpio.writeFileFromPath(sub_guest, sub_host, 0o644),
            .sym_link => {
                var link_buf: [4096]u8 = undefined;
                const n = Io.Dir.cwd().readLink(io, sub_host, &link_buf) catch |err| fatal("{s}: {t}", .{ sub_host, err });
                try cpio.writeSymlink(sub_guest, link_buf[0..n]);
            },
            else => {},
        }
    }
}

/// Concatenates gzipped initramfs layers, padding each to a 4-byte boundary.
fn concat(out_path: []const u8, inputs: []const []const u8) !void {
    var out_file = try Io.Dir.cwd().createFile(io, out_path, .{});
    defer out_file.close(io);
    var out_buf: [1 << 16]u8 = undefined;
    var out_writer = out_file.writerStreaming(io, &out_buf);

    var total: usize = 0;
    for (inputs) |in_path| {
        const data = Io.Dir.cwd().readFileAlloc(io, in_path, arena, .unlimited) catch |err| fatal("{s}: {t}", .{ in_path, err });
        try out_writer.interface.writeAll(data);
        total += data.len;
        const rem = total & 3;
        if (rem != 0) {
            const pad = 4 - rem;
            try out_writer.interface.writeAll("\x00\x00\x00"[0..pad]);
            total += pad;
        }
    }
    try out_writer.interface.flush();
}
