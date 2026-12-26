//! Helper for the steps where Kbuild would call binutils, bc, gzip, dd or sed.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const Command = enum {
    nm,
    binary,
    strip,
    @"prefix-symbols",
    stubcopy,
    gzip,
    offsets,
    timeconst,
    voffset,
    zoffset,
    pasyms,
    bzimage,
    modinfo,
    @"regdb-certs",
    inplace,
    kallsyms,
    @"check-same",
    modpost,
    @"cpio-list",
    fetch,
    @"oid-registry",
};

var io: Io = undefined;
var arena: Allocator = undefined;

pub fn main(init: std.process.Init) !void {
    io = init.io;
    arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) fatal("usage: kbtool <command> [args]", .{});
    const command = std.meta.stringToEnum(Command, args[1]) orelse fatal("unknown command {s}", .{args[1]});
    const rest: []const []const u8 = @ptrCast(args[2..]);
    switch (command) {
        .nm => try nm(rest),
        .binary => try binary(rest),
        .strip => try strip(rest),
        .@"prefix-symbols" => try prefixSymbols(rest),
        .stubcopy => try stubcopy(rest),
        .gzip => try gzip(rest),
        .offsets => try offsets(rest),
        .timeconst => try timeconst(rest),
        .voffset => try symbolHeader(rest, "VO_", true, &.{
            "_text", "__start_rodata", "_sinittext", "__inittext_end", "__bss_start", "_end",
        }),
        .zoffset => try symbolHeader(rest, "ZO_", false, &.{
            "startup_32", "efi*_stub_entry", "efi*_pe_entry", "input_data", "kernel_info", "_end", "_ehead",
            "_text",      "_data",           "_edata",        "_sbat",      "_esbat",      "z_*",
        }),
        .pasyms => try pasyms(rest),
        .bzimage => try bzimage(rest),
        .modinfo => try modinfo(rest),
        .@"regdb-certs" => try regdbCerts(rest),
        .inplace => try inplace(rest),
        .kallsyms => try kallsyms(rest),
        .modpost => try modpost(rest),
        .@"oid-registry" => try oidRegistry(rest),
        .@"cpio-list" => try cpioList(rest),
        .fetch => try fetch(rest),
        .@"check-same" => {
            if (!mem.eql(u8, try read(rest[0]), try read(rest[1]))) fatal("{s}", .{rest[2]});
            try write(rest[3], "");
        },
    }
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("kbtool: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

fn read(path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err|
        fatal("{s}: {t}", .{ path, err });
}

fn write(path: []const u8, data: []const u8) !void {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn alignUp(x: u64, a: u64) u64 {
    return if (a <= 1) x else (x + a - 1) / a * a;
}

/// An initrd description for gen_init_cpio: out init ([mode:]path=file | path->target)...
fn cpioList(args: []const []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena,
        \\dir /dev 0755 0 0
        \\nod /dev/console 0600 0 0 c 5 1
        \\file /init {s} 0755 0 0
        \\
    , .{args[1]});
    var dirs: std.array_hash_map.String(void) = .empty;
    for (args[2..]) |arg| {
        const is_link = mem.indexOf(u8, arg, "->") != null and
            (mem.indexOfScalar(u8, arg, '=') == null or mem.indexOf(u8, arg, "->").? < mem.indexOfScalar(u8, arg, '=').?);
        const lhs, const rhs = if (is_link) blk: {
            const idx = mem.indexOf(u8, arg, "->").?;
            break :blk .{ arg[0..idx], arg[idx + 2 ..] };
        } else mem.cutScalar(u8, arg, '=') orelse fatal("no '=' or '->' in {s}", .{arg});
        var mode: []const u8 = "0755";
        var path = lhs;
        if (!is_link and path.len > 0 and path[0] != '/') {
            const m, const p = mem.cutScalar(u8, lhs, ':') orelse fatal("invalid path {s}", .{lhs});
            mode = m;
            path = p;
        }
        for (path[1..], 1..) |c, i| {
            if (c != '/' or (try dirs.getOrPut(arena, path[0..i])).found_existing) continue;
            try out.print(arena, "dir {s} 0755 0 0\n", .{path[0..i]});
        }
        if (is_link) {
            try out.print(arena, "slink {s} {s} 0777 0 0\n", .{ path, rhs });
        } else {
            try out.print(arena, "file {s} {s} {s} 0 0\n", .{ path, rhs, mode });
        }
    }
    try write(args[0], out.items);
}

/// Downloads a single file, which the package manager cannot: out url sha256
fn fetch(args: []const []const u8) !void {
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    var body: Io.Writer.Allocating = .init(arena);
    const result = client.fetch(.{ .location = .{ .url = args[1] }, .response_writer = &body.writer }) catch |err|
        fatal("{s}: {t}", .{ args[1], err });
    if (result.status != .ok) fatal("{s}: {t}", .{ args[1], result.status });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body.written(), &digest, .{});
    if (!mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), args[2])) fatal("{s}: unexpected contents", .{args[1]});
    try write(args[0], body.written());
}

