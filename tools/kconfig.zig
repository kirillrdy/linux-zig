//! The Kconfig language parser: what flex and bison would generate from the
//! kernel's scripts/kconfig/lexer.l and parser.y. The rest of Kconfig is still
//! the kernel's own C code, which this builds the menu tree for.
//!
//! Like bison's parser this reads a token only when it needs one, because some
//! statements change how the text after them is read: `help` starts free text,
//! `source` switches files, and `NAME =` is followed by a raw value.

const std = @import("std");
const c = @import("c");
const mem = std.mem;

/// Variables that the C code declares but the parser defines.
export var cur_filename: [*c]const u8 = null;
/// Line of the current statement, while `yylineno` is where the lexer is.
export var cur_lineno: c_int = 0;
export var yylineno: c_int = 1;
export var cdebug: c_int = 0;
export var current_menu: ?*c.struct_menu = null;
export var current_entry: ?*c.struct_menu = null;

var current_choice: ?*c.struct_menu = null;
var error_count: u32 = 0;

fn report(comptime format: []const u8, args: anytype) void {
    std.debug.print(format, args);
}

fn reportAt(file: [*c]const u8, line: c_int, comptime format: []const u8, args: anytype) void {
    report("{s}:{d}: ", .{ mem.span(file), line });
    report(format ++ "\n", args);
}

fn failure(comptime format: []const u8, args: anytype) void {
    error_count += 1;
    reportAt(cur_filename, cur_lineno, format, args);
}

/// Copies a string into memory that C code may free.
fn copy(text: []const u8) [*:0]u8 {
    const out: [*]u8 = @ptrCast(c.malloc(text.len + 1) orelse @panic("OOM"));
    @memcpy(out[0..text.len], text);
    out[text.len] = 0;
    return out[0..text.len :0].ptr;
}

fn free(text: [*:0]u8) void {
    c.free(text);
}

// ----------------------------------------------------------------------- lexer

const Tag = enum {
    end_of_file,
    eol,
    help_text,
    word,
    word_quote,
    assign_value,

    @"||",
    @"&&",
    @"=",
    @"!=",
    @"<",
    @"<=",
    @">",
    @">=",
    @"!",
    @"(",
    @")",
    @":=",
    @"+=",

    // Every tag from here on is a keyword.
    bool,
    choice,
    comment,
    config,
    def_bool,
    def_hex,
    def_int,
    def_string,
    def_tristate,
    default,
    depends,
    endchoice,
    endif,
    endmenu,
    help,
    hex,
    @"if",
    imply,
    int,
    mainmenu,
    menu,
    menuconfig,
    modules,
    on,
    prompt,
    range,
    select,
    source,
    string,
    transitional,
    tristate,
    visible,

    fn keyword(text: []const u8) ?Tag {
        const tag = std.meta.stringToEnum(Tag, text) orelse return null;
        return if (@backingInt(tag) >= @backingInt(Tag.bool)) tag else null;
    }
};

const Token = struct {
    tag: Tag,
    /// For the first tags above, allocated with `copy`.
    text: [*:0]u8 = undefined,
};

const File = struct {
    text: []const u8,
    at: usize = 0,
    /// Where the file was included from, to return to.
    parent: ?*File = null,
    parent_name: [*c]const u8 = null,
    parent_line: c_int = 0,
    statement_line: c_int = 0,
};

