const std = @import("std");
pub const mk = @import("make.zig");
const mem = std.mem;
const Allocator = mem.Allocator;
const Make = mk.Make;

pub const Object = struct {
    stem: []const u8,
    lang: Lang,
    source: []const u8 = "",
    flags: []const []const u8,
    objcopy: ?[]const []const u8 = null,
    objtool: []const []const u8 = &.{},

    pub const Lang = enum {
        c,
        assembly,

        pub fn ext(l: Lang) []const u8 {
            return if (l == .c) ".c" else ".S";
        }
    };
};

pub const Final = struct { flags: []const []const u8, objtool: []const []const u8 };

pub const Library = struct { dir: []const u8, objects: []const usize };

pub const Tree = struct {
    objects: std.ArrayList(Object) = .empty,
    by_stem: std.array_hash_map.String(usize) = .empty,
    builtin: std.ArrayList(usize) = .empty,
    libraries: std.ArrayList(Library) = .empty,
    missing: std.ArrayList([]const u8) = .empty,

    pub fn library(t: *const Tree, dir: []const u8) ?Library {
        for (t.libraries.items) |l| if (mem.eql(u8, l.dir, dir)) return l;
        return null;
    }
};

pub const Options = struct {
    arena: Allocator,
    shared: *mk.Shared,
    srctree: []const u8,
    objtree: []const u8,
    cc: []const u8,
    ld: []const u8,
    auto_conf: []const u8,
    release: []const u8,
    generated: *const fn (shared: *mk.Shared, arena: Allocator, srctree: []const u8, rel: []const u8) bool,
};

