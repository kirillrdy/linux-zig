//! A small evaluator for the subset of GNU make that Kbuild relies on.
//!
//! It reads makefiles, evaluates variables, conditionals, functions and
//! target-specific variables, and records (but never runs) rules. `build.zig`
//! uses it to ask the kernel's own makefiles which objects exist and which
//! flags each one is compiled with, and then turns the answers into build steps.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const List = std.ArrayList(u8);
const mem = std.mem;

pub const Var = struct {
    value: []const u8,
    recursive: bool,
    origin: Origin = .file,
    exported: bool = false,

    pub const Origin = enum { file, environment, command_line, automatic };
};

pub const Op = enum { recursive, simple, append, conditional, shell };

pub const TargetVar = struct {
    target: []const u8,
    name: []const u8,
    op: Op,
    value: []const u8,
    /// Private variables are not inherited by prerequisites.
    private: bool,
};

pub const Rule = struct {
    targets: []const u8,
    /// Pattern of a static pattern rule, or empty.
    target_pattern: []const u8,
    prereqs: []const u8,
    recipe: std.ArrayList([]const u8) = .empty,
};

const Vars = std.array_hash_map.String(Var);

/// Files and directories are shared by every evaluator in one configure run.
pub const Shared = struct {
    gpa: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    /// Every file or directory consulted, so the configuration can be cached.
    files: std.array_hash_map.String(?[]const []const u8) = .empty,
    dirs: std.array_hash_map.String(?[]const []const u8) = .empty,
    shell_cache: std.array_hash_map.String([]const u8) = .empty,

    fn lines(s: *Shared, path: []const u8) ?[]const []const u8 {
        const gop = s.files.getOrPut(s.gpa, path) catch @panic("OOM");
        if (gop.found_existing) return gop.value_ptr.*;
        gop.key_ptr.* = s.gpa.dupe(u8, path) catch @panic("OOM");
        gop.value_ptr.* = null;
        const text = Io.Dir.cwd().readFileAlloc(s.io, path, s.gpa, .unlimited) catch return null;
        var out: std.ArrayList([]const u8) = .empty;
        var it = mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| out.append(s.gpa, line) catch @panic("OOM");
        gop.value_ptr.* = out.items;
        return out.items;
    }

    fn dir(s: *Shared, path: []const u8) ?[]const []const u8 {
        const gop = s.dirs.getOrPut(s.gpa, path) catch @panic("OOM");
        if (gop.found_existing) return gop.value_ptr.*;
        gop.key_ptr.* = s.gpa.dupe(u8, path) catch @panic("OOM");
        gop.value_ptr.* = null;
        var d = Io.Dir.cwd().openDir(s.io, path, .{ .iterate = true }) catch return null;
        defer d.close(s.io);
        var out: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        while (it.next(s.io) catch null) |entry|
            out.append(s.gpa, s.gpa.dupe(u8, entry.name) catch @panic("OOM")) catch @panic("OOM");
        mem.sort([]const u8, out.items, {}, lessThan);
        gop.value_ptr.* = out.items;
        return out.items;
    }

    /// Whether `path` exists, answered from cached directory listings.
    pub fn exists(s: *Shared, path: []const u8) bool {
        var p = path;
        while (p.len > 1 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
        const base = std.fs.path.basename(p);
        if (base.len == 0 or mem.eql(u8, base, ".") or mem.eql(u8, base, ".."))
            return s.dir(p) != null;
        const entries = s.dir(std.fs.path.dirname(p) orelse ".") orelse return false;
        return std.sort.binarySearch([]const u8, entries, base, struct {
            fn cmp(key: []const u8, item: []const u8) std.math.Order {
                return mem.order(u8, key, item);
            }
        }.cmp) != null;
    }
};

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return mem.lessThan(u8, a, b);
}