// ------------------------------------------------------------------------ ELF

const SHT = struct {
    const symtab = 2;
    const strtab = 3;
    const rela = 4;
    const nobits = 8;
    const rel = 9;
    const group = 17;
    const symtab_shndx = 18;
};
const SHF_ALLOC = 2;
const SHF_EXCLUDE = 0x80000000;

/// Field positions for the two ELF classes. All targets are little endian.
const Elf = struct {
    data: []u8,
    is64: bool,

    const Section = struct {
        name_off: u32,
        type: u32,
        flags: u64,
        addr: u64,
        offset: u64,
        size: u64,
        link: u32,
        info: u32,
        alignment: u64,
        entsize: u64,
        name: []const u8 = "",
    };
    const Segment = struct { type: u32, offset: u64, vaddr: u64, paddr: u64, filesz: u64, memsz: u64 };
    const Symbol = struct { name: []const u8, name_off: u32, info: u8, shndx: u16, value: u64, size: u64 };

    fn open(path: []const u8) !Elf {
        const data = try read(path);
        if (data.len < 52 or !mem.eql(u8, data[0..4], "\x7fELF")) fatal("{s}: not an ELF file", .{path});
        return .{ .data = data, .is64 = data[4] == 2 };
    }

    fn int(e: Elf, comptime T: type, off: u64) T {
        return mem.readInt(T, e.data[@intCast(off)..][0..@sizeOf(T)], .little);
    }

    /// Reads a word whose size depends on the class.
    fn word(e: Elf, off: u64) u64 {
        return if (e.is64) e.int(u64, off) else e.int(u32, off);
    }

    fn shoff(e: Elf) u64 {
        return e.word(if (e.is64) 40 else 32);
    }
    fn shentsize(e: Elf) u64 {
        return if (e.is64) 64 else 40;
    }
    fn symsize(e: Elf) u64 {
        return if (e.is64) 24 else 16;
    }

    fn rawSection(e: Elf, base: u64) Section {
        return if (e.is64) .{
            .name_off = e.int(u32, base),
            .type = e.int(u32, base + 4),
            .flags = e.int(u64, base + 8),
            .addr = e.int(u64, base + 16),
            .offset = e.int(u64, base + 24),
            .size = e.int(u64, base + 32),
            .link = e.int(u32, base + 40),
            .info = e.int(u32, base + 44),
            .alignment = e.int(u64, base + 48),
            .entsize = e.int(u64, base + 56),
        } else .{
            .name_off = e.int(u32, base),
            .type = e.int(u32, base + 4),
            .flags = e.int(u32, base + 8),
            .addr = e.int(u32, base + 12),
            .offset = e.int(u32, base + 16),
            .size = e.int(u32, base + 20),
            .link = e.int(u32, base + 24),
            .info = e.int(u32, base + 28),
            .alignment = e.int(u32, base + 32),
            .entsize = e.int(u32, base + 36),
        };
    }

    fn sections(e: Elf) ![]Section {
        const off = e.shoff();
        if (off == 0) return &.{};
        const first = e.rawSection(off);
        var count: u64 = e.int(u16, if (e.is64) 60 else 48);
        if (count == 0) count = first.size;
        var strndx: u32 = e.int(u16, if (e.is64) 62 else 50);
        if (strndx == 0xffff) strndx = first.link;
        const out = try arena.alloc(Section, @intCast(count));
        for (out, 0..) |*s, i| s.* = e.rawSection(off + i * e.shentsize());
        for (out) |*s| s.name = e.string(out[strndx], s.name_off);
        return out;
    }

    fn string(e: Elf, table: Section, off: u32) []const u8 {
        return mem.sliceTo(e.data[@intCast(table.offset + off)..], 0);
    }

    fn segments(e: Elf) ![]Segment {
        const off = e.word(if (e.is64) 32 else 28);
        const n = e.int(u16, if (e.is64) 56 else 44);
        const out = try arena.alloc(Segment, n);
        for (out, 0..) |*s, i| {
            const b = off + i * @as(u64, if (e.is64) 56 else 32);
            s.* = if (e.is64) .{
                .type = e.int(u32, b),
                .offset = e.int(u64, b + 8),
                .vaddr = e.int(u64, b + 16),
                .paddr = e.int(u64, b + 24),
                .filesz = e.int(u64, b + 32),
                .memsz = e.int(u64, b + 40),
            } else .{
                .type = e.int(u32, b),
                .offset = e.int(u32, b + 4),
                .vaddr = e.int(u32, b + 8),
                .paddr = e.int(u32, b + 12),
                .filesz = e.int(u32, b + 16),
                .memsz = e.int(u32, b + 20),
            };
        }
        return out;
    }

    fn symbols(e: Elf, secs: []const Section) ![]Symbol {
        const table = for (secs) |s| {
            if (s.type == SHT.symtab) break s;
        } else return &.{};
        const out = try arena.alloc(Symbol, @intCast(table.size / e.symsize()));
        for (out, 0..) |*s, i| {
            const b = table.offset + i * e.symsize();
            const name_off = e.int(u32, b);
            s.* = if (e.is64) .{
                .name = "",
                .name_off = name_off,
                .info = e.data[@intCast(b + 4)],
                .shndx = e.int(u16, b + 6),
                .value = e.int(u64, b + 8),
                .size = e.int(u64, b + 16),
            } else .{
                .name = "",
                .name_off = name_off,
                .info = e.data[@intCast(b + 12)],
                .shndx = e.int(u16, b + 14),
                .value = e.int(u32, b + 4),
                .size = e.int(u32, b + 8),
            };
            s.name = e.string(secs[table.link], name_off);
        }
        return out;
    }
};

