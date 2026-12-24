//! Writes a disk image that UEFI firmware boots from a USB stick:
//! usbimage out path-on-volume=file...
//!
//! It has a GUID partition table with one FAT32 EFI system partition. Names must
//! fit FAT's 8.3 format. All ids and dates are fixed to keep builds reproducible.

const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Crc32 = std.hash.Crc32;

const sector = 512;
const mib = 1024 * 1024 / sector;
/// First sector of the partition, and room for the backup table at the end.
const first = mib;
/// FAT32 needs at least 65525 clusters, which are one sector each here.
const min_volume = 64 * mib;

const reserved = 32;
const root_cluster = 2;
const end_of_chain = 0x0fffffff;
/// 2026-12-20
const date: u16 = (2026 - 1980) << 9 | 12 << 5 | 20;

const Node = struct {
    name: [11]u8,
    data: []const u8 = "",
    /// Null for files.
    children: ?std.ArrayList(*Node) = null,
};

var arena: mem.Allocator = undefined;

pub fn main(init: std.process.Init) !void {
    arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) fatal("usage: usbimage out path-on-volume=file...", .{});

    var root: Node = .{ .name = @splat(' '), .children = .empty };
    var content: usize = 0;
    for (args[2..]) |arg| {
        const eq = mem.indexOfScalar(u8, arg, '=') orelse fatal("no '=' in {s}", .{arg});
        const path = arg[eq + 1 ..];
        const data = Io.Dir.cwd().readFileAlloc(init.io, path, arena, .unlimited) catch |err| fatal("{s}: {t}", .{ path, err });
        try add(&root, arg[0..eq], data);
        content += data.len;
    }

    // Leave space to save logs to the stick.
    const volume_size: u32 = @intCast(mem.alignForward(usize, @max(min_volume, content / sector * 5 / 4 + 32 * mib), mib));
    const image = try arena.alloc(u8, (first + volume_size + mib) * sector);
    @memset(image, 0);
    writePartitionTable(image, first + volume_size - 1);
    var volume: Volume = .init(image[first * sector ..][0 .. volume_size * sector]);
    _ = try volume.addDirectory(&root, null);
    volume.finish();
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = image });
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("usbimage: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

fn add(root: *Node, path: []const u8, data: []const u8) !void {
    var dir = root;
    var it = mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        const name = shortName(part) orelse fatal("{s} is not an 8.3 name", .{part});
        const node = for (dir.children.?.items) |c| {
            if (mem.eql(u8, &c.name, &name)) break c;
        } else blk: {
            const new = try arena.create(Node);
            new.* = .{ .name = name };
            try dir.children.?.append(arena, new);
            break :blk new;
        };
        if (it.peek() == null) {
            node.data = data;
        } else {
            if (node.children == null) node.children = .empty;
            dir = node;
        }
    }
}

fn shortName(text: []const u8) ?[11]u8 {
    var name: [11]u8 = @splat(' ');
    const dot = mem.indexOfScalar(u8, text, '.') orelse text.len;
    const extension = if (dot < text.len) text[dot + 1 ..] else "";
    if (dot == 0 or dot > 8 or extension.len > 3) return null;
    for (text) |c| if (c != '.' and !std.ascii.isUpper(c) and !std.ascii.isDigit(c)) return null;
    @memcpy(name[0..dot], text[0..dot]);
    @memcpy(name[8..][0..extension.len], extension);
    return name;
}

fn put(comptime T: type, out: []u8, at: usize, value: T) void {
    mem.writeInt(T, out[at..][0..@sizeOf(T)], value, .little);
}

// ------------------------------------------------------------------------ GPT

fn writePartitionTable(image: []u8, last: u64) void {
    const total: u64 = image.len / sector;
    const entries_size = 128 * 128;
    const entries_sectors = entries_size / sector;

    // Protective MBR
    const partition = image[446..][0..16];
    partition[2] = 2;
    partition[4] = 0xee;
    @memset(partition[5..8], 0xff);
    put(u32, partition, 8, 1);
    put(u32, partition, 12, @intCast(total - 1));
    put(u16, image, 510, 0xaa55);

    const entries = image[2 * sector ..][0..entries_size];
    // EFI system partition, C12A7328-F81F-11D2-BA4B-00A0C93EC93B
    entries[0..16].* = .{ 0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11, 0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b };
    entries[16..32].* = "linux-zig\x00\x00\x40\x80\x00\x00\x01".*;
    put(u64, entries, 32, first);
    put(u64, entries, 40, last);
    for ("linux-zig", 0..) |c, i| entries[56 + 2 * i] = c;
    @memcpy(image[@intCast((total - 1 - entries_sectors) * sector)..][0..entries_size], entries);

    for ([_][3]u64{
        // this header, the other one, entries
        .{ 1, total - 1, 2 },
        .{ total - 1, 1, total - 1 - entries_sectors },
    }) |at| {
        const header = image[@intCast(at[0] * sector)..][0..92];
        header[0..8].* = "EFI PART".*;
        put(u32, header, 8, 0x00010000);
        put(u32, header, 12, header.len);
        put(u64, header, 24, at[0]);
        put(u64, header, 32, at[1]);
        put(u64, header, 40, 2 + entries_sectors);
        put(u64, header, 48, total - 2 - entries_sectors);
        header[56..72].* = "linux-zig\x00\x00\x40\x80\x00\x00\x00".*;
        put(u64, header, 72, at[2]);
        put(u32, header, 80, 128);
        put(u32, header, 84, 128);
        put(u32, header, 88, Crc32.hash(entries));
        put(u32, header, 16, Crc32.hash(header));
    }
}

