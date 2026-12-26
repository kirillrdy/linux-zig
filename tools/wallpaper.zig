const std = @import("std");
const flate = std.compress.flate;
const Crc32 = std.hash.Crc32;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) std.process.exit(1);

    const width = 640;
    const height = 400;

    var idat: std.Io.Writer.Allocating = try .initCapacity(arena, 64 << 10);
    var window: [flate.max_window_len]u8 = undefined;
    var comp: flate.Compress = try .init(&idat.writer, &window, .zlib, .level_6);
    var row: [1 + width * 3]u8 = undefined;
    row[0] = 0;
    for (0..height) |y| {
        const fy = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(height - 1));
        for (0..width) |x| {
            const fx = @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(width - 1));
            const dx = fx - 0.5;
            const dy = fy - 0.42;
            const glow = @max(0.0, 1.0 - @sqrt(dx * dx + dy * dy) * 1.35);
            row[1 + x * 3 + 0] = @intFromFloat(std.math.clamp(18.0 + 18.0 * (1.0 - fy) + 22.0 * glow, 0.0, 255.0));
            row[1 + x * 3 + 1] = @intFromFloat(std.math.clamp(34.0 + 36.0 * (1.0 - fy) + 46.0 * glow, 0.0, 255.0));
            row[1 + x * 3 + 2] = @intFromFloat(std.math.clamp(62.0 + 52.0 * (1.0 - fy) + 68.0 * glow, 0.0, 255.0));
        }
        try comp.writer.writeAll(&row);
    }
    try comp.finish();

    var png: std.ArrayList(u8) = .empty;
    try png.appendSlice(arena, "\x89PNG\r\n\x1a\n");

    var ihdr: [13]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 8, 2, 0, 0, 0 };
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    try appendChunk(arena, &png, "IHDR", &ihdr);
    try appendChunk(arena, &png, "IDAT", idat.written());
    try appendChunk(arena, &png, "IEND", &.{});

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = png.items });
}

fn appendChunk(gpa: std.mem.Allocator, out: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, @intCast(data.len), .big);
    try out.appendSlice(gpa, &buf);
    try out.appendSlice(gpa, kind);
    try out.appendSlice(gpa, data);
    var crc = Crc32.init();
    crc.update(kind);
    crc.update(data);
    std.mem.writeInt(u32, &buf, crc.final(), .big);
    try out.appendSlice(gpa, &buf);
}