pub const Make = struct {
    arena: Allocator,
    shared: *Shared,
    /// Working directory of `$(shell)` and base of relative paths.
    objtree: []const u8,
    vars: Vars = .empty,
    /// Automatic and target-specific variables of the target being queried.
    overlay: ?*Vars = null,
    target_vars: std.ArrayList(TargetVar) = .empty,
    rules: std.ArrayList(Rule) = .empty,
    makefile_list: List = .empty,
    /// Arguments of the `$(call)` being expanded.
    call_args: []const []const u8 = &.{},
    trace_warnings: bool = true,

    pub fn init(arena: Allocator, shared: *Shared, objtree: []const u8) Make {
        return .{ .arena = arena, .shared = shared, .objtree = objtree };
    }

    /// The evaluator for a recursive make: only exported variables survive.
    pub fn submake(m: *Make, arena: Allocator) Make {
        var child: Make = .init(arena, m.shared, m.objtree);
        for (m.vars.keys(), m.vars.values()) |name, v| {
            if (!v.exported and v.origin != .command_line) continue;
            const value = if (v.recursive) m.expand(v.value) else v.value;
            // Values pass through the environment, where `$` is not escaped.
            child.vars.put(arena, name, .{
                .value = arena.dupe(u8, value) catch @panic("OOM"),
                .recursive = true,
                .origin = if (v.origin == .command_line) .command_line else .environment,
                .exported = true,
            }) catch @panic("OOM");
        }
        return child;
    }

    fn dupe(m: *Make, s: []const u8) []const u8 {
        return m.arena.dupe(u8, s) catch @panic("OOM");
    }

    // ---------------------------------------------------------------- variables

    pub fn set(m: *Make, name: []const u8, value: []const u8, origin: Var.Origin) void {
        m.vars.put(m.arena, m.dupe(name), .{
            .value = m.dupe(value),
            .recursive = false,
            .origin = origin,
        }) catch @panic("OOM");
    }

    fn lookup(m: *Make, name: []const u8) ?Var {
        if (m.overlay) |o| if (o.get(name)) |v| return v;
        if (m.vars.get(name)) |v| return v;
        if (mem.eql(u8, name, "MAKEFILE_LIST"))
            return .{ .value = m.makefile_list.items, .recursive = false };
        if (m.shared.environ.get(name)) |v|
            return .{ .value = v, .recursive = true, .origin = .environment };
        return null;
    }

    /// The expanded value of a variable; empty when undefined.
    pub fn get(m: *Make, name: []const u8) []const u8 {
        const v = m.lookup(name) orelse return "";
        return if (v.recursive) m.expand(v.value) else v.value;
    }

    pub fn words(m: *Make, name: []const u8) []const []const u8 {
        return split(m.arena, m.get(name));
    }

    fn assignTo(m: *Make, table: *Vars, name: []const u8, op: Op, value: []const u8, override: bool) void {
        const old: ?Var = table.get(name) orelse if (table != &m.vars) m.vars.get(name) else null;
        if (old) |o| if (o.origin == .command_line and !override and table == &m.vars) return;
        var new: Var = .{ .value = "", .recursive = false, .exported = if (old) |o| o.exported else false };
        switch (op) {
            .recursive => {
                new.recursive = true;
                new.value = value;
            },
            .simple => new.value = m.expand(value),
            .shell => new.value = m.shell(m.expand(value)),
            .conditional => {
                if (old != null or m.lookup(name) != null) return;
                new.recursive = true;
                new.value = value;
            },
            .append => if (old orelse m.lookup(name)) |o| {
                const add = if (o.recursive) value else m.expand(value);
                new.recursive = o.recursive;
                new.value = if (o.value.len == 0)
                    add
                else
                    mem.concat(m.arena, u8, &.{ o.value, " ", add }) catch @panic("OOM");
            } else {
                new.recursive = true;
                new.value = value;
            },
        }
        new.value = m.dupe(new.value);
        table.put(m.arena, m.dupe(name), new) catch @panic("OOM");
    }

    fn setExported(m: *Make, name: []const u8, exported: bool) void {
        const gop = m.vars.getOrPut(m.arena, m.dupe(name)) catch @panic("OOM");
        if (!gop.found_existing) {
            const env = m.shared.environ.get(name);
            gop.value_ptr.* = .{ .value = env orelse "", .recursive = false };
        }
        gop.value_ptr.exported = exported;
    }

    /// Prepares automatic and target-specific variables for expanding flags of
    /// `target`. `inherit` lists targets that pull this one in as a prerequisite
    /// and so pass on their non-private variables.
    pub fn enterTarget(m: *Make, target: []const u8, stem: []const u8, first: []const u8, inherit: []const []const u8) void {
        const table = m.arena.create(Vars) catch @panic("OOM");
        table.* = .empty;
        m.overlay = table;
        const auto = [_][2][]const u8{
            .{ "@", target },
            .{ "*", stem },
            .{ "<", first },
            .{ "^", first },
            .{ "@F", std.fs.path.basename(target) },
            .{ "@D", std.fs.path.dirname(target) orelse "." },
        };
        for (auto) |a| table.put(m.arena, a[0], .{
            .value = a[1],
            .recursive = false,
            .origin = .automatic,
        }) catch @panic("OOM");
        for (inherit) |from| m.applyTargetVars(table, from, true);
        m.applyTargetVars(table, target, false);
    }

    fn applyTargetVars(m: *Make, table: *Vars, target: []const u8, inherited: bool) void {
        for ([_]bool{ true, false }) |patterns| for (m.target_vars.items) |tv| {
            if (inherited and tv.private) continue;
            const is_pattern = mem.indexOfScalar(u8, tv.target, '%') != null;
            if (is_pattern != patterns) continue;
            if (!(if (is_pattern) matchPattern(tv.target, target) != null else mem.eql(u8, tv.target, target))) continue;
            m.assignTo(table, tv.name, tv.op, tv.value, true);
        };
    }

    pub fn leaveTarget(m: *Make) void {
        m.overlay = null;
    }

    // ---------------------------------------------------------------- parsing

    const Cond = struct { active: bool, taken: bool, parent: bool };

    pub fn include(m: *Make, path: []const u8) error{FileNotFound}!void {
        const full = m.resolve(path);
        const lines = m.shared.lines(full) orelse return error.FileNotFound;
        m.makefile_list.print(m.arena, " {s}", .{path}) catch @panic("OOM");
        m.parse(lines);
    }

    fn resolve(m: *Make, path: []const u8) []const u8 {
        return std.fs.path.resolvePosix(m.arena, &.{ m.objtree, path }) catch @panic("OOM");
    }

    pub fn parseText(m: *Make, text: []const u8) void {
        var out: std.ArrayList([]const u8) = .empty;
        var it = mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| out.append(m.arena, line) catch @panic("OOM");
        m.parse(out.items);
    }

    fn parse(m: *Make, lines: []const []const u8) void {
        var conds: std.ArrayList(Cond) = .empty;
        var in_rule = false;
        var rule_index: ?usize = null;
        var i: usize = 0;
        while (i < lines.len) {
            const first = lines[i];
            const active = conds.items.len == 0 or conds.items[conds.items.len - 1].active;

            if (first.len > 0 and first[0] == '\t' and in_rule) {
                // Recipe: keep continuation lines verbatim.
                var text: List = .empty;
                text.appendSlice(m.arena, first[1..]) catch @panic("OOM");
                while (endsInBackslash(lines[i]) and i + 1 < lines.len) {
                    i += 1;
                    const next = lines[i];
                    text.append(m.arena, '\n') catch @panic("OOM");
                    text.appendSlice(m.arena, if (next.len > 0 and next[0] == '\t') next[1..] else next) catch @panic("OOM");
                }
                i += 1;
                if (active) if (rule_index) |r|
                    m.rules.items[r].recipe.append(m.arena, text.items) catch @panic("OOM");
                continue;
            }

            const line = m.joinLine(lines, &i);
            const t = mem.trim(u8, line, " \t");
            if (t.len == 0) continue;

            const word_end = mem.indexOfAny(u8, t, " \t(") orelse t.len;
            const word = t[0..word_end];
            const rest = mem.trim(u8, t[word_end..], " \t");

            if (isConditional(word)) {
                const value = active and m.condition(word, rest);
                conds.append(m.arena, .{ .active = value, .taken = value, .parent = active }) catch @panic("OOM");
                continue;
            }
            if (mem.eql(u8, word, "else")) {
                const c = &conds.items[conds.items.len - 1];
                const w2_end = mem.indexOfAny(u8, rest, " \t(") orelse rest.len;
                if (isConditional(rest[0..w2_end])) {
                    c.active = c.parent and !c.taken and
                        m.condition(rest[0..w2_end], mem.trim(u8, rest[w2_end..], " \t"));
                } else c.active = c.parent and !c.taken;
                c.taken = c.taken or c.active;
                continue;
            }
            if (mem.eql(u8, word, "endif")) {
                _ = conds.pop();
                continue;
            }
            if (mem.eql(u8, word, "define") or
                (mem.eql(u8, word, "export") and mem.startsWith(u8, rest, "define ")))
            {
                const spec = if (mem.eql(u8, word, "define")) rest else mem.trim(u8, rest["define ".len..], " \t");
                var body: List = .empty;
                var depth: usize = 1;
                var any = false;
                while (i < lines.len) : (i += 1) {
                    const l = lines[i];
                    const lt = mem.trim(u8, l, " \t");
                    if (mem.startsWith(u8, lt, "define ")) depth += 1;
                    if (mem.eql(u8, lt, "endef") or mem.startsWith(u8, lt, "endef ")) {
                        depth -= 1;
                        if (depth == 0) {
                            i += 1;
                            break;
                        }
                    }
                    if (any) body.append(m.arena, '\n') catch @panic("OOM");
                    any = true;
                    body.appendSlice(m.arena, l) catch @panic("OOM");
                }
                if (active) {
                    const a: Assignment = findAssignment(spec) orelse
                        .{ .name = spec, .op = .recursive, .value = "" };
                    m.assignTo(&m.vars, m.expand(a.name), a.op, body.items, false);
                }
                in_rule = false;
                continue;
            }
            if (!active) {
                // Track rule context so inactive recipes are not misparsed.
                if (line[0] != '\t') in_rule = findAssignment(t) == null and findRuleColon(t) != null;
                if (in_rule) rule_index = null;
                continue;
            }
            m.statement(t, word, rest, &in_rule, &rule_index);
        }
    }

    fn statement(m: *Make, t: []const u8, word: []const u8, rest: []const u8, in_rule: *bool, rule_index: *?usize) void {
        if (mem.eql(u8, word, "include") or mem.eql(u8, word, "-include") or mem.eql(u8, word, "sinclude")) {
            in_rule.* = false;
            for (split(m.arena, m.expand(rest))) |path| m.include(path) catch {
                if (word[0] == 'i') std.debug.panic("makefile not found: {s}", .{path});
            };
            return;
        }
        if (mem.eql(u8, word, "export") or mem.eql(u8, word, "unexport")) {
            in_rule.* = false;
            const on = word[0] == 'e';
            if (findAssignment(rest)) |a| {
                const name = m.expand(a.name);
                m.assignTo(&m.vars, name, a.op, a.value, false);
                m.setExported(name, on);
            } else for (split(m.arena, m.expand(rest))) |name| m.setExported(name, on);
            return;
        }
        if (mem.eql(u8, word, "override") or mem.eql(u8, word, "undefine")) {
            in_rule.* = false;
            if (findAssignment(rest)) |a| {
                m.assignTo(&m.vars, m.expand(a.name), a.op, a.value, true);
            } else if (word[0] == 'u') _ = m.vars.orderedRemove(m.expand(rest));
            return;
        }
        if (mem.eql(u8, word, "vpath")) return;

        if (findAssignment(t)) |a| {
            in_rule.* = false;
            m.assignTo(&m.vars, m.expand(a.name), a.op, a.value, false);
            return;
        }

        if (findRuleColon(t)) |colon| {
            const targets = m.expand(t[0..colon]);
            var after = t[colon + 1 ..];
            if (mem.startsWith(u8, after, ":")) after = after[1..];
            var spec = mem.trim(u8, after, " \t");
            var private = false;
            if (mem.startsWith(u8, spec, "private ")) {
                private = true;
                spec = mem.trim(u8, spec["private ".len..], " \t");
            }
            if (findAssignment(spec)) |a| {
                in_rule.* = false;
                const simple = a.op == .simple;
                const value = if (simple) m.expand(a.value) else a.value;
                for (split(m.arena, targets)) |target| m.target_vars.append(m.arena, .{
                    .target = target,
                    .name = m.expand(a.name),
                    // Already expanded: `$` must not be expanded again.
                    .op = a.op,
                    .value = if (simple) escapeDollars(m.arena, value) else value,
                    .private = private,
                }) catch @panic("OOM");
                return;
            }
            var pattern: []const u8 = "";
            var prereqs = m.expand(spec);
            if (findRuleColon(prereqs)) |c2| {
                pattern = mem.trim(u8, prereqs[0..c2], " \t");
                prereqs = prereqs[c2 + 1 ..];
            }
            rule_index.* = m.rules.items.len;
            m.rules.append(m.arena, .{
                .targets = targets,
                .target_pattern = pattern,
                .prereqs = prereqs,
            }) catch @panic("OOM");
            in_rule.* = true;
            return;
        }

        // A bare function call such as $(warning ...) or $(foreach ... $(eval ...)).
        const text = m.expand(t);
        if (mem.trim(u8, text, " \t\n").len != 0) m.parseText(text);
    }

    fn condition(m: *Make, word: []const u8, rest: []const u8) bool {
        if (mem.eql(u8, word, "ifdef") or mem.eql(u8, word, "ifndef")) {
            const name = mem.trim(u8, m.expand(rest), " \t");
            const defined = if (m.lookup(name)) |v| v.value.len != 0 else false;
            return defined == mem.eql(u8, word, "ifdef");
        }
        var a: []const u8 = "";
        var b: []const u8 = "";
        if (rest.len > 0 and rest[0] == '(') {
            const close = mem.lastIndexOfScalar(u8, rest, ')') orelse rest.len;
            const inner = rest[1..close];
            const comma = topLevelComma(inner, 0) orelse inner.len;
            a = m.expand(mem.trimEnd(u8, inner[0..comma], " \t"));
            b = if (comma < inner.len) m.expand(mem.trimStart(u8, inner[comma + 1 ..], " \t")) else "";
        } else if (rest.len > 0) {
            const q = rest[0];
            const end = mem.indexOfScalarPos(u8, rest, 1, q) orelse rest.len;
            a = m.expand(rest[1..end]);
            const second = mem.trim(u8, rest[@min(end + 1, rest.len)..], " \t");
            if (second.len > 1) {
                const end2 = mem.indexOfScalarPos(u8, second, 1, second[0]) orelse second.len;
                b = m.expand(second[1..end2]);
            }
        }
        return mem.eql(u8, a, b) == mem.eql(u8, word, "ifeq");
    }

    /// Joins continuation lines and strips the comment.
    fn joinLine(m: *Make, lines: []const []const u8, i: *usize) []const u8 {
        var line = lines[i.*];
        i.* += 1;
        if (endsInBackslash(line)) {
            var out: List = .empty;
            while (true) {
                const more = endsInBackslash(line);
                const body = if (more) mem.trimEnd(u8, line[0 .. line.len - 1], " \t") else line;
                if (out.items.len == 0) {
                    out.appendSlice(m.arena, body) catch @panic("OOM");
                } else {
                    out.append(m.arena, ' ') catch @panic("OOM");
                    out.appendSlice(m.arena, mem.trimStart(u8, body, " \t")) catch @panic("OOM");
                }
                if (!more or i.* >= lines.len) break;
                line = lines[i.*];
                i.* += 1;
            }
            line = out.items;
        }
        return m.stripComment(line);
    }

    fn stripComment(m: *Make, line: []const u8) []const u8 {
        if (mem.indexOfScalar(u8, line, '#') == null) return line;
        var out: List = .empty;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            if (line[i] == '\\' and i + 1 < line.len and line[i + 1] == '#') {
                out.append(m.arena, '#') catch @panic("OOM");
                i += 1;
            } else if (line[i] == '#') {
                break;
            } else out.append(m.arena, line[i]) catch @panic("OOM");
        }
        return out.items;
    }

    // ---------------------------------------------------------------- expansion

    pub fn expand(m: *Make, text: []const u8) []const u8 {
        if (mem.indexOfScalar(u8, text, '$') == null) return text;
        var out: List = .empty;
        m.expandInto(&out, text);
        return out.items;
    }

    fn expandInto(m: *Make, out: *List, text: []const u8) void {
        var i: usize = 0;
        while (i < text.len) {
            const d = mem.indexOfScalarPos(u8, text, i, '$') orelse {
                out.appendSlice(m.arena, text[i..]) catch @panic("OOM");
                return;
            };
            out.appendSlice(m.arena, text[i..d]) catch @panic("OOM");
            if (d + 1 >= text.len) return;
            const c = text[d + 1];
            if (c == '$') {
                out.append(m.arena, '$') catch @panic("OOM");
                i = d + 2;
            } else if (c == '(' or c == '{') {
                const end = matchParen(text, d + 1);
                m.reference(out, text[d + 2 .. end]);
                i = @min(end + 1, text.len);
            } else {
                m.variable(out, text[d + 1 .. d + 2]);
                i = d + 2;
            }
        }
    }

    fn variable(m: *Make, out: *List, name: []const u8) void {
        if (name.len > 0 and name.len <= 2 and std.ascii.isDigit(name[0])) {
            const n = std.fmt.parseInt(usize, name, 10) catch 0;
            if (n < m.call_args.len) out.appendSlice(m.arena, m.call_args[n]) catch @panic("OOM");
            return;
        }
        const v = m.lookup(name) orelse return;
        if (v.recursive) m.expandInto(out, v.value) else out.appendSlice(m.arena, v.value) catch @panic("OOM");
    }

    fn reference(m: *Make, out: *List, body: []const u8) void {
        const name_end = mem.indexOfAny(u8, body, " \t") orelse body.len;
        if (name_end < body.len) if (std.meta.stringToEnum(Function, body[0..name_end])) |f| {
            m.function(out, f, mem.trimStart(u8, body[name_end..], " \t"));
            return;
        };
        // $(var:a=b)
        if (substitutionColon(body)) |colon| {
            const spec = body[colon + 1 ..];
            if (topLevelIndex(spec, '=')) |eq| {
                var value_buf: List = .empty;
                m.variable(&value_buf, m.expand(body[0..colon]));
                const value = value_buf.items;
                var from = m.expand(spec[0..eq]);
                var to = m.expand(spec[eq + 1 ..]);
                if (mem.indexOfScalar(u8, from, '%') == null) {
                    from = mem.concat(m.arena, u8, &.{ "%", from }) catch @panic("OOM");
                    to = mem.concat(m.arena, u8, &.{ "%", to }) catch @panic("OOM");
                }
                m.patsubst(out, from, to, value);
                return;
            }
        }
        m.variable(out, m.expand(body));
    }

    const Function = enum {
        subst,
        patsubst,
        strip,
        findstring,
        filter,
        @"filter-out",
        sort,
        word,
        wordlist,
        words,
        firstword,
        lastword,
        dir,
        notdir,
        suffix,
        basename,
        addsuffix,
        addprefix,
        join,
        wildcard,
        realpath,
        abspath,
        @"if",
        @"or",
        @"and",
        intcmp,
        foreach,
        file,
        call,
        value,
        eval,
        origin,
        flavor,
        shell,
        @"error",
        warning,
        info,
        let,
    };

    fn argList(m: *Make, text: []const u8, max: usize) []const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var start: usize = 0;
        while (out.items.len + 1 < max) {
            const comma = topLevelComma(text, start) orelse break;
            out.append(m.arena, text[start..comma]) catch @panic("OOM");
            start = comma + 1;
        }
        out.append(m.arena, text[start..]) catch @panic("OOM");
        return out.items;
    }

    fn function(m: *Make, out: *List, f: Function, text: []const u8) void {
        const a = m.arena;
        const max: usize = switch (f) {
            .subst, .patsubst, .foreach, .@"if", .let, .wordlist => 3,
            .findstring, .filter, .@"filter-out", .word, .addsuffix, .addprefix, .join, .file => 2,
            .call, .@"or", .@"and" => std.math.maxInt(usize),
            .intcmp => 5,
            else => 1,
        };
        const raw = m.argList(text, max);
        const arg = struct {
            fn arg(mk: *Make, list: []const []const u8, i: usize) []const u8 {
                return if (i < list.len) mk.expand(list[i]) else "";
            }
        }.arg;
        switch (f) {
            .subst => {
                const from = arg(m, raw, 0);
                const to = arg(m, raw, 1);
                const in = arg(m, raw, 2);
                if (from.len == 0) {
                    out.appendSlice(a, in) catch @panic("OOM");
                } else out.appendSlice(a, mem.replaceOwned(u8, a, in, from, to) catch @panic("OOM")) catch @panic("OOM");
            },
            .patsubst => m.patsubst(out, mem.trim(u8, arg(m, raw, 0), " \t"), mem.trim(u8, arg(m, raw, 1), " \t"), arg(m, raw, 2)),
            .strip => emit(a, out, split(a, arg(m, raw, 0))),
            .findstring => {
                const needle = arg(m, raw, 0);
                if (mem.indexOf(u8, arg(m, raw, 1), needle) != null) out.appendSlice(a, needle) catch @panic("OOM");
            },
            .filter, .@"filter-out" => {
                const patterns = split(a, arg(m, raw, 0));
                var keep: std.ArrayList([]const u8) = .empty;
                for (split(a, arg(m, raw, 1))) |w| {
                    const hit = for (patterns) |p| {
                        if (matchPattern(p, w) != null) break true;
                    } else false;
                    if (hit == (f == .filter)) keep.append(a, w) catch @panic("OOM");
                }
                emit(a, out, keep.items);
            },
            .sort => {
                const list = split(a, arg(m, raw, 0));
                mem.sort([]const u8, list, {}, lessThan);
                var keep: std.ArrayList([]const u8) = .empty;
                for (list) |w| if (keep.items.len == 0 or !mem.eql(u8, keep.items[keep.items.len - 1], w))
                    keep.append(a, w) catch @panic("OOM");
                emit(a, out, keep.items);
            },
            .word => {
                const n = parseNum(arg(m, raw, 0));
                const list = split(a, arg(m, raw, 1));
                if (n >= 1 and n <= list.len) out.appendSlice(a, list[@intCast(n - 1)]) catch @panic("OOM");
            },
            .wordlist => {
                const list = split(a, arg(m, raw, 2));
                const s: usize = @intCast(@max(1, parseNum(arg(m, raw, 0))) - 1);
                const e: usize = @min(list.len, @as(usize, @intCast(@max(0, parseNum(arg(m, raw, 1))))));
                if (s < e) emit(a, out, list[s..e]);
            },
            .words => out.print(a, "{d}", .{split(a, arg(m, raw, 0)).len}) catch @panic("OOM"),
            .firstword, .lastword => {
                const list = split(a, arg(m, raw, 0));
                if (list.len > 0) out.appendSlice(a, if (f == .firstword) list[0] else list[list.len - 1]) catch @panic("OOM");
            },
            .dir, .notdir, .suffix, .basename, .realpath, .abspath => {
                var res: std.ArrayList([]const u8) = .empty;
                for (split(a, arg(m, raw, 0))) |w| {
                    const slash = if (mem.lastIndexOfScalar(u8, w, '/')) |s| s + 1 else 0;
                    const dot = mem.lastIndexOfScalar(u8, w[slash..], '.');
                    const r: ?[]const u8 = switch (f) {
                        .dir => if (slash == 0) "./" else w[0..slash],
                        .notdir => w[slash..],
                        .suffix => if (dot) |x| w[slash + x ..] else null,
                        .basename => if (dot) |x| w[0 .. slash + x] else w,
                        .abspath => std.fs.path.resolvePosix(a, &.{ m.objtree, w }) catch @panic("OOM"),
                        .realpath => if (m.shared.exists(m.resolve(w)))
                            std.fs.path.resolvePosix(a, &.{ m.objtree, w }) catch @panic("OOM")
                        else
                            null,
                        else => unreachable,
                    };
                    if (r) |x| res.append(a, x) catch @panic("OOM");
                }
                emit(a, out, res.items);
            },
            .addsuffix, .addprefix => {
                const fix = arg(m, raw, 0);
                for (split(a, arg(m, raw, 1)), 0..) |w, i| {
                    if (i > 0) out.append(a, ' ') catch @panic("OOM");
                    if (f == .addprefix) out.appendSlice(a, fix) catch @panic("OOM");
                    out.appendSlice(a, w) catch @panic("OOM");
                    if (f == .addsuffix) out.appendSlice(a, fix) catch @panic("OOM");
                }
            },
            .join => {
                const l = split(a, arg(m, raw, 0));
                const r = split(a, arg(m, raw, 1));
                for (0..@max(l.len, r.len)) |i| {
                    if (i > 0) out.append(a, ' ') catch @panic("OOM");
                    if (i < l.len) out.appendSlice(a, l[i]) catch @panic("OOM");
                    if (i < r.len) out.appendSlice(a, r[i]) catch @panic("OOM");
                }
            },
            .wildcard => {
                var res: std.ArrayList([]const u8) = .empty;
                for (split(a, arg(m, raw, 0))) |p| m.glob(&res, p);
                emit(a, out, res.items);
            },
            .@"if" => {
                const c = mem.trim(u8, m.expand(mem.trim(u8, raw[0], " \t")), " \t");
                if (c.len > 0) {
                    if (raw.len > 1) m.expandInto(out, raw[1]);
                } else if (raw.len > 2) m.expandInto(out, raw[2]);
            },
            .@"or" => for (raw) |r| {
                const v = m.expand(mem.trim(u8, r, " \t"));
                if (v.len > 0) {
                    out.appendSlice(a, v) catch @panic("OOM");
                    break;
                }
            },
            .@"and" => {
                var v: []const u8 = "";
                for (raw) |r| {
                    v = m.expand(mem.trim(u8, r, " \t"));
                    if (v.len == 0) break;
                }
                out.appendSlice(a, v) catch @panic("OOM");
            },
            .intcmp => {
                const x = parseNum(arg(m, raw, 0));
                const y = parseNum(arg(m, raw, 1));
                const which: usize = if (x < y) 2 else if (x == y) 3 else 4;
                if (raw.len == 2) {
                    if (x == y) out.print(a, "{d}", .{x}) catch @panic("OOM");
                } else if (which < raw.len) {
                    m.expandInto(out, raw[which]);
                } else if (which == 4 and raw.len == 4) m.expandInto(out, raw[3]);
            },
            .foreach => {
                const name = m.dupe(mem.trim(u8, arg(m, raw, 0), " \t"));
                const list = split(a, arg(m, raw, 1));
                const saved = m.vars.get(name);
                for (list, 0..) |w, i| {
                    if (i > 0) out.append(a, ' ') catch @panic("OOM");
                    m.vars.put(a, name, .{ .value = w, .recursive = false, .origin = .automatic }) catch @panic("OOM");
                    m.expandInto(out, raw[2]);
                }
                if (saved) |s| m.vars.put(a, name, s) catch @panic("OOM") else _ = m.vars.orderedRemove(name);
            },
            .let => std.debug.panic("make function $(let) is not supported", .{}),
            .file => {
                const op = mem.trim(u8, arg(m, raw, 0), " \t");
                if (op.len == 0 or op[0] != '<') std.debug.panic("$(file {s}) would write a file", .{op});
                const lines = m.shared.lines(m.resolve(mem.trim(u8, op[1..], " \t"))) orelse return;
                const joined = mem.join(a, "\n", lines) catch @panic("OOM");
                out.appendSlice(a, mem.trimEnd(u8, joined, "\n")) catch @panic("OOM");
            },
            .call => {
                const name = mem.trim(u8, arg(m, raw, 0), " \t");
                var args: std.ArrayList([]const u8) = .empty;
                args.append(a, name) catch @panic("OOM");
                for (raw[1..]) |r| args.append(a, m.expand(r)) catch @panic("OOM");
                if (std.meta.stringToEnum(Function, name)) |builtin| {
                    m.function(out, builtin, escapeDollars(a, mem.join(a, ",", args.items[1..]) catch @panic("OOM")));
                    return;
                }
                const v = m.lookup(name) orelse return;
                const saved = m.call_args;
                m.call_args = args.items;
                defer m.call_args = saved;
                if (v.recursive) m.expandInto(out, v.value) else out.appendSlice(a, v.value) catch @panic("OOM");
            },
            .value => if (m.lookup(arg(m, raw, 0))) |v| out.appendSlice(a, v.value) catch @panic("OOM"),
            .eval => {
                const code = arg(m, raw, 0);
                const saved = m.call_args;
                m.call_args = &.{};
                defer m.call_args = saved;
                m.parseText(code);
            },
            .origin => out.appendSlice(a, if (m.lookup(arg(m, raw, 0))) |v| switch (v.origin) {
                .file => "file",
                .environment => "environment",
                .command_line => "command line",
                .automatic => "automatic",
            } else "undefined") catch @panic("OOM"),
            .flavor => out.appendSlice(a, if (m.lookup(arg(m, raw, 0))) |v|
                (if (v.recursive) "recursive" else "simple")
            else
                "undefined") catch @panic("OOM"),
            .shell => out.appendSlice(a, m.shell(arg(m, raw, 0))) catch @panic("OOM"),
            .@"error" => {
                std.log.err("{s}: {s}", .{ m.makefile_list.items, arg(m, raw, 0) });
                std.process.exit(1);
            },
            .warning, .info => {
                const msg = arg(m, raw, 0);
                if (m.trace_warnings) std.log.warn("{s}", .{msg});
            },
        }
    }

    fn patsubst(m: *Make, out: *List, from: []const u8, to: []const u8, text: []const u8) void {
        for (split(m.arena, text), 0..) |w, i| {
            if (i > 0) out.append(m.arena, ' ') catch @panic("OOM");
            if (matchPattern(from, w)) |stem| {
                if (mem.indexOfScalar(u8, to, '%')) |p| {
                    out.appendSlice(m.arena, to[0..p]) catch @panic("OOM");
                    out.appendSlice(m.arena, stem) catch @panic("OOM");
                    out.appendSlice(m.arena, to[p + 1 ..]) catch @panic("OOM");
                } else out.appendSlice(m.arena, to) catch @panic("OOM");
            } else out.appendSlice(m.arena, w) catch @panic("OOM");
        }
    }

    fn glob(m: *Make, out: *std.ArrayList([]const u8), pattern: []const u8) void {
        const star = mem.indexOfAny(u8, pattern, "*?[") orelse {
            if (m.shared.exists(m.resolve(pattern))) out.append(m.arena, pattern) catch @panic("OOM");
            return;
        };
        const start = if (mem.lastIndexOfScalar(u8, pattern[0..star], '/')) |s| s + 1 else 0;
        const end = mem.indexOfScalarPos(u8, pattern, star, '/') orelse pattern.len;
        const base = if (start == 0) "." else pattern[0..start];
        for (m.shared.dir(m.resolve(base)) orelse return) |name| {
            if (name[0] == '.' and pattern[start] != '.') continue;
            if (!globMatch(pattern[start..end], name)) continue;
            const path = mem.concat(m.arena, u8, &.{ pattern[0..start], name, pattern[end..] }) catch @panic("OOM");
            if (end < pattern.len) m.glob(out, path) else out.append(m.arena, path) catch @panic("OOM");
        }
    }

    pub fn shell(m: *Make, command: []const u8) []const u8 {
        // Output directories are the build system's business.
        const text_in = mem.trim(u8, command, " \t");
        if (mem.startsWith(u8, text_in, "mkdir -p ") and mem.indexOfScalar(u8, text_in, ';') == null) return "";
        const gop = m.shared.shell_cache.getOrPut(m.shared.gpa, command) catch @panic("OOM");
        if (gop.found_existing) return gop.value_ptr.*;
        gop.key_ptr.* = m.shared.gpa.dupe(u8, command) catch @panic("OOM");
        const result = std.process.run(m.shared.gpa, m.shared.io, .{
            .argv = &.{ "sh", "-c", command },
            .cwd = .{ .path = m.objtree },
        }) catch |err| std.debug.panic("$(shell {s}): {t}", .{ command, err });
        if (result.stderr.len > 0 and m.trace_warnings)
            std.log.warn("$(shell {s}): {s}", .{ command, result.stderr });
        const trimmed = mem.trimEnd(u8, result.stdout, "\n");
        const text = m.shared.gpa.dupe(u8, trimmed) catch @panic("OOM");
        mem.replaceScalar(u8, text, '\n', ' ');
        gop.value_ptr.* = text;
        return text;
    }
};