const Lexer = struct {
    var file: *File = undefined;
    var mode: enum { normal, assign_value, help } = .normal;
    var previous: Tag = .eol;
    var before_previous: Tag = .eol;

    /// The rest of the file.
    fn rest() []const u8 {
        return file.text[file.at..];
    }

    fn peek() ?u8 {
        return if (file.at < file.text.len) file.text[file.at] else null;
    }

    fn restOfLine() []const u8 {
        return mem.sliceTo(rest(), '\n');
    }

    fn next() Token {
        while (true) {
            const token = switch (mode) {
                .normal => normal(),
                .assign_value => assignValue(),
                .help => helpText(),
            };
            if (previous == .eol or previous == .help_text) {
                if (token.tag == .eol) continue; // The parser never sees empty lines.
                cur_lineno = yylineno;
            }
            if (before_previous == .eol and previous == .word) switch (token.tag) {
                .@"=", .@":=", .@"+=" => mode = .assign_value,
                else => {},
            };
            before_previous = previous;
            previous = token.tag;
            return token;
        }
    }

    fn normal() Token {
        while (peek()) |char| {
            const text = rest();
            switch (char) {
                '#' => file.at += restOfLine().len,
                ' ', '\t' => file.at += 1,
                '\n' => return endOfLine(),
                '"', '\'' => return quoted(char),
                'A'...'Z', 'a'...'z', '0'...'9', '_', '-', '$' => {
                    var len: usize = 0;
                    var expands = false;
                    while (len < text.len) : (len += 1) switch (text[len]) {
                        'A'...'Z', 'a'...'z', '0'...'9', '_', '-' => {},
                        '$' => expands = true,
                        else => break,
                    };
                    if (!expands) {
                        file.at += len;
                        if (Tag.keyword(text[0..len])) |tag| return .{ .tag = tag };
                        return .{ .tag = .word, .text = copy(text[0..len]) };
                    }
                    const word = expand(c.expand_one_token);
                    if (word[0] != 0) return .{ .tag = .word, .text = word };
                    free(word);
                },
                else => {
                    if (mem.startsWith(u8, text, "\\\n")) {
                        file.at += 2;
                        yylineno += 1;
                        continue;
                    }
                    inline for (.{ "||", "&&", "!=", "<=", ">=", ":=", "+=", "=", "<", ">", "!", "(", ")" }) |operator| {
                        if (mem.startsWith(u8, text, operator)) {
                            file.at += operator.len;
                            return .{ .tag = @field(Tag, operator) };
                        }
                    }
                    file.at += 1;
                    report("{s}:{d}:warning: ignoring unsupported character '{s}'\n", .{
                        mem.span(cur_filename), yylineno, &[_]u8{char},
                    });
                },
            }
        }
        return endOfFile();
    }

    fn endOfLine() Token {
        file.at += 1;
        yylineno += 1;
        return .{ .tag = .eol };
    }

    fn assignValue() Token {
        while (peek()) |char| switch (char) {
            ' ', '\t' => file.at += 1,
            '\n' => {
                mode = .normal;
                return endOfLine();
            },
            else => {
                const value = restOfLine();
                file.at += value.len;
                return .{ .tag = .assign_value, .text = copy(value) };
            },
        };
        return endOfFile();
    }

    /// Lets the preprocessor expand what starts here. It gets the whole line,
    /// since only it knows where that ends, and says how much it did not use.
    fn expand(expander: *const fn ([*c][*c]const u8) callconv(.c) [*c]u8) [*:0]u8 {
        const line = copy(restOfLine());
        defer free(line);
        var unused: [*c]const u8 = line;
        const out = expander(&unused);
        file.at += @intFromPtr(unused) - @intFromPtr(line);
        return @ptrCast(out);
    }

    fn quoted(quote: u8) Token {
        file.at += 1;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.heap.c_allocator);
        while (peek()) |char| {
            var part: []const u8 = rest()[0..1];
            switch (char) {
                '$' => {
                    file.at += 1;
                    const text = expand(c.expand_dollar);
                    defer free(text);
                    append(&out, mem.span(text));
                    continue;
                },
                '\\' => {
                    file.at += 1;
                    part = restOfLine();
                    part = part[0..@min(part.len, 1)];
                },
                '\n' => {
                    report("{s}:{d}:warning: multi-line strings not supported\n", .{ mem.span(cur_filename), cur_lineno });
                    break;
                },
                else => if (char == quote) {
                    file.at += 1;
                    break;
                },
            }
            append(&out, part);
            file.at += part.len;
        }
        return .{ .tag = .word_quote, .text = copy(out.items) };
    }

    /// Help ends before the first line that is indented less than its first one.
    fn helpText() Token {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.heap.c_allocator);
        var first_indent: usize = 0;
        var last_indent: usize = 0;
        while (peek()) |_| {
            const line = restOfLine();
            const text = mem.trimStart(u8, line, " \t");
            const blank = line[0 .. line.len - text.len];
            if (text.len == 0 and file.at + line.len < file.text.len) {
                file.at += line.len + 1;
                yylineno += 1;
                // The next line is not indented, so it is a statement.
                if (peek()) |char| if (mem.indexOfScalar(u8, " \t\n", char) == null) break;
                append(&out, "\n");
                continue;
            }
            if (blank.len > 0) {
                file.at += blank.len;
                var indent: usize = 0;
                for (blank) |char| indent = if (char == '\t') (indent & ~@as(usize, 7)) + 8 else indent + 1;
                last_indent = indent;
                if (first_indent != 0) {
                    if (indent < first_indent) break;
                    out.appendNTimes(std.heap.c_allocator, ' ', indent - first_indent) catch @panic("OOM");
                }
            }
            if (text.len > 0) {
                file.at += text.len;
                append(&out, mem.trimEnd(u8, text, " \t"));
                if (first_indent == 0) first_indent = last_indent;
            }
        }
        mode = .normal;
        return .{ .tag = .help_text, .text = copy(out.items) };
    }

    fn append(out: *std.ArrayList(u8), text: []const u8) void {
        out.appendSlice(std.heap.c_allocator, text) catch @panic("OOM");
    }

    fn endOfFile() Token {
        mode = .normal;
        if (previous != .eol and previous != .help_text)
            report("{s}:{d}:warning: no new line at end of file\n", .{ mem.span(cur_filename), yylineno });
        const parent = file.parent orelse return .{ .tag = .end_of_file };
        yylineno = file.parent_line;
        cur_filename = file.parent_name;
        std.heap.c_allocator.free(file.text);
        std.heap.c_allocator.destroy(file);
        file = parent;
        return .{ .tag = .eol };
    }

    fn open(name: [*:0]const u8) ?*File {
        const stream = zconf_fopen(name) orelse return null;
        defer _ = c.fclose(stream);
        var text: std.ArrayList(u8) = .empty;
        while (true) {
            text.ensureUnusedCapacity(std.heap.c_allocator, 1 << 16) catch @panic("OOM");
            const space = text.unusedCapacitySlice();
            const n = c.fread(space.ptr, 1, space.len, stream);
            if (n == 0) break;
            text.items.len += n;
        }
        if (c.ferror(stream) != 0) { // A directory, for example.
            report("can't read file \"{s}\"\n", .{name});
            c.exit(1);
        }
        const new = std.heap.c_allocator.create(File) catch @panic("OOM");
        new.* = .{ .text = text.toOwnedSlice(std.heap.c_allocator) catch @panic("OOM") };
        return new;
    }

    fn include(name: [*:0]const u8) void {
        const new = open(name) orelse {
            reportAt(cur_filename, cur_lineno, "can't open file \"{s}\"", .{name});
            c.exit(1);
        };
        new.parent = file;
        new.parent_name = cur_filename;
        new.parent_line = yylineno;
        new.statement_line = cur_lineno;
        file = new;

        var recursive = false;
        var f = new;
        while (f.parent) |parent| : (f = parent) {
            if (mem.orderZ(u8, @ptrCast(f.parent_name), name) == .eq) recursive = true;
        }
        if (recursive) {
            report("Recursive inclusion detected.\nInclusion path:\n  current file : {s}\n", .{name});
            f = new;
            while (f.parent) |parent| : (f = parent)
                report("  included from: {s}:{d}\n", .{ mem.span(f.parent_name), f.statement_line });
            c.exit(1);
        }

        yylineno = 1;
        cur_filename = c.file_lookup(name, cur_filename, cur_lineno);
    }
};