/// The letter nm(1) would print, or null for symbols it hides.
fn symbolLetter(s: Elf.Symbol, secs: []const Elf.Section) ?u8 {
    const kind = s.info & 0xf;
    const bind = s.info >> 4;
    if (kind == 3 or kind == 4 or s.name.len == 0) return null; // section, file
    if (s.shndx == 0) return if (bind == 2) (if (kind == 1) 'v' else 'w') else 'U';
    if (bind == 2) return if (kind == 1) 'V' else 'W';
    const lower: u8 = if (s.shndx == 0xfff1)
        'a'
    else if (s.shndx == 0xfff2)
        'c'
    else if (s.shndx >= secs.len)
        '?'
    else blk: {
        const sec = secs[s.shndx];
        if (sec.flags & SHF_ALLOC == 0) break :blk 'n';
        if (sec.flags & 4 != 0) break :blk 't';
        if (sec.type == SHT.nobits) break :blk 'b';
        break :blk if (sec.flags & 1 != 0) 'd' else 'r';
    };
    return if (bind == 0) lower else std.ascii.toUpper(lower);
}

fn nm(args: []const []const u8) !void {
    const out_path = args[0];
    const with_size = mem.eql(u8, args[1], "-S");
    var out: std.ArrayList(u8) = .empty;
    for (args[if (with_size) 2 else 1..]) |path| {
        const e = try Elf.open(path);
        const secs = try e.sections();
        for (try e.symbols(secs)) |s| {
            const letter = symbolLetter(s, secs) orelse continue;
            if (letter == 'U' or letter == 'w' or letter == 'v') continue;
            if (e.is64) try out.print(arena, "{x:0>16} ", .{s.value}) else try out.print(arena, "{x:0>8} ", .{s.value});
            if (with_size and s.size != 0) try out.print(arena, "{x:0>16} ", .{s.size});
            try out.print(arena, "{c} {s}\n", .{ letter, s.name });
        }
    }
    try write(out_path, out.items);
}

/// objcopy -O binary
fn binary(args: []const []const u8) !void {
    const e = try Elf.open(args[0]);
    const removed = args[2..];
    const segs = try e.segments();
    var list: std.ArrayList(struct { lma: u64, sec: Elf.Section }) = .empty;
    for (try e.sections()) |s| {
        if (s.flags & SHF_ALLOC == 0 or s.type == SHT.nobits or s.size == 0) continue;
        if (matches(removed, s.name)) continue;
        const lma = for (segs) |g| {
            if (g.type == 1 and s.offset >= g.offset and s.offset + s.size <= g.offset + g.filesz)
                break g.paddr + (s.offset - g.offset);
        } else s.addr;
        try list.append(arena, .{ .lma = lma, .sec = s });
    }
    var low: u64 = std.math.maxInt(u64);
    var high: u64 = 0;
    for (list.items) |x| {
        low = @min(low, x.lma);
        high = @max(high, x.lma + x.sec.size);
    }
    if (list.items.len == 0) return write(args[1], "");
    const image = try arena.alloc(u8, @intCast(high - low));
    @memset(image, 0);
    for (list.items) |x|
        @memcpy(image[@intCast(x.lma - low)..][0..@intCast(x.sec.size)], e.data[@intCast(x.sec.offset)..][0..@intCast(x.sec.size)]);
    try write(args[1], image);
}

