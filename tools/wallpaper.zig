//! Generates a minimal PNG wallpaper (deep slate-blue vertical gradient).

const std = @import("std");
const flate = std.compress.flate;
const Crc32 = std.hash.Crc32;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) std.process.exit(1);

    const width: u32 = 640;
    const height: u32 = 400;

    var raw: std.ArrayList(u8) = .empty;
    try raw.ensureTotalCapacity(arena, @as(usize, height) * (1 + @as(usize, width) * 3));
    for (0..height) |y| {
        const fy = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(height - 1));
        try raw.append(arena, 0); // PNG filter: None
        for (0..width) |x| {
            const fx = @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(width - 1));
            const dx = fx - 0.5;
            const dy = fy - 0.42;
            const glow = @max(0.0, 1.0 - @sqrt(dx * dx + dy * dy) * 1.35);
            const r: u8 = @intFromFloat(std.math.clamp(18.0 + 18.0 * (1.0 - fy) + 22.0 * glow, 0.0, 255.0));
            const g: u8 = @intFromFloat(std.math.clamp(34.0 + 36.0 * (1.0 - fy) + 46.0 * glow, 0.0, 255.0));
            const b: u8 = @intFromFloat(std.math.clamp(62.0 + 52.0 * (1.0 - fy) + 68.0 * glow, 0.0, 255.0));
            try raw.appendSlice(arena, &.{ r, g, b });
        }
    }

    const idat_buf = try arena.alloc(u8, 1 << 20);
    var idat: std.Io.Writer = .fixed(idat_buf);
    const window = try arena.alloc(u8, flate.max_window_len);
    var comp: flate.Compress = try .init(&idat, window, .zlib, .level_6);
    try comp.writer.writeAll(raw.items);
    try comp.finish();

    var png: std.ArrayList(u8) = .empty;
    try png.appendSlice(arena, "\x89PNG\r\n\x1a\n");

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 2; // RGB
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try appendChunk(arena, &png, "IHDR", &ihdr);
    try appendChunk(arena, &png, "IDAT", idat.buffered());
    try appendChunk(arena, &png, "IEND", &.{});

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = png.items });
}

fn appendChunk(gpa: std.mem.Allocator, out: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len_buf);
    try out.appendSlice(gpa, kind);
    try out.appendSlice(gpa, data);
    var crc = Crc32.init();
    crc.update(kind);
    crc.update(data);
    var crc_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_buf, crc.final(), .big);
    try out.appendSlice(gpa, &crc_buf);
}
