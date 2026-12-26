//! Static Vulkan 1.3 software rasterizer for desktop-zig's compositor.
//!
//! Exports the C ABI symbols declared by <vulkan/vulkan_core.h> so desktop-zig
//! links statically without libvulkan or Mesa. Exposes a CPU Vulkan 1.3 device
//! that imports DRM dumb buffers via dma-buf mmap and executes the compositor's
//! textured-quad pipeline directly in software.

const std = @import("std");
const linux = std.os.linux;
const vk = @import("vulkan");

const allocator = std.heap.smp_allocator;

// ------------------------------------------------------------------ dma-buf sync

const DmaBufSync = extern struct {
    flags: u64,
};
const DMA_BUF_SYNC_READ: u64 = 1 << 0;
const DMA_BUF_SYNC_WRITE: u64 = 2 << 0;
const DMA_BUF_SYNC_RW: u64 = DMA_BUF_SYNC_READ | DMA_BUF_SYNC_WRITE;
const DMA_BUF_SYNC_START: u64 = 0 << 2;
const DMA_BUF_SYNC_END: u64 = 1 << 2;
const DMA_BUF_IOCTL_SYNC = linux.IOCTL.IOW('b', 0, DmaBufSync);

fn syncDmabuf(fd: i32, flags: u64) void {
    if (fd < 0) return;
    var s: DmaBufSync = .{ .flags = flags };
    _ = linux.ioctl(fd, DMA_BUF_IOCTL_SYNC, @intFromPtr(&s));
}

// ------------------------------------------------------------------ objects

const InstanceObj = struct {
    dummy: u32 = 1,
};

const PhysicalDeviceObj = struct {
    dummy: u32 = 2,
};

const DeviceObj = struct {
    queue: QueueObj = .{},
};

const QueueObj = struct {
    dummy: u32 = 3,
};

const MemoryObj = struct {
    ptr: ?[*]u8 = null,
    size: usize = 0,
    dmabuf_fd: i32 = -1,
    is_mmap: bool = false,
};

const BufferObj = struct {
    size: usize = 0,
    memory: ?*MemoryObj = null,
    offset: usize = 0,

    fn data(self: *const BufferObj) ?[*]u8 {
        const mem = self.memory orelse return null;
        const p = mem.ptr orelse return null;
        return p + self.offset;
    }
};

const ImageObj = struct {
    width: u32 = 0,
    height: u32 = 0,
    format: vk.VkFormat = vk.VK_FORMAT_B8G8R8A8_UNORM,
    row_pitch: usize = 0,
    plane_offset: usize = 0,
    memory: ?*MemoryObj = null,
    memory_offset: usize = 0,

    fn data(self: *const ImageObj) ?[*]u8 {
        const mem = self.memory orelse return null;
        const p = mem.ptr orelse return null;
        return p + self.memory_offset + self.plane_offset;
    }

    fn dmabufFd(self: *const ImageObj) i32 {
        const mem = self.memory orelse return -1;
        return mem.dmabuf_fd;
    }
};

const ImageViewObj = struct {
    image: *ImageObj,
    format: vk.VkFormat,
};

const DescriptorSetObj = struct {
    view: ?*ImageViewObj = null,
};

const PipelineObj = struct {
    blend: bool = true,
};

const FenceObj = struct {
    signaled: bool = false,
};

const Constants = extern struct {
    rect: [4]f32,
    out_x: [4]f32,
    out_y: [4]f32,
    viewport: [2]f32,
    uv_origin: [2]f32,
    uv_x: [2]f32,
    uv_y: [2]f32,
    opacity: f32,
    opaque_alpha: f32,
};

const Cmd = union(enum) {
    copy_buf_to_img: struct {
        src: *BufferObj,
        dst: *ImageObj,
        buf_offset: usize,
        buf_row_len: u32,
        img_x: i32,
        img_y: i32,
        width: u32,
        height: u32,
    },
    copy_img_to_buf: struct {
        src: *ImageObj,
        dst: *BufferObj,
        buf_offset: usize,
        buf_row_len: u32,
        img_x: i32,
        img_y: i32,
        width: u32,
        height: u32,
    },
    begin_rendering: struct {
        target: *ImageObj,
    },
    end_rendering: void,
    clear: struct {
        r: f32,
        g: f32,
        b: f32,
        a: f32,
        x: i32,
        y: i32,
        w: u32,
        h: u32,
    },
    bind_pipeline: struct {
        blend: bool,
    },
    set_scissor: struct {
        x: i32,
        y: i32,
        w: u32,
        h: u32,
    },
    bind_desc: struct {
        set: *DescriptorSetObj,
    },
    push_constants: Constants,
    draw: void,
};

const CommandBufferObj = struct {
    cmds: std.ArrayList(Cmd) = .empty,
};

const CommandPoolObj = struct {
    buffers: std.ArrayList(*CommandBufferObj) = .empty,
};

var g_physical_device: PhysicalDeviceObj = .{};

const device_extensions = [_][*:0]const u8{
    "VK_EXT_external_memory_dma_buf",
    "VK_KHR_external_memory_fd",
    "VK_EXT_image_drm_format_modifier",
    "VK_EXT_queue_family_foreign",
};

// ------------------------------------------------------------------ helpers