/// Matches section names; a trailing `*` is a wildcard.
fn matches(patterns: []const []const u8, name: []const u8) bool {
    for (patterns) |p| {
        if (mem.endsWith(u8, p, "*")) {
            if (mem.startsWith(u8, name, p[0 .. p.len - 1])) return true;
        } else if (mem.eql(u8, p, name)) return true;
    }
    return false;
}

/// strip in out all|sections [removed sections]: segments keep their offsets.
fn strip(args: []const []const u8) !void {
    const e = try Elf.open(args[0]);
    const all = mem.eql(u8, args[2], "all");
    const removed = args[3..];
    const secs = try e.sections();

    const map = try arena.alloc(u32, secs.len);
    var kept: std.ArrayList(usize) = .empty;
    var end: u64 = 0;
    for (try e.segments()) |g| end = @max(end, g.offset + g.filesz);
    for (secs, 0..) |s, i| {
        map[i] = 0;
        const alloc = s.flags & SHF_ALLOC != 0;
        // The section names are written anew.
        const keep = i == 0 or (!mem.eql(u8, s.name, ".shstrtab") and !matches(removed, s.name) and if (alloc) true else !all);
        if (!keep) continue;
        map[i] = @intCast(kept.items.len);
        try kept.append(arena, i);
        if (alloc and s.type != SHT.nobits) end = @max(end, s.offset + s.size);
    }

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, e.data[0..@intCast(end)]);
    var names: std.ArrayList(u8) = .empty;
    try names.append(arena, 0);
    var headers: std.ArrayList(u8) = .empty;
    const shstrtab_index: u32 = @intCast(kept.items.len);

    for (kept.items) |i| {
        var s = secs[i];
        if (i != 0) {
            s.name_off = @intCast(names.items.len);
            try names.appendSlice(arena, s.name);
            try names.append(arena, 0);
        }
        if (s.flags & SHF_ALLOC == 0 and s.type != SHT.nobits and i != 0) {
            try out.appendNTimes(arena, 0, @intCast(alignUp(out.items.len, s.alignment) - out.items.len));
            const body = e.data[@intCast(s.offset)..][0..@intCast(s.size)];
            s.offset = out.items.len;
            try out.appendSlice(arena, body);
            if (s.type == SHT.symtab) {
                // Drop the symbols of removed sections.
                const size: usize = @intCast(e.symsize());
                const index_at: usize = if (e.is64) 6 else 14;
                const table = out.items[@intCast(s.offset)..];
                const locals = s.info;
                var n: usize = 0;
                for (0..table.len / size) |sym| {
                    const entry = table[sym * size ..][0..size];
                    const ndx = mem.readInt(u16, entry[index_at..][0..2], .little);
                    if (ndx != 0 and ndx < secs.len) {
                        if (map[ndx] == 0) {
                            if (sym < locals) s.info -= 1;
                            continue;
                        }
                        mem.writeInt(u16, entry[index_at..][0..2], @intCast(map[ndx]), .little);
                    }
                    mem.copyForwards(u8, table[n * size ..][0..size], entry);
                    n += 1;
                }
                s.size = n * size;
                out.shrinkRetainingCapacity(@intCast(s.offset + s.size));
            } else if (s.type == SHT.rela or s.type == SHT.rel) {
                fatal("{s}: cannot keep relocations in {s}", .{ args[0], s.name });
            }
        }
        if (s.link < map.len) s.link = map[s.link];
        try appendSection(&headers, e.is64, s);
    }
    const name_off: u32 = @intCast(names.items.len);
    try names.appendSlice(arena, ".shstrtab\x00");
    const names_at = out.items.len;
    try out.appendSlice(arena, names.items);
    try appendSection(&headers, e.is64, .{
        .name_off = name_off,
        .type = SHT.strtab,
        .flags = 0,
        .addr = 0,
        .offset = names_at,
        .size = names.items.len,
        .link = 0,
        .info = 0,
        .alignment = 1,
        .entsize = 0,
    });
    try out.appendNTimes(arena, 0, @intCast(alignUp(out.items.len, 8) - out.items.len));
    const shoff = out.items.len;
    try out.appendSlice(arena, headers.items);
    setHeader(out.items, e.is64, shoff, @intCast(shstrtab_index + 1), @intCast(shstrtab_index));
    try write(args[1], out.items);
}

fn setHeader(d: []u8, is64: bool, shoff: u64, count: u16, strndx: u16) void {
    if (is64) mem.writeInt(u64, d[40..48], shoff, .little) else mem.writeInt(u32, d[32..36], @intCast(shoff), .little);
    const n: usize = if (is64) 60 else 48;
    mem.writeInt(u16, d[n..][0..2], count, .little);
    mem.writeInt(u16, d[n + 2 ..][0..2], strndx, .little);
}

