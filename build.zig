//! Builds Linux for x86_64 with the Zig build system instead of Kbuild.
//!
//! The kernel's makefiles stay the source of truth: build/kbuild.zig evaluates
//! them to learn which objects exist and how each one is compiled. This file
//! turns that into build steps, and spells out the parts Kbuild expresses as
//! custom rules: generated headers, the vDSO, real mode code, the staged
//! kallsyms link and the bzImage. Compiler and linker are the ones inside Zig.

const std = @import("std");
const kb = @import("build/kbuild.zig");
const wpa = @import("build/wpa.zig");
const desktop = @import("build/desktop.zig");
const git = @import("build/git.zig");
const Config = @import("build/config.zig").Config;
const mk = kb.mk;
const mem = std.mem;
const Build = std.Build;
const LazyPath = Build.LazyPath;
const Run = Build.Step.Run;

pub fn build(b: *Build) void {
    const source = b.option([]const u8, "source", "Build this kernel tree instead of the pinned release");
    const config_path = b.option([]const u8, "config", "Kernel configuration (default: .config)") orelse ".config";
    const timestamp = b.option([]const u8, "timestamp", "Build date to embed; fixed by default so builds are reproducible") orelse
        "Sun Dec 20 00:00:00 UTC 2026";
    const user_opt = b.option([]const u8, "user", "Guest username (default: user) and LINUX_COMPILE_BY");
    const compile_user = user_opt orelse "zig";
    const guest_user = user_opt orelse "user";
    const host = b.option([]const u8, "host", "Name for LINUX_COMPILE_HOST") orelse "zig";
    const qemu = b.option([]const u8, "qemu", "Use this QEMU for `zig build run` instead of building one");
    const display = b.option([]const u8, "display", "QEMU display for `zig build run` (default: vnc=127.0.0.1:0, or 'none')");
    const append = b.option([]const u8, "append", "Extra kernel command line for `zig build run` and `usb`") orelse "";

    const io = b.graph.io;
    const arena = b.allocator;
    const dep = b.dependency("linux", .{});
    const srctree = if (source) |s|
        std.Io.Dir.cwd().realPathFileAlloc(io, s, arena) catch |err| std.debug.panic("{s}: {t}", .{ s, err })
    else blk: {
        const root = dep.builder.root;
        const rel = b.fmt("{f}", .{root});
        break :blk std.Io.Dir.cwd().realPathFileAlloc(io, rel, arena) catch |err| std.debug.panic("{s}: {t}", .{ rel, err });
    };

    // $(shell) needs a directory to run in and put temporary files.
    const scratch = b.fmt("{f}", .{b.root.join(arena, ".zig-cache/kbuild") catch @panic("OOM")});
    std.Io.Dir.cwd().createDirPath(io, scratch) catch |err| std.debug.panic("{s}: {t}", .{ scratch, err });
    const objtree = std.Io.Dir.cwd().realPathFileAlloc(io, scratch, arena) catch @panic("scratch");

    const k = arena.create(Kernel) catch @panic("OOM");
    k.* = .{
        .b = b,
        .srctree = srctree,
        .objtree = objtree,
        .host = b.resolveTargetQuery(.{ .abi = .musl }),
        .kbtool = undefined,
        .config = .{},
        .shared = .{ .gpa = arena, .io = io, .environ = b.graph.arena.create(std.process.Environ.Map) catch @panic("OOM") },
        .timestamp = timestamp,
        .kbuild = undefined,
        .gen = undefined,
    };
    const empty_env: *std.process.Environ.Map = @constCast(k.shared.environ);
    empty_env.* = .init(arena);
    k.kbtool = b.addExecutable(.{
        .name = "kbtool",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/kbtool.zig"),
            .target = b.graph.host,
            .optimize = .fast,
        }),
    });

    k.release = k.kernelVersion();
    const config_file = b.root.join(arena, config_path) catch @panic("OOM");
    k.addConfigSteps(if (std.fs.path.isAbsolute(config_path)) config_path else b.pathJoin(&.{
        std.fs.path.dirname(std.fs.path.dirname(objtree).?).?, config_path,
    }));

    const config_name = if (std.fs.path.isAbsolute(config_path)) config_path else b.fmt("{f}", .{config_file});
    const config_text = std.Io.Dir.cwd().readFileAlloc(io, config_name, arena, .unlimited) catch {
        b.graph.poisonCache(); // A missing file cannot be tracked.
        const fail = b.addFail(b.fmt("no kernel configuration at {s}; run `zig build defconfig` first", .{config_path}));
        b.getInstallStep().dependOn(&fail.step);
        return;
    };
    b.dependOnFileContents(if (std.fs.path.isAbsolute(config_path)) .{ .cwd_relative = config_path } else b.path(config_path));
    k.config = .parse(arena, config_text);
    if (k.unsupported()) |message| {
        b.getInstallStep().dependOn(&b.addFail(message).step);
        return;
    }

    k.kbuild = .init(.{
        .arena = arena,
        .shared = &k.shared,
        .srctree = srctree,
        .objtree = objtree,
        .cc = b.fmt("{s} clang", .{b.graph.zig_exe}),
        .ld = b.fmt("{s} ld.lld", .{b.graph.zig_exe}),
        .auto_conf = k.config.autoConf(arena),
        .release = k.release,
        .generated = &isGenerated,
    });
    k.kbuild.walk();
    k.kbuild.visitExtra("drivers/firmware/efi/libstub");

    const image = k.buildKernel(compile_user, host);

    if (k.kbuild.tree.missing.items.len > 0) {
        const list = mem.join(arena, "\n  ", k.kbuild.tree.missing.items) catch @panic("OOM");
        b.getInstallStep().dependOn(&b.addFail(b.fmt("no rule to generate the source of:\n  {s}", .{list})).step);
        return;
    }
    // A local tree may change; the pinned release cannot.
    if (source != null) {
        for (k.shared.files.keys()) |path| if (mem.startsWith(u8, path, srctree)) b.dependOnFileContents(.{ .cwd_relative = path });
        for (k.shared.dirs.keys(), k.shared.dirs.values()) |path, entries|
            if (entries != null and mem.startsWith(u8, path, srctree)) b.dependOnDirectoryContents(.{ .cwd_relative = path });
    }

    const bundle = desktop.build(b, k.desktopTarget(), k.kbtool);
    k.addDesktopStep(bundle);
    const musl_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl, .cpu_model = .baseline });
    const git_bundle = git.build(b, musl_target);
    const zig_dep = b.dependency("zig_linux", .{});
    const cpio_tool = b.addExecutable(.{
        .name = "cpio",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/cpio.zig"),
            .target = b.graph.host,
            .optimize = .fast,
        }),
    });
    const zig_pack = b.addRunArtifact(cpio_tool);
    zig_pack.setName("pack zig initrd");
    zig_pack.addArg("zig");
    const zig_cpio = zig_pack.addOutputFileArg2("zig.cpio.gz", .{});
    zig_pack.addFileArg(zig_dep.path("zig-x86_64-linux-0.17.1/LICENSE"));

    const adwaita_icons_dep = b.dependency("adwaita_icons", .{});
    const icons_pack = b.addRunArtifact(cpio_tool);
    icons_pack.setName("pack adwaita icons");
    icons_pack.addArg("adwaita");
    const icons_cpio = icons_pack.addOutputFileArg2("adwaita-icons.cpio.gz", .{});
    icons_pack.addFileArg(adwaita_icons_dep.path("adwaita-icon-theme-49.0/index.theme"));

    k.addRunStep(image, bundle, git_bundle, cpio_tool, &.{ zig_cpio, icons_cpio }, guest_user, qemu, display, append);
    k.addUsbStep(image, bundle, git_bundle, cpio_tool, &.{ zig_cpio, icons_cpio }, guest_user, append);
}

/// Names and SHA-256 of the firmware for the Intel BE201 in Lunar Lake and Arrow
/// Lake laptops, in the newest version that this kernel and linux-firmware share.
const wifi_firmware = [_][2][]const u8{
    .{ "iwlwifi-bz-b0-fm-c0-c107.ucode", "75117e1bc7139e1aae3aff8af24a1118ad3f286e9473b547bedfde29868044d1" },
    .{ "iwlwifi-bz-b0-fm-c0.pnvm", "2da92f02418fbde8d8210eb582d9697faa222f8ee2da229e29b8a108ea5c4c5c" },
};

/// Sources and headers produced by the rules in `Kernel.generate`.
fn isGenerated(shared: *mk.Shared, arena: mem.Allocator, srctree: []const u8, rel: []const u8) bool {
    const known = [_][]const u8{
        "arch/x86/entry/vdso/vdso64/vdso64-image.c",
        "arch/x86/entry/vdso/vdso32/vdso32-image.c",
        "arch/x86/kernel/cpu/capflags.c",
        "arch/x86/boot/compressed/piggy.S",
        "drivers/tty/vt/consolemap_deftbl.c",
        "net/wireless/shipped-certs.c",
        "lib/raid/raid6/tables.c",
        "lib/raid/raid6/int1.c",
        "lib/raid/raid6/int2.c",
        "lib/raid/raid6/int4.c",
        "lib/raid/raid6/int8.c",
    };
    for (known) |n| if (mem.eql(u8, n, rel)) return true;
    const from = if (mem.endsWith(u8, rel, ".asn1.c"))
        rel[0 .. rel.len - 2]
    else
        mem.concat(arena, u8, &.{ rel, "_shipped" }) catch @panic("OOM");
    return shared.exists(std.fs.path.join(arena, &.{ srctree, from }) catch @panic("OOM"));
}