// -------------------------------------------------------------------- helpers

pub fn split(arena: Allocator, text: []const u8) [][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = mem.tokenizeAny(u8, text, " \t\n\r");
    while (it.next()) |w| out.append(arena, w) catch @panic("OOM");
    return out.items;
}

/// Splits a command line into arguments the way a shell would, handling quotes
/// and backslashes but no expansions.
pub fn shellSplit(arena: Allocator, text: []const u8) [][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var word: List = .empty;
    var have = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        ' ', '\t', '\n' => if (have) {
            out.append(arena, word.items) catch @panic("OOM");
            word = .empty;
            have = false;
        },
        '\'' => {
            have = true;
            const end = mem.indexOfScalarPos(u8, text, i + 1, '\'') orelse text.len;
            word.appendSlice(arena, text[i + 1 .. end]) catch @panic("OOM");
            i = end;
        },
        '"' => {
            have = true;
            i += 1;
            while (i < text.len and text[i] != '"') : (i += 1) {
                if (text[i] == '\\' and i + 1 < text.len and mem.indexOfScalar(u8, "\"\\$`", text[i + 1]) != null) i += 1;
                word.append(arena, text[i]) catch @panic("OOM");
            }
        },
        '\\' => {
            have = true;
            i += 1;
            if (i < text.len) word.append(arena, text[i]) catch @panic("OOM");
        },
        else => |c| {
            have = true;
            word.append(arena, c) catch @panic("OOM");
        },
    };
    if (have) out.append(arena, word.items) catch @panic("OOM");
    return out.items;
}