fn appendSection(out: *std.ArrayList(u8), is64: bool, s: Elf.Section) !void {
    var buf: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try w.writeInt(u32, s.name_off, .little);
    try w.writeInt(u32, s.type, .little);
    if (is64) {
        for ([_]u64{ s.flags, s.addr, s.offset, s.size }) |x| try w.writeInt(u64, x, .little);
        try w.writeInt(u32, s.link, .little);
        try w.writeInt(u32, s.info, .little);
        for ([_]u64{ s.alignment, s.entsize }) |x| try w.writeInt(u64, x, .little);
    } else {
        for ([_]u64{ s.flags, s.addr, s.offset, s.size, s.link, s.info, s.alignment, s.entsize }) |x|
            try w.writeInt(u32, @intCast(x), .little);
    }
    try out.appendSlice(arena, w.buffered());
}

/// objcopy --prefix-symbols: prefix in out
fn prefixSymbols(args: []const []const u8) !void {
    const prefix = args[0];
    const e = try Elf.open(args[1]);
    const secs = try e.sections();
    const table_index = for (secs, 0..) |s, i| {
        if (s.type == SHT.symtab) break i;
    } else fatal("{s}: no symbols", .{args[1]});
    const table = secs[table_index];
    const strings = secs[table.link];

    // The string table may also name sections, so the old one stays in front.
    var names: std.ArrayList(u8) = .empty;
    try names.appendSlice(arena, e.data[@intCast(strings.offset)..][0..@intCast(strings.size)]);
    for (try e.symbols(secs), 0..) |s, i| {
        if (s.name.len == 0 or s.info & 0xf == 3) continue;
        const at = table.offset + i * e.symsize();
        mem.writeInt(u32, e.data[@intCast(at)..][0..4], @intCast(names.items.len), .little);
        try names.appendSlice(arena, prefix);
        try names.appendSlice(arena, s.name);
        try names.append(arena, 0);
    }
    const header = e.shoff() + table.link * e.shentsize();
    if (e.is64) {
        mem.writeInt(u64, e.data[@intCast(header + 24)..][0..8], e.data.len, .little);
        mem.writeInt(u64, e.data[@intCast(header + 32)..][0..8], names.items.len, .little);
    } else {
        mem.writeInt(u32, e.data[@intCast(header + 16)..][0..4], @intCast(e.data.len), .little);
        mem.writeInt(u32, e.data[@intCast(header + 20)..][0..4], @intCast(names.items.len), .little);
    }
    try write(args[2], try mem.concat(arena, u8, &.{ e.data, names.items }));
}

/// The EFI stub's STUBCPY step: in out [removed sections]. Sections are marked
/// SHF_EXCLUDE, which makes the final link drop them.
fn stubcopy(args: []const []const u8) !void {
    const e = try Elf.open(args[0]);
    const secs = try e.sections();
    for (secs, 0..) |s, i| {
        if (s.type == SHT.rela and e.is64 and s.info < secs.len and secs[s.info].flags & SHF_ALLOC != 0) {
            var off: u64 = 0;
            while (off < s.size) : (off += 24) {
                if (e.int(u32, s.offset + off + 8) == 1)
                    fatal("{s}: absolute symbol references not allowed in the EFI stub ({s})", .{ args[0], s.name });
            }
        }
        if (!matches(args[2..], s.name)) continue;
        const at: usize = @intCast(e.shoff() + i * e.shentsize() + 8);
        mem.writeInt(u32, e.data[at..][0..4], @intCast((s.flags | SHF_EXCLUDE) & 0xffffffff), .little);
    }
    try write(args[1], e.data);
}

/// kallsyms/objtool/sorttable modify their input: in out command...
fn inplace(args: []const []const u8) !void {
    try write(args[1], try read(args[0]));
    const argv = try mem.concat(arena, []const u8, &.{ args[2..], args[1..2] });
    try spawn(argv, null);
}

fn spawn(argv: []const []const u8, stdout: ?Io.File) !void {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = if (stdout) |f| .{ .file = f } else .inherit,
        .stderr = .inherit,
    });
    switch (try child.wait(io)) {
        .exited => |code| if (code != 0) fatal("{s} exited with {d}", .{ argv[0], code }),
        else => fatal("{s} crashed", .{argv[0]}),
    }
}

/// kallsyms out.S out.bin command...: the assembly refers to the binary part by
/// path, which has to be a bare name because build outputs move.
fn kallsyms(args: []const []const u8) !void {
    {
        var f = try Io.Dir.cwd().createFile(io, args[0], .{});
        defer f.close(io);
        try spawn(try mem.concat(arena, []const u8, &.{ args[2..], args[1..2] }), f);
    }
    const text = try read(args[0]);
    try write(args[0], try mem.replaceOwned(u8, arena, text, args[1], std.fs.path.basename(args[1])));
}

// ----------------------------------------------------------------- generators

