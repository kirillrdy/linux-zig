//! Builds a static qemu-system-x86_64 with KVM and TCG.
//!
//! QEMU describes its build in Meson and generates code with Python. The
//! result of both for one configuration is kept here: sources.zon lists what to
//! compile and generated/ holds the generated files. See regenerate.sh.

const std = @import("std");
const Build = std.Build;

const Group = struct {
    flags: enum { common, system, target },
    /// Whether the files are in generated/qemu instead of the QEMU source.
    generated: bool,
    files: []const []const u8,
};

const sources: struct {
    /// Linked into the executable, in this order.
    exe: []const Group,
    /// Linked where needed: many are stubs for features that may be present.
    util: []const Group,
    glib: []const []const u8,
} = @import("sources.zon");

/// Firmware and option ROMs for x86, from QEMU's pc-bios directory.
const firmware = [_][]const u8{
    "bios-256k.bin",             "bios.bin",           "bios-microvm.bin",   "qboot.rom",
    "vgabios.bin",               "vgabios-stdvga.bin", "vgabios-cirrus.bin", "vgabios-vmware.bin",
    "vgabios-qxl.bin",           "vgabios-virtio.bin", "vgabios-ramfb.bin",  "vgabios-ati.bin",
    "vgabios-bochs-display.bin", "efi-e1000.rom",      "efi-e1000e.rom",     "efi-eepro100.rom",
    "efi-ne2k_pci.rom",          "efi-pcnet.rom",      "efi-rtl8139.rom",    "efi-virtio.rom",
    "efi-vmxnet3.rom",           "linuxboot_dma.bin",  "multiboot_dma.bin",  "kvmvapic.bin",
    "pvh.bin",
};

pub fn build(b: *Build) void {
    // The generated configuration is for this target. QEMU needs cmpxchg16b.
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .cpu_model = .baseline,
        .cpu_features_add = std.Target.x86.featureSet(&.{.cx16}),
        .os_tag = .linux,
        .abi = .musl,
    });
    // Not `fast`: that defines NDEBUG, and QEMU refuses to build without assert.
    const module_options: Build.Module.CreateOptions = .{
        .target = target,
        .optimize = .safe,
        .link_libc = true,
        .sanitize_c = .off,
        .strip = b.option(bool, "strip", "Leave out debug information (default: true)") orelse true,
    };

    const qemu = b.dependency("qemu", .{});
    const zlib = buildZlib(b, module_options);
    const glib = buildGlib(b, module_options);

    const util = b.createModule(module_options);
    addQemuSources(b, util, sources.util);
    const main = b.createModule(module_options);
    addQemuSources(b, main, sources.exe);
    // The linker must see all of these before the library, or it would take
    // stubs from there. So they become one object that is listed first.
    const exe = b.addExecutable(.{ .name = "qemu-system-x86_64", .linkage = .static, .root_module = b.createModule(module_options) });
    exe.root_module.addObject(b.addObject(.{ .name = "qemu-main", .root_module = main }));
    exe.root_module.linkLibrary(b.addLibrary(.{ .name = "qemuutil", .linkage = .static, .root_module = util }));

    // <asm/...> of QEMU's own copy of the kernel headers.
    const headers = b.addWriteFiles();
    _ = headers.addCopyDirectory(qemu.path("linux-headers/asm-x86"), "asm", .{});
    for ([_]*Build.Module{ util, main }) |m| {
        m.addSystemIncludePath(qemu.path("linux-headers"));
        m.addSystemIncludePath(headers.getDirectory());
        m.addIncludePath(zlib.getEmittedIncludeTree());
        m.addIncludePath(glib.getEmittedIncludeTree());
    }
    exe.root_module.linkLibrary(glib);
    exe.root_module.linkLibrary(zlib);
    b.installArtifact(exe);

    // QEMU looks for this next to the directory it was started from.
    for (firmware) |name| b.getInstallStep().dependOn(&b.addInstallFile(
        qemu.path(b.pathJoin(&.{ "pc-bios", name })),
        b.pathJoin(&.{ "share/qemu", name }),
    ).step);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    run.stdio = .inherit;
    b.step("run", "Run QEMU with the arguments after --").dependOn(&run.step);
}

