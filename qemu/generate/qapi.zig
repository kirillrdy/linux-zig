//! QEMU's scripts/qapi: C code for the types, commands and events that
//! qapi/*.json describes. docs/devel/qapi-code-gen.rst explains the language.
//!
//! This expects a schema that QEMU's own generator accepts. It checks little and
//! skips the documentation.

const std = @import("std");
const mem = std.mem;
const common = @import("common.zig");
const Text = common.Text;
const concat = common.concat;
const fatal = common.fatal;
const format = common.format;
const identifier = common.identifier;
const upper = common.upper;

/// Writes the files to `out`. Returns the names of the .trace-events files, which
/// are not written, with their contents.
pub fn generate(source: []const u8, out: []const u8) []const TraceEvents {
    Schema.load(source, "qapi-schema.json");
    generateTypes(out);
    generateVisitors(out);
    const trace_events = generateCommands(out);
    generateEvents(out);
    generateTypeInfos(out);
    generateIntrospection(out);
    generateFeatures(out);
    return trace_events;
}

pub const TraceEvents = struct { name: []const u8, text: []const u8 };

// The schema

const Value = union(enum) {
    string: []const u8,
    boolean: bool,
    list: []const Value,
    object: []const Entry,

    const Entry = struct { key: []const u8, value: Value };

    fn get(v: Value, key: []const u8) ?Value {
        if (v != .object) return null;
        for (v.object) |e| if (mem.eql(u8, e.key, key)) return e.value;
        return null;
    }

    fn getString(v: Value, key: []const u8) ?[]const u8 {
        return (v.get(key) orelse return null).string;
    }

    fn getBool(v: Value, key: []const u8, default: bool) bool {
        return (v.get(key) orelse return default).boolean;
    }

    /// Lists may have just the string for an object with only this key.
    fn stringOr(v: Value, key: []const u8) Value {
        return if (v == .object) v.get(key).? else v;
    }
};

/// A preprocessor expression, or "" for something unconditional.
const Condition = []const u8;

const Feature = struct {
    name: []const u8,
    cond: Condition,

    fn isSpecial(f: Feature) bool {
        return mem.eql(u8, f.name, "deprecated") or mem.eql(u8, f.name, "unstable");
    }
};

const EnumMember = struct {
    name: []const u8,
    cond: Condition = "",
    features: []const Feature = &.{},
};

/// A member of an object, or a branch of a union or alternate.
const Member = struct {
    name: []const u8,
    type_name: []const u8,
    optional: bool = false,
    cond: Condition = "",
    features: []const Feature = &.{},

    fn getType(m: Member) *Type {
        return Schema.getType(m.type_name);
    }

    /// Whether a has_NAME says that the member is there. Others can be null.
    fn needHas(m: Member) bool {
        const t = m.getType();
        return m.optional and (t.kind == .array or !mem.endsWith(u8, t.cType(), " *"));
    }
};

const Type = struct {
    name: []const u8,
    kind: Kind,
    cond: Condition = "",
    features: []const Feature = &.{},
    module: usize,
    ordinal: usize = undefined,

    const Kind = union(enum) {
        builtin: struct { json: []const u8, c: []const u8 },
        /// The name of the element type.
        array: []const u8,
        enumeration: struct { members: []const EnumMember, prefix: ?[]const u8 },
        object: Object,
        alternate: []const Member,
    };

    const Object = struct {
        base: ?[]const u8 = null,
        /// Without those of the base.
        members: []const Member = &.{},
        branches: ?struct { tag: []const u8, variants: []const Member } = null,

        fn getBase(o: Object) ?*Type {
            return Schema.getType(o.base orelse return null);
        }

        fn allMembers(o: Object) []const Member {
            const base = o.getBase() orelse return o.members;
            return mem.concat(common.arena, Member, &.{ base.kind.object.allMembers(), o.members }) catch @panic("OOM");
        }

        fn isEmpty(o: Object) bool {
            return o.branches == null and o.allMembers().len == 0;
        }

        fn tagMember(o: Object) Member {
            for (o.allMembers()) |m| if (mem.eql(u8, m.name, o.branches.?.tag)) return m;
            fatal("no union tag {s}", .{o.branches.?.tag});
        }
    };

    /// Made for an object that the schema does not give a name.
    fn isImplicit(t: *const Type) bool {
        return mem.startsWith(u8, t.name, "q_");
    }

    fn isEmptyObject(t: *const Type) bool {
        return mem.eql(u8, t.name, "q_empty");
    }

    fn condition(t: *const Type) Condition {
        return if (t.kind == .array) Schema.getType(t.kind.array).cond else t.cond;
    }

    fn cName(t: *const Type) []const u8 {
        return if (t.kind == .builtin) t.name else safeName(t.name);
    }

    fn cType(t: *const Type) []const u8 {
        return switch (t.kind) {
            .builtin => |b| b.c,
            .enumeration => t.cName(),
            .array, .object, .alternate => concat(&.{ t.cName(), " *" }),
        };
    }

    fn cParameterType(t: *const Type) []const u8 {
        return if (mem.eql(u8, t.name, "str")) "const char *" else t.cType();
    }

    fn cUnboxedType(t: *const Type) []const u8 {
        return if (t.kind == .object) t.cName() else t.cType();
    }

    fn qtype(t: *const Type) []const u8 {
        return switch (t.kind) {
            .enumeration => "QTYPE_QSTRING",
            .array => "QTYPE_QLIST",
            .object => "QTYPE_QDICT",
            .alternate => fatal("alternate {s} in an alternate", .{t.name}),
            .builtin => |b| std.StaticStringMap([]const u8).initComptime(.{
                .{ "null", "QTYPE_QNULL" }, .{ "string", "QTYPE_QSTRING" }, .{ "number", "QTYPE_QNUM" },
                .{ "int", "QTYPE_QNUM" },   .{ "boolean", "QTYPE_QBOOL" },
            }).get(b.json) orelse fatal("{s} in an alternate", .{t.name}),
        };
    }

    /// The name that clients see, which does not reveal the one in the schema.
    fn maskedName(t: *const Type) []const u8 {
        return switch (t.kind) {
            .builtin => |b| if (mem.eql(u8, b.json, "int")) "int" else t.name,
            .array => |element| format("[{s}]", .{Schema.getType(element).maskedName()}),
            else => format("{d}", .{t.ordinal}),
        };
    }
};

const Command = struct {
    name: []const u8,
    cond: Condition,
    features: []const Feature,
    arg: ?[]const u8,
    ret: ?[]const u8,
    gen: bool,
    success_response: bool,
    boxed: bool,
    allow_oob: bool,
    allow_preconfig: bool,
    coroutine: bool,
};

const Event = struct {
    name: []const u8,
    cond: Condition,
    features: []const Feature,
    arg: ?[]const u8,
    boxed: bool,
};

