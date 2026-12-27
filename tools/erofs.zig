//! Packs files into an uncompressed EROFS image: superblock, inode table, directories, contents.
//!
//! Specs: `/guest=host` (mode 0755) or `mode:/guest=host` for a file, `/guest->target` for a
//! symlink, `dir:/guest` for an empty directory and `tree:/guest=host` for a whole directory.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;

const block_size = 4096;
const inode_size = 32;
const dirent_size = 12;
const super_offset = 1024;
const inode_table = block_size;
const root_nid = inode_table / inode_size;
const magic = 0xe0f5e1e2;
const build_date = 1797724800; // 2026-12-20

const Kind = enum(u8) {
    file = 1,
    directory = 2,
    symlink = 7,

    fn mode(kind: Kind) u16 {
        return switch (kind) {
            .file => 0o100000,
            .directory => 0o040000,
            .symlink => 0o120000,
        };
    }
};

const Node = struct {
    name: []const u8,
    kind: Kind,
    parent: usize,
    mode: u16,
    links: u16 = 1,
    size: u64 = 0,
    block: u32 = 0,
    children: std.ArrayList(usize) = .empty,
    /// The host file for files, otherwise the contents.
    source: []const u8 = "",
};

const Dirent = struct { name: []const u8, node: usize };

var io: Io = undefined;
var arena: mem.Allocator = undefined;
var nodes: std.ArrayList(Node) = .empty;

pub fn main(init: std.process.Init) !void {
    io = init.io;
    arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) fatal("usage: erofs out spec...", .{});

    try nodes.append(arena, .{ .name = "", .kind = .directory, .parent = 0, .mode = 0o755, .links = 2 });
    for (args[2..]) |spec| try addSpec(spec);

    var next: u32 = @intCast(blocks(inode_table + nodes.items.len * inode_size));
    for (nodes.items, 0..) |*n, i| {
        if (n.kind == .directory) n.source = try directoryData(i);
        if (n.kind != .file) n.size = n.source.len;
        if (n.size > std.math.maxInt(u32)) fatal("{s} is too large", .{n.name});
        n.block = next;
        next += @intCast(blocks(n.size));
    }

    var out = try Io.Dir.cwd().createFile(io, args[1], .{});
    defer out.close(io);
    var out_buf: [1 << 16]u8 = undefined;
    var writer = out.writerStreaming(io, &out_buf);
    const w = &writer.interface;

    var super: [block_size]u8 = @splat(0);
    const s = super[super_offset..];
    put(u32, s, 0, magic);
    s[12] = std.math.log2_int(u32, block_size);
    put(u16, s, 14, root_nid);
    put(u64, s, 16, nodes.items.len);
    put(u64, s, 24, build_date);
    put(u32, s, 36, next);
    s[64..73].* = "linux-zig".*;
    try w.writeAll(&super);

    for (nodes.items, 1..) |n, number| {
        var inode: [inode_size]u8 = @splat(0);
        put(u16, &inode, 4, n.kind.mode() | n.mode);
        put(u16, &inode, 6, n.links);
        put(u32, &inode, 8, @intCast(n.size));
        put(u32, &inode, 16, n.block);
        put(u32, &inode, 20, @intCast(number));
        try w.writeAll(&inode);
    }
    try pad(w, nodes.items.len * inode_size);

    const gpa = std.heap.smp_allocator;
    for (nodes.items) |n| {
        if (n.kind == .file) {
            const data = Io.Dir.cwd().readFileAlloc(io, n.source, gpa, .unlimited) catch |err| fatal("{s}: {t}", .{ n.source, err });
            defer gpa.free(data);
            if (data.len != n.size) fatal("{s} changed while it was read", .{n.source});
            try w.writeAll(data);
        } else try w.writeAll(n.source);
        try pad(w, n.size);
    }
    try w.flush();
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("erofs: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

fn put(comptime T: type, out: []u8, at: usize, value: T) void {
    mem.writeInt(T, out[at..][0..@sizeOf(T)], value, .little);
}

fn blocks(size: usize) usize {
    return mem.alignForward(usize, size, block_size) / block_size;
}

fn pad(w: *Io.Writer, size: usize) !void {
    try w.splatByteAll(0, blocks(size) * block_size - size);
}

fn addSpec(spec: []const u8) !void {
    if (mem.cutPrefix(u8, spec, "dir:")) |path| {
        _ = try directory(path);
    } else if (mem.cutPrefix(u8, spec, "tree:")) |rest| {
        const guest, const host = mem.cutScalar(u8, rest, '=') orelse fatal("bad tree {s}", .{spec});
        try addTree(try directory(guest), host);
    } else if (mem.cut(u8, spec, "->")) |link| {
        try addAt(link[0], .{ .name = "", .kind = .symlink, .parent = 0, .mode = 0o777, .source = link[1] });
    } else {
        const left, const host = mem.cutScalar(u8, spec, '=') orelse fatal("bad spec {s}", .{spec});
        const mode, const guest = mem.cutScalar(u8, left, ':') orelse .{ "755", left };
        const st = Io.Dir.cwd().statFile(io, host, .{}) catch |err| fatal("{s}: {t}", .{ host, err });
        try addAt(guest, .{
            .name = "",
            .kind = .file,
            .parent = 0,
            .mode = std.fmt.parseInt(u12, mode, 8) catch fatal("bad mode {s}", .{spec}),
            .size = st.size,
            .source = host,
        });
    }
}

fn addAt(path: []const u8, node: Node) !void {
    var new = node;
    new.name = std.fs.path.basename(path);
    new.parent = try directory(std.fs.path.dirname(path) orelse "/");
    _ = try append(new);
}

fn append(node: Node) !usize {
    const index = nodes.items.len;
    const parent = &nodes.items[node.parent];
    try parent.children.append(arena, index);
    if (node.kind == .directory) parent.links += 1;
    try nodes.append(arena, node);
    return index;
}

/// Finds a directory, creating it and its parents when they are missing.
fn directory(path: []const u8) !usize {
    var at: usize = 0;
    var it = mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |name| {
        at = for (nodes.items[at].children.items) |child| {
            if (mem.eql(u8, nodes.items[child].name, name)) break child;
        } else try append(.{ .name = name, .kind = .directory, .parent = at, .mode = 0o755, .links = 2 });
        if (nodes.items[at].kind != .directory) fatal("{s}: {s} is not a directory", .{ path, name });
    }
    return at;
}

fn addTree(parent: usize, path: []const u8) !void {
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| fatal("{s}: {t}", .{ path, err });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        const name = try arena.dupe(u8, e.name);
        const host = try std.fs.path.join(arena, &.{ path, name });
        switch (e.kind) {
            .directory => try addTree(try append(.{ .name = name, .kind = .directory, .parent = parent, .mode = 0o755, .links = 2 }), host),
            .file => {
                const st = try dir.statFile(io, name, .{});
                const executable = st.permissions.toMode() & 0o100 != 0;
                _ = try append(.{
                    .name = name,
                    .kind = .file,
                    .parent = parent,
                    .mode = if (executable) 0o755 else 0o644,
                    .size = st.size,
                    .source = host,
                });
            },
            .sym_link => {
                var buf: [4096]u8 = undefined;
                const n = try dir.readLink(io, name, &buf);
                _ = try append(.{ .name = name, .kind = .symlink, .parent = parent, .mode = 0o777, .source = try arena.dupe(u8, buf[0..n]) });
            },
            else => fatal("{s}: unsupported file type {t}", .{ host, e.kind }),
        }
    }
}