/// A directory of generated files laid out like Kbuild's object tree.
const Tree = struct {
    wf: *Build.Step.WriteFile,
    files: std.array_hash_map.String(void) = .empty,
    dirs: std.array_hash_map.String(void) = .empty,

    fn init(b: *Build) *Tree {
        const t = b.allocator.create(Tree) catch @panic("OOM");
        t.* = .{ .wf = b.addWriteFiles() };
        return t;
    }

    fn note(t: *Tree, path: []const u8) void {
        const a = t.wf.step.owner.allocator;
        t.files.put(a, path, {}) catch @panic("OOM");
        var dir = std.fs.path.dirname(path);
        while (dir) |d| : (dir = std.fs.path.dirname(d)) t.dirs.put(a, d, {}) catch @panic("OOM");
    }

    fn put(t: *Tree, path: []const u8, file: LazyPath) void {
        t.note(path);
        _ = t.wf.addCopyFile(file, path);
    }

    fn text(t: *Tree, path: []const u8, contents: []const u8) void {
        t.note(path);
        _ = t.wf.add(path, contents);
    }

    fn at(t: *Tree, path: []const u8) LazyPath {
        return t.wf.getDirectory().path(t.wf.step.owner, path);
    }

    /// Starts a new tree with everything in this one.
    fn extend(t: *Tree) *Tree {
        const new = init(t.wf.step.owner);
        for (t.files.keys()) |f| new.put(f, t.at(f));
        return new;
    }
};