/// Each file is a module. There is only ever one schema.
const Schema = struct {
    const Entity = union(enum) {
        type: *Type,
        command: Command,
        event: Event,
        /// Index of a module.
        include: usize,
    };

    const Module = struct {
        name: []const u8,
        entities: std.ArrayList(Entity) = .empty,

        /// "qapi-types" becomes "qapi-types-NAME".
        fn fileName(m: *const Module, what: []const u8) []const u8 {
            return switch (m - modules.items.ptr) {
                0 => systemFileName(what, "builtin"),
                1 => what,
                else => format("{s}-{s}", .{ what, std.fs.path.stem(m.name) }),
            };
        }
    };

    var modules: std.ArrayList(Module) = .empty;
    var types: std.StringHashMapUnmanaged(*Type) = .empty;
    /// The number of types, commands and events so far.
    var definitions: usize = 0;
    var features: std.ArrayList([]const u8) = .empty;
    /// In order of definition. Arrays can come before their element type, which
    /// decides on the module.
    var entities: std.ArrayList(struct { module: usize, entity: Entity }) = .empty;

    fn load(dir: []const u8, main: []const u8) void {
        for ([_][]const u8{ "deprecated", "unstable" }) |f| features.append(common.arena, f) catch @panic("OOM");
        _ = getModule("./builtin");
        definePredefined();
        parse(dir, getModule(main).index);

        for (entities.items) |e| {
            const index = switch (e.entity) {
                .type => |t| if (t.kind == .array) getType(t.kind.array).module else e.module,
                else => e.module,
            };
            modules.items[index].entities.append(common.arena, e.entity) catch @panic("OOM");
            if (e.entity == .type) addMissingBranches(e.entity.type);
        }
    }

    fn getType(name: []const u8) *Type {
        return types.get(name) orelse fatal("unknown type {s}", .{name});
    }

    fn getModule(name: []const u8) struct { index: usize, is_new: bool } {
        for (modules.items, 0..) |m, i| if (mem.eql(u8, m.name, name)) return .{ .index = i, .is_new = false };
        modules.append(common.arena, .{ .name = name }) catch @panic("OOM");
        return .{ .index = modules.items.len - 1, .is_new = true };
    }

    fn addEntity(module: usize, entity: Entity) void {
        entities.append(common.arena, .{ .module = module, .entity = entity }) catch @panic("OOM");
    }

    fn addType(t: Type) void {
        const new = common.arena.create(Type) catch @panic("OOM");
        new.* = t;
        new.ordinal = definitions;
        definitions += 1;
        const entry = types.getOrPut(common.arena, t.name) catch @panic("OOM");
        if (entry.found_existing) fatal("{s} is already defined", .{t.name});
        entry.value_ptr.* = new;
        addEntity(t.module, .{ .type = new });
    }

    fn addArray(element: []const u8, module: usize) []const u8 {
        const name = concat(&.{ element, "List" });
        if (!types.contains(name)) addType(.{ .name = name, .kind = .{ .array = element }, .module = module });
        return name;
    }

    fn definePredefined() void {
        for ([_][3][]const u8{
            .{ "str", "string", "char *" },   .{ "number", "number", "double" }, .{ "int", "int", "int64_t" },
            .{ "int8", "int", "int8_t" },     .{ "int16", "int", "int16_t" },    .{ "int32", "int", "int32_t" },
            .{ "int64", "int", "int64_t" },   .{ "uint8", "int", "uint8_t" },    .{ "uint16", "int", "uint16_t" },
            .{ "uint32", "int", "uint32_t" }, .{ "uint64", "int", "uint64_t" },  .{ "size", "int", "uint64_t" },
            .{ "bool", "boolean", "bool" },   .{ "any", "value", "QObject *" },  .{ "null", "null", "QNull *" },
        }) |b| {
            addType(.{ .name = b[0], .kind = .{ .builtin = .{ .json = b[1], .c = b[2] } }, .module = 0 });
            _ = addArray(b[0], 0);
        }
        addType(.{ .name = "q_empty", .kind = .{ .object = .{} }, .module = 0 });
        addType(.{ .name = "QType", .module = 0, .kind = .{ .enumeration = .{ .prefix = null, .members = &.{
            .{ .name = "none" },  .{ .name = "qnull" }, .{ .name = "qnum" },  .{ .name = "qstring" },
            .{ .name = "qdict" }, .{ .name = "qlist" }, .{ .name = "qbool" },
        } } } });
    }

    fn parse(dir: []const u8, module: usize) void {
        const name = modules.items[module].name;
        var p: Parser = .{ .file = name, .src = common.read(&.{ dir, name }) };
        while (p.peek() != 0) {
            const expr = p.value();
            if (expr.get("pragma") != null) continue;
            if (expr.getString("include")) |file| {
                const included = getModule(file);
                addEntity(module, .{ .include = included.index });
                if (included.is_new) parse(dir, included.index);
            } else define(expr, module);
        }
    }

    fn define(expr: Value, module: usize) void {
        const cond = condition(expr);
        const fs = makeFeatures(expr);
        const data = expr.get("data");
        const boxed = expr.getBool("boxed", false);
        if (expr.getString("enum")) |name| {
            const members = common.arena.alloc(EnumMember, data.?.list.len) catch @panic("OOM");
            for (members, data.?.list) |*m, v| m.* = .{
                .name = v.stringOr("name").string,
                .cond = condition(v),
                .features = makeFeatures(v),
            };
            addType(.{ .name = name, .cond = cond, .features = fs, .module = module, .kind = .{
                .enumeration = .{ .members = members, .prefix = expr.getString("prefix") },
            } });
        } else if (expr.getString("struct")) |name| {
            const members = makeMembers(data.?, module);
            addType(.{ .name = name, .cond = cond, .features = fs, .module = module, .kind = .{
                .object = .{ .base = expr.getString("base"), .members = members },
            } });
        } else if (expr.getString("union")) |name| {
            const base = objectName(expr.get("base"), name, "base", cond, module);
            const variants = makeMembers(data.?, module);
            addType(.{ .name = name, .cond = cond, .features = fs, .module = module, .kind = .{ .object = .{
                .base = base,
                .branches = .{ .tag = expr.getString("discriminator").?, .variants = variants },
            } } });
        } else if (expr.getString("alternate")) |name| {
            const variants = makeMembers(data.?, module);
            addType(.{ .name = name, .cond = cond, .features = fs, .module = module, .kind = .{ .alternate = variants } });
        } else if (expr.getString("command")) |name| {
            const arg = objectName(data, name, "arg", cond, module);
            const ret = if (expr.get("returns")) |r| typeName(r, module) else null;
            definitions += 1;
            addEntity(module, .{ .command = .{
                .name = name,
                .cond = cond,
                .features = fs,
                .arg = arg,
                .ret = ret,
                .gen = expr.getBool("gen", true),
                .success_response = expr.getBool("success-response", true),
                .boxed = boxed,
                .allow_oob = expr.getBool("allow-oob", false),
                .allow_preconfig = expr.getBool("allow-preconfig", false),
                .coroutine = expr.getBool("coroutine", false),
            } });
        } else if (expr.getString("event")) |name| {
            const arg = objectName(data, name, "arg", cond, module);
            definitions += 1;
            addEntity(module, .{ .event = .{ .name = name, .cond = cond, .features = fs, .arg = arg, .boxed = boxed } });
        } else fatal("{s}: unknown definition", .{modules.items[module].name});
    }

    fn typeName(v: Value, module: usize) []const u8 {
        return if (v == .list) addArray(v.list[0].string, module) else v.string;
    }

    /// Defines a type if `v` has members instead of the name of one.
    fn objectName(v: ?Value, owner: []const u8, role: []const u8, cond: Condition, module: usize) ?[]const u8 {
        const value = v orelse return null;
        if (value == .string) return value.string;
        const members = makeMembers(value, module);
        if (members.len == 0) return null;
        const name = format("q_obj_{s}-{s}", .{ owner, role });
        addType(.{ .name = name, .cond = cond, .module = module, .kind = .{ .object = .{ .members = members } } });
        return name;
    }

    fn makeMembers(data: Value, module: usize) []const Member {
        const members = common.arena.alloc(Member, data.object.len) catch @panic("OOM");
        for (members, data.object) |*m, e| {
            const optional = e.key[0] == '*';
            m.* = .{
                .name = e.key[@intFromBool(optional)..],
                .optional = optional,
                .type_name = typeName(e.value.stringOr("type"), module),
                .cond = condition(e.value),
                .features = makeFeatures(e.value),
            };
        }
        return members;
    }

    fn makeFeatures(owner: Value) []const Feature {
        const list = (owner.get("features") orelse return &.{}).list;
        const result = common.arena.alloc(Feature, list.len) catch @panic("OOM");
        for (result, list) |*f, v| {
            f.* = .{ .name = v.stringOr("name").string, .cond = condition(v) };
            for (features.items) |name| {
                if (mem.eql(u8, name, f.name)) break;
            } else features.append(common.arena, f.name) catch @panic("OOM");
        }
        return result;
    }

    /// Unions need not list the values of the tag that add no members.
    fn addMissingBranches(t: *Type) void {
        if (t.kind != .object) return;
        const branches = if (t.kind.object.branches) |*b| b else return;
        var variants: std.ArrayList(Member) = .empty;
        variants.appendSlice(common.arena, branches.variants) catch @panic("OOM");
        for (t.kind.object.tagMember().getType().kind.enumeration.members) |value| {
            for (branches.variants) |v| {
                if (mem.eql(u8, v.name, value.name)) break;
            } else variants.append(common.arena, .{
                .name = value.name,
                .type_name = "q_empty",
                .cond = value.cond,
            }) catch @panic("OOM");
        }
        branches.variants = variants.items;
    }

    fn condition(owner: Value) Condition {
        return renderCondition(owner.get("if") orelse return "", false);
    }

    fn renderCondition(v: Value, nested: bool) []const u8 {
        if (v == .string) return format("defined({s})", .{v.string});
        if (v.get("not")) |operand| return concat(&.{ "!", renderCondition(operand, true) });
        const all = v.get("all");
        var text: Text = .{};
        for ((all orelse v.get("any").?).list, 0..) |operand, i| {
            if (i != 0) text.add(if (all != null) " && " else " || ");
            text.add(renderCondition(operand, true));
        }
        return if (nested) format("({s})", .{text.list.items}) else text.list.items;
    }
};