// ---------------------------------------------------------------------- FAT32

const Volume = struct {
    bytes: []u8,
    fat_sectors: u32,
    clusters: u32,
    next: u32 = root_cluster,

    fn init(bytes: []u8) Volume {
        const total: u32 = @intCast(bytes.len / sector);
        // Each FAT sector describes 128 clusters and takes up space in both FATs.
        // The first two entries are not clusters.
        const fat_sectors = std.math.divCeil(u32, total - reserved + 2, 128 + 2) catch unreachable;
        var v: Volume = .{
            .bytes = bytes,
            .fat_sectors = fat_sectors,
            .clusters = total - reserved - 2 * fat_sectors,
        };
        v.setFat(0, 0x0ffffff8);
        v.setFat(1, end_of_chain);
        return v;
    }

    fn setFat(v: *Volume, cluster: u32, value: u32) void {
        for (0..2) |i| put(u32, v.bytes, (reserved + i * v.fat_sectors) * sector + 4 * cluster, value);
    }

    /// Reserves consecutive clusters.
    fn allocate(v: *Volume, size: usize) struct { u32, []u8 } {
        const start = v.next;
        const count: u32 = @intCast(@max(1, std.math.divCeil(usize, size, sector) catch unreachable));
        v.next += count;
        std.debug.assert(v.next <= v.clusters + 2);
        for (start..v.next) |c| v.setFat(@intCast(c), if (c + 1 == v.next) end_of_chain else @intCast(c + 1));
        const at = (reserved + 2 * v.fat_sectors + start - 2) * sector;
        return .{ start, v.bytes[at..][0 .. count * sector] };
    }

    fn addDirectory(v: *Volume, dir: *Node, parent: ?u32) !u32 {
        const children = dir.children.?.items;
        const start, const out = v.allocate((children.len + 2) * 32);
        if (parent) |p| {
            entry(out[0..32], ".          ".*, 0x10, start, 0);
            // The root directory is written as cluster 0 here.
            entry(out[32..64], "..         ".*, 0x10, if (p == root_cluster) 0 else p, 0);
        } else {
            entry(out[0..32], "LINUX-ZIG  ".*, 0x08, 0, 0);
        }
        const skip: usize = if (parent == null) 1 else 2;
        for (children, skip..) |child, i| {
            const slot = out[i * 32 ..][0..32];
            if (child.children != null) {
                entry(slot, child.name, 0x10, try v.addDirectory(child, start), 0);
            } else if (child.data.len == 0) {
                entry(slot, child.name, 0x20, 0, 0);
            } else {
                const cluster, const space = v.allocate(child.data.len);
                @memcpy(space[0..child.data.len], child.data);
                entry(slot, child.name, 0x20, cluster, @intCast(child.data.len));
            }
        }
        return start;
    }

    fn entry(out: *[32]u8, name: [11]u8, attributes: u8, cluster: u32, size: u32) void {
        out[0..11].* = name;
        out[11] = attributes;
        for ([_]usize{ 16, 18, 24 }) |at| put(u16, out, at, date);
        put(u16, out, 20, @intCast(cluster >> 16));
        put(u16, out, 26, @truncate(cluster));
        put(u32, out, 28, size);
    }

    /// Writes the boot sector and the free space information, twice each.
    fn finish(v: *Volume) void {
        for ([_]usize{ 0, 6 }) |at| {
            const boot = v.bytes[at * sector ..][0..sector];
            boot[0..11].* = "\xeb\x58\x90linuxzig".*;
            put(u16, boot, 11, sector);
            boot[13] = 1; // sectors per cluster
            put(u16, boot, 14, reserved);
            boot[16] = 2; // FATs
            boot[21] = 0xf8; // hard disk
            put(u16, boot, 24, 63); // sectors per track
            put(u16, boot, 26, 255); // heads
            put(u32, boot, 28, first);
            put(u32, boot, 32, @intCast(v.bytes.len / sector));
            put(u32, boot, 36, v.fat_sectors);
            put(u32, boot, 44, root_cluster);
            put(u16, boot, 48, 1); // free space information
            put(u16, boot, 50, 6); // copy of this sector
            boot[64] = 0x80;
            boot[66] = 0x29;
            put(u32, boot, 67, 0x20261220); // serial number
            boot[71..90].* = "LINUX-ZIG  FAT32   ".*;
            put(u16, boot, 510, 0xaa55);

            const info = v.bytes[(at + 1) * sector ..][0..sector];
            put(u32, info, 0, 0x41615252);
            put(u32, info, 484, 0x61417272);
            put(u32, info, 488, v.clusters + 2 - v.next);
            put(u32, info, 492, v.next);
            put(u32, info, 508, 0xaa550000);
        }
    }
};