/// Opens a file in the current directory or else in $srctree.
export fn zconf_fopen(name: [*c]const u8) ?*c.FILE {
    if (c.fopen(name, "r")) |f| return f;
    if (name == null or name[0] == '/') return null;
    const srctree = c.getenv("srctree") orelse return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ mem.span(srctree), mem.span(name) }, 0) catch return null;
    return c.fopen(path, "r");
}

// ---------------------------------------------------------------------- parser

const Error = error{
    /// Handled by the innermost list of statements, which skips the line.
    Syntax,
    /// The file ended inside of a statement.
    EndOfFile,
};

const Parser = struct {
    var lookahead: ?Token = null;
    /// After an error, others are not reported until three tokens were fine.
    var recovering: u8 = 0;

    fn peek() Tag {
        if (lookahead == null) lookahead = Lexer.next();
        return lookahead.?.tag;
    }

    fn take() Token {
        _ = peek();
        defer lookahead = null;
        recovering -|= 1;
        return lookahead.?;
    }

    fn accept(tag: Tag) bool {
        if (peek() != tag) return false;
        _ = take();
        return true;
    }

    fn expect(tag: Tag) Error!Token {
        return if (peek() == tag) take() else error.Syntax;
    }

    /// Reports a syntax error at the next token and skips the line.
    fn recover() Error!void {
        if (recovering == 0) {
            error_count += 1;
            reportAt(cur_filename, cur_lineno, "syntax error", .{});
        } else if (recovering == 3) try discard();
        recovering = 3;
        while (peek() != .eol) try discard();
        _ = take();
    }

    fn discard() Error!void {
        if (peek() == .end_of_file) return error.EndOfFile;
        lookahead = null;
    }

    fn file() Error!void {
        if (peek() == .mainmenu) {
            _ = take();
            // There is no list of statements yet that could handle errors.
            const text = mainMenu() catch {
                error_count += 1;
                reportAt(cur_filename, cur_lineno, "syntax error", .{});
                return error.EndOfFile;
            };
            _ = c.menu_add_prompt(c.P_MENU, text, null);
        }
        _ = try statements(false, null);
    }

    fn mainMenu() Error![*:0]u8 {
        const title = try expect(.word_quote);
        _ = try expect(.eol);
        return title.text;
    }

    /// Parses statements up to the end of the block, and returns the name of the
    /// block that the last one ends. Without a block it goes on to the end of file.
    fn statements(in_choice: bool, block: ?*c.struct_menu) Error![]const u8 {
        // Mentions the block if the file ends in it.
        errdefer if (block) |entry| {
            reportAt(entry.filename, entry.lineno, "missing end statement for this entry", .{});
            if (current_menu == entry) c.menu_end_menu();
        };
        while (true) {
            switch (peek()) {
                .end_of_file => if (block == null) return "",
                .endmenu, .endchoice, .endif => if (block != null) {
                    const name = @tagName(take().tag)["end".len..];
                    if (accept(.eol)) return name;
                    try recover();
                    failure("invalid statement", .{});
                    continue;
                },
                .word => if (!in_choice) {
                    const name = take().text;
                    defer free(name);
                    assignment(name) catch |err| {
                        if (err == error.EndOfFile) return err;
                        try recover();
                        failure("unknown statement \"{s}\"", .{name});
                    };
                    continue;
                },
                else => {},
            }
            statement(in_choice) catch |err| {
                if (err == error.EndOfFile) return err;
                try recover();
                failure("invalid statement", .{});
            };
        }
    }

    fn statement(in_choice: bool) Error!void {
        switch (peek()) {
            .config => try config(false),
            .comment => try comment(),
            .@"if" => try ifBlock(in_choice),
            .menuconfig, .menu, .choice, .source => |tag| if (in_choice) return error.Syntax else switch (tag) {
                .menuconfig => try config(true),
                .menu => try menu(),
                .choice => try choice(),
                else => {
                    _ = take();
                    const name = try expect(.word_quote);
                    _ = try expect(.eol);
                    Lexer.include(name.text);
                    free(name.text);
                },
            },
            else => return error.Syntax,
        }
    }

    fn assignment(name: [*:0]const u8) Error!void {
        const flavor: c.enum_variable_flavor = switch (peek()) {
            .@"=" => c.VAR_RECURSIVE,
            .@":=" => c.VAR_SIMPLE,
            .@"+=" => c.VAR_APPEND,
            else => return error.Syntax,
        };
        _ = take();
        const value = if (peek() == .assign_value) take().text else copy("");
        defer free(value);
        _ = try expect(.eol);
        c.variable_add(name, value, flavor);
    }

    fn config(is_menu: bool) Error!void {
        _ = take();
        const sym = try name_();
        _ = try expect(.eol);
        c.menu_add_entry(sym, if (is_menu) c.M_MENU else c.M_NORMAL);
        while (try configOption() or try depends() or try help()) {}

        const entry = current_entry.?;
        if (is_menu) {
            if (entry.prompt != null) {
                entry.prompt.*.type = c.P_MENU;
            } else failure("menuconfig statement without prompt", .{});
        } else if (current_choice) |parent| {
            if (entry.prompt == null) {
                error_count += 1;
                reportAt(entry.filename, entry.lineno, "error: choice member must have a prompt", .{});
            }
            if (entry.sym.*.type != c.S_BOOLEAN) {
                error_count += 1;
                reportAt(entry.filename, entry.lineno, "error: choice member must be bool", .{});
            }
            // list_add_tail
            const link = &entry.sym.*.choice_link;
            const head = &parent.choice_members;
            link.next = head;
            link.prev = head.prev;
            head.prev.*.next = link;
            head.prev = link;
        }
    }

    fn configOption() Error!bool {
        const entry = current_entry.?;
        switch (peek()) {
            .bool, .tristate, .int, .hex, .string => {
                const kind = symbolType(take().tag);
                if (peek() == .word_quote) {
                    const text = take().text;
                    _ = c.menu_add_prompt(c.P_PROMPT, text, try ifExpression());
                }
                _ = try expect(.eol);
                c.menu_set_type(@intCast(kind));
            },
            .prompt => {
                try prompt();
            },
            .transitional => {
                _ = take();
                _ = try expect(.eol);
                entry.sym.*.flags |= c.SYMBOL_TRANS;
            },
            .default, .def_bool, .def_tristate, .def_int, .def_hex, .def_string => {
                const kind = symbolType(take().tag);
                const value = try expression();
                const condition = try ifExpression();
                _ = try expect(.eol);
                c.menu_add_expr(c.P_DEFAULT, value, condition);
                if (kind != c.S_UNKNOWN) c.menu_set_type(@intCast(kind));
            },
            .select, .imply => {
                const kind: c.enum_prop_type = if (take().tag == .select) c.P_SELECT else c.P_IMPLY;
                try symbolOption(kind);
            },
            .range => {
                _ = take();
                const low = try symbol();
                const high = try symbol();
                const condition = try ifExpression();
                _ = try expect(.eol);
                c.menu_add_expr(c.P_RANGE, c.expr_alloc_comp(c.E_RANGE, low, high), condition);
            },
            .modules => {
                _ = take();
                _ = try expect(.eol);
                if (c.modules_sym != null)
                    failure("symbol '{s}' redefines option 'modules' already defined by symbol '{s}'", .{
                        mem.span(entry.sym.*.name), mem.span(c.modules_sym.*.name),
                    });
                c.modules_sym = entry.sym;
            },
            else => return false,
        }
        return true;
    }

    fn symbolType(tag: Tag) c.enum_symbol_type {
        return switch (tag) {
            .bool, .def_bool => c.S_BOOLEAN,
            .tristate, .def_tristate => c.S_TRISTATE,
            .int, .def_int => c.S_INT,
            .hex, .def_hex => c.S_HEX,
            .string, .def_string => c.S_STRING,
            else => c.S_UNKNOWN,
        };
    }

    fn prompt() Error!void {
        _ = take();
        const text = try expect(.word_quote);
        const condition = try ifExpression();
        _ = try expect(.eol);
        _ = c.menu_add_prompt(c.P_PROMPT, text.text, condition);
    }

    fn symbolOption(kind: c.enum_prop_type) Error!void {
        const sym = try name_();
        const condition = try ifExpression();
        _ = try expect(.eol);
        c.menu_add_symbol(kind, sym, condition);
    }

    fn choice() Error!void {
        _ = take();
        _ = try expect(.eol);
        c.menu_add_entry(c.sym_lookup(null, 0), c.M_CHOICE);
        c.menu_set_type(c.S_BOOLEAN);
        const entry = current_entry.?;
        entry.choice_members.next = &entry.choice_members;
        entry.choice_members.prev = &entry.choice_members;

        while (true) switch (peek()) {
            .prompt => {
                try prompt();
            },
            .default => {
                _ = take();
                try symbolOption(c.P_DEFAULT);
            },
            else => if (!try depends() and !try help()) break,
        };
        if (entry.prompt == null) {
            error_count += 1;
            reportAt(entry.filename, entry.lineno, "error: choice must have a prompt", .{});
        }
        const block = c.menu_add_menu();
        current_choice = current_entry;
        const end = try statements(true, block);
        current_choice = null;
        if (endsBlock(end, "choice")) c.menu_end_menu();
    }

    fn ifBlock(in_choice: bool) Error!void {
        _ = take();
        const condition = try expression();
        _ = try expect(.eol);
        c.menu_add_entry(null, c.M_IF);
        c.menu_add_dep(condition, null);
        if (endsBlock(try statements(in_choice, c.menu_add_menu()), "if")) c.menu_end_menu();
    }

    fn menu() Error!void {
        _ = take();
        const title = try expect(.word_quote);
        _ = try expect(.eol);
        c.menu_add_entry(null, c.M_MENU);
        _ = c.menu_add_prompt(c.P_MENU, title.text, null);
        while (true) {
            if (accept(.visible)) {
                const condition = try ifExpression();
                _ = try expect(.eol);
                c.menu_add_visibility(condition);
            } else if (!try depends()) break;
        }
        if (endsBlock(try statements(false, c.menu_add_menu()), "menu")) c.menu_end_menu();
    }

    fn comment() Error!void {
        _ = take();
        const text = try expect(.word_quote);
        _ = try expect(.eol);
        c.menu_add_entry(null, c.M_COMMENT);
        _ = c.menu_add_prompt(c.P_COMMENT, text.text, null);
        while (try depends()) {}
    }

    fn endsBlock(name: []const u8, expected: []const u8) bool {
        if (!mem.eql(u8, name, expected)) {
            failure("unexpected '{s}' within {s} block", .{ name, expected });
            return false;
        }
        const block = current_menu.?;
        if (mem.orderZ(u8, @ptrCast(block.filename), @ptrCast(cur_filename)) != .eq) {
            failure("'{s}' in different file than '{s}'", .{ name, expected });
            reportAt(block.filename, block.lineno, "location of the '{s}'", .{expected});
            return false;
        }
        return true;
    }

    fn depends() Error!bool {
        if (!accept(.depends)) return false;
        _ = try expect(.on);
        const dependency = try expression();
        const condition = try ifExpression();
        _ = try expect(.eol);
        c.menu_add_dep(dependency, condition);
        return true;
    }

    fn help() Error!bool {
        if (!accept(.help)) return false;
        _ = try expect(.eol);
        Lexer.mode = .help;
        const text = (try expect(.help_text)).text;
        const entry = current_entry.?;
        const name: []const u8 = if (entry.sym.*.name) |n| mem.span(n) else "<choice>";
        if (entry.help != null) {
            c.free(entry.help);
            failure("'{s}' defined with more than one help text", .{name});
        }
        if (mem.trimStart(u8, mem.span(text), &std.ascii.whitespace).len == 0)
            failure("'{s}' defined with blank help text", .{name});
        entry.help = text;
        return true;
    }

    fn ifExpression() Error!?*c.struct_expr {
        return if (accept(.@"if")) try expression() else null;
    }

    /// || binds less than &&, and both group from the left.
    fn expression() Error!?*c.struct_expr {
        var left = try conjunction();
        while (accept(.@"||")) left = c.expr_alloc_two(c.E_OR, left, try conjunction());
        return left;
    }

    fn conjunction() Error!?*c.struct_expr {
        var left = try term();
        while (accept(.@"&&")) left = c.expr_alloc_two(c.E_AND, left, try term());
        return left;
    }

    fn term() Error!?*c.struct_expr {
        if (accept(.@"!")) return c.expr_alloc_one(c.E_NOT, try term());
        if (accept(.@"(")) {
            const inner = try expression();
            _ = try expect(.@")");
            return inner;
        }
        const left = try symbol();
        const comparison: c.enum_expr_type = switch (peek()) {
            .@"<" => c.E_LTH,
            .@"<=" => c.E_LEQ,
            .@">" => c.E_GTH,
            .@">=" => c.E_GEQ,
            .@"=" => c.E_EQUAL,
            .@"!=" => c.E_UNEQUAL,
            else => return c.expr_alloc_symbol(left),
        };
        _ = take();
        return c.expr_alloc_comp(comparison, left, try symbol());
    }

    /// A symbol where quoted constants are not accepted.
    fn name_() Error!*c.struct_symbol {
        const word = try expect(.word);
        defer free(word.text);
        return c.sym_lookup(word.text, 0);
    }

    fn symbol() Error!*c.struct_symbol {
        if (peek() != .word_quote) return name_();
        const word = take();
        defer free(word.text);
        return c.sym_lookup(word.text, c.SYMBOL_CONST);
    }
};