fn fromHandle(comptime T: type, handle: anytype) ?*T {
    const ptr = handle orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn toHandle(comptime H: type, ptr: anytype) H {
    return @ptrCast(ptr);
}

fn clampU8(v: f32) u8 {
    if (v <= 0.0) return 0;
    if (v >= 255.0) return 255;
    return @intFromFloat(v + 0.5);
}

fn readTexelBGRA(src: [*]const u8, stride: usize, x: i32, y: i32, w: i32, h: i32, swap_rb: bool) [4]u8 {
    const cx: usize = @intCast(std.math.clamp(x, 0, w - 1));
    const cy: usize = @intCast(std.math.clamp(y, 0, h - 1));
    const p = src + cy * stride + cx * 4;
    if (swap_rb) return .{ p[2], p[1], p[0], p[3] };
    return .{ p[0], p[1], p[2], p[3] };
}

fn sampleBilinear(src: [*]const u8, stride: usize, w: i32, h: i32, u: f32, v: f32, swap_rb: bool) [4]f32 {
    const cu = std.math.clamp(u, 0.0, 1.0);
    const cv = std.math.clamp(v, 0.0, 1.0);
    const fx = cu * @as(f32, @floatFromInt(w)) - 0.5;
    const fy = cv * @as(f32, @floatFromInt(h)) - 0.5;
    const x0: i32 = @intFromFloat(@floor(fx));
    const y0: i32 = @intFromFloat(@floor(fy));
    const tx = fx - @as(f32, @floatFromInt(x0));
    const ty = fy - @as(f32, @floatFromInt(y0));
    const c00 = readTexelBGRA(src, stride, x0, y0, w, h, swap_rb);
    const c10 = readTexelBGRA(src, stride, x0 + 1, y0, w, h, swap_rb);
    const c01 = readTexelBGRA(src, stride, x0, y0 + 1, w, h, swap_rb);
    const c11 = readTexelBGRA(src, stride, x0 + 1, y0 + 1, w, h, swap_rb);
    const w00 = (1.0 - tx) * (1.0 - ty);
    const w10 = tx * (1.0 - ty);
    const w01 = (1.0 - tx) * ty;
    const w11 = tx * ty;
    var out: [4]f32 = undefined;
    inline for (0..4) |c| {
        out[c] = @as(f32, @floatFromInt(c00[c])) * w00 +
            @as(f32, @floatFromInt(c10[c])) * w10 +
            @as(f32, @floatFromInt(c01[c])) * w01 +
            @as(f32, @floatFromInt(c11[c])) * w11;
    }
    return out;
}

inline fn blendOver(dst: *[4]u8, sb: u8, sg: u8, sr: u8, sa: u8) void {
    if (sa == 0) return;
    if (sa == 255) {
        dst.* = .{ sb, sg, sr, 255 };
        return;
    }
    const inv: u32 = 255 - @as(u32, sa);
    dst[0] = @intCast(@min(@as(u32, 255), @as(u32, sb) + (@as(u32, dst[0]) * inv + 127) / 255));
    dst[1] = @intCast(@min(@as(u32, 255), @as(u32, sg) + (@as(u32, dst[1]) * inv + 127) / 255));
    dst[2] = @intCast(@min(@as(u32, 255), @as(u32, sr) + (@as(u32, dst[2]) * inv + 127) / 255));
    dst[3] = @intCast(@min(@as(u32, 255), @as(u32, sa) + (@as(u32, dst[3]) * inv + 127) / 255));
}

fn executeDraw(
    target: *ImageObj,
    src_img: *ImageObj,
    blend: bool,
    scissor: [4]i32,
    c: Constants,
) void {
    const dst_base = target.data() orelse return;
    const src_base = src_img.data() orelse return;
    if (target.width == 0 or target.height == 0 or src_img.width == 0 or src_img.height == 0) return;
    if (c.rect[2] <= 0 or c.rect[3] <= 0 or c.viewport[0] <= 0 or c.viewport[1] <= 0) return;

    const fb_w: f32 = @floatFromInt(target.width);
    const fb_h: f32 = @floatFromInt(target.height);
    const swap_rb = src_img.format == vk.VK_FORMAT_R8G8B8A8_UNORM;
    const force_opaque = c.opaque_alpha > 0.5;
    const opacity = std.math.clamp(c.opacity, 0.0, 1.0);

    // Map quad corner (px, py) in [0,1]^2 -> framebuffer pixels (fbx, fby).
    const mapCorner = struct {
        fn f(k: Constants, w: f32, h: f32, px: f32, py: f32) [2]f32 {
            const sx = (k.rect[0] + px * k.rect[2]) / k.viewport[0];
            const sy = (k.rect[1] + py * k.rect[3]) / k.viewport[1];
            const ox = k.out_x[0] * sx + k.out_x[1] * sy + k.out_x[2];
            const oy = k.out_y[0] * sx + k.out_y[1] * sy + k.out_y[2];
            return .{ ox * w, oy * h };
        }
    }.f;

    const p00 = mapCorner(c, fb_w, fb_h, 0, 0);
    const p10 = mapCorner(c, fb_w, fb_h, 1, 0);
    const p01 = mapCorner(c, fb_w, fb_h, 0, 1);
    const p11 = mapCorner(c, fb_w, fb_h, 1, 1);

    const ax = p10[0] - p00[0];
    const ay = p10[1] - p00[1];
    const bx = p01[0] - p00[0];
    const by = p01[1] - p00[1];
    const det = ax * by - ay * bx;
    if (@abs(det) < 1e-6) return;

    const min_xf = @min(@min(p00[0], p10[0]), @min(p01[0], p11[0]));
    const max_xf = @max(@max(p00[0], p10[0]), @max(p01[0], p11[0]));
    const min_yf = @min(@min(p00[1], p10[1]), @min(p01[1], p11[1]));
    const max_yf = @max(@max(p00[1], p10[1]), @max(p01[1], p11[1]));

    const sc_x0 = @max(0, scissor[0]);
    const sc_y0 = @max(0, scissor[1]);
    const sc_x1 = @min(@as(i32, @intCast(target.width)), scissor[0] +| scissor[2]);
    const sc_y1 = @min(@as(i32, @intCast(target.height)), scissor[1] +| scissor[3]);

    const x0: i32 = @max(sc_x0, @as(i32, @intFromFloat(@floor(min_xf))));
    const y0: i32 = @max(sc_y0, @as(i32, @intFromFloat(@floor(min_yf))));
    const x1: i32 = @min(sc_x1, @as(i32, @intFromFloat(@ceil(max_xf))));
    const y1: i32 = @min(sc_y1, @as(i32, @intFromFloat(@ceil(max_yf))));
    if (x1 <= x0 or y1 <= y0) return;

    const src_w: i32 = @intCast(src_img.width);
    const src_h: i32 = @intCast(src_img.height);

    // Fast path: 1:1 unrotated, unscaled, unit-UV, opacity == 1.0 (almost all UI surfaces).
    const is_axis_1to1 = !swap_rb and
        opacity >= 0.9999 and
        @abs(ay) < 1e-4 and @abs(bx) < 1e-4 and
        @abs(ax - @as(f32, @floatFromInt(src_w))) < 0.01 and
        @abs(by - @as(f32, @floatFromInt(src_h))) < 0.01 and
        @abs(c.uv_origin[0]) < 1e-4 and @abs(c.uv_origin[1]) < 1e-4 and
        @abs(c.uv_x[0] - 1.0) < 1e-4 and @abs(c.uv_x[1]) < 1e-4 and
        @abs(c.uv_y[0]) < 1e-4 and @abs(c.uv_y[1] - 1.0) < 1e-4 and
        @abs(p00[0] - @round(p00[0])) < 0.01 and
        @abs(p00[1] - @round(p00[1])) < 0.01;

    if (is_axis_1to1) {
        const ox: i32 = @intFromFloat(@round(p00[0]));
        const oy: i32 = @intFromFloat(@round(p00[1]));
        const span_x0 = @max(x0, ox);
        const span_y0 = @max(y0, oy);
        const span_x1 = @min(x1, ox + src_w);
        const span_y1 = @min(y1, oy + src_h);
        if (span_x1 <= span_x0 or span_y1 <= span_y0) return;
        const count: usize = @intCast(span_x1 - span_x0);
        const src_start_x: usize = @intCast(span_x0 - ox);
        const dst_start_x: usize = @intCast(span_x0);

        var y = span_y0;
        while (y < span_y1) : (y += 1) {
            const sy: usize = @intCast(y - oy);
            const dy: usize = @intCast(y);
            const srow = src_base + sy * src_img.row_pitch + src_start_x * 4;
            const drow = dst_base + dy * target.row_pitch + dst_start_x * 4;
            if (!blend) {
                if (!force_opaque) {
                    @memcpy(drow[0 .. count * 4], srow[0 .. count * 4]);
                } else {
                    for (0..count) |i| {
                        const sp = srow + i * 4;
                        const dp = drow + i * 4;
                        dp[0] = sp[0];
                        dp[1] = sp[1];
                        dp[2] = sp[2];
                        dp[3] = 255;
                    }
                }
            } else {
                for (0..count) |i| {
                    const sp = srow + i * 4;
                    const dp: *[4]u8 = @ptrCast(drow + i * 4);
                    const sa: u8 = if (force_opaque) 255 else sp[3];
                    blendOver(dp, sp[0], sp[1], sp[2], sa);
                }
            }
        }
        return;
    }

    // General affine quad path with bilinear sampling.
    const inv_det = 1.0 / det;
    const dpx_dx = by * inv_det;
    const dpx_dy = -bx * inv_det;
    const dpy_dx = -ay * inv_det;
    const dpy_dy = ax * inv_det;

    var y = y0;
    while (y < y1) : (y += 1) {
        const fy = @as(f32, @floatFromInt(y)) + 0.5 - p00[1];
        const drow = dst_base + @as(usize, @intCast(y)) * target.row_pitch;
        var x = x0;
        while (x < x1) : (x += 1) {
            const fx = @as(f32, @floatFromInt(x)) + 0.5 - p00[0];
            const px = fx * dpx_dx + fy * dpx_dy;
            const py = fx * dpy_dx + fy * dpy_dy;
            if (px < 0.0 or px > 1.0 or py < 0.0 or py > 1.0) continue;

            const u = c.uv_origin[0] + px * c.uv_x[0] + py * c.uv_y[0];
            const v = c.uv_origin[1] + px * c.uv_x[1] + py * c.uv_y[1];
            var sample = sampleBilinear(src_base, src_img.row_pitch, src_w, src_h, u, v, swap_rb);
            if (force_opaque) sample[3] = 255.0;
            const sb = clampU8(sample[0] * opacity);
            const sg = clampU8(sample[1] * opacity);
            const sr = clampU8(sample[2] * opacity);
            const sa = clampU8(sample[3] * opacity);

            const dp: *[4]u8 = @ptrCast(drow + @as(usize, @intCast(x)) * 4);
            if (!blend) {
                dp.* = .{ sb, sg, sr, sa };
            } else {
                blendOver(dp, sb, sg, sr, sa);
            }
        }
    }
}

fn executeCommandBuffer(cb: *CommandBufferObj) void {
    var target: ?*ImageObj = null;
    var blend: bool = true;
    var scissor: [4]i32 = .{ 0, 0, 0, 0 };
    var bound_set: ?*DescriptorSetObj = null;
    var constants: Constants = std.mem.zeroes(Constants);

    for (cb.cmds.items) |cmd| {
        switch (cmd) {
            .copy_buf_to_img => |op| {
                const src = op.src.data() orelse continue;
                const dst = op.dst.data() orelse continue;
                const src_stride: usize = (if (op.buf_row_len != 0) op.buf_row_len else op.width) * 4;
                const row_bytes: usize = @as(usize, op.width) * 4;
                const fd = op.dst.dmabufFd();
                syncDmabuf(fd, DMA_BUF_SYNC_START | DMA_BUF_SYNC_WRITE);
                defer syncDmabuf(fd, DMA_BUF_SYNC_END | DMA_BUF_SYNC_WRITE);
                for (0..op.height) |row| {
                    const dy: usize = @intCast(@as(i64, op.img_y) + @as(i64, @intCast(row)));
                    const dx: usize = @intCast(op.img_x);
                    if (dy >= op.dst.height) break;
                    const s = src + op.buf_offset + row * src_stride;
                    const d = dst + dy * op.dst.row_pitch + dx * 4;
                    @memcpy(d[0..row_bytes], s[0..row_bytes]);
                }
            },
            .copy_img_to_buf => |op| {
                const src = op.src.data() orelse continue;
                const dst = op.dst.data() orelse continue;
                const dst_stride: usize = (if (op.buf_row_len != 0) op.buf_row_len else op.width) * 4;
                const row_bytes: usize = @as(usize, op.width) * 4;
                const fd = op.src.dmabufFd();
                syncDmabuf(fd, DMA_BUF_SYNC_START | DMA_BUF_SYNC_READ);
                defer syncDmabuf(fd, DMA_BUF_SYNC_END | DMA_BUF_SYNC_READ);
                for (0..op.height) |row| {
                    const sy: usize = @intCast(@as(i64, op.img_y) + @as(i64, @intCast(row)));
                    const sx: usize = @intCast(op.img_x);
                    if (sy >= op.src.height) break;
                    const s = src + sy * op.src.row_pitch + sx * 4;
                    const d = dst + op.buf_offset + row * dst_stride;
                    @memcpy(d[0..row_bytes], s[0..row_bytes]);
                }
            },
            .begin_rendering => |op| {
                target = op.target;
                scissor = .{ 0, 0, @intCast(op.target.width), @intCast(op.target.height) };
                syncDmabuf(op.target.dmabufFd(), DMA_BUF_SYNC_START | DMA_BUF_SYNC_RW);
            },
            .end_rendering => {
                if (target) |t| syncDmabuf(t.dmabufFd(), DMA_BUF_SYNC_END | DMA_BUF_SYNC_RW);
                target = null;
            },
            .clear => |op| {
                const t = target orelse continue;
                const dst = t.data() orelse continue;
                const x0 = @max(0, op.x);
                const y0 = @max(0, op.y);
                const x1 = @min(@as(i32, @intCast(t.width)), op.x +| @as(i32, @intCast(op.w)));
                const y1 = @min(@as(i32, @intCast(t.height)), op.y +| @as(i32, @intCast(op.h)));
                if (x1 <= x0 or y1 <= y0) continue;
                const px = [4]u8{
                    clampU8(op.b * 255.0),
                    clampU8(op.g * 255.0),
                    clampU8(op.r * 255.0),
                    clampU8(op.a * 255.0),
                };
                const px_u32 = std.mem.bytesToValue(u32, &px);
                var y = y0;
                while (y < y1) : (y += 1) {
                    const row_ptr: [*]u32 = @ptrCast(@alignCast(dst + @as(usize, @intCast(y)) * t.row_pitch));
                    const slice = row_ptr[@intCast(x0)..@intCast(x1)];
                    @memset(slice, px_u32);
                }
            },
            .bind_pipeline => |op| blend = op.blend,
            .set_scissor => |op| scissor = .{ op.x, op.y, @intCast(op.w), @intCast(op.h) },
            .bind_desc => |op| bound_set = op.set,
            .push_constants => |c| constants = c,
            .draw => {
                const t = target orelse continue;
                const set = bound_set orelse continue;
                const view = set.view orelse continue;
                const src_fd = view.image.dmabufFd();
                syncDmabuf(src_fd, DMA_BUF_SYNC_START | DMA_BUF_SYNC_READ);
                defer syncDmabuf(src_fd, DMA_BUF_SYNC_END | DMA_BUF_SYNC_READ);
                executeDraw(t, view.image, blend, scissor, constants);
            },
        }
    }
}

// ------------------------------------------------------------------ Vulkan C ABI

export fn vkCreateInstance(_: ?*const vk.VkInstanceCreateInfo, _: ?*const vk.VkAllocationCallbacks, pInstance: ?*vk.VkInstance) callconv(.c) vk.VkResult {
    const inst = allocator.create(InstanceObj) catch return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
    inst.* = .{};
    if (pInstance) |out| out.* = toHandle(vk.VkInstance, inst);
    return vk.VK_SUCCESS;
}

export fn vkDestroyInstance(instance: vk.VkInstance, _: ?*const vk.VkAllocationCallbacks) callconv(.c) void {
    if (fromHandle(InstanceObj, instance)) |inst| allocator.destroy(inst);
}

export fn vkEnumeratePhysicalDevices(_: vk.VkInstance, pPhysicalDeviceCount: ?*u32, pPhysicalDevices: ?[*]vk.VkPhysicalDevice) callconv(.c) vk.VkResult {
    const count = pPhysicalDeviceCount orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    if (pPhysicalDevices == null) {
        count.* = 1;
        return vk.VK_SUCCESS;
    }
    if (count.* == 0) return vk.VK_INCOMPLETE;
    pPhysicalDevices.?[0] = toHandle(vk.VkPhysicalDevice, &g_physical_device);
    count.* = 1;
    return vk.VK_SUCCESS;
}

export fn vkGetPhysicalDeviceProperties(_: vk.VkPhysicalDevice, pProperties: ?*vk.VkPhysicalDeviceProperties) callconv(.c) void {
    const props = pProperties orelse return;
    props.* = std.mem.zeroes(vk.VkPhysicalDeviceProperties);
    props.apiVersion = vk.VK_API_VERSION_1_3;
    props.driverVersion = 1;
    props.vendorID = 0x10005;
    props.deviceID = 0;
    props.deviceType = vk.VK_PHYSICAL_DEVICE_TYPE_CPU;
    const name = "linux-zig software Vulkan";
    @memcpy(props.deviceName[0..name.len], name);
    props.limits.maxImageDimension2D = 16384;
}

export fn vkGetPhysicalDeviceProperties2(physicalDevice: vk.VkPhysicalDevice, pProperties: ?*vk.VkPhysicalDeviceProperties2) callconv(.c) void {
    const props = pProperties orelse return;
    vkGetPhysicalDeviceProperties(physicalDevice, &props.properties);
}

export fn vkEnumerateDeviceExtensionProperties(_: vk.VkPhysicalDevice, _: ?[*:0]const u8, pPropertyCount: ?*u32, pProperties: ?[*]vk.VkExtensionProperties) callconv(.c) vk.VkResult {
    const count = pPropertyCount orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    if (pProperties == null) {
        count.* = device_extensions.len;
        return vk.VK_SUCCESS;
    }
    const n = @min(@as(usize, count.*), device_extensions.len);
    for (0..n) |i| {
        pProperties.?[i] = std.mem.zeroes(vk.VkExtensionProperties);
        const ext = std.mem.span(device_extensions[i]);
        @memcpy(pProperties.?[i].extensionName[0..ext.len], ext);
        pProperties.?[i].specVersion = 1;
    }
    count.* = @intCast(n);
    return if (n < device_extensions.len) vk.VK_INCOMPLETE else vk.VK_SUCCESS;
}

export fn vkGetPhysicalDeviceQueueFamilyProperties(_: vk.VkPhysicalDevice, pQueueFamilyPropertyCount: ?*u32, pQueueFamilyProperties: ?[*]vk.VkQueueFamilyProperties) callconv(.c) void {
    const count = pQueueFamilyPropertyCount orelse return;
    if (pQueueFamilyProperties == null) {
        count.* = 1;
        return;
    }
    if (count.* >= 1) {
        pQueueFamilyProperties.?[0] = .{
            .queueFlags = vk.VK_QUEUE_GRAPHICS_BIT | vk.VK_QUEUE_COMPUTE_BIT | vk.VK_QUEUE_TRANSFER_BIT,
            .queueCount = 1,
            .timestampValidBits = 64,
            .minImageTransferGranularity = .{ .width = 1, .height = 1, .depth = 1 },
        };
        count.* = 1;
    }
}

export fn vkGetPhysicalDeviceMemoryProperties(_: vk.VkPhysicalDevice, pMemoryProperties: ?*vk.VkPhysicalDeviceMemoryProperties) callconv(.c) void {
    const props = pMemoryProperties orelse return;
    props.* = std.mem.zeroes(vk.VkPhysicalDeviceMemoryProperties);
    props.memoryTypeCount = 1;
    props.memoryTypes[0] = .{
        .propertyFlags = vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT |
            vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
            vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT |
            vk.VK_MEMORY_PROPERTY_HOST_CACHED_BIT,
        .heapIndex = 0,
    };
    props.memoryHeapCount = 1;
    props.memoryHeaps[0] = .{
        .size = 4 * 1024 * 1024 * 1024,
        .flags = vk.VK_MEMORY_HEAP_DEVICE_LOCAL_BIT,
    };
}

export fn vkGetPhysicalDeviceFormatProperties2(_: vk.VkPhysicalDevice, format: vk.VkFormat, pFormatProperties: ?*vk.VkFormatProperties2) callconv(.c) void {
    const props = pFormatProperties orelse return;
    const supported = format == vk.VK_FORMAT_B8G8R8A8_UNORM or format == vk.VK_FORMAT_R8G8B8A8_UNORM;
    const features: vk.VkFormatFeatureFlags = if (supported)
        vk.VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT |
            vk.VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT |
            vk.VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT |
            vk.VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT |
            vk.VK_FORMAT_FEATURE_TRANSFER_SRC_BIT |
            vk.VK_FORMAT_FEATURE_TRANSFER_DST_BIT
    else
        0;
    props.formatProperties = .{
        .linearTilingFeatures = features,
        .optimalTilingFeatures = features,
        .bufferFeatures = 0,
    };
    var next: ?*vk.VkBaseOutStructure = @ptrCast(@alignCast(props.pNext));
    while (next) |node| : (next = node.pNext) {
        if (node.sType == vk.VK_STRUCTURE_TYPE_DRM_FORMAT_MODIFIER_PROPERTIES_LIST_2_EXT) {
            const list: *vk.VkDrmFormatModifierPropertiesList2EXT = @ptrCast(node);
            if (!supported) {
                list.drmFormatModifierCount = 0;
            } else if (list.pDrmFormatModifierProperties == null) {
                list.drmFormatModifierCount = 1;
            } else if (list.drmFormatModifierCount >= 1) {
                list.drmFormatModifierCount = 1;
                list.pDrmFormatModifierProperties[0] = .{
                    .drmFormatModifier = 0,
                    .drmFormatModifierPlaneCount = 1,
                    .drmFormatModifierTilingFeatures = features,
                };
            }
        }
    }
}

export fn vkGetPhysicalDeviceImageFormatProperties2(_: vk.VkPhysicalDevice, pImageFormatInfo: ?*const vk.VkPhysicalDeviceImageFormatInfo2, pImageFormatProperties: ?*vk.VkImageFormatProperties2) callconv(.c) vk.VkResult {
    const info = pImageFormatInfo orelse return vk.VK_ERROR_FORMAT_NOT_SUPPORTED;
    const props = pImageFormatProperties orelse return vk.VK_ERROR_FORMAT_NOT_SUPPORTED;
    if (info.format != vk.VK_FORMAT_B8G8R8A8_UNORM and info.format != vk.VK_FORMAT_R8G8B8A8_UNORM) {
        return vk.VK_ERROR_FORMAT_NOT_SUPPORTED;
    }
    props.imageFormatProperties = .{
        .maxExtent = .{ .width = 16384, .height = 16384, .depth = 1 },
        .maxMipLevels = 1,
        .maxArrayLayers = 1,
        .sampleCounts = vk.VK_SAMPLE_COUNT_1_BIT,
        .maxResourceSize = 1 << 30,
    };
    var next: ?*vk.VkBaseOutStructure = @ptrCast(@alignCast(props.pNext));
    while (next) |node| : (next = node.pNext) {
        if (node.sType == vk.VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES) {
            const ext: *vk.VkExternalImageFormatProperties = @ptrCast(node);
            ext.externalMemoryProperties = .{
                .externalMemoryFeatures = vk.VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT,
                .exportFromImportedHandleTypes = 0,
                .compatibleHandleTypes = vk.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
            };
        }
    }
    return vk.VK_SUCCESS;
}

export fn vkGetPhysicalDeviceExternalSemaphoreProperties(_: vk.VkPhysicalDevice, _: ?*const vk.VkPhysicalDeviceExternalSemaphoreInfo, pExternalSemaphoreProperties: ?*vk.VkExternalSemaphoreProperties) callconv(.c) void {
    const props = pExternalSemaphoreProperties orelse return;
    props.exportFromImportedHandleTypes = 0;
    props.compatibleHandleTypes = 0;
    props.externalSemaphoreFeatures = 0;
}

export fn vkCreateDevice(_: vk.VkPhysicalDevice, _: ?*const vk.VkDeviceCreateInfo, _: ?*const vk.VkAllocationCallbacks, pDevice: ?*vk.VkDevice) callconv(.c) vk.VkResult {
    const dev = allocator.create(DeviceObj) catch return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
    dev.* = .{};
    if (pDevice) |out| out.* = toHandle(vk.VkDevice, dev);
    return vk.VK_SUCCESS;
}

export fn vkDestroyDevice(device: vk.VkDevice, _: ?*const vk.VkAllocationCallbacks) callconv(.c) void {
    if (fromHandle(DeviceObj, device)) |dev| allocator.destroy(dev);
}

export fn vkDeviceWaitIdle(_: vk.VkDevice) callconv(.c) vk.VkResult {
    return vk.VK_SUCCESS;
}

export fn vkGetDeviceQueue(device: vk.VkDevice, _: u32, _: u32, pQueue: ?*vk.VkQueue) callconv(.c) void {
    const dev = fromHandle(DeviceObj, device) orelse return;
    if (pQueue) |out| out.* = toHandle(vk.VkQueue, &dev.queue);
}

fn getMemoryFdPropertiesKHR(_: vk.VkDevice, _: vk.VkExternalMemoryHandleTypeFlagBits, _: c_int, pMemoryFdProperties: ?*vk.VkMemoryFdPropertiesKHR) callconv(.c) vk.VkResult {
    if (pMemoryFdProperties) |props| props.memoryTypeBits = 1;
    return vk.VK_SUCCESS;
}

fn getMemoryFdKHR(_: vk.VkDevice, _: ?*const vk.VkMemoryGetFdInfoKHR, _: ?*c_int) callconv(.c) vk.VkResult {
    return vk.VK_ERROR_FEATURE_NOT_PRESENT;
}

fn getImageDrmFormatModifierPropertiesEXT(_: vk.VkDevice, _: vk.VkImage, pProperties: ?*vk.VkImageDrmFormatModifierPropertiesEXT) callconv(.c) vk.VkResult {
    if (pProperties) |props| props.drmFormatModifier = 0;
    return vk.VK_SUCCESS;
}

export fn vkGetDeviceProcAddr(_: vk.VkDevice, pName: ?[*:0]const u8) callconv(.c) vk.PFN_vkVoidFunction {
    const name = std.mem.span(pName orelse return null);
    if (std.mem.eql(u8, name, "vkGetMemoryFdPropertiesKHR")) return @ptrCast(&getMemoryFdPropertiesKHR);
    if (std.mem.eql(u8, name, "vkGetMemoryFdKHR")) return @ptrCast(&getMemoryFdKHR);
    if (std.mem.eql(u8, name, "vkGetImageDrmFormatModifierPropertiesEXT")) return @ptrCast(&getImageDrmFormatModifierPropertiesEXT);
    return null;
}

// ------------------------------------------------------------------ resources

export fn vkCreateBuffer(_: vk.VkDevice, pCreateInfo: ?*const vk.VkBufferCreateInfo, _: ?*const vk.VkAllocationCallbacks, pBuffer: ?*vk.VkBuffer) callconv(.c) vk.VkResult {
    const info = pCreateInfo orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    const buf = allocator.create(BufferObj) catch return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
    buf.* = .{ .size = @intCast(info.size) };
    if (pBuffer) |out| out.* = toHandle(vk.VkBuffer, buf);
    return vk.VK_SUCCESS;
}

export fn vkDestroyBuffer(_: vk.VkDevice, buffer: vk.VkBuffer, _: ?*const vk.VkAllocationCallbacks) callconv(.c) void {
    if (fromHandle(BufferObj, buffer)) |buf| allocator.destroy(buf);
}

export fn vkGetBufferMemoryRequirements(_: vk.VkDevice, buffer: vk.VkBuffer, pMemoryRequirements: ?*vk.VkMemoryRequirements) callconv(.c) void {
    const buf = fromHandle(BufferObj, buffer) orelse return;
    const req = pMemoryRequirements orelse return;
    req.* = .{
        .size = @max(buf.size, 16),
        .alignment = 16,
        .memoryTypeBits = 1,
    };
}

export fn vkBindBufferMemory(_: vk.VkDevice, buffer: vk.VkBuffer, memory: vk.VkDeviceMemory, memoryOffset: vk.VkDeviceSize) callconv(.c) vk.VkResult {
    const buf = fromHandle(BufferObj, buffer) orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    const mem = fromHandle(MemoryObj, memory) orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    buf.memory = mem;
    buf.offset = @intCast(memoryOffset);
    return vk.VK_SUCCESS;
}

export fn vkCreateImage(_: vk.VkDevice, pCreateInfo: ?*const vk.VkImageCreateInfo, _: ?*const vk.VkAllocationCallbacks, pImage: ?*vk.VkImage) callconv(.c) vk.VkResult {
    const info = pCreateInfo orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    const img = allocator.create(ImageObj) catch return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
    var row_pitch: usize = @as(usize, info.extent.width) * 4;
    var plane_offset: usize = 0;

    var next: ?*const vk.VkBaseInStructure = @ptrCast(@alignCast(info.pNext));
    while (next) |node| : (next = node.pNext) {
        if (node.sType == vk.VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT) {
            const explicit: *const vk.VkImageDrmFormatModifierExplicitCreateInfoEXT = @ptrCast(node);
            if (explicit.drmFormatModifierPlaneCount > 0 and explicit.pPlaneLayouts != null) {
                row_pitch = @intCast(explicit.pPlaneLayouts[0].rowPitch);
                plane_offset = @intCast(explicit.pPlaneLayouts[0].offset);
            }
        }
    }

    img.* = .{
        .width = info.extent.width,
        .height = info.extent.height,
        .format = info.format,
        .row_pitch = row_pitch,
        .plane_offset = plane_offset,
    };
    if (pImage) |out| out.* = toHandle(vk.VkImage, img);
    return vk.VK_SUCCESS;
}

export fn vkDestroyImage(_: vk.VkDevice, image: vk.VkImage, _: ?*const vk.VkAllocationCallbacks) callconv(.c) void {
    if (fromHandle(ImageObj, image)) |img| allocator.destroy(img);
}

export fn vkGetImageMemoryRequirements(_: vk.VkDevice, image: vk.VkImage, pMemoryRequirements: ?*vk.VkMemoryRequirements) callconv(.c) void {
    const img = fromHandle(ImageObj, image) orelse return;
    const req = pMemoryRequirements orelse return;
    req.* = .{
        .size = @max(img.plane_offset + img.row_pitch * img.height, 16),
        .alignment = 16,
        .memoryTypeBits = 1,
    };
}

export fn vkGetImageSubresourceLayout(_: vk.VkDevice, image: vk.VkImage, _: ?*const vk.VkImageSubresource, pLayout: ?*vk.VkSubresourceLayout) callconv(.c) void {
    const img = fromHandle(ImageObj, image) orelse return;
    const layout = pLayout orelse return;
    layout.* = .{
        .offset = img.plane_offset,
        .size = img.row_pitch * img.height,
        .rowPitch = img.row_pitch,
        .arrayPitch = 0,
        .depthPitch = 0,
    };
}

export fn vkBindImageMemory(_: vk.VkDevice, image: vk.VkImage, memory: vk.VkDeviceMemory, memoryOffset: vk.VkDeviceSize) callconv(.c) vk.VkResult {
    const img = fromHandle(ImageObj, image) orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    const mem = fromHandle(MemoryObj, memory) orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    img.memory = mem;
    img.memory_offset = @intCast(memoryOffset);
    return vk.VK_SUCCESS;
}

export fn vkAllocateMemory(_: vk.VkDevice, pAllocateInfo: ?*const vk.VkMemoryAllocateInfo, _: ?*const vk.VkAllocationCallbacks, pMemory: ?*vk.VkDeviceMemory) callconv(.c) vk.VkResult {
    const info = pAllocateInfo orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    const mem = allocator.create(MemoryObj) catch return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
    errdefer allocator.destroy(mem);

    var import_fd: i32 = -1;
    var next: ?*const vk.VkBaseInStructure = @ptrCast(@alignCast(info.pNext));
    while (next) |node| : (next = node.pNext) {
        if (node.sType == vk.VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR) {
            const imp: *const vk.VkImportMemoryFdInfoKHR = @ptrCast(node);
            if (imp.handleType == vk.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT) {
                import_fd = imp.fd;
            }
        }
    }

    const size: usize = @max(@as(usize, @intCast(info.allocationSize)), 16);
    if (import_fd >= 0) {
        const end = linux.lseek(import_fd, 0, linux.SEEK.END);
        const map_size: usize = if (linux.errno(end) == .SUCCESS and end >= size) @intCast(end) else size;
        const rc = linux.mmap(null, map_size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, import_fd, 0);
        if (linux.errno(rc) != .SUCCESS) return vk.VK_ERROR_INVALID_EXTERNAL_HANDLE;
        mem.* = .{
            .ptr = @ptrFromInt(rc),
            .size = map_size,
            .dmabuf_fd = import_fd,
            .is_mmap = true,
        };
    } else {
        const slice = allocator.alignedAlloc(u8, .@"16", size) catch return vk.VK_ERROR_OUT_OF_DEVICE_MEMORY;
        @memset(slice, 0);
        mem.* = .{
            .ptr = slice.ptr,
            .size = size,
        };
    }
    if (pMemory) |out| out.* = toHandle(vk.VkDeviceMemory, mem);
    return vk.VK_SUCCESS;
}

export fn vkFreeMemory(_: vk.VkDevice, memory: vk.VkDeviceMemory, _: ?*const vk.VkAllocationCallbacks) callconv(.c) void {
    const mem = fromHandle(MemoryObj, memory) orelse return;
    if (mem.ptr) |ptr| {
        if (mem.is_mmap) {
            _ = linux.munmap(ptr, mem.size);
        } else {
            const aligned: [*]align(16) u8 = @alignCast(ptr);
            allocator.free(aligned[0..mem.size]);
        }
    }
    if (mem.dmabuf_fd >= 0) _ = linux.close(mem.dmabuf_fd);
    allocator.destroy(mem);
}

export fn vkMapMemory(_: vk.VkDevice, memory: vk.VkDeviceMemory, offset: vk.VkDeviceSize, _: vk.VkDeviceSize, _: vk.VkMemoryMapFlags, ppData: ?*?*anyopaque) callconv(.c) vk.VkResult {
    const mem = fromHandle(MemoryObj, memory) orelse return vk.VK_ERROR_MEMORY_MAP_FAILED;
    const ptr = mem.ptr orelse return vk.VK_ERROR_MEMORY_MAP_FAILED;
    if (ppData) |out| out.* = @ptrCast(ptr + @as(usize, @intCast(offset)));
    return vk.VK_SUCCESS;
}

export fn vkCreateImageView(_: vk.VkDevice, pCreateInfo: ?*const vk.VkImageViewCreateInfo, _: ?*const vk.VkAllocationCallbacks, pView: ?*vk.VkImageView) callconv(.c) vk.VkResult {
    const info = pCreateInfo orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    const img = fromHandle(ImageObj, info.image) orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    const view = allocator.create(ImageViewObj) catch return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
    view.* = .{ .image = img, .format = info.format };
    if (pView) |out| out.* = toHandle(vk.VkImageView, view);
    return vk.VK_SUCCESS;
}

export fn vkDestroyImageView(_: vk.VkDevice, imageView: vk.VkImageView, _: ?*const vk.VkAllocationCallbacks) callconv(.c) void {
    if (fromHandle(ImageViewObj, imageView)) |v| allocator.destroy(v);
}

export fn vkCreateSampler(_: vk.VkDevice, _: ?*const vk.VkSamplerCreateInfo, _: ?*const vk.VkAllocationCallbacks, pSampler: ?*vk.VkSampler) callconv(.c) vk.VkResult {
    if (pSampler) |out| out.* = @ptrFromInt(0x1001);
    return vk.VK_SUCCESS;
}

export fn vkDestroySampler(_: vk.VkDevice, _: vk.VkSampler, _: ?*const vk.VkAllocationCallbacks) callconv(.c) void {}

export fn vkCreateDescriptorSetLayout(_: vk.VkDevice, _: ?*const vk.VkDescriptorSetLayoutCreateInfo, _: ?*const vk.VkAllocationCallbacks, pSetLayout: ?*vk.VkDescriptorSetLayout) callconv(.c) vk.VkResult {
    if (pSetLayout) |out| out.* = @ptrFromInt(0x1002);
    return vk.VK_SUCCESS;
}

export fn vkDestroyDescriptorSetLayout(_: vk.VkDevice, _: vk.VkDescriptorSetLayout, _: ?*const vk.VkAllocationCallbacks) callconv(.c) void {}

export fn vkCreateDescriptorPool(_: vk.VkDevice, _: ?*const vk.VkDescriptorPoolCreateInfo, _: ?*const vk.VkAllocationCallbacks, pDescriptorPool: ?*vk.VkDescriptorPool) callconv(.c) vk.VkResult {
    if (pDescriptorPool) |out| out.* = @ptrFromInt(0x1003);
    return vk.VK_SUCCESS;
}

export fn vkDestroyDescriptorPool(_: vk.VkDevice, _: vk.VkDescriptorPool, _: ?*const vk.VkAllocationCallbacks) callconv(.c) void {}

export fn vkAllocateDescriptorSets(_: vk.VkDevice, pAllocateInfo: ?*const vk.VkDescriptorSetAllocateInfo, pDescriptorSets: ?[*]vk.VkDescriptorSet) callconv(.c) vk.VkResult {
    const info = pAllocateInfo orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    const sets = pDescriptorSets orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    for (0..info.descriptorSetCount) |i| {
        const s = allocator.create(DescriptorSetObj) catch return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
        s.* = .{};
        sets[i] = toHandle(vk.VkDescriptorSet, s);
    }
    return vk.VK_SUCCESS;
}

export fn vkFreeDescriptorSets(_: vk.VkDevice, _: vk.VkDescriptorPool, descriptorSetCount: u32, pDescriptorSets: ?[*]const vk.VkDescriptorSet) callconv(.c) vk.VkResult {
    const sets = pDescriptorSets orelse return vk.VK_SUCCESS;
    for (0..descriptorSetCount) |i| {
        if (fromHandle(DescriptorSetObj, sets[i])) |s| allocator.destroy(s);
    }
    return vk.VK_SUCCESS;
}

export fn vkUpdateDescriptorSets(_: vk.VkDevice, descriptorWriteCount: u32, pDescriptorWrites: ?[*]const vk.VkWriteDescriptorSet, _: u32, _: ?[*]const vk.VkCopyDescriptorSet) callconv(.c) void {
    const writes = pDescriptorWrites orelse return;
    for (0..descriptorWriteCount) |i| {
        const w = writes[i];
        const set = fromHandle(DescriptorSetObj, w.dstSet) orelse continue;
        if (w.pImageInfo) |img_info| {
            set.view = fromHandle(ImageViewObj, img_info[0].imageView);
        }
    }
}

export fn vkCreatePipelineLayout(_: vk.VkDevice, _: ?*const vk.VkPipelineLayoutCreateInfo, _: ?*const vk.VkAllocationCallbacks, pPipelineLayout: ?*vk.VkPipelineLayout) callconv(.c) vk.VkResult {
    if (pPipelineLayout) |out| out.* = @ptrFromInt(0x1004);
    return vk.VK_SUCCESS;
}

export fn vkDestroyPipelineLayout(_: vk.VkDevice, _: vk.VkPipelineLayout, _: ?*const vk.VkAllocationCallbacks) callconv(.c) void {}

export fn vkCreateShaderModule(_: vk.VkDevice, _: ?*const vk.VkShaderModuleCreateInfo, _: ?*const vk.VkAllocationCallbacks, pShaderModule: ?*vk.VkShaderModule) callconv(.c) vk.VkResult {
    if (pShaderModule) |out| out.* = @ptrFromInt(0x1005);
    return vk.VK_SUCCESS;
}

export fn vkDestroyShaderModule(_: vk.VkDevice, _: vk.VkShaderModule, _: ?*const vk.VkAllocationCallbacks) callconv(.c) void {}

export fn vkCreateGraphicsPipelines(_: vk.VkDevice, _: vk.VkPipelineCache, createInfoCount: u32, pCreateInfos: ?[*]const vk.VkGraphicsPipelineCreateInfo, _: ?*const vk.VkAllocationCallbacks, pPipelines: ?[*]vk.VkPipeline) callconv(.c) vk.VkResult {
    const infos = pCreateInfos orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    const out = pPipelines orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    for (0..createInfoCount) |i| {
        const pipe = allocator.create(PipelineObj) catch return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
        var blend = true;
        if (infos[i].pColorBlendState) |bs| {
            if (bs.*.attachmentCount > 0 and bs.*.pAttachments != null) {
                blend = bs.*.pAttachments[0].blendEnable != vk.VK_FALSE;
            }
        }
        pipe.* = .{ .blend = blend };
        out[i] = toHandle(vk.VkPipeline, pipe);
    }
    return vk.VK_SUCCESS;
}

export fn vkDestroyPipeline(_: vk.VkDevice, pipeline: vk.VkPipeline, _: ?*const vk.VkAllocationCallbacks) callconv(.c) void {
    if (fromHandle(PipelineObj, pipeline)) |p| allocator.destroy(p);
}

// ------------------------------------------------------------------ sync & commands

export fn vkCreateFence(_: vk.VkDevice, pCreateInfo: ?*const vk.VkFenceCreateInfo, _: ?*const vk.VkAllocationCallbacks, pFence: ?*vk.VkFence) callconv(.c) vk.VkResult {
    const f = allocator.create(FenceObj) catch return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
    const signaled = if (pCreateInfo) |info| (info.flags & vk.VK_FENCE_CREATE_SIGNALED_BIT) != 0 else false;
    f.* = .{ .signaled = signaled };
    if (pFence) |out| out.* = toHandle(vk.VkFence, f);
    return vk.VK_SUCCESS;
}

export fn vkDestroyFence(_: vk.VkDevice, fence: vk.VkFence, _: ?*const vk.VkAllocationCallbacks) callconv(.c) void {
    if (fromHandle(FenceObj, fence)) |f| allocator.destroy(f);
}

export fn vkResetFences(_: vk.VkDevice, fenceCount: u32, pFences: ?[*]const vk.VkFence) callconv(.c) vk.VkResult {
    const fences = pFences orelse return vk.VK_SUCCESS;
    for (0..fenceCount) |i| {
        if (fromHandle(FenceObj, fences[i])) |f| f.signaled = false;
    }
    return vk.VK_SUCCESS;
}

export fn vkWaitForFences(_: vk.VkDevice, _: u32, _: ?[*]const vk.VkFence, _: vk.VkBool32, _: u64) callconv(.c) vk.VkResult {
    return vk.VK_SUCCESS;
}

export fn vkCreateSemaphore(_: vk.VkDevice, _: ?*const vk.VkSemaphoreCreateInfo, _: ?*const vk.VkAllocationCallbacks, pSemaphore: ?*vk.VkSemaphore) callconv(.c) vk.VkResult {
    if (pSemaphore) |out| out.* = @ptrFromInt(0x1006);
    return vk.VK_SUCCESS;
}

export fn vkDestroySemaphore(_: vk.VkDevice, _: vk.VkSemaphore, _: ?*const vk.VkAllocationCallbacks) callconv(.c) void {}

export fn vkCreateCommandPool(_: vk.VkDevice, _: ?*const vk.VkCommandPoolCreateInfo, _: ?*const vk.VkAllocationCallbacks, pCommandPool: ?*vk.VkCommandPool) callconv(.c) vk.VkResult {
    const pool = allocator.create(CommandPoolObj) catch return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
    pool.* = .{};
    if (pCommandPool) |out| out.* = toHandle(vk.VkCommandPool, pool);
    return vk.VK_SUCCESS;
}

export fn vkDestroyCommandPool(_: vk.VkDevice, commandPool: vk.VkCommandPool, _: ?*const vk.VkAllocationCallbacks) callconv(.c) void {
    const pool = fromHandle(CommandPoolObj, commandPool) orelse return;
    for (pool.buffers.items) |cb| {
        cb.cmds.deinit(allocator);
        allocator.destroy(cb);
    }
    pool.buffers.deinit(allocator);
    allocator.destroy(pool);
}

export fn vkAllocateCommandBuffers(_: vk.VkDevice, pAllocateInfo: ?*const vk.VkCommandBufferAllocateInfo, pCommandBuffers: ?[*]vk.VkCommandBuffer) callconv(.c) vk.VkResult {
    const info = pAllocateInfo orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    const pool = fromHandle(CommandPoolObj, info.commandPool) orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    const out = pCommandBuffers orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    for (0..info.commandBufferCount) |i| {
        const cb = allocator.create(CommandBufferObj) catch return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
        cb.* = .{};
        pool.buffers.append(allocator, cb) catch return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
        out[i] = toHandle(vk.VkCommandBuffer, cb);
    }
    return vk.VK_SUCCESS;
}

export fn vkBeginCommandBuffer(commandBuffer: vk.VkCommandBuffer, _: ?*const vk.VkCommandBufferBeginInfo) callconv(.c) vk.VkResult {
    const cb = fromHandle(CommandBufferObj, commandBuffer) orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    cb.cmds.clearRetainingCapacity();
    return vk.VK_SUCCESS;
}

export fn vkEndCommandBuffer(_: vk.VkCommandBuffer) callconv(.c) vk.VkResult {
    return vk.VK_SUCCESS;
}

export fn vkCmdPipelineBarrier2(_: vk.VkCommandBuffer, _: ?*const vk.VkDependencyInfo) callconv(.c) void {}

export fn vkCmdCopyBufferToImage(commandBuffer: vk.VkCommandBuffer, srcBuffer: vk.VkBuffer, dstImage: vk.VkImage, _: vk.VkImageLayout, regionCount: u32, pRegions: ?[*]const vk.VkBufferImageCopy) callconv(.c) void {
    const cb = fromHandle(CommandBufferObj, commandBuffer) orelse return;
    const src = fromHandle(BufferObj, srcBuffer) orelse return;
    const dst = fromHandle(ImageObj, dstImage) orelse return;
    const regions = pRegions orelse return;
    for (0..regionCount) |i| {
        const r = regions[i];
        cb.cmds.append(allocator, .{ .copy_buf_to_img = .{
            .src = src,
            .dst = dst,
            .buf_offset = @intCast(r.bufferOffset),
            .buf_row_len = r.bufferRowLength,
            .img_x = r.imageOffset.x,
            .img_y = r.imageOffset.y,
            .width = r.imageExtent.width,
            .height = r.imageExtent.height,
        } }) catch {};
    }
}

export fn vkCmdCopyImageToBuffer(commandBuffer: vk.VkCommandBuffer, srcImage: vk.VkImage, _: vk.VkImageLayout, dstBuffer: vk.VkBuffer, regionCount: u32, pRegions: ?[*]const vk.VkBufferImageCopy) callconv(.c) void {
    const cb = fromHandle(CommandBufferObj, commandBuffer) orelse return;
    const src = fromHandle(ImageObj, srcImage) orelse return;
    const dst = fromHandle(BufferObj, dstBuffer) orelse return;
    const regions = pRegions orelse return;
    for (0..regionCount) |i| {
        const r = regions[i];
        cb.cmds.append(allocator, .{ .copy_img_to_buf = .{
            .src = src,
            .dst = dst,
            .buf_offset = @intCast(r.bufferOffset),
            .buf_row_len = r.bufferRowLength,
            .img_x = r.imageOffset.x,
            .img_y = r.imageOffset.y,
            .width = r.imageExtent.width,
            .height = r.imageExtent.height,
        } }) catch {};
    }
}

export fn vkCmdBeginRendering(commandBuffer: vk.VkCommandBuffer, pRenderingInfo: ?*const vk.VkRenderingInfo) callconv(.c) void {
    const cb = fromHandle(CommandBufferObj, commandBuffer) orelse return;
    const info = pRenderingInfo orelse return;
    if (info.colorAttachmentCount == 0 or info.pColorAttachments == null) return;
    const view = fromHandle(ImageViewObj, info.pColorAttachments[0].imageView) orelse return;
    cb.cmds.append(allocator, .{ .begin_rendering = .{ .target = view.image } }) catch {};
}

export fn vkCmdEndRendering(commandBuffer: vk.VkCommandBuffer) callconv(.c) void {
    const cb = fromHandle(CommandBufferObj, commandBuffer) orelse return;
    cb.cmds.append(allocator, .end_rendering) catch {};
}

export fn vkCmdClearAttachments(commandBuffer: vk.VkCommandBuffer, attachmentCount: u32, pAttachments: ?[*]const vk.VkClearAttachment, rectCount: u32, pRects: ?[*]const vk.VkClearRect) callconv(.c) void {
    const cb = fromHandle(CommandBufferObj, commandBuffer) orelse return;
    if (attachmentCount == 0 or pAttachments == null or pRects == null) return;
    const col = pAttachments.?[0].clearValue.color.float32;
    for (0..rectCount) |i| {
        const r = pRects.?[i].rect;
        cb.cmds.append(allocator, .{ .clear = .{
            .r = col[0],
            .g = col[1],
            .b = col[2],
            .a = col[3],
            .x = r.offset.x,
            .y = r.offset.y,
            .w = r.extent.width,
            .h = r.extent.height,
        } }) catch {};
    }
}

export fn vkCmdBindPipeline(commandBuffer: vk.VkCommandBuffer, _: vk.VkPipelineBindPoint, pipeline: vk.VkPipeline) callconv(.c) void {
    const cb = fromHandle(CommandBufferObj, commandBuffer) orelse return;
    const pipe = fromHandle(PipelineObj, pipeline) orelse return;
    cb.cmds.append(allocator, .{ .bind_pipeline = .{ .blend = pipe.blend } }) catch {};
}

export fn vkCmdSetViewport(_: vk.VkCommandBuffer, _: u32, _: u32, _: ?[*]const vk.VkViewport) callconv(.c) void {}

export fn vkCmdSetScissor(commandBuffer: vk.VkCommandBuffer, _: u32, scissorCount: u32, pScissors: ?[*]const vk.VkRect2D) callconv(.c) void {
    const cb = fromHandle(CommandBufferObj, commandBuffer) orelse return;
    if (scissorCount == 0 or pScissors == null) return;
    const s = pScissors.?[0];
    cb.cmds.append(allocator, .{ .set_scissor = .{
        .x = s.offset.x,
        .y = s.offset.y,
        .w = s.extent.width,
        .h = s.extent.height,
    } }) catch {};
}

export fn vkCmdBindDescriptorSets(commandBuffer: vk.VkCommandBuffer, _: vk.VkPipelineBindPoint, _: vk.VkPipelineLayout, _: u32, descriptorSetCount: u32, pDescriptorSets: ?[*]const vk.VkDescriptorSet, _: u32, _: ?[*]const u32) callconv(.c) void {
    const cb = fromHandle(CommandBufferObj, commandBuffer) orelse return;
    if (descriptorSetCount == 0 or pDescriptorSets == null) return;
    const set = fromHandle(DescriptorSetObj, pDescriptorSets.?[0]) orelse return;
    cb.cmds.append(allocator, .{ .bind_desc = .{ .set = set } }) catch {};
}

export fn vkCmdPushConstants(commandBuffer: vk.VkCommandBuffer, _: vk.VkPipelineLayout, _: vk.VkShaderStageFlags, offset: u32, size: u32, pValues: ?*const anyopaque) callconv(.c) void {
    const cb = fromHandle(CommandBufferObj, commandBuffer) orelse return;
    if (offset != 0 or size < @sizeOf(Constants) or pValues == null) return;
    const src: *const [@sizeOf(Constants)]u8 = @ptrCast(pValues.?);
    const c = std.mem.bytesToValue(Constants, src);
    cb.cmds.append(allocator, .{ .push_constants = c }) catch {};
}

export fn vkCmdDraw(commandBuffer: vk.VkCommandBuffer, _: u32, _: u32, _: u32, _: u32) callconv(.c) void {
    const cb = fromHandle(CommandBufferObj, commandBuffer) orelse return;
    cb.cmds.append(allocator, .draw) catch {};
}

export fn vkQueueSubmit2(_: vk.VkQueue, submitCount: u32, pSubmits: ?[*]const vk.VkSubmitInfo2, fence: vk.VkFence) callconv(.c) vk.VkResult {
    if (pSubmits) |submits| {
        for (0..submitCount) |i| {
            const sub = submits[i];
            if (sub.pCommandBufferInfos) |cbs| {
                for (0..sub.commandBufferInfoCount) |j| {
                    if (fromHandle(CommandBufferObj, cbs[j].commandBuffer)) |cb| {
                        executeCommandBuffer(cb);
                    }
                }
            }
        }
    }
    if (fromHandle(FenceObj, fence)) |f| f.signaled = true;
    return vk.VK_SUCCESS;
}