/// The files are like JSON, with single quotes and with comments.
const Parser = struct {
    file: []const u8,
    src: []const u8,
    pos: usize = 0,

    fn fail(p: *Parser) noreturn {
        fatal("{s}:{d}: syntax error", .{ p.file, 1 + mem.countScalar(u8, p.src[0..p.pos], '\n') });
    }

    /// The first character of the next token, or 0 at the end.
    fn peek(p: *Parser) u8 {
        while (p.pos < p.src.len) switch (p.src[p.pos]) {
            ' ', '\t', '\r', '\n' => p.pos += 1,
            '#' => p.pos = mem.indexOfScalarPos(u8, p.src, p.pos, '\n') orelse p.src.len,
            else => |c| return c,
        };
        return 0;
    }

    fn accept(p: *Parser, c: u8) bool {
        if (p.peek() != c) return false;
        p.pos += 1;
        return true;
    }

    fn string(p: *Parser) []const u8 {
        if (!p.accept('\'')) p.fail();
        const start = p.pos;
        p.pos = mem.indexOfAnyPos(u8, p.src, start, "'\\\n") orelse p.fail();
        if (p.src[p.pos] != '\'') p.fail();
        p.pos += 1;
        return p.src[start .. p.pos - 1];
    }

    fn value(p: *Parser) Value {
        switch (p.peek()) {
            '{' => {
                p.pos += 1;
                var entries: std.ArrayList(Value.Entry) = .empty;
                if (p.accept('}')) return .{ .object = &.{} };
                while (true) {
                    const key = p.string();
                    if (!p.accept(':')) p.fail();
                    entries.append(common.arena, .{ .key = key, .value = p.value() }) catch @panic("OOM");
                    if (p.accept('}')) return .{ .object = entries.items };
                    if (!p.accept(',')) p.fail();
                }
            },
            '[' => {
                p.pos += 1;
                var items: std.ArrayList(Value) = .empty;
                if (p.accept(']')) return .{ .list = &.{} };
                while (true) {
                    items.append(common.arena, p.value()) catch @panic("OOM");
                    if (p.accept(']')) return .{ .list = items.items };
                    if (!p.accept(',')) p.fail();
                }
            },
            '\'' => return .{ .string = p.string() },
            else => {
                for ([_][]const u8{ "false", "true" }, [_]bool{ false, true }) |word, b| {
                    if (!mem.startsWith(u8, p.src[p.pos..], word)) continue;
                    p.pos += word.len;
                    return .{ .boolean = b };
                }
                p.fail();
            },
        }
    }
};

// Names in C

const reserved: std.StaticStringMap(void) = .initComptime(blk: {
    const words = [_][]const u8{
        // C
        "auto",       "break",      "case",             "char",          "const",    "continue",
        "default",    "do",         "double",           "else",          "enum",     "extern",
        "float",      "for",        "goto",             "if",            "int",      "long",
        "register",   "return",     "short",            "signed",        "sizeof",   "static",
        "struct",     "switch",     "typedef",          "union",         "unsigned", "void",
        "volatile",   "while",      "inline",           "restrict",      "_Bool",    "_Complex",
        "_Imaginary", "_Alignas",   "_Alignof",         "_Atomic",       "_Generic", "_Noreturn",
        "asm",        "typeof",     "_Static_assert",   "_Thread_local",
        // C++
        "bool",     "catch",
        "class",      "const_cast", "delete",           "dynamic_cast",  "explicit", "false",
        "friend",     "mutable",    "namespace",        "new",           "operator", "private",
        "protected",  "public",     "reinterpret_cast", "static_cast",   "template", "this",
        "throw",      "true",       "try",              "typeid",        "typename", "using",
        "virtual",    "wchar_t",    "and",              "and_eq",        "bitand",   "bitor",
        "compl",      "not",        "not_eq",           "or",            "or_eq",    "xor",
        "xor_eq",
        // Macros of some systems
            "unix",       "errno",            "mips",          "sparc",    "i386",
        "linux",
    };
    var list: [words.len]struct { []const u8 } = undefined;
    for (&list, words) |*l, w| l.* = .{w};
    break :blk list;
});

fn safeName(name: []const u8) []const u8 {
    const c = identifier(name);
    return if (reserved.has(c) or std.ascii.isDigit(c[0])) concat(&.{ "q_", c }) else c;
}

/// EnumName1 becomes ENUM_NAME1.
fn camelToUpper(name: []const u8) []const u8 {
    var ret: std.ArrayList(u8) = .empty;
    ret.append(common.arena, name[0]) catch @panic("OOM");
    var was_upper = std.ascii.isUpper(name[0]);
    for (name[1..]) |c| {
        const n = ret.items.len;
        const is_upper = std.ascii.isUpper(c);
        if (was_upper and !is_upper) {
            // The word began with the last upper case letter.
            if (n > 2 and std.ascii.isAlphanumeric(ret.items[n - 2])) ret.insert(common.arena, n - 1, '_') catch @panic("OOM");
        } else if (is_upper and !was_upper) {
            if (std.ascii.isAlphanumeric(ret.items[n - 1])) ret.append(common.arena, '_') catch @panic("OOM");
        }
        ret.append(common.arena, c) catch @panic("OOM");
        was_upper = is_upper;
    }
    return mem.trimStart(u8, safeName(upper(ret.items)), "_");
}

fn enumConstant(type_name: []const u8, value: []const u8, prefix: ?[]const u8) []const u8 {
    return format("{s}_{s}", .{ prefix orelse camelToUpper(type_name), upper(identifier(value)) });
}

fn featureMask(features: []const Feature) []const u8 {
    if (features.len == 0) return "0";
    var text: Text = .{};
    for (features, 0..) |f, i| {
        if (i != 0) text.add(" | ");
        text.print("1u << {s}", .{enumConstant("qapi_feature", f.name, null)});
    }
    return text.list.items;
}

// Files

fn systemFileName(what: []const u8, name: []const u8) []const u8 {
    return format("qapi-{s}-{s}", .{ name, what["qapi-".len..] });
}

fn openIf(text: *Text, cond: Condition) void {
    if (cond.len != 0) text.print("#if {s}\n", .{cond});
}

fn closeIf(text: *Text, cond: Condition) void {
    if (cond.len != 0) text.print("#endif /* {s} */\n", .{cond});
}

/// A .c or .h file. The preamble comes before the body.
const Code = struct {
    preamble: Text = .{},
    body: Text = .{},
    marks: [2]usize = undefined,

    fn begin(c: *Code) void {
        c.marks = .{ c.preamble.list.items.len, c.body.list.items.len };
    }

    /// Makes what was added since `begin` depend on the condition.
    fn end(c: *Code, cond: Condition) void {
        for ([_]*Text{ &c.preamble, &c.body }, c.marks) |text, mark| {
            const added = common.arena.dupe(u8, text.list.items[mark..]) catch @panic("OOM");
            if (added.len == 0) continue;
            text.list.shrinkRetainingCapacity(mark);
            const blank = @intFromBool(added[0] == '\n');
            text.add(added[0..blank]);
            openIf(text, cond);
            text.add(added[blank..]);
            closeIf(text, cond);
        }
    }
};

const File = struct {
    name: []const u8,
    about: About,
    c: Code = .{},
    h: Code = .{},

    const About = struct { what: []const u8, copyright: []const u8 };

    fn begin(f: *File) void {
        f.c.begin();
        f.h.begin();
    }

    fn end(f: *File, cond: Condition) void {
        f.c.end(cond);
        f.h.end(cond);
    }

    fn write(f: *File, out: []const u8) void {
        const values = .{ .what = f.about.what, .copyright = f.about.copyright };
        const top =
            \\/* AUTOMATICALLY GENERATED by qapi-gen.py DO NOT MODIFY */
            \\
            \\/*
            \\ * $(what)
            \\ *
            \\ * $(copyright)
            \\ *
            \\ * This work is licensed under the terms of the GNU LGPL, version 2.1 or later.
            \\ * See the COPYING.LIB file in the top-level directory.
            \\ */
            \\
            \\
        ;
        var c: Text = .{};
        c.emit(top, values);
        c.add(f.c.preamble.list.items);
        c.add(f.c.body.list.items);
        c.emit(
            \\
            \\/* Dummy declaration to prevent empty .o file */
            \\char qapi_dummy_$(name)_c;
            \\
        , .{ .name = identifier(f.name) });
        common.write(format("{s}/{s}.c", .{ out, f.name }), c.list.items);

        const guard = .{ .guard = concat(&.{ upper(identifier(f.name)), "_H" }) };
        var h: Text = .{};
        h.emit(top, values);
        h.emit(
            \\#ifndef $(guard)
            \\#define $(guard)
            \\
            \\
        , guard);
        h.add(f.h.preamble.list.items);
        h.add(f.h.body.list.items);
        h.emit(
            \\
            \\#endif /* $(guard) */
            \\
        , guard);
        common.write(format("{s}/{s}.h", .{ out, f.name }), h.list.items);
    }
};