fn emit(arena: Allocator, out: *List, list: []const []const u8) void {
    for (list, 0..) |w, i| {
        if (i > 0) out.append(arena, ' ') catch @panic("OOM");
        out.appendSlice(arena, w) catch @panic("OOM");
    }
}

fn escapeDollars(arena: Allocator, text: []const u8) []const u8 {
    if (mem.indexOfScalar(u8, text, '$') == null) return text;
    return mem.replaceOwned(u8, arena, text, "$", "$$") catch @panic("OOM");
}

fn parseNum(text: []const u8) i64 {
    return std.fmt.parseInt(i64, mem.trim(u8, text, " \t"), 10) catch 0;
}

/// Matches a make `%` pattern and returns the stem.
pub fn matchPattern(pattern: []const u8, word: []const u8) ?[]const u8 {
    const p = mem.indexOfScalar(u8, pattern, '%') orelse
        return if (mem.eql(u8, pattern, word)) "" else null;
    const pre = pattern[0..p];
    const post = pattern[p + 1 ..];
    if (word.len < pre.len + post.len) return null;
    if (!mem.startsWith(u8, word, pre) or !mem.endsWith(u8, word, post)) return null;
    return word[pre.len .. word.len - post.len];
}

fn globMatch(pattern: []const u8, name: []const u8) bool {
    if (pattern.len == 0) return name.len == 0;
    switch (pattern[0]) {
        '*' => {
            for (0..name.len + 1) |i| if (globMatch(pattern[1..], name[i..])) return true;
            return false;
        },
        '?' => return name.len > 0 and globMatch(pattern[1..], name[1..]),
        '[' => {
            const end = mem.indexOfScalar(u8, pattern, ']') orelse return false;
            if (name.len == 0) return false;
            var i: usize = 1;
            const hit = while (i < end) : (i += 1) {
                if (i + 2 < end and pattern[i + 1] == '-') {
                    if (name[0] >= pattern[i] and name[0] <= pattern[i + 2]) break true;
                    i += 2;
                } else if (pattern[i] == name[0]) break true;
            } else false;
            return hit and globMatch(pattern[end + 1 ..], name[1..]);
        },
        else => return name.len > 0 and name[0] == pattern[0] and globMatch(pattern[1..], name[1..]),
    }
}