// ---------------------------------------------------------------------- checks

fn isYes(e: ?*const c.struct_expr) bool {
    const expr = e orelse return true;
    return expr.type == c.E_SYMBOL and expr.left.sym == &c.symbol_yes;
}

/// Transitional symbols can have nothing but a type and help.
fn checkTransitional(menu: *const c.struct_menu) bool {
    const message = "error: transitional symbols can only have help sections";
    if (menu.sym == null or menu.sym.*.flags & c.SYMBOL_TRANS == 0) return true;
    if (!isYes(menu.dep) or !isYes(menu.visibility)) {
        reportAt(menu.filename, menu.lineno, message, .{});
        return false;
    }
    var next: ?*c.struct_property = menu.sym.*.prop;
    while (next) |property| : (next = property.next) if (property.type != c.P_COMMENT) {
        reportAt(property.filename, property.lineno, message, .{});
        return false;
    };
    return true;
}

fn checkChoiceMember(menu: *const c.struct_menu) bool {
    var good = true;
    var next: ?*c.struct_property = menu.sym.*.prop;
    while (next) |property| : (next = property.next) {
        if (property.type == c.P_DEFAULT) {
            reportAt(property.filename, property.lineno, "error: defaults for choice values not supported", .{});
            good = false;
        }
        if (property.menu != menu and property.type == c.P_PROMPT) {
            reportAt(property.filename, property.lineno, "error: choice value must not have a prompt in another entry", .{});
            good = false;
        }
    }
    return good;
}