fn include(f: *File, module: usize, what: []const u8) void {
    f.h.preamble.print("#include \"{s}.h\"\n", .{Schema.modules.items[module].fileName(what)});
}

/// The parameters of a function that takes the members of `arg`.
fn parameters(arg: ?[]const u8, boxed: bool, extra: ?[]const u8) []const u8 {
    var text: Text = .{};
    if (arg) |name| {
        const t = Schema.getType(name);
        if (boxed) {
            text.emit("$(type) arg", .{ .type = t.cParameterType() });
        } else for (t.kind.object.allMembers(), 0..) |m, i| {
            if (i != 0) text.add(", ");
            const values = .{ .type = m.getType().cParameterType(), .name = safeName(m.name) };
            if (m.needHas()) text.emit("bool has_$(name), ", values);
            text.emit("$(type) $(name)", values);
        }
    }
    if (extra) |e| {
        if (text.list.items.len != 0) text.add(", ");
        text.add(e);
    }
    return if (text.list.items.len == 0) "void" else text.list.items;
}

fn hasArguments(arg: ?[]const u8, boxed: bool) bool {
    return boxed or if (arg) |name| !Schema.getType(name).kind.object.isEmpty() else false;
}

// qapi-types

fn generateTypes(out: []const u8) void {
    const copyright = "Copyright IBM, Corp. 2011\n * Copyright (c) 2013-2018 Red Hat Inc.";
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    seen.put(common.arena, "q_empty", {}) catch @panic("OOM");
    for (Schema.modules.items, 0..) |*module, i| {
        var f: File = .{
            .name = module.fileName("qapi-types"),
            .about = .{ .copyright = copyright, .what = if (i == 0) "Built-in QAPI types" else "Schema-defined QAPI types" },
        };
        if (i == 0) {
            f.c.preamble.add(
                \\#include "qemu/osdep.h"
                \\#include "qapi/dealloc-visitor.h"
                \\#include "qapi/qapi-builtin-types.h"
                \\#include "qapi/qapi-builtin-visit.h"
                \\
            );
            f.h.preamble.add("#include \"qapi/util.h\"\n");
        } else {
            f.c.preamble.emit(
                \\#include "qemu/osdep.h"
                \\#include "qapi/dealloc-visitor.h"
                \\#include "$(types).h"
                \\#include "$(visit).h"
                \\#include "qapi-features.h"
                \\
            , .{ .types = f.name, .visit = module.fileName("qapi-visit") });
            f.h.preamble.add("#include \"qapi/qapi-builtin-types.h\"\n");
        }
        for (module.entities.items) |entity| switch (entity) {
            .include => |m| include(&f, m, "qapi-types"),
            .command, .event => {},
            .type => |t| generateType(&f, t, &seen),
        };
        f.write(out);
    }
}

fn generateType(f: *File, t: *Type, seen: *std.StringHashMapUnmanaged(void)) void {
    if (t.kind == .builtin or t.isEmptyObject()) return;
    const cond = t.condition();
    const name = t.cName();
    f.begin();
    if (t.kind == .enumeration) {
        const e = t.kind.enumeration;
        writeEnum(&f.h.preamble, t.name, e.members, e.prefix);
        writeEnumLookup(&f.c.body, t.name, e.members, e.prefix);
        return f.end(cond);
    }
    f.h.preamble.emit(
        \\
        \\typedef struct $(name) $(name);
        \\
    , .{ .name = name });
    if (t.kind == .array) {
        f.h.body.emit(
            \\
            \\struct $(name) {
            \\    $(name) *next;
            \\    $(element) value;
            \\};
            \\
        , .{ .name = name, .element = Schema.getType(t.kind.array).cType() });
    } else {
        // These have conditions of their own, for each struct.
        f.end(cond);
        writeStruct(&f.h.body, t, seen);
        f.begin();
        if (t.kind == .object) if (t.kind.object.getBase()) |base| if (!base.isImplicit()) f.h.body.emit(
            \\
            \\static inline $(base) *qapi_$(name)_base(const $(name) *obj)
            \\{
            \\    return ($(base) *)obj;
            \\}
            \\
        , .{ .name = name, .base = base.cName() });
    }
    if (!t.isImplicit()) {
        f.h.body.emit(
            \\
            \\void qapi_free_$(name)($(name) *obj);
            \\G_DEFINE_AUTOPTR_CLEANUP_FUNC($(name), qapi_free_$(name))
            \\
        , .{ .name = name });
        f.c.body.emit(
            \\
            \\void qapi_free_$(name)($(name) *obj)
            \\{
            \\    Visitor *v;
            \\
            \\    if (!obj) {
            \\        return;
            \\    }
            \\
            \\    v = qapi_dealloc_visitor_new();
            \\    visit_type_$(name)(v, NULL, &obj, NULL);
            \\    visit_free(v);
            \\}
            \\
        , .{ .name = name });
    }
    f.end(cond);
}

fn writeEnum(text: *Text, name: []const u8, members: []const EnumMember, prefix: ?[]const u8) void {
    const values = .{ .name = safeName(name), .max = enumConstant(name, "_MAX", prefix) };
    text.emit(
        \\
        \\typedef enum $(name) {
        \\
    , values);
    for (members) |m| {
        openIf(text, m.cond);
        text.print("    {s},\n", .{enumConstant(name, m.name, prefix)});
        closeIf(text, m.cond);
    }
    text.emit(
        \\    $(max),
        \\} $(name);
        \\
        \\#define $(name)_str(val) \
        \\    qapi_enum_lookup(&$(name)_lookup, (val))
        \\
        \\extern const QEnumLookup $(name)_lookup;
        \\
    , values);
}

fn writeEnumLookup(text: *Text, name: []const u8, members: []const EnumMember, prefix: ?[]const u8) void {
    const values = .{ .name = safeName(name), .max = enumConstant(name, "_MAX", prefix) };
    text.emit(
        \\
        \\const QEnumLookup $(name)_lookup = {
        \\    .array = (const char *const[]) {
        \\
    , values);
    var has_features = false;
    for (members) |m| {
        has_features = has_features or m.features.len != 0;
        openIf(text, m.cond);
        text.print("        [{s}] = \"{s}\",\n", .{ enumConstant(name, m.name, prefix), m.name });
        closeIf(text, m.cond);
    }
    if (has_features) {
        text.emit(
            \\    },
            \\    .features = (const uint64_t[$(max)]) {
            \\
        , values);
        for (members) |m| if (m.features.len != 0) {
            text.print("        [{s}] = {s},\n", .{ enumConstant(name, m.name, prefix), featureMask(m.features) });
        };
    }
    text.emit(
        \\    },
        \\    .size = $(max)
        \\};
        \\
    , values);
}

/// Defines an object or alternate, after the branches that it embeds.
fn writeStruct(text: *Text, t: *Type, seen: *std.StringHashMapUnmanaged(void)) void {
    if ((seen.getOrPut(common.arena, t.name) catch @panic("OOM")).found_existing) return;
    const variants: ?[]const Member = switch (t.kind) {
        .object => |o| if (o.branches) |b| b.variants else null,
        .alternate => |v| v,
        else => unreachable,
    };
    for (variants orelse &.{}) |v| {
        const branch = v.getType();
        if (branch.kind == .object) writeStruct(text, branch, seen);
    }

    text.add("\n");
    openIf(text, t.cond);
    text.print("struct {s} {{\n", .{t.cName()});
    if (t.kind == .object) {
        const o = t.kind.object;
        if (o.getBase()) |base| {
            if (!base.isImplicit()) text.print("    /* Members inherited from {s}: */\n", .{base.cName()});
            writeStructMembers(text, base.kind.object.allMembers());
            if (!base.isImplicit()) text.add("    /* Own members: */\n");
        }
        writeStructMembers(text, o.members);
        if (o.isEmpty()) text.add("    char qapi_dummy_for_empty_struct;\n");
    } else text.add("    QType type;\n");
    if (variants) |list| {
        const tag = if (t.kind == .object) t.kind.object.branches.?.tag else "type";
        text.print("    union {{ /* union tag is @{s} */\n", .{safeName(tag)});
        for (list) |v| {
            const branch = v.getType();
            if (branch.isEmptyObject()) continue;
            openIf(text, v.cond);
            text.emit("        $(type) $(name);\n", .{ .type = branch.cUnboxedType(), .name = safeName(v.name) });
            closeIf(text, v.cond);
        }
        text.add("    } u;\n");
    }
    text.add("};\n");
    closeIf(text, t.cond);
}