fn endsInBackslash(line: []const u8) bool {
    var n: usize = 0;
    while (n < line.len and line[line.len - 1 - n] == '\\') n += 1;
    return n % 2 == 1;
}

fn isConditional(word: []const u8) bool {
    for ([_][]const u8{ "ifeq", "ifneq", "ifdef", "ifndef" }) |k| if (mem.eql(u8, word, k)) return true;
    return false;
}

/// Index of the bracket matching the one at `open`, or `text.len`.
fn matchParen(text: []const u8, open: usize) usize {
    const o = text[open];
    const c: u8 = if (o == '(') ')' else '}';
    var depth: usize = 0;
    for (text[open..], open..) |ch, i| {
        if (ch == o) depth += 1;
        if (ch == c) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return text.len;
}

fn topLevelComma(text: []const u8, start: usize) ?usize {
    var depth: usize = 0;
    for (text[start..], start..) |c, i| switch (c) {
        '(', '{' => depth += 1,
        ')', '}' => depth -|= 1,
        ',' => if (depth == 0) return i,
        else => {},
    };
    return null;
}

fn topLevelIndex(text: []const u8, needle: u8) ?usize {
    var depth: usize = 0;
    for (text, 0..) |c, i| {
        if (c == '(' or c == '{') depth += 1;
        if (c == ')' or c == '}') depth -|= 1;
        if (c == needle and depth == 0) return i;
    }
    return null;
}

fn substitutionColon(body: []const u8) ?usize {
    return topLevelIndex(body, ':');
}

const Assignment = struct { name: []const u8, op: Op, value: []const u8 };

/// Recognises `name OP value`. Returns null when a rule colon comes first.
fn findAssignment(text: []const u8) ?Assignment {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '$' and i + 1 < text.len and (text[i + 1] == '(' or text[i + 1] == '{')) {
            i = matchParen(text, i + 1);
            continue;
        }
        var name_end = i;
        var op: Op = .recursive;
        var after = i + 1;
        switch (c) {
            '=' => if (i > 0) switch (text[i - 1]) {
                '+' => {
                    op = .append;
                    name_end = i - 1;
                },
                '?' => {
                    op = .conditional;
                    name_end = i - 1;
                },
                '!' => {
                    op = .shell;
                    name_end = i - 1;
                },
                else => {},
            },
            ':' => {
                var j = i;
                while (j < text.len and text[j] == ':') j += 1;
                if (j >= text.len or text[j] != '=') return null;
                op = .simple;
                after = j + 1;
            },
            else => continue,
        }
        const name = mem.trim(u8, text[0..name_end], " \t");
        if (name.len == 0) return null;
        return .{ .name = name, .op = op, .value = mem.trimStart(u8, text[after..], " \t") };
    }
    return null;
}

fn findRuleColon(text: []const u8) ?usize {
    return topLevelIndex(text, ':');
}