/// Concatenates the inputs into a gzip file: out in...
fn gzip(args: []const []const u8) !void {
    const flate = std.compress.flate;
    var f = try Io.Dir.cwd().createFile(io, args[0], .{});
    defer f.close(io);
    var out_buf: [1 << 16]u8 = undefined;
    var out = f.writerStreaming(io, &out_buf);
    const window = try arena.alloc(u8, flate.max_window_len);
    var c: flate.Compress = try .init(&out.interface, window, .gzip, .level_9);
    for (args[1..]) |path| try c.writer.writeAll(try read(path));
    try c.finish();
    try out.interface.flush();
}

/// Turns the `.ascii "->NAME value comment"` lines of a .s file into a header:
/// guard in out
fn offsets(args: []const []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "#ifndef {s}\n#define {s}\n/* Generated from {s} */\n\n", .{
        args[0], args[0], std.fs.path.basename(args[1]),
    });
    var it = mem.splitScalar(u8, try read(args[1]), '\n');
    while (it.next()) |raw| {
        var line = mem.trim(u8, raw, " \t");
        if (!mem.startsWith(u8, line, ".ascii")) continue;
        const open = mem.indexOfScalar(u8, line, '"') orelse continue;
        const close = mem.lastIndexOfScalar(u8, line, '"').?;
        line = line[open + 1 .. close];
        if (!mem.startsWith(u8, line, "->")) continue;
        line = line[2..];
        if (mem.startsWith(u8, line, "#")) {
            try out.print(arena, "/* {s} */\n", .{line[1..]});
        } else if (line.len == 0) {
            try out.append(arena, '\n');
        } else {
            const a = mem.indexOfScalar(u8, line, ' ') orelse fatal("bad offset line: {s}", .{line});
            const b = mem.indexOfScalarPos(u8, line, a + 1, ' ') orelse line.len;
            try out.print(arena, "#define {s} {s} /* {s} */\n", .{
                line[0..a], mem.trimStart(u8, line[a + 1 .. b], "$#"), mem.trim(u8, line[b..], " "),
            });
        }
    }
    try out.appendSlice(arena, "\n#endif\n");
    try write(args[2], out.items);
}

/// kernel/time/timeconst.bc: hz out
fn timeconst(args: []const []const u8) !void {
    const hz = try std.fmt.parseInt(u128, args[0], 10);
    if (hz < 2) fatal("HZ={d} makes no sense", .{hz});
    const H = struct {
        fn fmul(b: u7, n: u128, d: u128) u128 {
            return ((@as(u128, 1) << b) * n + d - 1) / d;
        }
        fn fadj(b: u7, n: u128, d0: u128) u128 {
            const d = d0 / std.math.gcd(n, d0);
            return (@as(u128, 1) << b) * (d - 1) / d;
        }
        fn fmuls(n: u128, d: u128) u7 {
            var s: u7 = 0;
            while (fmul(s, n, d) < 1 << 31) s += 1;
            return s;
        }
    };
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena,
        \\/* Time conversion constants for HZ == {d} */
        \\#ifndef KERNEL_TIMECONST_H
        \\#define KERNEL_TIMECONST_H
        \\
        \\#include <linux/param.h>
        \\#include <linux/types.h>
        \\
        \\#if HZ != {d}
        \\#error "include/generated/timeconst.h has the wrong HZ value!"
        \\#endif
        \\
        \\
    , .{ hz, hz });
    for ([_]struct { []const u8, u128 }{ .{ "MSEC", 1000 }, .{ "USEC", 1000000 }, .{ "NSEC", 1000000000 } }) |unit| {
        const name, const per = unit;
        if (per <= 1000000) for ([_]bool{ true, false }) |from_hz| {
            const n = if (from_hz) per else hz;
            const d = if (from_hz) hz else per;
            const s = H.fmuls(n, d);
            const a = if (from_hz) "HZ" else name;
            const b = if (from_hz) name else "HZ";
            try out.print(arena,
                \\#define {s}_TO_{s}_MUL32 U64_C(0x{X})
                \\#define {s}_TO_{s}_ADJ32 U64_C(0x{X})
                \\#define {s}_TO_{s}_SHR32 {d}
                \\
            , .{ a, b, H.fmul(s, n, d), a, b, H.fadj(s, n, d), a, b, s });
        };
        const g = std.math.gcd(hz, per);
        try out.print(arena,
            \\#define HZ_TO_{s}_NUM {d}
            \\#define HZ_TO_{s}_DEN {d}
            \\#define {s}_TO_HZ_NUM {d}
            \\#define {s}_TO_HZ_DEN {d}
            \\
            \\
        , .{ name, per / g, name, hz / g, name, hz / g, name, per / g });
    }
    try out.appendSlice(arena, "#endif /* KERNEL_TIMECONST_H */\n");
    try write(args[1], out.items);
}