fn writeStructMembers(text: *Text, members: []const Member) void {
    for (members) |m| {
        openIf(text, m.cond);
        const values = .{ .type = m.getType().cType(), .name = safeName(m.name) };
        if (m.needHas()) text.emit("    bool has_$(name);\n", values);
        text.emit("    $(type) $(name);\n", values);
        closeIf(text, m.cond);
    }
}

// qapi-visit

fn generateVisitors(out: []const u8) void {
    const copyright = "Copyright IBM, Corp. 2011\n * Copyright (C) 2014-2018 Red Hat, Inc.";
    for (Schema.modules.items, 0..) |*module, i| {
        var f: File = .{
            .name = module.fileName("qapi-visit"),
            .about = .{ .copyright = copyright, .what = if (i == 0) "Built-in QAPI visitors" else "Schema-defined QAPI visitors" },
        };
        if (i == 0) {
            f.c.preamble.add(
                \\#include "qemu/osdep.h"
                \\#include "qapi/error.h"
                \\#include "qapi/qapi-builtin-visit.h"
                \\
            );
            f.h.preamble.add(
                \\#include "qapi/visitor.h"
                \\#include "qapi/qapi-builtin-types.h"
                \\
                \\
            );
        } else {
            f.c.preamble.emit(
                \\#include "qemu/osdep.h"
                \\#include "qapi/error.h"
                \\#include "$(visit).h"
                \\#include "qapi-features.h"
                \\
            , .{ .visit = f.name });
            f.h.preamble.emit(
                \\#include "qapi/qapi-builtin-visit.h"
                \\#include "$(types).h"
                \\
                \\
            , .{ .types = module.fileName("qapi-types") });
        }
        for (module.entities.items) |entity| switch (entity) {
            .include => |m| include(&f, m, "qapi-visit"),
            .command, .event => {},
            .type => |t| {
                f.begin();
                generateVisitor(&f, t);
                f.end(t.condition());
            },
        };
        f.write(out);
    }
}

fn generateVisitor(f: *File, t: *Type) void {
    if (t.kind == .builtin or t.isEmptyObject()) return;
    const name = t.cName();
    const c = &f.c.body;
    if (t.kind == .object) {
        f.h.body.emit(
            \\
            \\bool visit_type_$(name)_members(Visitor *v, $(name) *obj, Error **errp);
            \\
        , .{ .name = name });
        writeVisitMembers(c, t);
        if (t.isImplicit()) return;
    }
    f.h.body.emit(
        \\
        \\bool visit_type_$(name)(Visitor *v, const char *name,
        \\                 $(name) $(pointer)obj, Error **errp);
        \\
    , .{ .name = name, .pointer = if (t.kind == .enumeration) "*" else "**" });
    switch (t.kind) {
        .builtin => unreachable,
        .enumeration => c.emit(
            \\
            \\bool visit_type_$(name)(Visitor *v, const char *name,
            \\                 $(name) *obj, Error **errp)
            \\{
            \\    int value = *obj;
            \\    bool ok = visit_type_enum(v, name, &value, &$(name)_lookup, errp);
            \\    *obj = value;
            \\    return ok;
            \\}
            \\
        , .{ .name = name }),
        .array => |element| c.emit(
            \\
            \\bool visit_type_$(name)(Visitor *v, const char *name,
            \\                 $(name) **obj, Error **errp)
            \\{
            \\    bool ok = false;
            \\    $(name) *tail;
            \\    size_t size = sizeof(**obj);
            \\
            \\    if (!visit_start_list(v, name, (GenericList **)obj, size, errp)) {
            \\        return false;
            \\    }
            \\
            \\    for (tail = *obj; tail;
            \\         tail = ($(name) *)visit_next_list(v, (GenericList *)tail, size)) {
            \\        if (!visit_type_$(element)(v, NULL, &tail->value, errp)) {
            \\            goto out_obj;
            \\        }
            \\    }
            \\
            \\    ok = visit_check_list(v, errp);
            \\out_obj:
            \\    visit_end_list(v, (void **)obj);
            \\    if (!ok && visit_is_input(v)) {
            \\        qapi_free_$(name)(*obj);
            \\        *obj = NULL;
            \\    }
            \\    return ok;
            \\}
            \\
        , .{ .name = name, .element = Schema.getType(element).cName() }),
        .object => c.emit(
            \\
            \\bool visit_type_$(name)(Visitor *v, const char *name,
            \\                 $(name) **obj, Error **errp)
            \\{
            \\    bool ok = false;
            \\
            \\    if (!visit_start_struct(v, name, (void **)obj, sizeof($(name)), errp)) {
            \\        return false;
            \\    }
            \\    if (!*obj) {
            \\        /* incomplete */
            \\        assert(visit_is_dealloc(v));
            \\        ok = true;
            \\        goto out_obj;
            \\    }
            \\    if (!visit_type_$(name)_members(v, *obj, errp)) {
            \\        goto out_obj;
            \\    }
            \\    ok = visit_check_struct(v, errp);
            \\out_obj:
            \\    visit_end_struct(v, (void **)obj);
            \\    if (!ok && visit_is_input(v)) {
            \\        qapi_free_$(name)(*obj);
            \\        *obj = NULL;
            \\    }
            \\    return ok;
            \\}
            \\
        , .{ .name = name }),
        .alternate => |variants| writeVisitAlternate(c, t, variants),
    }
}

fn writeVisitMembers(c: *Text, t: *Type) void {
    const o = t.kind.object;
    c.emit(
        \\
        \\bool visit_type_$(name)_members(Visitor *v, $(name) *obj, Error **errp)
        \\{
        \\
    , .{ .name = t.cName() });
    var has_locals = false;
    for (o.members) |m| if (m.optional and !m.needHas()) {
        has_locals = true;
        openIf(c, m.cond);
        c.emit("    bool has_$(name) = !!obj->$(name);\n", .{ .name = safeName(m.name) });
        closeIf(c, m.cond);
    };
    if (has_locals) c.add("\n");
    if (o.getBase()) |base| c.emit(
        \\    if (!visit_type_$(base)_members(v, ($(base) *)obj, errp)) {
        \\        return false;
        \\    }
        \\
    , .{ .base = base.cName() });
    for (o.members) |m| {
        const values = .{
            .json = m.name,
            .name = safeName(m.name),
            .type = m.getType().cName(),
            .obj = if (m.needHas()) "obj->" else "",
            .features = featureMask(m.features),
        };
        openIf(c, m.cond);
        if (m.optional) {
            c.emit("    if (visit_optional(v, \"$(json)\", &$(obj)has_$(name))) {\n", values);
            c.indent += 4;
        }
        if (m.features.len != 0) {
            c.emit(
                \\    if (visit_policy_reject(v, "$(json)", $(features), errp)) {
                \\        return false;
                \\    }
                \\    if (!visit_policy_skip(v, "$(json)", $(features))) {
                \\
            , values);
            c.indent += 4;
        }
        c.emit(
            \\    if (!visit_type_$(type)(v, "$(json)", &obj->$(name), errp)) {
            \\        return false;
            \\    }
            \\
        , values);
        while (c.indent != 0) {
            c.indent -= 4;
            c.emit("    }\n", .{});
        }
        closeIf(c, m.cond);
    }
    if (o.branches) |branches| {
        const tag = o.tagMember();
        const tag_type = tag.getType();
        c.print("    switch (obj->{s}) {{\n", .{safeName(tag.name)});
        for (branches.variants) |v| {
            const branch = v.getType();
            openIf(c, v.cond);
            c.print("    case {s}:\n", .{enumConstant(tag_type.name, v.name, tag_type.kind.enumeration.prefix)});
            if (branch.isEmptyObject()) {
                c.add("        break;\n");
            } else c.emit(
                "        return visit_type_$(type)_members(v, &obj->u.$(name), errp);\n",
                .{ .type = branch.cName(), .name = safeName(v.name) },
            );
            closeIf(c, v.cond);
        }
        c.add(
            \\    default:
            \\        abort();
            \\    }
            \\
        );
    }
    c.add(
        \\    return true;
        \\}
        \\
    );
}