export fn conf_parse(name: [*:0]const u8) void {
    c.autoconf_cmd = c.str_new();
    c.str_append(&c.autoconf_cmd, "\ndeps_config := \\\n");

    Lexer.file = Lexer.open(name) orelse {
        report("can't find file {s}\n", .{name});
        c.exit(1);
    };
    cur_filename = c.file_lookup(name, null, 0);
    yylineno = 1;
    c._menu_init();
    Parser.file() catch {}; // Counted in error_count

    c.str_append(&c.autoconf_cmd, "\n$(autoconfig): $(deps_config)\n$(deps_config): ;\n");
    c.env_write_dep(&c.autoconf_cmd);
    // Variables are only used while parsing.
    c.variable_all_del();

    if (error_count > 0) c.exit(1);
    if (c.modules_sym == null) c.modules_sym = &c.symbol_no;
    if (!c.menu_has_prompt(&c.rootmenu)) {
        current_entry = &c.rootmenu;
        _ = c.menu_add_prompt(c.P_MENU, "Main menu", null);
    }

    error_count += @intCast(c.menu_finalize());
    var next: ?*c.struct_menu = c.menu_next(&c.rootmenu, &c.rootmenu);
    while (next) |menu| : (next = c.menu_next(menu, &c.rootmenu)) {
        if (menu.sym != null and c.sym_check_deps(menu.sym) != null) error_count += 1;
        if (!checkTransitional(menu)) error_count += 1;
        if (menu.sym == null or menu.sym.*.name != null) continue;
        // A symbol without a name is a choice.
        var member: ?*c.struct_menu = c.menu_next(menu, menu);
        while (member) |m| : (member = c.menu_next(m, menu)) {
            if (m.sym != null and !checkChoiceMember(m)) error_count += 1;
        }
    }
    if (error_count > 0) c.exit(1);
    c.conf_set_changed(true);
}