/// Addresses of selected symbols as macros: in out
fn symbolHeader(args: []const []const u8, prefix: []const u8, as_ul: bool, names: []const []const u8) !void {
    const e = try Elf.open(args[0]);
    const secs = try e.sections();
    var out: std.ArrayList(u8) = .empty;
    for (try e.symbols(secs)) |s| {
        if (symbolLetter(s, secs) == null or s.shndx == 0) continue;
        const wanted = for (names) |n| {
            if (mem.indexOfScalar(u8, n, '*')) |star| {
                if (s.name.len + 1 >= n.len and mem.startsWith(u8, s.name, n[0..star]) and mem.endsWith(u8, s.name, n[star + 1 ..])) break true;
            } else if (mem.eql(u8, n, s.name)) break true;
        } else false;
        if (!wanted) continue;
        if (as_ul)
            try out.print(arena, "#define {s}{s} _AC(0x{x:0>16},UL)\n", .{ prefix, s.name, s.value })
        else
            try out.print(arena, "#define {s}{s} 0x{x:0>16}\n", .{ prefix, s.name, s.value });
    }
    try write(args[1], out.items);
}

/// Linker script lines giving real mode symbols physical aliases: out in...
fn pasyms(args: []const []const u8) !void {
    var lines: std.ArrayList([]const u8) = .empty;
    for (args[1..]) |path| {
        const e = try Elf.open(path);
        const secs = try e.sections();
        for (try e.symbols(secs)) |s| {
            const letter = symbolLetter(s, secs) orelse continue;
            if (mem.indexOfScalar(u8, "ABCDGRSTVW", letter) == null) continue;
            try lines.append(arena, try std.fmt.allocPrint(arena, "pa_{s} = {s};\n", .{ s.name, s.name }));
        }
    }
    mem.sort([]const u8, lines.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return mem.lessThan(u8, a, b);
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    for (lines.items, 0..) |l, i| {
        if (i > 0 and mem.eql(u8, l, lines.items[i - 1])) continue;
        try out.appendSlice(arena, l);
    }
    try write(args[0], out.items);
}

/// setup.bin padded to 4 KiB followed by the protected mode part: setup vmlinux out
fn bzimage(args: []const []const u8) !void {
    const setup = try read(args[0]);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, setup);
    try out.appendNTimes(arena, 0, @intCast(alignUp(setup.len, 4096) - setup.len));
    try out.appendSlice(arena, try read(args[1]));
    try write(args[2], out.items);
}

/// Extracts .modinfo and the list of built-in modules: in modinfo builtin
fn modinfo(args: []const []const u8) !void {
    const e = try Elf.open(args[0]);
    const info = for (try e.sections()) |s| {
        if (mem.eql(u8, s.name, ".modinfo")) break e.data[@intCast(s.offset)..][0..@intCast(s.size)];
    } else fatal("{s}: no .modinfo", .{args[0]});
    try write(args[1], info);
    var out: std.ArrayList(u8) = .empty;
    var last: []const u8 = "";
    var it = mem.splitScalar(u8, info, 0);
    while (it.next()) |entry| {
        const eq = mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (!mem.endsWith(u8, entry[0..eq], ".file")) continue;
        var files = mem.tokenizeScalar(u8, entry[eq + 1 ..], ' ');
        while (files.next()) |f| {
            if (mem.eql(u8, f, last)) continue;
            last = f;
            try out.print(arena, "kernel/{s}.ko\n", .{f});
        }
    }
    try write(args[2], out.items);
}

/// net/wireless/shipped-certs.c: out in...
fn regdbCerts(args: []const []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "#include \"reg.h\"\nconst u8 shipped_regdb_certs[] = {\n\n");
    for (args[1..]) |path| try out.appendSlice(arena, try read(path));
    try out.appendSlice(arena, "};\nunsigned int shipped_regdb_certs_len = sizeof(shipped_regdb_certs);\n");
    try write(args[0], out.items);
}