fn addQemuSources(b: *Build, module: *Build.Module, groups: []const Group) void {
    const a = b.allocator;
    const source = b.dependency("qemu", .{});
    const src = absolute(b, source.builder.root);
    const gen = b.pathJoin(&.{ absolute(b, b.root), "generated/qemu" });

    var common: std.ArrayList([]const u8) = .empty;
    common.appendSlice(a, &.{
        "-std=gnu11",                             "-w",                                     "-UNDEBUG",
        "-D_GNU_SOURCE",                          "-D_FILE_OFFSET_BITS=64",                 "-D_LARGEFILE_SOURCE",
        "-fno-strict-aliasing",                   "-fno-common",                            "-fwrapv",
        "-pthread",                               "-ftrivial-auto-var-init=zero",           "-fzero-call-used-regs=used-gpr",
        b.fmt("-ffile-prefix-map={s}/=", .{src}), b.fmt("-ffile-prefix-map={s}/=", .{gen}),
    }) catch @panic("OOM");
    // Quoted includes only, since QEMU has headers named like libc's.
    for ([_][2][]const u8{
        .{ gen, "" },
        .{ src, "" },
        .{ src, "include" },
        .{ src, "host/include/x86_64" },
        .{ src, "host/include/generic" },
        .{ src, "tcg/x86_64" },
    }) |dir| common.appendSlice(a, &.{ "-iquote", b.pathJoin(&dir) }) catch @panic("OOM");
    for ([_][]const u8{ "", "qapi", "trace", "ui", "block" }) |dir|
        common.append(a, b.fmt("-I{s}", .{b.pathJoin(&.{ gen, dir })})) catch @panic("OOM");
    common.append(a, b.fmt("-I{s}", .{src})) catch @panic("OOM");

    const system = [_][]const u8{ "-DCONFIG_SOFTMMU", "-DCOMPILING_SYSTEM_VS_USER" };
    const target = [_][]const u8{
        "-DCOMPILING_PER_TARGET",
        "-DTARGET_ARCH_PREFIX=target_i386",
        "-DCONFIG_TARGET=\"x86_64-softmmu-config-target.h\"",
        "-DCONFIG_DEVICES=\"x86_64-softmmu-config-devices.h\"",
        b.fmt("-I{s}/target/i386", .{src}),
    };
    for (groups) |g| module.addCSourceFiles(.{
        .root = if (g.generated) b.path("generated/qemu") else source.path("."),
        .files = g.files,
        .flags = std.mem.concat(a, []const u8, &.{ common.items, switch (g.flags) {
            .common => &.{},
            .system => &system,
            .target => &target,
        } }) catch @panic("OOM"),
    });
}

fn buildGlib(b: *Build, options: Build.Module.CreateOptions) *Build.Step.Compile {
    const source = b.dependency("glib", .{});
    const m = b.createModule(options);
    m.addCSourceFiles(.{ .root = source.path("."), .files = sources.glib, .flags = &.{
        "-std=gnu11",                           "-w",
        "-D_GNU_SOURCE",                        "-D_FILE_OFFSET_BITS=64",
        "-fno-strict-aliasing",                 "-fvisibility=hidden",
        "-pthread",                             "-DGLIB_COMPILATION",
        "-DPCRE2_STATIC",                       "-DG_LOG_DOMAIN=\"GLib\"",
        "-DGLIB_CHARSETALIAS_DIR=\"/usr/lib\"",
    } });
    const generated = b.path("generated/glib");
    m.addIncludePath(generated);
    m.addIncludePath(generated.path(b, "glib"));
    m.addIncludePath(source.path("."));
    m.addIncludePath(source.path("glib"));
    m.linkLibrary(b.dependency("pcre2", .{
        .target = options.target.?,
        .optimize = options.optimize.?,
        .linkage = .static,
    }).artifact("pcre2-8"));

    const lib = b.addLibrary(.{ .name = "glib-2.0", .linkage = .static, .root_module = m });
    lib.installHeader(source.path("gmodule/gmodule.h"), "gmodule.h");
    lib.installHeadersDirectory(generated.path(b, "gmodule"), "gmodule", .{});
    lib.installHeadersDirectory(source.path("glib"), "", .{});
    lib.installHeadersDirectory(source.path("glib"), "glib", .{});
    lib.installHeadersDirectory(generated.path(b, "glib"), "", .{});
    lib.installHeadersDirectory(generated.path(b, "glib"), "glib", .{});
    return lib;
}

fn buildZlib(b: *Build, options: Build.Module.CreateOptions) *Build.Step.Compile {
    const source = b.dependency("zlib", .{});
    const m = b.createModule(options);
    m.addCSourceFiles(.{ .root = source.path("."), .files = &.{
        "adler32.c", "compress.c", "crc32.c",   "deflate.c",  "gzclose.c", "gzlib.c",   "gzread.c", "gzwrite.c",
        "infback.c", "inffast.c",  "inflate.c", "inftrees.c", "trees.c",   "uncompr.c", "zutil.c",
    }, .flags = &.{ "-w", "-DHAVE_UNISTD_H", "-D_LARGEFILE64_SOURCE=1" } });
    const lib = b.addLibrary(.{ .name = "z", .linkage = .static, .root_module = m });
    lib.installHeader(source.path("zlib.h"), "zlib.h");
    lib.installHeader(source.path("zconf.h"), "zconf.h");
    return lib;
}

fn absolute(b: *Build, path: Build.Cache.Path) []const u8 {
    const name = b.fmt("{f}", .{path});
    return std.Io.Dir.cwd().realPathFileAlloc(b.graph.io, if (name.len == 0) "." else name, b.allocator) catch |err|
        std.debug.panic("{s}: {t}", .{ name, err });
}