const Kernel = struct {
    b: *Build,
    srctree: []const u8,
    objtree: []const u8,
    host: Build.ResolvedTarget,
    kbtool: *Build.Step.Compile,
    config: Config,
    shared: mk.Shared,
    timestamp: []const u8,
    kbuild: kb.Kbuild,
    release: []const u8 = "",
    /// Headers and sources that do not depend on compiled kernel objects.
    gen: *Tree,
    /// The part of `gen` that host tools may include.
    base: *Tree = undefined,
    objtool: ?*Build.Step.Compile = null,
    compiled: std.array_hash_map.Auto(usize, LazyPath) = .empty,

    fn src(k: *Kernel, path: []const u8) LazyPath {
        return .{ .cwd_relative = k.b.pathJoin(&.{ k.srctree, path }) };
    }

    fn exists(k: *Kernel, path: []const u8) bool {
        return k.shared.exists(k.b.pathJoin(&.{ k.srctree, path }));
    }

    fn kernelVersion(k: *Kernel) []const u8 {
        const b = k.b;
        const path = b.pathJoin(&.{ k.srctree, "Makefile" });
        const text = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .unlimited) catch |err|
            std.debug.panic("{s}: {t}", .{ path, err });
        var parts: [4][]const u8 = @splat("");
        var it = mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| for ([_][]const u8{ "VERSION", "PATCHLEVEL", "SUBLEVEL", "EXTRAVERSION" }, &parts) |name, *part| {
            if (mem.startsWith(u8, line, name) and mem.startsWith(u8, mem.trimStart(u8, line[name.len..], " "), "="))
                part.* = mem.trim(u8, line[mem.indexOfScalar(u8, line, '=').? + 1 ..], " ");
        };
        return b.fmt("{s}.{s}.{s}{s}", .{ parts[0], parts[1], parts[2], parts[3] });
    }

    /// Options whose build rules have no counterpart here.
    fn unsupported(k: *Kernel) ?[]const u8 {
        const c = k.config;
        if (!c.enabled("X86_64")) return "only x86_64 configurations are supported";
        if (!c.enabled("CC_IS_CLANG")) return "the configuration was not made for clang; run `zig build olddefconfig`";
        if (!c.enabled("KERNEL_GZIP")) return "only CONFIG_KERNEL_GZIP is supported as kernel compression";
        if (!c.enabled("KALLSYMS")) return "CONFIG_KALLSYMS is required";
        for ([_][]const u8{
            "MODVERSIONS",                    "LTO_CLANG",              "DEBUG_INFO_BTF",           "RUST",
            "MODULE_SIG",                     "TRIM_UNUSED_KSYMS",      "X86_X32_ABI",              "XEN",
            "IMA_APPRAISE_MODSIG",            "SYSTEM_REVOCATION_LIST", "BUILTIN_MODULE_RANGES",    "GENERIC_BUILTIN_DTB",
            "ARCH_WANTS_PRE_LINK_VMLINUX",    "KLP_BUILD",              "SYSTEM_EXTRA_CERTIFICATE", "EFI_SBAT",
            "FTRACE_MCOUNT_USE_RECORDMCOUNT",
        }) |name| if (c.enabled(name)) return k.b.fmt("CONFIG_{s} is not supported by this build", .{name});
        for ([_][]const u8{ "SYSTEM_TRUSTED_KEYS", "INITRAMFS_SOURCE", "SYSTEM_BLACKLIST_HASH_LIST", "CFG80211_EXTRA_REGDB_KEYDIR" }) |name|
            if (c.string(k.b.allocator, name).len > 0) return k.b.fmt("CONFIG_{s} must be empty", .{name});
        return null;
    }

    // ------------------------------------------------------------------ tools

    fn hostTool(k: *Kernel, name: []const u8, files: []const []const u8, flags: []const []const u8, includes: []const LazyPath) *Build.Step.Compile {
        const b = k.b;
        const mod = b.createModule(.{
            .target = k.host,
            .optimize = .fast,
            .link_libc = true,
            .sanitize_c = .off,
        });
        const all = mem.concat(b.allocator, []const u8, &.{ &.{ "-std=gnu11", "-w", "-D_GNU_SOURCE" }, flags }) catch @panic("OOM");
        mod.addCSourceFiles(.{ .root = k.src("."), .files = files, .flags = all });
        for (includes) |i| mod.addIncludePath(i);
        mod.addIncludePath(k.src("scripts/include"));
        return b.addExecutable(.{ .name = name, .root_module = mod, .linkage = .static });
    }

    fn tool(k: *Kernel, command: []const u8) *Run {
        const run = k.b.addRunArtifact(k.kbtool);
        run.setName(command);
        run.addArg(command);
        return run;
    }

    fn system(k: *Kernel, name: []const u8, argv: []const []const u8) *Run {
        const run = k.b.addSystemCommand(argv);
        run.setName(name);
        return run;
    }

    fn sh(k: *Kernel, script: []const u8) *Run {
        const run = k.system(k.b.fmt("GEN {s}", .{std.fs.path.basename(script)}), &.{"sh"});
        run.addFileArg(k.src(script));
        return run;
    }

    fn lld(k: *Kernel, name: []const u8, flags: []const []const u8) *Run {
        const run = k.system(k.b.fmt("LD {s}", .{name}), &.{ k.b.graph.zig_exe, "ld.lld" });
        run.addArgs(flags);
        return run;
    }

    fn buildObjtool(k: *Kernel) *Build.Step.Compile {
        const b = k.b;
        const generated = b.addWriteFiles();
        inline for (.{
            .{ "inat-tables.c", "tools/arch/x86/tools/gen-insn-attr-x86.awk", "tools/arch/x86/lib/x86-opcode-map.txt" },
            .{ "cpu-feature-names.c", "tools/arch/x86/tools/gen-cpu-feature-names-x86.awk", "tools/arch/x86/include/asm/cpufeatures.h" },
        }) |g| if (k.exists(g[1])) {
            _ = generated.addCopyFile(k.awk(g[1], g[2], g[0]), g[0]);
        };

        const flags = &[_][]const u8{ "-DBUILD_ORC", "-fomit-frame-pointer", "-D_FILE_OFFSET_BITS=64" };
        const exe = k.hostTool("objtool", &.{
            "tools/objtool/weak.c",           "tools/objtool/check.c",           "tools/objtool/special.c",
            "tools/objtool/builtin-check.c",  "tools/objtool/elf.c",             "tools/objtool/klp-symid.c",
            "tools/objtool/objtool.c",        "tools/objtool/orc_gen.c",         "tools/objtool/orc_dump.c",
            "tools/objtool/signal.c",         "tools/objtool/arch/x86/decode.c", "tools/objtool/arch/x86/special.c",
            "tools/objtool/arch/x86/orc.c",   "tools/lib/string.c",              "tools/lib/ctype.c",
            "tools/lib/str_error_r.c",        "tools/lib/rbtree.c",              "tools/lib/subcmd/exec-cmd.c",
            "tools/lib/subcmd/help.c",        "tools/lib/subcmd/pager.c",        "tools/lib/subcmd/parse-options.c",
            "tools/lib/subcmd/run-command.c", "tools/lib/subcmd/sigchain.c",     "tools/lib/subcmd/subcmd-config.c",
        }, flags, &.{
            k.src("tools/include"),               k.src("tools/include/uapi"),
            k.src("tools/arch/x86/include/uapi"), k.src("tools/arch/x86/include"),
            k.src("tools/objtool/include"),       k.src("tools/objtool/arch/x86/include"),
            k.src("tools/lib"),                   generated.getDirectory(),
        });
        const elf = k.buildLibelf();
        exe.root_module.linkLibrary(elf);
        exe.root_module.addIncludePath(b.dependency("elfutils", .{}).path("libelf"));
        return exe;
    }

    fn buildLibelf(k: *Kernel) *Build.Step.Compile {
        const b = k.b;
        const dep = b.dependency("elfutils", .{});
        const mod = b.createModule(.{
            .target = k.host,
            .optimize = .fast,
            .link_libc = true,
            .sanitize_c = .off,
        });
        const root = dep.builder.root;
        const dir = std.Io.Dir.cwd().openDir(b.graph.io, b.fmt("{f}", .{root.join(b.allocator, "libelf") catch @panic("OOM")}), .{ .iterate = true }) catch |err|
            std.debug.panic("elfutils: {t}", .{err});
        var files: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(b.graph.io) catch null) |e| {
            // Compressed sections would need zlib and zstd; objtool never sees any.
            const skip = [_][]const u8{ "nlist.c", "elf_compress.c", "elf_compress_gnu.c" };
            if (!mem.endsWith(u8, e.name, ".c")) continue;
            for (skip) |s| {
                if (mem.eql(u8, e.name, s)) break;
            } else files.append(b.allocator, b.dupe(e.name)) catch @panic("OOM");
        }
        mem.sort([]const u8, files.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return mem.lessThan(u8, x, y);
            }
        }.lt);
        const flags = &[_][]const u8{ "-std=gnu11", "-w", "-DHAVE_CONFIG_H", "-D_GNU_SOURCE", "-D_FILE_OFFSET_BITS=64" };
        mod.addCSourceFiles(.{ .root = dep.path("libelf"), .files = files.items, .flags = flags });
        mod.addCSourceFiles(.{ .root = dep.path("lib"), .files = &.{"eu-search.c"}, .flags = flags });
        mod.addObject(b.addObject(.{ .name = "no_compress", .root_module = b.createModule(.{
            .root_source_file = b.path("tools/no_compress.zig"),
            .target = k.host,
            .optimize = .fast,
        }) }));
        // What configure would find with musl and no compression libraries.
        const config = b.addWriteFiles();
        _ = config.add("config.h",
            \\#define PACKAGE "elfutils"
            \\#define PACKAGE_NAME "elfutils"
            \\#define PACKAGE_VERSION "0.195"
            \\#define HAVE_VISIBILITY 1
            \\#define HAVE_FALLTHROUGH 1
            \\#define HAVE_MREMAP 1
            \\#define HAVE_DECL_MEMPCPY 1
            \\#define HAVE_DECL_MEMRCHR 1
            \\#define HAVE_DECL_POWEROF2 1
            \\#define HAVE_DECL_RAWMEMCHR 0
            \\#define HAVE_DECL_REALLOCARRAY 1
            \\#define HAVE_ERR_H 1
            \\#include <eu-config.h>
            \\
        );
        mod.addIncludePath(config.getDirectory());
        mod.addIncludePath(dep.path("libelf"));
        mod.addIncludePath(dep.path("lib"));
        return b.addLibrary(.{ .name = "elf", .root_module = mod, .linkage = .static });
    }

    // ----------------------------------------------------------- configuration

    fn addConfigSteps(k: *Kernel, config: []const u8) void {
        const b = k.b;
        const conf = k.hostTool("conf", &.{
            "scripts/kconfig/conf.c", "scripts/kconfig/confdata.c",   "scripts/kconfig/expr.c",
            "scripts/kconfig/menu.c", "scripts/kconfig/preprocess.c", "scripts/kconfig/symbol.c",
            "scripts/kconfig/util.c",
        }, &.{}, &.{k.src("scripts/kconfig")});
        // The language parser, which is flex and bison input in the kernel.
        const headers = b.addTranslateC(.{
            .root_source_file = b.addWriteFiles().add("kconfig.h",
                \\#include <stdio.h>
                \\#include <stdlib.h>
                \\#include "lkc.h"
                \\#include "internal.h"
                \\#include "preprocess.h"
                \\
            ),
            .target = k.host,
            .optimize = .fast,
        });
        headers.addIncludePath(k.src("scripts/kconfig"));
        headers.addIncludePath(k.src("scripts/include"));
        const parser = b.createModule(.{
            .root_source_file = b.path("tools/kconfig.zig"),
            .target = k.host,
            .optimize = .safe,
            .link_libc = true,
        });
        parser.addImport("c", headers.createModule());
        conf.root_module.addObject(b.addObject(.{ .name = "kconfig", .root_module = parser }));
        for ([_][3][]const u8{
            .{ "defconfig", "--defconfig=arch/x86/configs/x86_64_defconfig", "Write .config with the x86_64 defaults" },
            .{ "olddefconfig", "--olddefconfig", "Complete .config after editing it" },
            .{ "oldconfig", "--oldconfig", "Complete .config, asking about new options" },
            .{ "allnoconfig", "--allnoconfig", "Write .config with as little as possible" },
        }) |s| {
            const run = b.addRunArtifact(conf);
            run.setName(s[0]);
            run.addArgs(&.{ s[1], "Kconfig" });
            run.setCwd(.{ .cwd_relative = k.objtree });
            const zig = b.graph.zig_exe;
            for ([_][2][]const u8{
                .{ "srctree", k.srctree },
                .{ "KCONFIG_CONFIG", config },
                .{ "ARCH", "x86" },
                .{ "SRCARCH", "x86" },
                .{ "KERNELVERSION", k.release },
                .{ "CC", b.fmt("{s} clang", .{zig}) },
                .{ "CLANG_FLAGS", "--target=x86_64-linux-gnu -fintegrated-as -Werror=unknown-warning-option -Werror=ignored-optimization-argument -Werror=option-ignored -Werror=unused-command-line-argument" },
                .{ "HOSTCC", b.fmt("{s} cc", .{zig}) },
                .{ "HOSTCXX", b.fmt("{s} c++", .{zig}) },
                .{ "LD", b.fmt("{s} ld.lld", .{zig}) },
                .{ "AR", b.fmt("{s} ar", .{zig}) },
                .{ "NM", "false" },
                .{ "OBJCOPY", "false" },
                .{ "PAHOLE", "false" },
                .{ "RUSTC", "false" },
                .{ "BINDGEN", "false" },
                .{ "CONFIG_SHELL", "sh" },
                .{ "CC_VERSION_TEXT", mem.trim(u8, mem.sliceTo(b.run(&.{ zig, "clang", "--version" }), '\n'), " ") },
                .{ "RUSTC_VERSION_TEXT", "" },
                .{ "PAHOLE_VERSION", "0" },
            }) |e| run.setEnvironmentVariable(e[0], e[1]);
            run.stdio = .inherit;
            b.step(s[0], s[2]).dependOn(&run.step);
        }
    }

    // --------------------------------------------------------------- compiling

    /// Adds kernel compiler flags, pointing object tree paths at `trees`.
    fn addFlags(k: *Kernel, run: *Run, flags: []const []const u8, trees: []const *Tree) void {
        _ = k;
        var i: usize = 0;
        while (i < flags.len) : (i += 1) {
            const f = flags[i];
            const is_include = mem.eql(u8, f, "-include");
            if (!is_include and !mem.startsWith(u8, f, "-I")) {
                run.addArg(f);
                continue;
            }
            var path = f[2..];
            if (is_include or path.len == 0) {
                i += 1;
                path = flags[i];
            }
            if (std.fs.path.isAbsolute(path)) {
                run.addArgs(&.{ if (is_include) "-include" else "-I", path });
                continue;
            }
            while (mem.startsWith(u8, path, "./")) path = path[2..];
            path = mem.trimEnd(u8, path, "/");
            for (trees) |t| {
                if (is_include) {
                    if (!t.files.contains(path)) continue;
                    run.addArg("-include");
                    run.addFileArg(t.at(path));
                    break;
                } else if (t.dirs.contains(path)) run.addDirectoryArg2(t.at(path), .{ .prefix = "-I" });
            } else if (is_include) std.debug.panic("nothing generates {s}", .{path});
        }
    }

    const Source = union(enum) {
        /// Relative to the kernel tree.
        tree: []const u8,
        generated: LazyPath,
    };

    fn clang(k: *Kernel, name: []const u8, flags: []const []const u8, mode: []const []const u8, source: Source, out: []const u8, trees: []const *Tree) LazyPath {
        const run = k.system(name, &.{ k.b.graph.zig_exe, "clang" });
        k.addFlags(run, flags, trees);
        // .incbin paths in assembly are relative to the object tree.
        if (source == .tree and mem.endsWith(u8, source.tree, ".S")) for (trees) |t|
            run.addDirectoryArg2(t.wf.getDirectory(), .{ .prefix = "-I" });
        run.addArgs(&.{ "-MMD", "-MF" });
        _ = run.addDepFileOutputArg2(k.b.fmt("{s}.d", .{out}), .{});
        run.addArgs(mode);
        run.addArg("-o");
        const result = run.addOutputFileArg2(out, .{});
        switch (source) {
            // Absolute, because the flags map this prefix away in __FILE__.
            .tree => |p| run.addArg(k.b.pathJoin(&.{ k.srctree, p })),
            .generated => |p| run.addFileArg(p),
        }
        return result;
    }

    fn runObjtool(k: *Kernel, args: []const []const u8, input: LazyPath, out: []const u8) LazyPath {
        const run = k.b.addRunArtifact(k.kbtool);
        run.setName(k.b.fmt("OBJTOOL {s}", .{out}));
        run.addArg("inplace");
        run.addFileArg(input);
        const result = run.addOutputFileArg2(out, .{});
        run.addArtifactArg2(k.objtool.?, .{});
        run.addArgs(args);
        return result;
    }

    /// The compiled object with the given index in the Kbuild tree.
    fn object(k: *Kernel, index: usize, extra: []const *Tree) LazyPath {
        const b = k.b;
        if (k.compiled.get(index)) |p| return p;
        const o = k.kbuild.tree.objects.items[index];
        const base = std.fs.path.basename(o.stem);
        const result = if (o.objcopy) |args| blk: {
            const input = k.object(k.kbuild.tree.by_stem.get(o.source).?, extra);
            const prefix = "--prefix-symbols=";
            if (args.len == 1 and mem.startsWith(u8, args[0], prefix)) {
                const run = k.tool("prefix-symbols");
                run.addArg(args[0][prefix.len..]);
                run.addFileArg(input);
                break :blk run.addOutputFileArg2(b.fmt("{s}.o", .{base}), .{});
            }
            const run = k.tool("stubcopy");
            run.addFileArg(input);
            const out = run.addOutputFileArg2(b.fmt("{s}.o", .{base}), .{});
            const remove = "--remove-section=";
            for (args) |a| {
                if (!mem.startsWith(u8, a, remove)) std.debug.panic("{s}: objcopy {s} is not supported", .{ o.stem, a });
                run.addArg(a[remove.len..]);
            }
            break :blk out;
        } else blk: {
            const trees = mem.concat(b.allocator, *Tree, &.{ extra, &.{k.gen} }) catch @panic("OOM");
            const source: Source = if (k.exists(o.source)) .{ .tree = o.source } else for (trees) |t| {
                if (t.files.contains(o.source)) break .{ .generated = t.at(o.source) };
            } else std.debug.panic("nothing generates {s}", .{o.source});
            const name = b.fmt("{s} {s}.o", .{ if (o.lang == .c) "CC" else "AS", o.stem });
            const out = k.clang(name, o.flags, &.{"-c"}, source, b.fmt("{s}.o", .{base}), trees);
            break :blk if (o.objtool.len > 0) k.runObjtool(o.objtool, out, b.fmt("{s}.o", .{base})) else out;
        };
        k.compiled.put(b.allocator, index, result) catch @panic("OOM");
        return result;
    }

    fn addObjects(k: *Kernel, run: *Run, list: []const usize, extra: []const *Tree) void {
        for (list) |i| run.addFileArg(k.object(i, extra));
    }

    /// Preprocesses a linker script.
    fn linkerScript(k: *Kernel, m: *mk.Make, path: []const u8, trees: []const *Tree) LazyPath {
        const flags = k.kbuild.argsFor(m, path, "cpp_flags");
        return k.clang(
            k.b.fmt("LDS {s}", .{path}),
            flags,
            &.{ "-E", "-P", "-Ux86_64", "-Ux86", "-D__ASSEMBLY__", "-DLINKER_SCRIPT", "-x", "assembler-with-cpp" },
            .{ .tree = k.b.fmt("{s}.S", .{path}) },
            std.fs.path.basename(path),
            trees,
        );
    }

    // -------------------------------------------------------------- generating

    fn awk(k: *Kernel, script: []const u8, input: []const u8, out: []const u8) LazyPath {
        const run = k.system(k.b.fmt("GEN {s}", .{out}), &.{ "awk", "-f" });
        run.addFileArg(k.src(script));
        run.addFileArg(k.src(input));
        return run.captureStdOut(.{ .basename = out });
    }

    /// Runs a host tool that prints a file, or takes the output as argument.
    fn printed(k: *Kernel, exe: *Build.Step.Compile, inputs: []const LazyPath, out: []const u8) LazyPath {
        const run = k.b.addRunArtifact(exe);
        for (inputs) |i| run.addFileArg(i);
        return run.captureStdOut(.{ .basename = out });
    }

    /// Compiles a file of `->NAME value` markers and turns it into a header.
    fn offsetsHeader(k: *Kernel, m: *mk.Make, stem: []const u8, guard: []const u8, out: []const u8, trees: []const *Tree) LazyPath {
        const dir = m.get("obj");
        const target = if (mem.eql(u8, dir, ".")) k.b.fmt("./{s}.s", .{stem}) else k.b.fmt("{s}.s", .{stem});
        const flags = k.kbuild.argsFor(m, target, "c_flags");
        const assembly = k.clang(k.b.fmt("CC {s}.s", .{stem}), flags, &.{ "-fverbose-asm", "-S" }, .{
            .tree = k.b.fmt("{s}.c", .{stem}),
        }, k.b.fmt("{s}.s", .{std.fs.path.basename(stem)}), trees);
        const run = k.tool("offsets");
        run.addArg(guard);
        run.addFileArg(assembly);
        return run.addOutputFileArg2(out, .{});
    }

    fn syscallHeader(k: *Kernel, script: []const u8, args: []const []const u8, table: []const u8, out: []const u8) LazyPath {
        const run = k.sh(script);
        run.addArgs(args);
        run.addFileArg(k.src(table));
        return run.addOutputFileArg2(out, .{});
    }

    /// `make prepare`: every header other code includes.
    fn prepare(k: *Kernel, user: []const u8, build_host: []const u8) void {
        const b = k.b;
        const a = b.allocator;
        const c = k.config;
        const t = Tree.init(b);
        k.base = t;
        t.text("lib/crc/.keep", ""); // Makes "../../include/generated" resolve.

        t.text("include/generated/autoconf.h", c.autoconfHeader(a));
        t.text("include/generated/utsrelease.h", b.fmt("#define UTS_RELEASE \"{s}\"\n", .{k.release}));
        const lld_version = std.fmt.parseInt(u32, c.string(a, "LLD_VERSION"), 10) catch 0;
        t.text("include/generated/compile.h", b.fmt(
            \\#define UTS_MACHINE "x86_64"
            \\#define LINUX_COMPILE_BY "{s}"
            \\#define LINUX_COMPILE_HOST "{s}"
            \\#define LINUX_COMPILER "{s}, LLD {d}.{d}.{d}"
            \\
        , .{
            user,                build_host,              c.string(a, "CC_VERSION_TEXT"),
            lld_version / 10000, lld_version / 100 % 100, lld_version % 100,
        }));
        var version: [3]u32 = @splat(0);
        var it = mem.splitScalar(u8, k.release, '.');
        for (&version) |*v| v.* = std.fmt.parseInt(u32, mem.sliceTo(it.next() orelse "0", '-'), 10) catch 0;
        t.text("include/generated/uapi/linux/version.h", b.fmt(
            \\#define LINUX_VERSION_CODE {d}
            \\#define KERNEL_VERSION(a,b,c) (((a) << 16) + ((b) << 8) + ((c) > 255 ? 255 : (c)))
            \\#define LINUX_VERSION_MAJOR {d}
            \\#define LINUX_VERSION_PATCHLEVEL {d}
            \\#define LINUX_VERSION_SUBLEVEL {d}
            \\
        , .{ version[0] * 65536 + version[1] * 256 + @min(version[2], 255), version[0], version[1], version[2] }));
        {
            const run = k.tool("timeconst");
            run.addArg(c.string(a, "HZ"));
            t.put("include/generated/timeconst.h", run.addOutputFileArg2("timeconst.h", .{}));
        }

        // Wrappers for headers the architecture takes from asm-generic.
        const asm_dir = "arch/x86/include/generated/asm";
        const uapi_dir = "arch/x86/include/generated/uapi/asm";
        for ([_][2][]const u8{ .{ asm_dir, "include/asm-generic" }, .{ uapi_dir, "include/uapi/asm-generic" } }) |d|
            for (k.kbuild.genericHeaders(d[0], d[1])) |path|
                t.text(path, b.fmt("#include <asm-generic/{s}>\n", .{path[d[0].len + 1 ..]}));

        const table32 = "arch/x86/entry/syscalls/syscall_32.tbl";
        const table64 = "arch/x86/entry/syscalls/syscall_64.tbl";
        const hdr = "scripts/syscallhdr.sh";
        const tbl = "scripts/syscalltbl.sh";
        t.put(uapi_dir ++ "/unistd_32.h", k.syscallHeader(hdr, &.{ "--abis", "i386", "--emit-nr" }, table32, "unistd_32.h"));
        t.put(uapi_dir ++ "/unistd_64.h", k.syscallHeader(hdr, &.{ "--abis", "common,64", "--emit-nr" }, table64, "unistd_64.h"));
        t.put(uapi_dir ++ "/unistd_x32.h", k.syscallHeader(hdr, &.{ "--abis", "common,x32", "--emit-nr", "--offset", "__X32_SYSCALL_BIT" }, table64, "unistd_x32.h"));
        t.put(asm_dir ++ "/unistd_32_ia32.h", k.syscallHeader(hdr, &.{ "--abis", "i386", "--emit-nr", "--prefix", "ia32_" }, table32, "unistd_32_ia32.h"));
        t.put(asm_dir ++ "/unistd_64_x32.h", k.syscallHeader(hdr, &.{ "--abis", "x32", "--emit-nr", "--prefix", "x32_" }, table64, "unistd_64_x32.h"));
        t.put(asm_dir ++ "/syscalls_32.h", k.syscallHeader(tbl, &.{ "--abis", "i386" }, table32, "syscalls_32.h"));
        t.put(asm_dir ++ "/syscalls_64.h", k.syscallHeader(tbl, &.{ "--abis", "common,64" }, table64, "syscalls_64.h"));

        {
            const conf = b.addWriteFiles().add("config", c.autoConf(a));
            const run = k.system("GEN cpufeaturemasks.h", &.{ "awk", "-f" });
            run.addFileArg(k.src("arch/x86/tools/cpufeaturemasks.awk"));
            run.addFileArg(k.src("arch/x86/include/asm/cpufeatures.h"));
            run.addFileArg(conf);
            t.put(asm_dir ++ "/cpufeaturemasks.h", run.captureStdOut(.{ .basename = "cpufeaturemasks.h" }));
        }
        if (c.enabled("UNWINDER_ORC")) {
            const run = k.sh("scripts/orc_hash.sh");
            run.setStdIn(.{ .lazy_path = k.src("arch/x86/include/asm/orc_types.h") });
            t.put(asm_dir ++ "/orc_hash.h", run.captureStdOut(.{ .basename = "orc_hash.h" }));
        }

        // Constants the compiler has to compute, each needing the previous ones.
        var m = k.kbuild.enter(&k.kbuild.top, ".", a);
        const t1 = t.extend();
        t1.put("include/generated/bounds.h", k.offsetsHeader(&m, "kernel/bounds", "__LINUX_BOUNDS_H__", "bounds.h", &.{t}));
        const t2 = t1.extend();
        t2.put("include/generated/asm-offsets.h", k.offsetsHeader(&m, "arch/x86/kernel/asm-offsets", "__ASM_OFFSETS_H__", "asm-offsets.h", &.{t1}));
        const t3 = t2.extend();
        if (k.exists("kernel/sched/rq-offsets.c"))
            t3.put("include/generated/rq-offsets.h", k.offsetsHeader(&m, "kernel/sched/rq-offsets", "__RQ_OFFSETS_H__", "rq-offsets.h", &.{t2}));
        k.gen = t3;
        k.generate(t3);
    }

    /// Sources and private headers generated for single directories.
    fn generate(k: *Kernel, t: *Tree) void {
        const b = k.b;
        const c = k.config;
        const objects = &k.kbuild.tree.by_stem;

        {
            const run = k.sh("arch/x86/kernel/cpu/mkcapflags.sh");
            const out = run.addOutputFileArg2("capflags.c", .{});
            run.addFileArg(k.src("arch/x86/include/asm/cpufeatures.h"));
            run.addFileArg(k.src("arch/x86/include/asm/vmxfeatures.h"));
            t.put("arch/x86/kernel/cpu/capflags.c", out);
        }
        t.put("arch/x86/lib/inat-tables.c", k.awk("arch/x86/tools/gen-insn-attr-x86.awk", "arch/x86/lib/x86-opcode-map.txt", "inat-tables.c"));
        // Lets `../kernel/cpu/capflags.c` and `../voffset.h` resolve.
        t.text("arch/x86/boot/.keep", "");
        t.text("arch/x86/boot/compressed/.keep", "");

        if (objects.contains("lib/oid_registry")) {
            const run = k.tool("oid-registry");
            run.addFileArg(k.src("include/linux/oid_registry.h"));
            t.put("lib/oid_registry_data.c", run.addOutputFileArg2("oid_registry_data.c", .{}));
        }
        for ([_][3][]const u8{
            .{ "lib/crc/crc32-main", "gen_crc32table", "crc32table.h" },
            .{ "lib/crc/crc64-main", "gen_crc64table", "crc64table.h" },
        }) |g| if (objects.contains(g[0])) {
            const exe = k.hostTool(g[1], &.{b.fmt("lib/crc/{s}.c", .{g[1]})}, &.{}, &.{ k.src("lib/crc"), k.base.at("lib/crc") });
            t.put(b.fmt("lib/crc/{s}", .{g[2]}), k.printed(exe, &.{}, g[2]));
        };
        if (objects.contains("lib/raid/raid6/int1")) {
            const exe = k.hostTool("mktables", &.{"lib/raid/raid6/mktables.c"}, &.{}, &.{});
            t.put("lib/raid/raid6/tables.c", k.printed(exe, &.{}, "tables.c"));
            for ([_][]const u8{ "1", "2", "4", "8" }) |n| {
                const run = k.system("UNROLL int.uc", &.{ "awk", "-v", b.fmt("N={s}", .{n}), "-f" });
                run.addFileArg(k.src("lib/raid/raid6/unroll.awk"));
                run.setStdIn(.{ .lazy_path = k.src("lib/raid/raid6/int.uc") });
                const name = b.fmt("int{s}.c", .{n});
                t.put(b.fmt("lib/raid/raid6/{s}", .{name}), run.captureStdOut(.{ .basename = name }));
            }
        }

        var asn1: ?*Build.Step.Compile = null;
        for (k.kbuild.tree.objects.items) |o| {
            if (k.exists(o.source) or o.objcopy != null) continue;
            if (mem.endsWith(u8, o.source, ".asn1.c")) {
                asn1 = asn1 orelse k.hostTool("asn1_compiler", &.{"scripts/asn1_compiler.c"}, &.{}, &.{k.src("include")});
                const run = b.addRunArtifact(asn1.?);
                const grammar = o.source[0 .. o.source.len - 2];
                const base = std.fs.path.basename(grammar);
                run.addFileArg(k.src(grammar));
                t.put(o.source, run.addOutputFileArg2(b.fmt("{s}.c", .{base}), .{}));
                t.put(b.fmt("{s}.h", .{grammar}), run.addOutputFileArg2(b.fmt("{s}.h", .{base}), .{}));
            } else {
                const shipped = b.fmt("{s}_shipped", .{o.source});
                if (k.exists(shipped)) t.put(o.source, k.src(shipped));
            }
        }

        for ([_][]const u8{ "ucs_width_table.h", "ucs_recompose_table.h", "ucs_fallback_table.h" }) |h| {
            const path = b.fmt("drivers/tty/vt/{s}", .{h});
            const shipped = b.fmt("{s}_shipped", .{path});
            if (k.exists(shipped)) t.put(path, k.src(shipped));
        }
        if (objects.contains("drivers/tty/vt/consolemap_deftbl")) {
            const exe = k.hostTool("conmakehash", &.{"drivers/tty/vt/conmakehash.c"}, &.{}, &.{});
            t.put("drivers/tty/vt/consolemap_deftbl.c", k.printed(exe, &.{k.src("drivers/tty/vt/cp437.uni")}, "consolemap_deftbl.c"));
        }
        if (objects.contains("net/wireless/shipped-certs")) {
            const run = k.tool("regdb-certs");
            t.put("net/wireless/shipped-certs.c", run.addOutputFileArg2("shipped-certs.c", .{}));
            var m = k.kbuild.enter(&k.kbuild.top, "net/wireless", b.allocator);
            for (mk.split(b.allocator, m.expand("$(sort $(wildcard $(src)/certs/*.hex))"))) |f| run.addFileArg(.{ .cwd_relative = f });
        }
        if (objects.contains("drivers/scsi/scsi_sysfs")) {
            const run = k.system("GEN scsi_devinfo_tbl.c", &.{ "sed", "-n", "s/.*define *BLIST_\\([A-Z0-9_]*\\) *.*/BLIST_FLAG_NAME(\\1),/p" });
            run.addFileArg(k.src("include/scsi/scsi_devinfo.h"));
            t.put("drivers/scsi/scsi_devinfo_tbl.c", run.captureStdOut(.{ .basename = "scsi_devinfo_tbl.c" }));
        }
        if (c.enabled("SECURITY_SELINUX")) {
            const exe = k.hostTool("genheaders", &.{"security/selinux/genheaders.c"}, &.{}, &.{k.src("security/selinux/include")});
            const run = b.addRunArtifact(exe);
            t.put("security/selinux/flask.h", run.addOutputFileArg2("flask.h", .{}));
            t.put("security/selinux/av_permissions.h", run.addOutputFileArg2("av_permissions.h", .{}));
        }

        // Empty key material: `unsupported` rejects configurations with keys.
        t.text("certs/x509_certificate_list", "");
        t.text("certs/signing_key.x509", "");
        t.text("certs/blacklist_hash_list", "NULL\n");

        if (c.enabled("BLK_DEV_INITRD")) {
            const run = b.addRunArtifact(k.genInitCpio());
            run.addArgs(&.{ "-t", "0", "-o" });
            t.put("usr/initramfs_inc_data", run.addOutputFileArg2("initramfs_inc_data", .{}));
            run.addFileArg(k.src("usr/default_cpio_list"));
        }

        const uts = b.fmt("#define UTS_VERSION \"{s}\"\n", .{k.utsVersion()});
        t.text("init/utsversion-tmp.h", uts);
        t.text("include/generated/utsversion.h", uts);
    }

    fn genInitCpio(k: *Kernel) *Build.Step.Compile {
        return k.hostTool("gen_init_cpio", &.{"scripts/gen_init_cpio.c"}, &.{}, &.{});
    }

    fn utsVersion(k: *Kernel) []const u8 {
        const c = k.config;
        const preempt = if (c.enabled("PREEMPT_RT"))
            " PREEMPT_RT"
        else if (c.enabled("PREEMPT_DYNAMIC"))
            " PREEMPT_DYNAMIC"
        else if (c.enabled("PREEMPT_BUILD"))
            " PREEMPT"
        else
            "";
        const all = k.b.fmt("#1{s}{s} {s}", .{ if (c.enabled("SMP")) " SMP" else "", preempt, k.timestamp });
        return all[0..@min(all.len, 64)];
    }

    // ----------------------------------------------------------------- linking

    const Image = struct { bzimage: LazyPath };

    fn buildKernel(k: *Kernel, user: []const u8, build_host: []const u8) Image {
        const b = k.b;
        const c = k.config;
        if (c.enabled("OBJTOOL")) k.objtool = k.buildObjtool();
        k.prepare(user, build_host);

        const relocs = k.hostTool("relocs", &.{
            "arch/x86/tools/relocs_32.c", "arch/x86/tools/relocs_64.c", "arch/x86/tools/relocs_common.c",
        }, &.{}, &.{ k.src("tools/include"), k.src("arch/x86/tools") });

        const images = Tree.init(b);
        k.buildVdso(images, "64", "arch/x86/entry/vdso/vdso64");
        if (c.enabled("COMPAT_32")) k.buildVdso(images, "32", "arch/x86/entry/vdso/vdso32");
        k.buildRealmode(images, relocs);

        const vmlinux_o = k.linkVmlinuxObject(images);
        const post = k.modpost(vmlinux_o, images);
        const vmlinux = k.linkVmlinux(vmlinux_o, post);
        const bzimage = k.buildBzImage(vmlinux.file, relocs);

        const stripped = k.tool("strip");
        stripped.addFileArg(vmlinux.file);
        const vmlinux_out = stripped.addOutputFileArg2("vmlinux", .{});
        stripped.addArgs(&.{ "sections", ".modinfo", ".rel*" });

        const info = k.tool("modinfo");
        info.addFileArg(vmlinux.file);
        const modinfo = info.addOutputFileArg2("modules.builtin.modinfo", .{});
        const builtin = info.addOutputFileArg2("modules.builtin", .{});

        const install = b.getInstallStep();
        const modules = b.fmt("lib/modules/{s}", .{k.release});
        for ([_]struct { LazyPath, []const u8 }{
            .{ bzimage, "boot/bzImage" },
            .{ vmlinux_out, "boot/vmlinux" },
            .{ vmlinux.map, "boot/System.map" },
            .{ b.addWriteFiles().add("config", k.configText()), "boot/config" },
            .{ modinfo, b.fmt("{s}/modules.builtin.modinfo", .{modules}) },
            .{ builtin, b.fmt("{s}/modules.builtin", .{modules}) },
        }) |f| install.dependOn(&b.addInstallFile(f[0], f[1]).step);
        k.linkModules(post, modules);
        return .{ .bzimage = bzimage };
    }

    fn configText(k: *Kernel) []const u8 {
        const a = k.b.allocator;
        var out: std.ArrayList(u8) = .empty;
        for (k.config.values.keys(), k.config.values.values()) |name, v|
            out.print(a, "CONFIG_{s}={s}\n", .{ name, v }) catch @panic("OOM");
        return out.items;
    }

    fn buildVdso(k: *Kernel, images: *Tree, bits: []const u8, dir: []const u8) void {
        const b = k.b;
        var m = k.kbuild.enter(&k.kbuild.top, dir, b.allocator);
        const objs = k.kbuild.objects(&m, m.words("vobjs-y"));
        const lds = k.linkerScript(&m, b.fmt("{s}/vdso{s}.lds", .{ dir, bits }), &.{k.gen});

        const link = k.lld(b.fmt("vdso{s}.so.dbg", .{bits}), &.{"-o"});
        const dbg = link.addOutputFileArg2("vdso.so.dbg", .{});
        link.addArgs(m.words("VDSO_LDFLAGS"));
        link.addArgs(m.words(b.fmt("VDSO_LDFLAGS_{s}", .{bits})));
        link.addArg("-T");
        link.addFileArg(lds);
        k.addObjects(link, objs, &.{});

        const strip = k.tool("strip");
        strip.addFileArg(dbg);
        const so = strip.addOutputFileArg2("vdso.so", .{});
        strip.addArgs(&.{ "all", "__ex_table" });

        const vdso2c = k.hostTool("vdso2c", &.{"arch/x86/tools/vdso2c.c"}, &.{}, &.{
            k.src("tools/include"), k.src("include/uapi"), k.src("arch/x86/include/uapi"),
        });
        const run = b.addRunArtifact(vdso2c);
        run.addFileArg(dbg);
        run.addFileArg(so);
        const name = b.fmt("vdso{s}-image.c", .{bits});
        images.put(b.fmt("{s}/{s}", .{ dir, name }), run.addOutputFileArg2(name, .{}));
    }

    fn buildRealmode(k: *Kernel, images: *Tree, relocs: *Build.Step.Compile) void {
        const b = k.b;
        const dir = "arch/x86/realmode/rm";
        var parent = k.kbuild.enter(&k.kbuild.top, "arch/x86/realmode", b.allocator);
        var m = k.kbuild.enter(&parent, dir, b.allocator);
        const objs = k.kbuild.objects(&m, m.words("REALMODE_OBJS"));

        const symbols = k.tool("pasyms");
        const tree = Tree.init(b);
        tree.put(dir ++ "/pasyms.h", symbols.addOutputFileArg2("pasyms.h", .{}));
        k.addObjects(symbols, objs, &.{});
        const lds = k.linkerScript(&m, dir ++ "/realmode.lds", &.{ tree, k.gen });

        const link = k.lld("realmode.elf", k.kbuild.argsFor(&m, dir ++ "/realmode.elf", "ld_flags"));
        link.addFileArg(lds);
        k.addObjects(link, objs, &.{});
        link.addArg("-o");
        const elf = link.addOutputFileArg2("realmode.elf", .{});

        const run = b.addRunArtifact(relocs);
        run.addArg("--realmode");
        run.addFileArg(elf);
        images.put(dir ++ "/realmode.relocs", run.captureStdOut(.{ .basename = "realmode.relocs" }));

        const bin = k.tool("binary");
        bin.addFileArg(elf);
        images.put(dir ++ "/realmode.bin", bin.addOutputFileArg2("realmode.bin", .{}));
    }

    /// Everything built in, linked into one relocatable file and checked by objtool.
    fn linkVmlinuxObject(k: *Kernel, images: *Tree) LazyPath {
        const tree = &k.kbuild.tree;
        const link = k.lld("vmlinux.o", k.kbuild.top.words("KBUILD_LDFLAGS"));
        link.addArgs(&.{ "-r", "-o" });
        const out = link.addOutputFileArg2("vmlinux.o", .{});
        k.addObjects(link, tree.builtin.items, &.{images});
        for (k.kbuild.top.words("KBUILD_VMLINUX_OBJS")) |path| {
            if (mem.eql(u8, path, "built-in.a")) continue;
            const lib = tree.library(std.fs.path.dirname(path).?) orelse continue;
            k.addObjects(link, lib.objects, &.{images});
        }
        if (k.kbuild.top.words("KBUILD_VMLINUX_LIBS").len > 0) @panic("KBUILD_VMLINUX_LIBS is not supported");
        const args = k.kbuild.vmlinuxObjtool() orelse return out;
        return k.runObjtool(args, out, "vmlinux.o");
    }

    /// The compiled constant tables of /proc/kallsyms for a linked kernel.
    fn kallsyms(k: *Kernel, exe: *Build.Step.Compile, pass: usize, input: ?LazyPath) struct { object: LazyPath, map: ?LazyPath } {
        const b = k.b;
        const run = k.tool("kallsyms");
        run.setName(b.fmt("KSYMS pass {d}", .{pass}));
        const assembly = run.addOutputFileArg2("kallsyms.S", .{});
        const data = run.addOutputFileArg2("kallsyms.bin", .{});
        run.addArtifactArg2(exe, .{});
        const map: ?LazyPath = if (input != null) run.addOutputFileArg2("System.map", .{ .prefix = "--sysmap=" }) else null;
        if (k.config.enabled("KALLSYMS_ALL")) run.addArg("--all-symbols");
        if (k.config.enabled("64BIT")) run.addArg("--pc-relative");
        run.addFileArg(input orelse b.addWriteFiles().add("empty.syms", ""));

        var flags: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "NOSTDINC_FLAGS", "LINUXINCLUDE", "KBUILD_CPPFLAGS", "KBUILD_AFLAGS", "KBUILD_AFLAGS_KERNEL" }) |name|
            flags.appendSlice(b.allocator, mk.shellSplit(b.allocator, k.kbuild.top.get(name))) catch @panic("OOM");
        const cc = k.system(b.fmt("AS kallsyms pass {d}", .{pass}), &.{ b.graph.zig_exe, "clang" });
        k.addFlags(cc, flags.items, &.{k.gen});
        cc.addDirectoryArg2(data.dirname(), .{ .prefix = "-I" });
        cc.addFileInput(data);
        cc.addArgs(&.{ "-c", "-o" });
        const object_file = cc.addOutputFileArg2("kallsyms.o", .{});
        cc.addFileArg(assembly);
        return .{ .object = object_file, .map = map };
    }

    /// scripts/link-vmlinux.sh: the symbol table is part of the kernel it
    /// describes, so link until it stops moving.
    fn linkVmlinux(k: *Kernel, vmlinux_o: LazyPath, post: Modpost) struct { file: LazyPath, map: LazyPath } {
        const b = k.b;
        const c = k.config;
        const exe = k.hostTool("kallsyms", &.{
            "scripts/kallsyms.c", "scripts/kallsyms-sysmap.c", "scripts/elf-parse.c",
        }, &.{}, &.{ k.src("tools/include"), k.src("scripts") });

        var m = k.kbuild.enter(&k.kbuild.top, "arch/x86/kernel", b.allocator);
        const lds = k.linkerScript(&m, "arch/x86/kernel/vmlinux.lds", &.{k.gen});
        const export_info = k.kbuild.final(".vmlinux.export.o", false);
        var export_o = k.clang("CC .vmlinux.export.o", export_info.flags, &.{"-c"}, .{
            .generated = post.dir.path(b, ".vmlinux.export.c"),
        }, "vmlinux.export.o", &.{k.gen});
        if (export_info.objtool.len > 0) export_o = k.runObjtool(export_info.objtool, export_o, "vmlinux.export.o");
        var init = k.kbuild.enter(&k.kbuild.top, "init", b.allocator);
        const timestamp_o = k.object(k.kbuild.object(&init, "init/version-timestamp.o").?, &.{});

        var syms = k.kallsyms(exe, 0, null);
        var linked: LazyPath = undefined;
        const passes = 3;
        for (1..passes + 1) |pass| {
            const last = pass == passes;
            const link = k.lld(b.fmt("vmlinux pass {d}", .{pass}), k.kbuild.top.words("KBUILD_LDFLAGS"));
            link.addArgs(k.kbuild.top.words("LDFLAGS_vmlinux"));
            link.addFileArg2(lds, .{ .prefix = "--script=" });
            if (!last) link.addArg("--strip-debug") else if (c.enabled("ARCH_VMLINUX_NEEDS_RELOCS")) link.addArg("--emit-relocs");
            link.addArg("-o");
            linked = link.addOutputFileArg2("vmlinux", .{});
            link.addArg("--whole-archive");
            for ([_]LazyPath{ vmlinux_o, export_o, timestamp_o }) |o| link.addFileArg(o);
            link.addArg("--no-whole-archive");
            link.addFileArg(syms.object);
            if (!last) syms = k.kallsyms(exe, pass, linked);
        }

        const sysmap = b.addRunArtifact(exe);
        sysmap.setName("SYSMAP System.map");
        const map = sysmap.addOutputFileArg2("System.map", .{ .prefix = "--sysmap=" });
        sysmap.addFileArg(linked);
        const check = k.tool("check-same");
        check.addFileArg(map);
        check.addFileArg(syms.map.?);
        check.addArg("inconsistent kallsyms data: the kernel needs another link pass");
        const checked = check.addOutputFileArg2("checked", .{});

        if (c.enabled("BUILDTIME_TABLE_SORT")) {
            var flags: std.ArrayList([]const u8) = .empty;
            if (c.enabled("UNWINDER_ORC")) flags.append(b.allocator, "-DUNWINDER_ORC_ENABLED") catch @panic("OOM");
            if (c.enabled("BUILDTIME_MCOUNT_SORT")) flags.append(b.allocator, "-DMCOUNT_SORT_ENABLED") catch @panic("OOM");
            const sorttable = k.hostTool("sorttable", &.{ "scripts/sorttable.c", "scripts/elf-parse.c" }, flags.items, &.{
                k.src("tools/include"), k.src("tools/arch/x86/include"), k.src("scripts"),
            });
            const names = k.tool("nm");
            const list = names.addOutputFileArg2("vmlinux.nm", .{});
            names.addArg("-S");
            names.addFileArg(linked);
            const sort = k.tool("inplace");
            sort.setName("SORTTAB vmlinux");
            sort.addFileArg(linked);
            sort.addFileInput(checked);
            const sorted = sort.addOutputFileArg2("vmlinux", .{});
            sort.addArtifactArg2(sorttable, .{});
            sort.addArg("-s");
            sort.addFileArg(list);
            linked = sorted;
        }
        return .{ .file = linked, .map = map };
    }

    fn buildBzImage(k: *Kernel, vmlinux: LazyPath, relocs: *Build.Step.Compile) LazyPath {
        const b = k.b;
        const c = k.config;
        const dir = "arch/x86/boot";
        const tree = Tree.init(b);
        tree.text(dir ++ "/compressed/.keep", "");

        const voffset = k.tool("voffset");
        voffset.addFileArg(vmlinux);
        tree.put(dir ++ "/voffset.h", voffset.addOutputFileArg2("voffset.h", .{}));
        {
            const mkcpustr = k.hostTool("mkcpustr", &.{}, &.{}, &.{
                k.src("tools/include"), k.gen.at("include"), k.gen.at(dir), k.src(dir),
            });
            mkcpustr.root_module.addCSourceFile(.{
                .file = b.addWriteFiles().add("mkcpustr.c",
                    \\#include "generated/autoconf.h"
                    \\#include <mkcpustr.c>
                    \\
                ),
                .flags = &.{ "-w", "-D__EXPORTED_HEADERS__" },
            });
            tree.put(dir ++ "/cpustr.h", k.printed(mkcpustr, &.{}, "cpustr.h"));
        }

        // The compressed kernel, wrapped in an object file.
        const strip = k.tool("strip");
        strip.addFileArg(vmlinux);
        const stripped = strip.addOutputFileArg2("vmlinux.bin", .{});
        strip.addArgs(&.{ "all", ".comment", ".modinfo" });
        const gzip = k.tool("gzip");
        const gz = gzip.addOutputFileArg2("vmlinux.bin.gz", .{});
        gzip.addFileArg(stripped);
        if (c.enabled("X86_NEED_RELOCS")) {
            gzip.addFileArg(k.printed(relocs, &.{vmlinux}, "vmlinux.relocs"));
            const check = b.addRunArtifact(relocs);
            check.setName("RELOCS check");
            check.addArg("--abs-relocs");
            check.addFileArg(vmlinux);
            gzip.addFileInput(check.captureStdOut(.{ .basename = "abs-relocs" }));
        }
        const mkpiggy = k.hostTool("mkpiggy", &.{dir ++ "/compressed/mkpiggy.c"}, &.{}, &.{k.src("tools/include")});
        const piggy = b.addRunArtifact(mkpiggy);
        piggy.setCwd(gz.dirname()); // The name ends up in an .incbin.
        piggy.addFileArg(gz);
        tree.put(dir ++ "/compressed/piggy.S", piggy.captureStdOut(.{ .basename = "piggy.S" }));
        tree.put(dir ++ "/compressed/vmlinux.bin.gz", gz);

        var cm = k.kbuild.enter(&k.kbuild.top, dir ++ "/compressed", b.allocator);
        const names = cm.words("vmlinux-objs-y");
        var objs: std.ArrayList([]const u8) = .empty;
        for (names) |n| if (mem.endsWith(u8, n, ".o")) objs.append(b.allocator, n) catch @panic("OOM");
        const list = k.kbuild.objects(&cm, objs.items);
        const lds = k.linkerScript(&cm, dir ++ "/compressed/vmlinux.lds", &.{ tree, k.gen });
        const link = k.lld("compressed/vmlinux", k.kbuild.argsFor(&cm, dir ++ "/compressed/vmlinux", "ld_flags"));
        link.addFileArg(lds);
        k.addObjects(link, list, &.{tree});
        for (cm.words("vmlinux-libs-y")) |path| {
            const lib_dir = std.fs.path.dirname(if (mem.startsWith(u8, path, "./")) path[2..] else path).?;
            const lib = k.kbuild.tree.library(lib_dir) orelse std.debug.panic("no objects for {s}", .{path});
            link.addArg("--start-lib");
            k.addObjects(link, lib.objects, &.{});
            link.addArg("--end-lib");
        }
        link.addArg("-o");
        const compressed = link.addOutputFileArg2("vmlinux", .{});

        const zoffset = k.tool("zoffset");
        zoffset.addFileArg(compressed);
        const setup_tree = Tree.init(b);
        setup_tree.put(dir ++ "/zoffset.h", zoffset.addOutputFileArg2("zoffset.h", .{}));

        // The real mode part that the boot loader enters.
        var sm = k.kbuild.enter(&k.kbuild.top, dir, b.allocator);
        k.kbuild.inherit = &.{dir ++ "/bzImage"};
        const setup_objs = k.kbuild.objects(&sm, sm.words("setup-y"));
        k.kbuild.inherit = &.{};
        const setup = k.lld("setup.elf", k.kbuild.argsFor(&sm, dir ++ "/setup.elf", "ld_flags"));
        setup.addFileArg(k.src(dir ++ "/setup.ld"));
        k.addObjects(setup, setup_objs, &.{ setup_tree, tree });
        setup.addArg("-o");
        const setup_elf = setup.addOutputFileArg2("setup.elf", .{});

        const setup_bin = k.tool("binary");
        setup_bin.addFileArg(setup_elf);
        const setup_out = setup_bin.addOutputFileArg2("setup.bin", .{});
        const main_bin = k.tool("binary");
        main_bin.addFileArg(compressed);
        const main_out = main_bin.addOutputFileArg2("vmlinux.bin", .{});
        main_bin.addArgs(&.{ ".note", ".comment" });

        const image = k.tool("bzimage");
        image.addFileArg(setup_out);
        image.addFileArg(main_out);
        return image.addOutputFileArg2("bzImage", .{});
    }

    // ----------------------------------------------------------------- modules

    const Modpost = struct {
        /// Holds a `.mod.c` per module and `.vmlinux.export.c`.
        dir: LazyPath,
        symvers: LazyPath,
        objects: []const LazyPath,
    };

    fn modpost(k: *Kernel, vmlinux_o: LazyPath, images: *Tree) Modpost {
        const b = k.b;
        const c = k.config;
        const a = b.allocator;

        var sm = k.kbuild.enter(&k.kbuild.top, "scripts/mod", a);
        const headers = b.addWriteFiles();
        _ = headers.addCopyFile(k.offsetsHeader(&sm, "scripts/mod/devicetable-offsets", "__DEVICETABLE_OFFSETS_H__", "devicetable-offsets.h", &.{k.gen}), "devicetable-offsets.h");
        _ = headers.add("elfconfig.h", "#define KERNEL_ELFCLASS ELFCLASS64\n#define KERNEL_ELFDATA ELFDATA2LSB\n#define MODULE_SYMBOL_PREFIX \"\"\n");
        const exe = k.hostTool("modpost", &.{
            "scripts/mod/modpost.c", "scripts/mod/file2alias.c", "scripts/mod/sumversion.c", "scripts/mod/symsearch.c",
        }, &.{}, &.{ headers.getDirectory(), k.src("scripts/mod") });

        // modpost writes next to its inputs, so kbtool stages them.
        const run = k.tool("modpost");
        run.setName("MODPOST Module.symvers");
        const dir = run.addOutputDirectoryArg2("modpost", .{});
        run.addArtifactArg2(exe, .{ .make_absolute = true });
        run.addFileArg2(vmlinux_o, .{ .make_absolute = true });
        if (c.enabled("MODULES")) run.addArg("-M");
        if (c.enabled("MODULE_SRCVERSION_ALL")) run.addArg("-a");
        if (!c.enabled("SECTION_MISMATCH_WARN_ONLY")) run.addArg("-E");
        if (c.enabled("MODULE_ALLOW_MISSING_NAMESPACE_IMPORTS")) run.addArg("-N");
        run.addArg("--");

        const objects = a.alloc(LazyPath, k.kbuild.tree.modules.items.len) catch @panic("OOM");
        for (k.kbuild.tree.modules.items, objects) |module, *o| {
            const name = b.fmt("{s}.o", .{std.fs.path.basename(module.name)});
            if (module.composite) {
                const link = k.lld(b.fmt("[M] {s}", .{module.name}), module.ld_flags);
                link.addArgs(&.{ "-r", "-o" });
                o.* = link.addOutputFileArg2(name, .{});
                k.addObjects(link, module.parts, &.{images});
                if (module.objtool.len > 0) o.* = k.runObjtool(module.objtool, o.*, name);
            } else o.* = k.object(module.parts[0], &.{images});
            run.addArg(b.fmt("{s}.o", .{module.name}));
            run.addFileArg2(o.*, .{ .make_absolute = true });
        }
        return .{ .dir = dir, .symvers = dir.path(b, "Module.symvers"), .objects = objects };
    }

    fn linkModules(k: *Kernel, post: Modpost, install_dir: []const u8) void {
        const b = k.b;
        const a = b.allocator;
        const install = b.getInstallStep();
        const modules = k.kbuild.tree.modules.items;
        if (modules.len == 0) return;

        var scripts = k.kbuild.enter(&k.kbuild.top, "scripts", a);
        const lds = k.linkerScript(&scripts, "scripts/module.lds", &.{k.gen});
        const common = k.kbuild.final(".module-common.o", true);
        var common_o = k.clang("CC .module-common.o", common.flags, &.{"-c"}, .{ .tree = "scripts/module-common.c" }, "module-common.o", &.{k.gen});
        if (common.objtool.len > 0) common_o = k.runObjtool(common.objtool, common_o, "module-common.o");

        var order: std.ArrayList(u8) = .empty;
        for (modules, post.objects) |module, object_file| {
            const base = std.fs.path.basename(module.name);
            var mod_o = k.clang(b.fmt("CC [M] {s}.mod.o", .{module.name}), module.mod.flags, &.{"-c"}, .{
                .generated = post.dir.path(b, b.fmt("{s}.mod.c", .{module.name})),
            }, b.fmt("{s}.mod.o", .{base}), &.{k.gen});
            if (module.mod.objtool.len > 0) mod_o = k.runObjtool(module.mod.objtool, mod_o, b.fmt("{s}.mod.o", .{base}));

            const link = k.lld(b.fmt("[M] {s}.ko", .{module.name}), &.{"-r"});
            for ([_][]const u8{ "KBUILD_LDFLAGS", "KBUILD_LDFLAGS_MODULE", "LDFLAGS_MODULE" }) |v| link.addArgs(k.kbuild.top.words(v));
            link.addArg("-T");
            link.addFileArg(lds);
            link.addArg("-o");
            const ko = link.addOutputFileArg2(b.fmt("{s}.ko", .{base}), .{});
            for ([_]LazyPath{ object_file, mod_o, common_o }) |o| link.addFileArg(o);
            install.dependOn(&b.addInstallFile(ko, b.fmt("{s}/kernel/{s}.ko", .{ install_dir, module.name })).step);
            order.print(a, "kernel/{s}.ko\n", .{module.name}) catch @panic("OOM");
        }
        install.dependOn(&b.addInstallFile(b.addWriteFiles().add("modules.order", order.items), b.fmt("{s}/modules.order", .{install_dir})).step);
        install.dependOn(&b.addInstallFile(post.symvers, "boot/Module.symvers").step);
    }

    // ----------------------------------------------------------------- running

    /// A path in the initrd and the contents.
    const File = desktop.File;
    const Symlink = desktop.Symlink;

    fn desktopTarget(k: *Kernel) Build.ResolvedTarget {
        return k.b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .none, .cpu_model = .baseline });
    }

    fn addDesktopStep(k: *Kernel, bundle: desktop.Bundle) void {
        const b = k.b;
        const step = b.step("desktop", "Build static desktop-zig, dbus-broker, terminal and browser into zig-out/bin");
        step.dependOn(&b.addInstallArtifact(bundle.exe, .{}).step);
        step.dependOn(&b.addInstallArtifact(bundle.dbus, .{}).step);
        step.dependOn(&b.addInstallArtifact(bundle.terminal, .{}).step);
        step.dependOn(&b.addInstallArtifact(bundle.browser, .{}).step);
    }

    /// The shell of tools/init.zig and extra files for it.
    fn buildInitrd(k: *Kernel, git_bundle: git.Bundle, cpio_tool: *Build.Step.Compile, extra_cpios: []const LazyPath, guest_user: []const u8, files: []const File, symlinks: []const Symlink) LazyPath {
        const b = k.b;
        const init_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .cpu_model = .baseline });
        const init_exe = b.addExecutable(.{
            .name = "init",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/init.zig"),
                .target = init_target,
                .optimize = .small,
            }),
        });
        const sudo_exe = b.addExecutable(.{
            .name = "sudo",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/sudo.zig"),
                .target = init_target,
                .optimize = .small,
            }),
        });
        const etc = b.addWriteFiles();
        const passwd = etc.add("passwd", b.fmt(
            \\root:x:0:0:root:/root:/bin/sh
            \\{s}:x:1000:1000:{s}:/home/{s}:/bin/sh
            \\
        , .{ guest_user, guest_user, guest_user }));
        const group = etc.add("group", b.fmt(
            \\root:x:0:
            \\wheel:x:10:{s}
            \\video:x:26:{s}
            \\input:x:97:{s}
            \\{s}:x:1000:
            \\
        , .{ guest_user, guest_user, guest_user, guest_user }));
        const hosts = etc.add("hosts",
            \\127.0.0.1 localhost
            \\::1 localhost
            \\
        );
        const gitconfig = etc.add("gitconfig",
            \\[init]
            \\    defaultBranch = main
            \\[core]
            \\    pager = cat
            \\
        );

        const cpio = b.addRunArtifact(k.genInitCpio());
        cpio.addArgs(&.{ "-t", "0", "-o" });
        const initrd = cpio.addOutputFileArg2("initrd.cpio", .{});
        const list = b.addRunArtifact(k.kbtool);
        list.addArg("cpio-list");
        const list_file = list.addOutputFileArg2("list", .{});
        list.addFileArg2(init_exe.getEmittedBin(), .{ .make_absolute = true });
        cpio.addFileArg(list_file);
        cpio.addFileInput(init_exe.getEmittedBin());
        for ([_]File{
            .{ "4755:/bin/sudo", sudo_exe.getEmittedBin() },
            .{ "0644:/etc/passwd", passwd },
            .{ "0644:/etc/group", group },
            .{ "0644:/etc/hosts", hosts },
            .{ "0644:/etc/gitconfig", gitconfig },
            .{ "/usr/bin/git", git_bundle.git.getEmittedBin() },
            .{ "/usr/libexec/git-core/git-remote-https", git_bundle.remote_https.getEmittedBin() },
        }) |f| {
            list.addFileArg2(f[1], .{ .prefix = b.fmt("{s}=", .{f[0]}), .make_absolute = true });
            cpio.addFileInput(f[1]);
        }
        for (files) |f| {
            list.addFileArg2(f[1], .{ .prefix = b.fmt("{s}=", .{f[0]}), .make_absolute = true });
            cpio.addFileInput(f[1]);
        }
        for ([_]Symlink{
            .{ "/bin/git", "/usr/bin/git" },
            .{ "/usr/libexec/git-core/git", "/usr/bin/git" },
            .{ "/usr/libexec/git-core/git-remote-http", "/usr/libexec/git-core/git-remote-https" },
        }) |s| {
            list.addArg(b.fmt("{s}->{s}", .{ s[0], s[1] }));
        }
        for (symlinks) |s| {
            list.addArg(b.fmt("{s}->{s}", .{ s[0], s[1] }));
        }
        const merge = b.addRunArtifact(cpio_tool);
        merge.setName("merge initrd");
        merge.addArg("concat");
        const final_initrd = merge.addOutputFileArg2("initrd.cpio.gz", .{});
        merge.addFileArg(initrd);
        for (extra_cpios) |part| merge.addFileArg(part);
        return final_initrd;
    }

    fn addRunStep(k: *Kernel, image: Image, bundle: desktop.Bundle, git_bundle: git.Bundle, cpio_tool: *Build.Step.Compile, extra_cpios: []const LazyPath, guest_user: []const u8, qemu_path: ?[]const u8, display: ?[]const u8, append: []const u8) void {
        const b = k.b;

        // A build of its own, so that only running the kernel downloads QEMU.
        const qemu_dir = b.root.join(b.allocator, "qemu") catch @panic("OOM");
        const build_qemu = b.addSystemCommand(&.{ b.graph.zig_exe, "build" });
        build_qemu.setName("build QEMU");
        build_qemu.setCwd(b.path("qemu"));
        build_qemu.has_side_effects = true; // It has its own cache.
        build_qemu.stdio = .inherit;
        b.step("qemu", "Build QEMU into qemu/zig-out").dependOn(&build_qemu.step);

        const qemu = b.addSystemCommand(&.{
            qemu_path orelse b.fmt("{f}/zig-out/bin/qemu-system-x86_64", .{qemu_dir}),
            "-serial",    "mon:stdio",
            "-no-reboot", "-m",
            "2048",       "-smp",
            "2",
        });
        const disp = display orelse "vnc=127.0.0.1:0";
        if (mem.eql(u8, disp, "none")) {
            qemu.addArgs(&.{ "-display", "none" });
        } else if (mem.startsWith(u8, disp, "vnc=")) {
            qemu.addArgs(&.{ "-display", "none", "-vnc", disp["vnc=".len..] });
        } else {
            qemu.addArgs(&.{ "-display", disp });
        }
        qemu.addArgs(&.{
            "-machine", "q35,accel=kvm:tcg",     "-cpu",    "max",
            "-vga",     "none",                  "-device", "virtio-gpu-pci",
            "-device",  "virtio-keyboard-pci",   "-device", "virtio-tablet-pci",
            "-netdev",  "user,id=net0",          "-device", "virtio-net-pci,netdev=net0",
            "-kernel",
        });
        qemu.addFileArg(image.bzimage);
        qemu.addArg("-initrd");
        qemu.addFileArg(k.buildInitrd(git_bundle, cpio_tool, extra_cpios, guest_user, bundle.files, bundle.symlinks));
        qemu.addArgs(&.{ "-append", b.fmt("console=ttyS0 panic=-1 {s}", .{append}) });
        qemu.stdio = .inherit;
        if (qemu_path == null) qemu.step.dependOn(&build_qemu.step);
        b.step("run", "Boot the kernel in QEMU into a small shell").dependOn(&qemu.step);
    }

    /// An image that UEFI firmware boots from a USB stick into the same shell.
    fn addUsbStep(k: *Kernel, image: Image, bundle: desktop.Bundle, git_bundle: git.Bundle, cpio_tool: *Build.Step.Compile, extra_cpios: []const LazyPath, guest_user: []const u8, append: []const u8) void {
        const b = k.b;
        const step = b.step("usb", "Write zig-out/usb.img, a bootable USB stick image for UEFI machines");
        // Without these it would not start, or start with a black screen.
        for ([_][]const u8{ "EFI_STUB", "BLK_DEV_INITRD", "DRM_EFIDRM", "FRAMEBUFFER_CONSOLE" }) |name| {
            if (!k.config.enabled(name)) step.dependOn(&b.addFail(b.fmt("the USB image needs CONFIG_{s}=y", .{name})).step);
        }

        const loader = b.addExecutable(.{
            .name = "usbloader",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/usbloader.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .uefi, .cpu_model = .baseline }),
                .optimize = .small,
            }),
        });
        const target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl, .cpu_model = .baseline });
        var files: std.ArrayList(File) = .empty;
        files.append(b.allocator, .{ "/bin/wpa_supplicant", wpa.build(b, target).getEmittedBin() }) catch @panic("OOM");
        for (wifi_firmware) |f| {
            const fetch = k.tool("fetch");
            fetch.setName(b.fmt("fetch {s}", .{f[0]}));
            files.append(b.allocator, .{ b.fmt("/lib/firmware/{s}", .{f[0]}), fetch.addOutputFileArg2(f[0], .{}) }) catch @panic("OOM");
            fetch.addArgs(&.{ b.fmt("https://gitlab.com/kernel-firmware/linux-firmware/-/raw/20261124/intel/iwlwifi/{s}", .{f[0]}), f[1] });
        }
        files.appendSlice(b.allocator, bundle.files) catch @panic("OOM");
        const usbimage = b.addExecutable(.{
            .name = "usbimage",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/usbimage.zig"),
                .target = b.graph.host,
                .optimize = .fast,
            }),
        });
        // nomodeset keeps the firmware's display mode: GPU drivers would replace
        // it, but cannot work without firmware files. earlycon shows messages
        // before the framebuffer console starts.
        const cmdline = b.addWriteFiles().add("cmdline.txt", b.fmt("console=tty0 earlycon=efifb nomodeset {s}\n", .{append}));

        const run = b.addRunArtifact(usbimage);
        run.setName("usb.img");
        const out = run.addOutputFileArg2("usb.img", .{});
        for ([_]struct { []const u8, LazyPath }{
            .{ "EFI/BOOT/BOOTX64.EFI=", loader.getEmittedBin() },
            .{ "LINUX.EFI=", image.bzimage },
            .{ "INITRD.IMG=", k.buildInitrd(git_bundle, cpio_tool, extra_cpios, guest_user, files.items, bundle.symlinks) },
            .{ "CMDLINE.TXT=", cmdline },
        }) |f| run.addPrefixedFileArg(f[0], f[1]);
        step.dependOn(&b.addInstallFile(out, "usb.img").step);
    }
};
