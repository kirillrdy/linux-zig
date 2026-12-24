//! The boot loader on the image of `zig build usb`: \EFI\BOOT\BOOTX64.EFI.
//!
//! The kernel is an EFI program itself, but firmware starts it without a command
//! line, and so without an initrd. This starts it with both.

const std = @import("std");
const uefi = std.os.uefi;
const W = std.unicode.utf8ToUtf16LeStringLiteral;

/// The kernel's EFI stub loads the initrd from the volume the kernel is on.
const initrd_option = "initrd=\\INITRD.IMG ";

pub fn main() uefi.Status {
    boot() catch |err| {
        print(W("Cannot boot Linux: "));
        var name: [64]u16 = @splat(0);
        const text = @errorName(err);
        for (text[0..@min(text.len, name.len - 1)], name[0..@min(text.len, name.len - 1)]) |c, *w| w.* = c;
        print(name[0 .. name.len - 1 :0]);
        print(W("\r\nReturning to the firmware in 30 seconds.\r\n"));
        uefi.system_table.boot_services.?.stall(30_000_000) catch {};
    };
    return .load_error;
}

fn boot() !void {
    const services = uefi.system_table.boot_services.?;
    const self = try services.handleProtocol(uefi.protocol.LoadedImage, uefi.handle) orelse return error.NoLoadedImage;
    const device = self.device_handle orelse return error.NoBootDevice;
    const fs = try services.handleProtocol(uefi.protocol.SimpleFileSystem, device) orelse return error.NoFileSystem;
    const root = try fs.openVolume();

    print(W("Loading Linux...\r\n"));
    const kernel = try readFile(root, W("\\LINUX.EFI"));
    const text = try readFile(root, W("\\CMDLINE.TXT"));

    // Load options are UTF-16. Line breaks separate options like spaces do.
    const bytes = try services.allocatePool(.loader_data, (initrd_option.len + text.len + 1) * 2);
    const options: []u16 = @ptrCast(bytes);
    for (initrd_option, options[0..initrd_option.len]) |c, *w| w.* = c;
    for (text, options[initrd_option.len..][0..text.len]) |c, *w| w.* = if (std.ascii.isWhitespace(c)) ' ' else c;
    options[options.len - 1] = 0;

    // Fails with Secure Boot, because nothing here is signed.
    const image = try services.loadImage(false, uefi.handle, .{ .buffer = kernel });
    const loaded = try services.handleProtocol(uefi.protocol.LoadedImage, image) orelse return error.NoLoadedImage;
    loaded.device_handle = device; // Unknown to the firmware for an image in memory.
    loaded.load_options = options.ptr;
    loaded.load_options_size = @intCast(bytes.len);
    _ = try services.startImage(image);
    return error.KernelReturned;
}

fn readFile(root: *uefi.protocol.File, path: [*:0]const u16) ![]u8 {
    const file = try root.open(path, .read, .{});
    defer file.close() catch {};
    // Seeking to the last position is defined to go to the end.
    try file.setPosition(std.math.maxInt(u64));
    const size: usize = @intCast(try file.getPosition());
    try file.setPosition(0);
    const data = try uefi.system_table.boot_services.?.allocatePool(.loader_data, size);
    var done: usize = 0;
    while (done < size) {
        // Some firmware cannot read much at once from USB.
        const n = try file.read(data[done..][0..@min(size - done, 1 << 20)]);
        if (n == 0) return error.UnexpectedEndOfFile;
        done += n;
    }
    return data;
}

fn print(text: [*:0]const u16) void {
    const out = uefi.system_table.con_out orelse return;
    _ = out.outputString(text) catch {};
}