pub const Kbuild = struct {
    opt: Options,
    top: Make,
    tree: Tree = .{},
    inherit: []const []const u8 = &.{},

    pub fn init(opt: Options) Kbuild {
        const a = opt.arena;
        for ([_][2][]const u8{
            .{ "include/config/auto.conf", opt.auto_conf },
            .{ "include/config/auto.conf.cmd", "" },
            .{ "include/config/kernel.release", opt.release },
        }) |f| {
            const path = std.fs.path.join(a, &.{ opt.objtree, f[0] }) catch @panic("OOM");
            var list: std.ArrayList([]const u8) = .empty;
            var it = mem.splitScalar(u8, f[1], '\n');
            while (it.next()) |l| list.append(a, l) catch @panic("OOM");
            opt.shared.files.put(opt.shared.gpa, path, list.items) catch @panic("OOM");
        }

        var top: Make = .init(a, opt.shared, opt.objtree);
        for ([_][2][]const u8{
            .{ "MAKE_VERSION", "4.4.1" },
            .{ ".FEATURES", "output-sync notintermediate" },
            .{ "MAKEFLAGS", "rR --no-print-directory" },
            .{ "CURDIR", opt.objtree },
            .{ "MAKECMDGOALS", "bzImage" },
            .{ "MAKE", "false" },
        }) |v| top.set(v[0], v[1], .file);
        for ([_][2][]const u8{
            .{ "sub_make_done", "1" },
            .{ "objtree", "." },
            .{ "srcroot", opt.srctree },
            .{ "quiet", "quiet_" },
            .{ "KBUILD_CHECKSRC", "0" },
        }) |v| {
            top.set(v[0], v[1], .environment);
            top.vars.getPtr(v[0]).?.exported = true;
        }
        for ([_][2][]const u8{
            .{ "LLVM", "1" },
            .{ "ARCH", "x86_64" },
            .{ "CC", opt.cc },
            .{ "HOSTCC", opt.cc },
            .{ "LD", opt.ld },
            .{ "KBUILD_BUILTIN", "y" },
        }) |v| top.set(v[0], v[1], .command_line);

        const makefile = std.fs.path.join(a, &.{ opt.srctree, "Makefile" }) catch @panic("OOM");
        top.include(makefile) catch std.debug.panic("no kernel source at {s}", .{opt.srctree});
        return .{ .opt = opt, .top = top };
    }

    pub fn enter(k: *Kbuild, parent: *Make, dir: []const u8) Make {
        return k.evalMakefile(parent, "scripts/Makefile.build", &.{
            .{ "obj", dir }, .{ "need-builtin", "1" }, .{ "need-modorder", "1" },
        });
    }

    pub fn walk(k: *Kbuild) void {
        k.visit(&k.top, ".", true);
    }

    fn visit(k: *Kbuild, parent: *Make, dir: []const u8, builtin: bool) void {
        const a = k.opt.arena;
        var m = k.enter(parent, dir);

        const lib_objs = m.words("lib-y");
        const objs = m.words("real-obj-y");

        for (objs) |o| {
            if (mem.endsWith(u8, o, "/built-in.a")) {
                k.visit(&m, relative(o[0 .. o.len - "/built-in.a".len]), builtin);
            } else if (k.object(&m, o)) |index| {
                if (builtin and mem.indexOfScalar(usize, k.tree.builtin.items, index) == null)
                    k.tree.builtin.append(a, index) catch @panic("OOM");
            }
        }
        if (lib_objs.len > 0) {
            var list: std.ArrayList(usize) = .empty;
            for (lib_objs) |o| if (k.object(&m, o)) |i| list.append(a, i) catch @panic("OOM");
            k.tree.libraries.append(a, .{
                .dir = dir,
                .objects = list.items,
            }) catch @panic("OOM");
        }
    }

    pub fn object(k: *Kbuild, m: *Make, path_raw: []const u8) ?usize {
        const a = k.opt.arena;
        const path = relative(path_raw);
        const stem = path[0 .. path.len - 2];
        if (k.tree.by_stem.get(stem)) |i| return i;

        const obj = m.get("obj");
        const target = if (mem.eql(u8, obj, ".")) std.fmt.allocPrint(m.arena, "./{s}", .{path}) catch @panic("OOM") else path;
        const target_stem = if (mem.startsWith(u8, target, obj)) target[obj.len + 1 .. target.len - 2] else stem;

        var new: Object = .{ .stem = stem, .lang = .c, .flags = &.{} };
        const derived: ?[2][]const u8 = if (mem.endsWith(u8, stem, ".pi"))
            .{ ".pi", "OBJCOPYFLAGS" }
        else if (mem.endsWith(u8, stem, ".stub"))
            .{ ".stub", "STUBCOPY_FLAGS-y" }
        else
            null;
        if (derived) |d| {
            const base = std.fmt.allocPrint(m.arena, "{s}.o", .{stem[0 .. stem.len - d[0].len]}) catch @panic("OOM");
            const base_index = k.object(m, base) orelse return null;
            m.enterTarget(path, target_stem, base, &.{});
            defer m.leaveTarget();
            new.source = k.tree.objects.items[base_index].stem;
            new.objcopy = mk.shellSplit(a, m.get(d[1]));
        } else {
            const src = k.findSource(m, stem) orelse {
                k.tree.missing.append(a, new.stem) catch @panic("OOM");
                return null;
            };
            new.lang = src.lang;
            new.source = src.path;
            m.enterTarget(target, target_stem, std.fs.path.join(m.arena, &.{ k.opt.srctree, src.path }) catch @panic("OOM"), k.inherit);
            defer m.leaveTarget();
            new.flags = cleanFlags(a, mk.shellSplit(m.arena, m.get(if (src.lang == .c) "c_flags" else "a_flags")));
            if (m.get("CONFIG_OBJTOOL").len > 0 and mem.trim(u8, m.get("objtool-enabled"), " ").len > 0)
                new.objtool = mk.shellSplit(a, m.get("objtool-args"));
        }
        const index = k.tree.objects.items.len;
        k.tree.objects.append(a, new) catch @panic("OOM");
        k.tree.by_stem.put(a, new.stem, index) catch @panic("OOM");
        return index;
    }

    const Source = struct { path: []const u8, lang: Object.Lang };

    fn findSource(k: *Kbuild, m: *Make, stem: []const u8) ?Source {
        const arena = m.arena;
        for ([_]Object.Lang{ .c, .assembly }) |lang| {
            const rel = mem.concat(arena, u8, &.{ stem, lang.ext() }) catch @panic("OOM");
            if (k.available(arena, rel)) return .{ .path = rel, .lang = lang };
        }
        const target = std.fmt.allocPrint(arena, "{s}.o", .{stem}) catch @panic("OOM");
        for (m.rules.items) |rule| for (mk.split(arena, rule.targets)) |pattern| {
            if (mem.indexOfScalar(u8, pattern, '%') == null) continue;
            const match = mk.matchPattern(pattern, target) orelse continue;
            const prereqs = mk.split(arena, rule.prereqs);
            if (prereqs.len == 0 or !mem.startsWith(u8, prereqs[0], k.opt.srctree)) continue;
            const rel = mem.replaceOwned(u8, arena, prereqs[0][k.opt.srctree.len + 1 ..], "%", match) catch @panic("OOM");
            for ([_]Object.Lang{ .c, .assembly }) |lang|
                if (mem.endsWith(u8, rel, lang.ext()) and k.available(arena, rel)) return .{ .path = rel, .lang = lang };
        };
        return null;
    }

    fn available(k: *Kbuild, arena: Allocator, rel: []const u8) bool {
        if (k.opt.generated(k.opt.shared, arena, k.opt.srctree, rel)) return true;
        return k.opt.shared.exists(std.fs.path.join(arena, &.{ k.opt.srctree, rel }) catch @panic("OOM"));
    }

    pub fn final(k: *Kbuild, target: []const u8) Final {
        const a = k.opt.arena;
        var m = k.top.submake();
        m.set("MAKE_VERSION", "4.4.1", .file);
        m.include("include/config/auto.conf") catch unreachable;
        for ([_][]const u8{ "scripts/Kbuild.include", "scripts/Makefile.lib" }) |inc|
            m.include(std.fs.path.join(a, &.{ k.opt.srctree, inc }) catch @panic("OOM")) catch @panic("missing makefile");
        m.enterTarget(target, target[0 .. target.len - 2], target, &.{});
        return .{
            .flags = cleanFlags(a, mk.shellSplit(m.arena, m.get("c_flags"))),
            .objtool = if (m.get("CONFIG_OBJTOOL").len > 0 and m.get("objtool-enabled").len > 0)
                mk.shellSplit(a, m.get("objtool-args"))
            else
                &.{},
        };
    }

    pub fn vmlinuxObjtool(k: *Kbuild) ?[]const []const u8 {
        var m = k.submakefile("scripts/Makefile.vmlinux_o", &.{});
        if (m.get("CONFIG_OBJTOOL").len == 0 or m.get("objtool-enabled").len == 0) return null;
        return mk.shellSplit(k.opt.arena, m.get("objtool-args"));
    }

    pub fn genericHeaders(k: *Kbuild, dir: []const u8, generic: []const u8) []const []const u8 {
        var m = k.submakefile("scripts/Makefile.asm-headers", &.{ .{ "obj", dir }, .{ "generic", generic } });
        return m.words("generic-y");
    }

    fn evalMakefile(k: *Kbuild, parent: *Make, path: []const u8, variables: []const [2][]const u8) Make {
        var m = parent.submake();
        for (variables) |v| m.set(v[0], v[1], .command_line);
        for ([_][2][]const u8{
            .{ "MAKE_VERSION", "4.4.1" },
            .{ ".FEATURES", "output-sync notintermediate" },
            .{ "CURDIR", k.opt.objtree },
        }) |v| m.set(v[0], v[1], .file);
        m.include(std.fs.path.join(k.opt.arena, &.{ k.opt.srctree, path }) catch @panic("OOM")) catch
            std.debug.panic("{s} is missing", .{path});
        return m;
    }

    pub fn submakefile(k: *Kbuild, path: []const u8, variables: []const [2][]const u8) Make {
        return k.evalMakefile(&k.top, path, variables);
    }

    pub fn visitExtra(k: *Kbuild, dir: []const u8) void {
        k.visit(&k.top, dir, false);
    }

    pub fn objects(k: *Kbuild, m: *Make, names: []const []const u8) []const usize {
        const dir = m.get("obj");
        var out: std.ArrayList(usize) = .empty;
        for (names) |n| {
            const path = if (mem.startsWith(u8, n, dir)) n else std.fs.path.join(m.arena, &.{ dir, n }) catch @panic("OOM");
            if (k.object(m, path)) |i| out.append(k.opt.arena, i) catch @panic("OOM");
        }
        return out.items;
    }

    pub fn argsFor(k: *Kbuild, m: *Make, target: []const u8, variable: []const u8) []const []const u8 {
        const base = std.fs.path.basename(target);
        const stem = base[0 .. mem.lastIndexOfScalar(u8, base, '.') orelse base.len];
        m.enterTarget(target, stem, target, &.{});
        defer m.leaveTarget();
        return cleanFlags(k.opt.arena, mk.shellSplit(m.arena, m.get(variable)));
    }
};

fn relative(path: []const u8) []const u8 {
    return if (mem.startsWith(u8, path, "./")) path[2..] else path;
}

fn cleanFlags(arena: Allocator, args: []const []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (args) |arg| {
        if (mem.startsWith(u8, arg, "-Wp,-MMD,")) continue;
        out.append(arena, arg) catch @panic("OOM");
    }
    return out.items;
}