fn writeVisitAlternate(c: *Text, t: *Type, variants: []const Member) void {
    const values = .{ .json = t.name, .name = t.cName() };
    c.emit(
        \\
        \\bool visit_type_$(name)(Visitor *v, const char *name,
        \\                 $(name) **obj, Error **errp)
        \\{
        \\    bool ok = false;
        \\
        \\    if (!visit_start_alternate(v, name, (GenericAlternate **)obj,
        \\                               sizeof(**obj), errp)) {
        \\        return false;
        \\    }
        \\    if (!*obj) {
        \\        /* incomplete */
        \\        assert(visit_is_dealloc(v));
        \\        ok = true;
        \\        goto out_obj;
        \\    }
        \\    switch ((*obj)->type) {
        \\
    , values);
    for (variants) |v| {
        const branch = v.getType();
        const branch_values = .{ .type = branch.cName(), .name = safeName(v.name), .qtype = branch.qtype() };
        openIf(c, v.cond);
        c.emit("    case $(qtype):\n", branch_values);
        c.emit(if (branch.kind == .object)
            \\        if (!visit_start_struct(v, name, NULL, 0, errp)) {
            \\            break;
            \\        }
            \\        if (visit_type_$(type)_members(v, &(*obj)->u.$(name), errp)) {
            \\            ok = visit_check_struct(v, errp);
            \\        }
            \\        visit_end_struct(v, NULL);
            \\
        else
            \\        ok = visit_type_$(type)(v, name, &(*obj)->u.$(name), errp);
            \\
        , branch_values);
        c.add("        break;\n");
        closeIf(c, v.cond);
    }
    c.emit(
        \\    case QTYPE_NONE:
        \\        abort();
        \\    default:
        \\        assert(visit_is_input(v));
        \\        error_setg(errp,
        \\                   "Invalid parameter type for '%s', expected: $(json)",
        \\                   name ? name : "null");
        \\        /* Avoid passing invalid *obj to qapi_free_$(name)() */
        \\        g_free(*obj);
        \\        *obj = NULL;
        \\    }
        \\out_obj:
        \\    visit_end_alternate(v, (void **)obj);
        \\    if (!ok && visit_is_input(v)) {
        \\        qapi_free_$(name)(*obj);
        \\        *obj = NULL;
        \\    }
        \\    return ok;
        \\}
        \\
    , values);
}

// qapi-commands