/// modpost names its outputs after its inputs, so give it a directory where
/// they have the names Kbuild would use:
/// outdir modpost vmlinux.o flags... -- (name.o path)...
fn modpost(args: []const []const u8) !void {
    const split = for (args, 0..) |a, i| {
        if (mem.eql(u8, a, "--")) break i;
    } else fatal("modpost: missing --", .{});
    var dir = try Io.Dir.cwd().createDirPathOpen(io, args[0], .{});
    defer dir.close(io);
    var order: std.ArrayList(u8) = .empty;
    try dir.symLink(io, args[2], "vmlinux.o", .{});
    var i = split + 1;
    while (i + 1 < args.len) : (i += 2) {
        if (std.fs.path.dirname(args[i])) |d| try dir.createDirPath(io, d);
        try dir.symLink(io, args[i + 1], args[i], .{});
        try order.print(arena, "{s}\n", .{args[i]});
    }
    try dir.writeFile(io, .{ .sub_path = "modules.order", .data = order.items });

    const argv = try mem.concat(arena, []const u8, &.{
        args[1..2], args[3..split], &.{ "-o", "Module.symvers", "-T", "modules.order", "vmlinux.o" },
    });
    var child = try std.process.spawn(io, .{ .argv = argv, .cwd = .{ .dir = dir }, .stdin = .ignore });
    switch (try child.wait(io)) {
        .exited => |code| if (code != 0) fatal("modpost exited with {d}", .{code}),
        else => fatal("modpost crashed", .{}),
    }
    try dir.deleteFile(io, "vmlinux.o");
    i = split + 1;
    while (i + 1 < args.len) : (i += 2) try dir.deleteFile(io, args[i]);
}

const Oid = struct {
    name: []const u8,
    index: usize,
    octets: []const u8,
    hash: u8,

    fn lessThan(_: void, a: Oid, b: Oid) bool {
        if (a.hash != b.hash) return a.hash < b.hash;
        if (a.octets.len != b.octets.len) return a.octets.len < b.octets.len;
        var i = a.octets.len;
        while (i > 0) {
            i -= 1;
            if (a.octets[i] != b.octets[i]) return a.octets[i] < b.octets[i];
        }
        return false;
    }
};

/// lib/build_OID_registry, which needs bc and writes garbage without it.
fn oidRegistry(args: []const []const u8) !void {
    var oids: std.ArrayList(Oid) = .empty;
    var total: usize = 0;
    var lines = mem.splitScalar(u8, try read(args[0]), '\n');
    while (lines.next()) |line| {
        var words = mem.tokenizeAny(u8, line, " \t");
        const name = words.next() orelse continue;
        if (!mem.startsWith(u8, name, "OID_") or name[name.len - 1] != ',') continue;
        if (!mem.eql(u8, words.next() orelse continue, "/*")) continue;
        const text = words.next() orelse continue;
        if (!std.ascii.isDigit(text[0]) or !mem.startsWith(u8, words.next() orelse continue, "*/")) continue;

        var octets: std.ArrayList(u8) = .empty;
        var parts = mem.splitScalar(u8, text, '.');
        const first = try std.fmt.parseInt(u8, parts.next().?, 10);
        try octets.append(arena, first * 40 + try std.fmt.parseInt(u8, parts.next().?, 10));
        while (parts.next()) |part| {
            const n = try std.fmt.parseInt(u64, part, 10);
            var groups: u6 = 1;
            while (groups < 10 and n >> (groups * 7) != 0) groups += 1;
            while (groups > 0) {
                groups -= 1;
                const more: u8 = if (groups > 0) 0x80 else 0;
                try octets.append(arena, @as(u8, @truncate(n >> (groups * 7))) & 0x7f | more);
            }
        }
        var hash: u64 = octets.items.len - 1;
        for (octets.items) |o| hash += @as(u64, o) * 33;
        hash = (hash >> 24) ^ (hash >> 16) ^ (hash >> 8) ^ hash;
        try oids.append(arena, .{
            .name = name[4 .. name.len - 1],
            .index = total,
            .octets = octets.items,
            .hash = @truncate(hash),
        });
        total += octets.items.len;
    }
    if (oids.items.len == 0) fatal("{s}: no OIDs found", .{args[0]});

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "static const unsigned {s} oid_index[OID__NR + 1] = {{\n", .{if (total <= 255) "char" else "short"});
    for (oids.items) |o| try out.print(arena, "\t[OID_{s}] = {d},\n", .{ o.name, o.index });
    try out.print(arena, "\t[OID__NR] = {d}\n}};\n\nstatic const unsigned char oid_data[{d}] = {{\n", .{ total, total });
    for (oids.items) |o| {
        try out.append(arena, '\t');
        for (o.octets) |b| try out.print(arena, "{d}, ", .{b});
        try out.print(arena, "\t// {s}\n", .{o.name});
    }
    const bits: u8 = if (oids.items.len <= 256) 8 else 16;
    try out.print(arena, "}};\n\nstatic const struct {{\n\tunsigned char hash;\n\tenum OID oid : {d};\n}} oid_search_table[OID__NR] = {{\n", .{bits});
    mem.sort(Oid, oids.items, {}, Oid.lessThan);
    for (oids.items, 0..) |o, i| try out.print(arena, "\t[{d}] = {{ {d}, OID_{s} }}, // {x}\n", .{ i, o.hash, o.name, o.octets });
    try out.appendSlice(arena, "};\n");
    try write(args[1], out.items);
}