/// Every block holds its own entries followed by their names; entries are sorted for binary search.
fn directoryData(index: usize) ![]const u8 {
    const dir = nodes.items[index];
    const entries = try arena.alloc(Dirent, dir.children.items.len + 2);
    entries[0] = .{ .name = ".", .node = index };
    entries[1] = .{ .name = "..", .node = dir.parent };
    for (dir.children.items, entries[2..]) |child, *e| e.* = .{ .name = nodes.items[child].name, .node = child };
    mem.sort(Dirent, entries, {}, struct {
        fn lessThan(_: void, a: Dirent, b: Dirent) bool {
            return mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    for (entries[1..], entries[0 .. entries.len - 1]) |a, b|
        if (mem.eql(u8, a.name, b.name)) fatal("{s} appears twice in {s}", .{ a.name, dir.name });

    var out: std.ArrayList(u8) = .empty;
    var rest: []const Dirent = entries;
    while (rest.len > 0) {
        var used: usize = 0;
        const count = for (rest, 0..) |e, i| {
            used += dirent_size + e.name.len;
            if (used > block_size) break i;
        } else rest.len;

        try out.appendNTimes(arena, 0, mem.alignForward(usize, out.items.len, block_size) - out.items.len);
        const start = out.items.len;
        try out.appendNTimes(arena, 0, count * dirent_size);
        for (rest[0..count], 0..) |e, i| {
            const entry = out.items[start + i * dirent_size ..][0..dirent_size];
            put(u64, entry, 0, root_nid + e.node);
            put(u16, entry, 8, @intCast(out.items.len - start));
            entry[10] = @backingInt(nodes.items[e.node].kind);
            try out.appendSlice(arena, e.name);
        }
        rest = rest[count..];
    }
    return out.items;
}