fn generateCommands(out: []const u8) []const TraceEvents {
    const copyright = "Copyright IBM, Corp. 2011\n * Copyright (C) 2014-2018 Red Hat, Inc.";
    var trace_events: std.ArrayList(TraceEvents) = .empty;
    var init: File = .{
        .name = systemFileName("qapi-commands", "init"),
        .about = .{ .copyright = copyright, .what = "QAPI Commands initialization" },
    };
    init.h.body.add(
        \\#include "qapi/qmp-registry.h"
        \\
        \\void qmp_init_marshal(QmpCommandList *cmds);
        \\
    );
    init.c.body.add(
        \\#include "qemu/osdep.h"
        \\#include "qapi-commands.h"
        \\#include "qapi-init-commands.h"
        \\#include "qapi-features.h"
        \\
        \\void qmp_init_marshal(QmpCommandList *cmds)
        \\{
        \\    QTAILQ_INIT(cmds);
        \\
        \\
    );
    for (Schema.modules.items[1..], 1..) |*module, i| {
        var f: File = .{
            .name = module.fileName("qapi-commands"),
            .about = .{ .copyright = copyright, .what = "Schema-defined QAPI/QMP commands" },
        };
        f.c.body.emit(
            \\#include "qemu/osdep.h"
            \\#include "qapi/compat-policy.h"
            \\#include "qapi/visitor.h"
            \\#include "qobject/qdict.h"
            \\#include "qapi/dealloc-visitor.h"
            \\#include "qapi/error.h"
            \\#include "$(visit).h"
            \\#include "$(commands).h"
            \\
        , .{ .visit = module.fileName("qapi-visit"), .commands = f.name });
        if (i != 1) f.c.body.emit(
            \\#include "qobject/qjson.h"
            \\#include "trace/trace-$(name)_trace_events.h"
            \\
        , .{ .name = identifier(f.name) });
        f.h.body.emit(
            \\#include "$(types).h"
            \\
            \\
        , .{ .types = module.fileName("qapi-types") });

        var trace: Text = .{};
        for (module.entities.items) |entity| switch (entity) {
            .include => |m| include(&f, m, "qapi-commands"),
            .type, .event => {},
            .command => |command| if (command.gen) {
                f.begin();
                generateCommand(&f, command);
                f.end(command.cond);
                trace.emit(
                    \\
                    \\qmp_enter_$(name)(const char *json) "%s"
                    \\qmp_exit_$(name)(const char *result, bool succeeded) "%s %d"
                    \\
                , .{ .name = safeName(command.name) });
                init.begin();
                registerCommand(&init.c.body, command);
                init.end(command.cond);
            },
        };
        f.write(out);
        if (i != 1) trace_events.append(common.arena, .{
            .name = concat(&.{ f.name, ".trace-events" }),
            .text = trace.list.items,
        }) catch @panic("OOM");
    }
    init.c.body.add("}\n");
    init.write(out);
    return trace_events.items;
}

fn registerCommand(c: *Text, command: Command) void {
    var options: Text = .{};
    for ([_]struct { bool, []const u8 }{
        .{ !command.success_response, "QCO_NO_SUCCESS_RESP" },
        .{ command.allow_oob, "QCO_ALLOW_OOB" },
        .{ command.allow_preconfig, "QCO_ALLOW_PRECONFIG" },
        .{ command.coroutine, "QCO_COROUTINE" },
    }) |option| if (option[0]) {
        if (options.list.items.len != 0) options.add(" | ");
        options.add(option[1]);
    };
    c.emit(
        \\    qmp_register_command(cmds, "$(json)",
        \\                         qmp_marshal_$(name), $(options), $(features));
        \\
    , .{
        .json = command.name,
        .name = safeName(command.name),
        .options = if (options.list.items.len == 0) "0" else options.list.items,
        .features = featureMask(command.features),
    });
}

fn generateCommand(f: *File, command: Command) void {
    const ret: ?*Type = if (command.ret) |name| Schema.getType(name) else null;
    const has_args = hasArguments(command.arg, command.boxed);
    const name = safeName(command.name);

    var args: Text = .{};
    if (command.boxed) {
        args.add("&arg, ");
    } else if (command.arg) |arg| for (Schema.getType(arg).kind.object.allMembers()) |m| {
        if (m.needHas()) args.print("arg.has_{s}, ", .{safeName(m.name)});
        args.print("arg.{s}, ", .{safeName(m.name)});
    };

    const values = .{
        .name = name,
        .upper = upper(name),
        .coroutine = if (command.coroutine) "coroutine_fn " else "",
        .ret = if (ret) |t| t.cType() else "void",
        .ret_name = if (ret) |t| t.cName() else "",
        .params = parameters(command.arg, command.boxed, "Error **errp"),
        .arg_type = if (has_args) Schema.getType(command.arg.?).cName() else "",
        .args = args.list.items,
        .assign = if (ret != null) "retval = " else "",
    };
    f.h.body.emit(
        \\$(ret) $(coroutine)qmp_$(name)($(params));
        \\void $(coroutine)qmp_marshal_$(name)(QDict *args, QObject **ret, Error **errp);
        \\
    , values);

    const c = &f.c.body;
    c.emit(
        \\
        \\void $(coroutine)qmp_marshal_$(name)(QDict *args, QObject **ret, Error **errp)
        \\{
        \\    Error *err = NULL;
        \\    bool ok = false;
        \\    Visitor *v;
        \\
    , values);
    if (ret != null) c.emit(
        \\    $(ret) retval;
        \\    Visitor *ov;
        \\
    , values);
    if (has_args) c.emit("    $(arg_type) arg = {0};\n", values);
    c.add(
        \\
        \\    v = qobject_input_visitor_new_qmp(QOBJECT(args));
        \\    if (!visit_start_struct(v, NULL, NULL, 0, errp)) {
        \\        goto out;
        \\    }
        \\
    );
    c.emit(if (has_args)
        \\    if (visit_type_$(arg_type)_members(v, &arg, errp)) {
        \\        ok = visit_check_struct(v, errp);
        \\    }
        \\
    else
        \\    ok = visit_check_struct(v, errp);
        \\
    , values);
    c.emit(
        \\    visit_end_struct(v, NULL);
        \\    if (!ok) {
        \\        goto out;
        \\    }
        \\
        \\    if (trace_event_get_state_backends(TRACE_QMP_ENTER_$(upper))) {
        \\        g_autoptr(GString) req_json = qobject_to_json(QOBJECT(args));
        \\
        \\        trace_qmp_enter_$(name)(req_json->str);
        \\    }
        \\
        \\    $(assign)qmp_$(name)($(args)&err);
        \\    if (err) {
        \\        trace_qmp_exit_$(name)(error_get_pretty(err), false);
        \\        error_propagate(errp, err);
        \\        goto out;
        \\    }
        \\
    , values);
    c.emit(if (ret != null)
        \\
        \\    ov = qobject_output_visitor_new_qmp(ret);
        \\    if (visit_type_$(ret_name)(ov, "unused", &retval, errp)) {
        \\        visit_complete(ov, ret);
        \\    }
        \\    visit_free(ov);
        \\    ov = qapi_dealloc_visitor_new();
        \\    visit_type_$(ret_name)(ov, "unused", &retval, NULL);
        \\    visit_free(ov);
        \\
        \\    if (trace_event_get_state_backends(TRACE_QMP_EXIT_$(upper))) {
        \\        g_autoptr(GString) ret_json = qobject_to_json(*ret);
        \\
        \\        trace_qmp_exit_$(name)(ret_json->str, true);
        \\    }
        \\
    else
        \\
        \\    trace_qmp_exit_$(name)("{}", true);
        \\
    , values);
    c.add(
        \\
        \\out:
        \\    visit_free(v);
        \\    v = qapi_dealloc_visitor_new();
        \\    visit_start_struct(v, NULL, NULL, 0, NULL);
        \\
    );
    if (has_args) c.emit("    visit_type_$(arg_type)_members(v, &arg, NULL);\n", values);
    c.add(
        \\    visit_end_struct(v, NULL);
        \\    visit_free(v);
        \\}
        \\
    );
}

// qapi-events

fn generateEvents(out: []const u8) void {
    const copyright = "Copyright (c) 2014 Wenchao Xia\n * Copyright (c) 2015-2018 Red Hat Inc.";
    var names: std.ArrayList(EnumMember) = .empty;
    for (Schema.modules.items[1..]) |*module| {
        var f: File = .{
            .name = module.fileName("qapi-events"),
            .about = .{ .copyright = copyright, .what = "Schema-defined QAPI/QMP events" },
        };
        f.c.body.emit(
            \\#include "qemu/osdep.h"
            \\#include "qapi-emit-events.h"
            \\#include "$(events).h"
            \\#include "$(visit).h"
            \\#include "qapi/compat-policy.h"
            \\#include "qapi/error.h"
            \\#include "qobject/qdict.h"
            \\#include "qapi/qmp-event.h"
            \\
        , .{ .events = f.name, .visit = module.fileName("qapi-visit") });
        f.h.body.emit(
            \\#include "qapi/util.h"
            \\#include "$(types).h"
            \\
        , .{ .types = module.fileName("qapi-types") });
        for (module.entities.items) |entity| switch (entity) {
            .include => |m| include(&f, m, "qapi-events"),
            .type, .command => {},
            .event => |event| {
                f.begin();
                generateEvent(&f, event);
                f.end(event.cond);
                names.append(common.arena, .{ .name = event.name }) catch @panic("OOM");
            },
        };
        f.write(out);
    }

    var emit: File = .{
        .name = systemFileName("qapi-events", "emit"),
        .about = .{ .copyright = copyright, .what = "QAPI Events emission" },
    };
    emit.c.preamble.add(
        \\#include "qemu/osdep.h"
        \\#include "qapi-emit-events.h"
        \\
    );
    emit.h.preamble.add("#include \"qapi/util.h\"\n");
    writeEnum(&emit.h.body, "QAPIEvent", names.items, null);
    writeEnumLookup(&emit.c.body, "QAPIEvent", names.items, null);
    emit.h.body.add(
        \\
        \\void qapi_event_emit(QAPIEvent event, QDict *qdict);
        \\
    );
    emit.write(out);
}

fn generateEvent(f: *File, event: Event) void {
    const has_args = hasArguments(event.arg, event.boxed);
    const arg: ?*Type = if (event.arg) |name| Schema.getType(name) else null;
    const values = .{
        .json = event.name,
        .name = safeName(std.ascii.allocLowerString(common.arena, event.name) catch @panic("OOM")),
        .params = parameters(event.arg, event.boxed, null),
        .constant = enumConstant("QAPIEvent", event.name, null),
        .arg_type = if (arg) |t| t.cName() else "",
    };
    f.h.body.emit(
        \\
        \\void qapi_event_send_$(name)($(params));
        \\
    , values);

    const c = &f.c.body;
    c.emit(
        \\
        \\void qapi_event_send_$(name)($(params))
        \\{
        \\    QDict *qmp;
        \\
    , values);
    if (has_args) {
        c.add(
            \\    QObject *obj;
            \\    Visitor *v;
            \\
        );
        if (!event.boxed) {
            c.emit("    $(arg_type) param = {\n        ", values);
            for (arg.?.kind.object.allMembers(), 0..) |m, i| {
                if (i != 0) c.add(", ");
                if (m.needHas()) c.print("has_{s}, ", .{safeName(m.name)});
                if (mem.eql(u8, m.type_name, "str")) c.add("(char *)");
                c.add(safeName(m.name));
            }
            c.add("\n    };\n");
            if (!arg.?.isImplicit()) c.emit("    $(arg_type) *arg = &param;\n", values);
        }
    }
    for (event.features) |feature| if (feature.isSpecial()) c.emit(
        \\
        \\    if (compat_policy.$(feature)_output == COMPAT_POLICY_OUTPUT_HIDE) {
        \\        return;
        \\    }
        \\
    , .{ .feature = feature.name });
    c.emit(
        \\
        \\    qmp = qmp_event_build_dict("$(json)");
        \\
        \\
    , values);
    if (has_args) {
        c.add("    v = qobject_output_visitor_new_qmp(&obj);\n");
        c.emit(if (arg.?.isImplicit())
            \\
            \\    visit_start_struct(v, "$(json)", NULL, 0, &error_abort);
            \\    visit_type_$(arg_type)_members(v, &param, &error_abort);
            \\    visit_check_struct(v, &error_abort);
            \\    visit_end_struct(v, NULL);
            \\
        else
            \\    visit_type_$(arg_type)(v, "$(json)", &arg, &error_abort);
            \\
        , values);
        c.add(
            \\
            \\    visit_complete(v, &obj);
            \\    if (qdict_size(qobject_to(QDict, obj))) {
            \\        qdict_put_obj(qmp, "data", obj);
            \\    } else {
            \\        qobject_unref(obj);
            \\    }
            \\
        );
    }
    c.emit("    qapi_event_emit($(constant), qmp);\n\n", values);
    if (has_args) c.add("    visit_free(v);\n");
    c.add(
        \\    qobject_unref(qmp);
        \\}
        \\
    );
}

// qapi-type-infos

fn generateTypeInfos(out: []const u8) void {
    for (Schema.modules.items, 0..) |*module, i| {
        var f: File = .{
            .name = module.fileName("qapi-type-infos"),
            .about = .{ .copyright = "", .what = if (i == 0) "Built-in QAPI type info" else "Schema-defined QAPI type info" },
        };
        if (i == 0) {
            f.c.preamble.add(
                \\#include "qemu/osdep.h"
                \\#include "qapi/qapi-builtin-types.h"
                \\#include "qapi/qapi-builtin-type-infos.h"
                \\
            );
            f.h.preamble.add("#include \"qapi/qapi-type-info.h\"\n");
        } else {
            f.c.preamble.emit(
                \\#include "qemu/osdep.h"
                \\#include "$(types).h"
                \\#include "$(infos).h"
                \\
            , .{ .types = module.fileName("qapi-types"), .infos = f.name });
            f.h.preamble.add("#include \"qapi/qapi-builtin-type-infos.h\"\n");
        }
        for (module.entities.items) |entity| switch (entity) {
            .include => |m| include(&f, m, "qapi-type-infos"),
            .command, .event => {},
            .type => |t| {
                if (t.isImplicit()) continue;
                const values = .{ .json = t.name, .name = identifier(t.name), .masked = t.maskedName() };
                f.begin();
                f.h.body.emit(
                    \\
                    \\extern const QAPITypeInfo $(name)_type_info;
                    \\
                , values);
                f.c.body.emit(
                    \\
                    \\const QAPITypeInfo $(name)_type_info = {
                    \\    .name = "$(json)",
                    \\    .masked_name = "$(masked)",
                    \\
                , values);
                if (t.kind == .enumeration) f.c.body.emit("    .lookup = &$(name)_lookup,\n", values);
                f.c.body.add("};\n");
                f.end(t.condition());
            },
        };
        f.write(out);
    }
}

// qapi-introspect

/// Data for the query-qmp-schema command.
const Json = union(enum) {
    null,
    string: []const u8,
    boolean: bool,
    list: []const Item,
    /// Sorted by key.
    dict: []const Entry,

    const Entry = struct { key: []const u8, value: Json };
    const Item = struct { value: Json, cond: Condition = "", comment: ?[]const u8 = null };

    fn write(json: Json, text: *Text, level: usize) void {
        switch (json) {
            .null => text.add("QLIT_QNULL"),
            .string => |s| text.print("QLIT_QSTR(\"{s}\")", .{s}),
            .boolean => |b| text.print("QLIT_QBOOL({})", .{b}),
            .list => |items| {
                text.add("QLIT_QLIST(((QLitObject[]) {\n");
                for (items) |item| {
                    if (item.comment) |comment| {
                        writeIndent(text, level + 1);
                        text.print("/* {s} */\n", .{comment});
                    }
                    openIf(text, item.cond);
                    writeIndent(text, level + 1);
                    item.value.write(text, level + 1);
                    text.add("\n");
                    closeIf(text, item.cond);
                }
            },
            .dict => |entries| {
                text.add("QLIT_QDICT(((QLitDictEntry[]) {\n");
                for (entries) |e| {
                    writeIndent(text, level + 1);
                    text.print("{{ \"{s}\", ", .{e.key});
                    e.value.write(text, level + 1);
                    text.add(" },\n");
                }
            },
        }
        if (json == .list or json == .dict) {
            writeIndent(text, level + 1);
            text.add("{}\n");
            writeIndent(text, level);
            text.add("}))");
        }
        if (level > 0) text.add(",");
    }

    fn writeIndent(text: *Text, level: usize) void {
        text.list.appendNTimes(common.arena, ' ', 4 * level) catch @panic("OOM");
    }
};

const Introspection = struct {
    seen: std.StringHashMapUnmanaged(void) = .empty,
    items: std.ArrayList(Json.Item) = .empty,

    /// Adds the common keys to `entries`, unless there is one with this name.
    fn add(
        self: *Introspection,
        name: []const u8,
        real_name: []const u8,
        meta: []const u8,
        cond: Condition,
        features: []const Feature,
        entries: []const Json.Entry,
    ) void {
        if ((self.seen.getOrPut(common.arena, name) catch @panic("OOM")).found_existing) return;
        self.items.append(common.arena, .{
            .value = dict(&.{ entries, &.{
                .{ .key = "name", .value = .{ .string = name } },
                .{ .key = "meta-type", .value = .{ .string = meta } },
            }, featureEntry(features) }),
            .cond = cond,
            .comment = if (mem.eql(u8, name, real_name)) null else format("\"{s}\" = {s}", .{ name, real_name }),
        }) catch @panic("OOM");
    }

    fn dict(parts: []const []const Json.Entry) Json {
        const entries = mem.concat(common.arena, Json.Entry, parts) catch @panic("OOM");
        mem.sort(Json.Entry, entries, {}, struct {
            fn lessThan(_: void, a: Json.Entry, b: Json.Entry) bool {
                return mem.lessThan(u8, a.key, b.key);
            }
        }.lessThan);
        return .{ .dict = entries };
    }

    fn list(len: usize) []Json.Item {
        return common.arena.alloc(Json.Item, len) catch @panic("OOM");
    }

    fn featureEntry(features: []const Feature) []const Json.Entry {
        if (features.len == 0) return &.{};
        const items = list(features.len);
        for (items, features) |*item, f| item.* = .{ .value = .{ .string = f.name }, .cond = f.cond };
        return common.arena.dupe(Json.Entry, &.{.{ .key = "features", .value = .{ .list = items } }}) catch @panic("OOM");
    }

    fn typeEntry(key: []const u8, name: ?[]const u8) Json.Entry {
        return .{ .key = key, .value = .{ .string = Schema.getType(name orelse "q_empty").maskedName() } };
    }

    fn addType(self: *Introspection, t: *Type) void {
        const name = t.maskedName();
        const cond = t.condition();
        switch (t.kind) {
            .builtin => |b| self.add(name, t.name, "builtin", cond, &.{}, &.{.{ .key = "json-type", .value = .{ .string = b.json } }}),
            .array => |element| self.add(name, t.name, "array", cond, &.{}, &.{typeEntry("element-type", element)}),
            .enumeration => |e| {
                const members = list(e.members.len);
                const names = list(e.members.len);
                for (members, names, e.members) |*member, *n, m| {
                    n.* = .{ .value = .{ .string = m.name }, .cond = m.cond };
                    member.* = .{ .value = dict(&.{ &.{.{ .key = "name", .value = n.value }}, featureEntry(m.features) }), .cond = m.cond };
                }
                self.add(name, t.name, "enum", cond, t.features, &.{
                    .{ .key = "members", .value = .{ .list = members } },
                    .{ .key = "values", .value = .{ .list = names } },
                });
            },
            .object => |o| {
                const all = o.allMembers();
                const members = list(all.len);
                for (members, all) |*member, m| member.* = .{ .cond = m.cond, .value = dict(&.{
                    &.{ .{ .key = "name", .value = .{ .string = m.name } }, typeEntry("type", m.type_name) },
                    if (m.optional) &.{.{ .key = "default", .value = .null }} else &.{},
                    featureEntry(m.features),
                }) };
                const members_entry: Json.Entry = .{ .key = "members", .value = .{ .list = members } };
                const branches = o.branches orelse return self.add(name, t.name, "object", cond, t.features, &.{members_entry});
                const variants = list(branches.variants.len);
                for (variants, branches.variants) |*variant, v| variant.* = .{ .cond = v.cond, .value = dict(&.{
                    &.{ .{ .key = "case", .value = .{ .string = v.name } }, typeEntry("type", v.type_name) },
                }) };
                self.add(name, t.name, "object", cond, t.features, &.{
                    members_entry,
                    .{ .key = "tag", .value = .{ .string = branches.tag } },
                    .{ .key = "variants", .value = .{ .list = variants } },
                });
            },
            .alternate => |variants| {
                const members = list(variants.len);
                for (members, variants) |*member, v| member.* = .{
                    .cond = v.cond,
                    .value = dict(&.{&.{typeEntry("type", v.type_name)}}),
                };
                self.add(name, t.name, "alternate", cond, t.features, &.{.{ .key = "members", .value = .{ .list = members } }});
            },
        }
    }
};

fn generateIntrospection(out: []const u8) void {
    var all: Introspection = .{};
    for (Schema.modules.items) |*module| for (module.entities.items) |entity| switch (entity) {
        .include => {},
        .type => |t| all.addType(t),
        .command => |c| {
            const types = [_]Json.Entry{ Introspection.typeEntry("arg-type", c.arg), Introspection.typeEntry("ret-type", c.ret) };
            const oob = [_]Json.Entry{.{ .key = "allow-oob", .value = .{ .boolean = true } }};
            const entries = if (c.allow_oob) &(types ++ oob) else &types;
            all.add(c.name, c.name, "command", c.cond, c.features, entries);
        },
        .event => |e| all.add(e.name, e.name, "event", e.cond, e.features, &.{Introspection.typeEntry("arg-type", e.arg)}),
    };

    var f: File = .{
        .name = "qapi-introspect",
        .about = .{ .copyright = "Copyright (C) 2015-2021 Red Hat, Inc.", .what = "QAPI/QMP schema introspection" },
    };
    f.h.body.add(
        \\#include "qobject/qlit.h"
        \\
        \\extern const QLitObject qmp_schema_qlit;
        \\
    );
    f.c.body.add(
        \\#include "qemu/osdep.h"
        \\#include "qapi-introspect.h"
        \\
        \\const QLitObject qmp_schema_qlit = 
    );
    const json: Json = .{ .list = all.items.items };
    json.write(&f.c.body, 0);
    f.c.body.add(";\n");
    f.write(out);
}

// qapi-features

fn generateFeatures(out: []const u8) void {
    var f: File = .{
        .name = "qapi-features",
        .about = .{ .copyright = "Copyright 2024 Red Hat", .what = "Schema-defined QAPI features" },
    };
    const h = &f.h.body;
    h.add(
        \\#include "qapi/util.h"
        \\
        \\typedef enum {
        \\
    );
    for (Schema.features.items) |name| {
        h.print("    {s}", .{enumConstant("qapi_feature", name, null)});
        const special = (Feature{ .name = name, .cond = "" }).isSpecial();
        if (special) h.print(" = {s}", .{enumConstant("qapi", name, null)});
        h.add(",\n");
    }
    h.add("} QapiFeature;\n");
    f.write(out);
}
