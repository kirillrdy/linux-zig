//! Pure-Zig Git remote helper for HTTPS and HTTP (Smart HTTP v2 and v0/v1).
//!
//! Uses Zig's std.http.Client + TLS + /etc/ssl/certs/ca-certificates.crt so
//! upstream git can clone, fetch, pull and push over HTTPS without libcurl or
//! OpenSSL.

const std = @import("std");
const Io = std.Io;
const http = std.http;
const mem = std.mem;
const linux = std.os.linux;

const user_agent = "git/2.98.0";

var io: Io = undefined;
var gpa: mem.Allocator = undefined;
var client: http.Client = undefined;
var base_url: []u8 = "";
var saved_discovery: ?[]u8 = null;

const Options = struct {
    verbosity: i32 = 1,
    progress: bool = false,
    thin: bool = true,
    dry_run: bool = false,
    atomic: bool = false,
    force_if_includes: bool = false,
    cloning: bool = false,
    followtags: bool = false,
    refetch: bool = false,
    deepen_relative: bool = false,
    filter: ?[]u8 = null,
    depth: ?[]u8 = null,
    deepen_since: ?[]u8 = null,
    deepen_not: std.ArrayList([]u8) = .empty,
    push_options: std.ArrayList([]u8) = .empty,

    fn set(self: *Options, key: []const u8, val: []const u8) !bool {
        if (mem.eql(u8, key, "verbosity")) {
            self.verbosity = std.fmt.parseInt(i32, val, 10) catch return false;
            return true;
        }
        if (mem.eql(u8, key, "object-format")) return true;
        inline for (.{
            .{ "progress", "progress" },               .{ "thin", "thin" },
            .{ "dry-run", "dry_run" },                 .{ "atomic", "atomic" },
            .{ "force-if-includes", "force_if_includes" }, .{ "cloning", "cloning" },
            .{ "followtags", "followtags" },           .{ "refetch", "refetch" },
            .{ "deepen-relative", "deepen_relative" },
        }) |pair| {
            if (mem.eql(u8, key, pair[0])) {
                @field(self, pair[1]) = mem.eql(u8, val, "true");
                return true;
            }
        }
        inline for (.{ .{ "depth", "depth" }, .{ "deepen-since", "deepen_since" }, .{ "filter", "filter" } }) |pair| {
            if (mem.eql(u8, key, pair[0])) {
                if (@field(self, pair[1])) |old| gpa.free(old);
                @field(self, pair[1]) = try gpa.dupe(u8, val);
                return true;
            }
        }
        inline for (.{ .{ "deepen-not", "deepen_not" }, .{ "push-option", "push_options" } }) |pair| {
            if (mem.eql(u8, key, pair[0])) {
                try @field(self, pair[1]).append(gpa, try gpa.dupe(u8, val));
                return true;
            }
        }
        return false;
    }
};
var opts: Options = .{};

pub fn main(init: std.process.Init) !void {
    io = init.io;
    gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) fatal("usage: git-remote-https <remote> [<url>]", .{});

    const raw_url = if (args.len >= 3) args[2] else args[1];
    base_url = try gpa.dupe(u8, mem.trimEnd(u8, raw_url, "/"));

    client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(gpa);

    while (try readLineFd(0, &line_buf)) {
        const line = line_buf.items;
        if (line.len == 0) break;

        if (mem.eql(u8, line, "capabilities")) {
            writeAllFd(1, "stateless-connect\nfetch\npush\noption\ncheck-connectivity\nobject-format\n\n");
        } else if (mem.startsWith(u8, line, "option ")) {
            const rest = line["option ".len..];
            const key, const val = mem.cutScalar(u8, rest, ' ') orelse .{ rest, "true" };
            writeAllFd(1, if (try opts.set(key, val)) "ok\n" else "unsupported\n");
        } else if (mem.startsWith(u8, line, "stateless-connect ")) {
            if (try statelessConnect(line["stateless-connect ".len..])) break;
        } else if (mem.eql(u8, line, "list")) {
            try handleList(false);
        } else if (mem.eql(u8, line, "list for-push")) {
            try handleList(true);
        } else if (mem.startsWith(u8, line, "fetch ")) {
            try handleTransfer(false, line, &line_buf);
        } else if (mem.startsWith(u8, line, "push ")) {
            try handleTransfer(true, line, &line_buf);
        } else {
            fatal("unknown command '{s}'", .{line});
        }
    }
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [2048]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "git-remote-https: " ++ fmt ++ "\n", args) catch "git-remote-https: error\n";
    writeAllFd(2, msg);
    std.process.exit(128);
}

// ------------------------------------------------------------ HTTP discovery

const Discovery = struct { payload: []u8, is_v2: bool };

fn discoverRefs(service: []const u8, request_v2: bool) !Discovery {
    const query_svc = if (mem.eql(u8, service, "git-upload-archive")) "git-upload-pack" else service;
    const url_str = try std.fmt.allocPrint(gpa, "{s}/info/refs?service={s}", .{ base_url, query_svc });
    defer gpa.free(url_str);
    const accept_val = try std.fmt.allocPrint(gpa, "application/x-{s}-advertisement", .{query_svc});
    defer gpa.free(accept_val);

    var hdrs = [_]http.Header{
        .{ .name = "Accept", .value = accept_val },
        .{ .name = "User-Agent", .value = user_agent },
        .{ .name = "Git-Protocol", .value = "version=2" },
    };
    const uri = std.Uri.parse(url_str) catch |err| fatal("invalid url '{s}': {t}", .{ url_str, err });
    var req = client.request(.GET, uri, .{
        .extra_headers = hdrs[0..if (request_v2) 3 else 2],
        .redirect_behavior = .init(8),
    }) catch |err| fatal("GET {s}: {t}", .{ url_str, err });
    defer req.deinit();

    req.sendBodiless() catch |err| fatal("send GET {s}: {t}", .{ url_str, err });
    var redirect_buf: [8192]u8 = undefined;
    var resp = req.receiveHead(&redirect_buf) catch |err| fatal("receive {s}: {t}", .{ url_str, err });
    if (resp.head.status != .ok) fatal("HTTP {d} from {s}", .{ @intFromEnum(resp.head.status), url_str });

    // Update base_url if we were redirected (e.g. missing .git or moved repo).
    const final_url = try std.fmt.allocPrint(gpa, "{f}", .{req.uri});
    defer gpa.free(final_url);
    if (mem.indexOf(u8, final_url, "/info/refs")) |idx| {
        const new_base = mem.trimEnd(u8, final_url[0..idx], "/");
        if (!mem.eql(u8, new_base, base_url)) {
            gpa.free(base_url);
            base_url = try gpa.dupe(u8, new_base);
        }
    }

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try readResponse(&resp, &body, null);

    // Strip leading `# service=<svc>\n` pkt-line and its `0000` flush-pkt.
    var pos: usize = 0;
    if (parseHex4(body.items)) |fl| {
        if (fl >= 4 and fl <= body.items.len and mem.startsWith(u8, body.items[4..fl], "# service=")) {
            pos = fl;
            if (pos + 4 <= body.items.len and mem.eql(u8, body.items[pos .. pos + 4], "0000")) pos += 4;
        }
    }

    const payload = try gpa.dupe(u8, body.items[pos..]);
    const is_v2 = if (parseHex4(payload)) |l|
        l >= 4 and l <= payload.len and mem.eql(u8, mem.trimEnd(u8, payload[4..l], "\n"), "version 2")
    else
        false;
    return .{ .payload = payload, .is_v2 = is_v2 };
}

fn readResponse(resp: *http.Client.Response, out_buf: ?*std.ArrayList(u8), out_fd: ?i32) !void {
    var transfer_buf: [32768]u8 = undefined;
    var decompress: http.Decompress = undefined;
    var decompress_buf: [std.compress.flate.max_window_len]u8 = undefined;
    const reader = resp.readerDecompressing(&transfer_buf, &decompress, &decompress_buf);
    var chunk: [32768]u8 = undefined;
    while (true) {
        const n = reader.readSliceShort(&chunk) catch |err| fatal("read HTTP response: {t}", .{err});
        if (n == 0) break;
        if (out_buf) |b| try b.appendSlice(gpa, chunk[0..n]);
        if (out_fd) |fd| writeAllFd(fd, chunk[0..n]);
    }
}

// -------------------------------------------------------- Smart HTTP v2 RPC

fn statelessConnect(service: []const u8) !bool {
    const disc = try discoverRefs(service, true);
    defer gpa.free(disc.payload);

    if (!disc.is_v2) {
        writeAllFd(1, "fallback\n");
        return false;
    }

    writeAllFd(1, "\n");
    if (!mem.eql(u8, service, "git-upload-archive")) writeAllFd(1, disc.payload);

    var req_buf: std.ArrayList(u8) = .empty;
    defer req_buf.deinit(gpa);
    while (true) {
        req_buf.clearRetainingCapacity();
        if (!try readPktRequest(0, &req_buf)) break;
        try postRpc(service, req_buf.items, true, 1);
    }
    return true;
}

fn postRpc(service: []const u8, req_body: []u8, v2: bool, out_fd: i32) !void {
    const url_str = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ base_url, service });
    defer gpa.free(url_str);
    const ct = try std.fmt.allocPrint(gpa, "application/x-{s}-request", .{service});
    defer gpa.free(ct);
    const accept = try std.fmt.allocPrint(gpa, "application/x-{s}-result", .{service});
    defer gpa.free(accept);

    var hdrs = [_]http.Header{
        .{ .name = "Content-Type", .value = ct },
        .{ .name = "Accept", .value = accept },
        .{ .name = "User-Agent", .value = user_agent },
        .{ .name = "Git-Protocol", .value = "version=2" },
    };
    const uri = std.Uri.parse(url_str) catch |err| fatal("invalid url '{s}': {t}", .{ url_str, err });
    var req = client.request(.POST, uri, .{
        .extra_headers = hdrs[0..if (v2) 4 else 3],
        .redirect_behavior = .init(8),
    }) catch |err| fatal("POST {s}: {t}", .{ url_str, err });
    defer req.deinit();

    req.sendBodyComplete(req_body) catch |err| fatal("send POST {s}: {t}", .{ url_str, err });
    var redirect_buf: [8192]u8 = undefined;
    var resp = req.receiveHead(&redirect_buf) catch |err| fatal("receive POST {s}: {t}", .{ url_str, err });
    if (resp.head.status != .ok) fatal("HTTP {d} from POST {s}", .{ @intFromEnum(resp.head.status), url_str });

    try readResponse(&resp, null, out_fd);
    if (v2) writeAllFd(out_fd, "0002");
}

// ------------------------------------------------ Smart HTTP v0/v1 list/fetch/push

fn handleList(for_push: bool) !void {
    const service = if (for_push) "git-receive-pack" else "git-upload-pack";
    const disc = try discoverRefs(service, false);
    if (saved_discovery) |old| gpa.free(old);
    saved_discovery = disc.payload;

    var pos: usize = 0;
    const data = disc.payload;
    var first = true;
    while (pos + 4 <= data.len) {
        const plen = parseHex4(data[pos..]) orelse break;
        if (plen < 4 or pos + plen > data.len) break;
        const pkt = data[pos + 4 .. pos + plen];
        pos += plen;

        const nul = mem.indexOfScalar(u8, pkt, 0);
        const ref_part = mem.trimEnd(u8, if (nul) |i| pkt[0..i] else pkt, "\n");
        const caps = if (nul) |i| mem.trimEnd(u8, pkt[i + 1 ..], "\n") else "";

        if (first and caps.len > 0) {
            var it = mem.tokenizeScalar(u8, caps, ' ');
            while (it.next()) |cap| {
                var out: [512]u8 = undefined;
                if (mem.startsWith(u8, cap, "symref=HEAD:")) {
                    writeAllFd(1, std.fmt.bufPrint(&out, "@{s} HEAD\n", .{cap["symref=HEAD:".len..]}) catch continue);
                } else if (mem.startsWith(u8, cap, "object-format=")) {
                    writeAllFd(1, std.fmt.bufPrint(&out, ":object-format {s}\n", .{cap["object-format=".len..]}) catch continue);
                }
            }
        }
        first = false;

        if (mem.cutScalar(u8, ref_part, ' ')) |pair| {
            if (mem.eql(u8, pair[1], "capabilities^{}")) continue;
            var out: [1024]u8 = undefined;
            writeAllFd(1, std.fmt.bufPrint(&out, "{s} {s}\n", .{ pair[0], pair[1] }) catch continue);
        }
    }
    writeAllFd(1, "\n");
}

fn handleTransfer(is_push: bool, first_line: []const u8, line_buf: *std.ArrayList(u8)) !void {
    const prefix = if (is_push) "push " else "fetch ";
    const service = if (is_push) "git-receive-pack" else "git-upload-pack";

    var preamble: std.ArrayList(u8) = .empty;
    defer preamble.deinit(gpa);
    try appendPktLine(&preamble, first_line[prefix.len..]);
    while (try readLineFd(0, line_buf)) {
        if (line_buf.items.len == 0) break;
        if (!mem.startsWith(u8, line_buf.items, prefix)) fatal("unexpected {s}line", .{prefix});
        try appendPktLine(&preamble, line_buf.items[prefix.len..]);
    }
    try preamble.appendSlice(gpa, "0000");

    const heads = saved_discovery orelse blk: {
        const d = try discoverRefs(service, false);
        saved_discovery = d.payload;
        break :blk d.payload;
    };

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    if (is_push) {
        try argv.appendSlice(gpa, &.{ "git", "send-pack", "--stateless-rpc", "--helper-status" });
        if (opts.thin) try argv.append(gpa, "--thin");
        if (opts.dry_run) try argv.append(gpa, "--dry-run");
        if (opts.atomic) try argv.append(gpa, "--atomic");
        if (opts.force_if_includes) try argv.append(gpa, "--force-if-includes");
        if (opts.verbosity == 0) try argv.append(gpa, "--quiet") else if (opts.verbosity > 1) try argv.append(gpa, "--verbose");
        try argv.append(gpa, if (opts.progress) "--progress" else "--no-progress");
        for (opts.push_options.items) |po| try argv.append(gpa, try std.fmt.allocPrint(gpa, "--push-option={s}", .{po}));
        try argv.appendSlice(gpa, &.{ base_url, "--stdin" });
    } else {
        try argv.appendSlice(gpa, &.{ "git", "fetch-pack", "--stateless-rpc", "--stdin", "--lock-pack", "--check-self-contained-and-connected" });
        if (opts.thin) try argv.append(gpa, "--thin");
        if (opts.cloning) try argv.append(gpa, "--cloning");
        if (opts.followtags) try argv.append(gpa, "--include-tag");
        if (opts.refetch) try argv.append(gpa, "--refetch");
        if (opts.deepen_relative) try argv.append(gpa, "--deepen-relative");
        if (opts.verbosity == 0) try argv.append(gpa, "-q") else if (opts.verbosity > 1) try argv.append(gpa, "-v");
        if (opts.depth) |d| try argv.appendSlice(gpa, &.{ "--depth", d });
        if (opts.deepen_since) |d| try argv.appendSlice(gpa, &.{ "--shallow-since", d });
        for (opts.deepen_not.items) |d| try argv.appendSlice(gpa, &.{ "--shallow-exclude", d });
        if (opts.filter) |f| try argv.append(gpa, try std.fmt.allocPrint(gpa, "--filter={s}", .{f}));
        try argv.append(gpa, base_url);
    }

    try runStatelessSubprocess(argv.items, service, preamble.items, heads);
    writeAllFd(1, "\n");
}

fn runStatelessSubprocess(argv: []const []const u8, service: []const u8, preamble: []const u8, heads: []const u8) !void {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    const child_in = child.stdin.?.handle;
    const child_out = child.stdout.?.handle;

    writeAllFd(child_in, preamble);
    writeAllFd(child_in, heads);

    var req_buf: std.ArrayList(u8) = .empty;
    defer req_buf.deinit(gpa);
    while (true) {
        req_buf.clearRetainingCapacity();
        while (true) {
            var hdr: [4]u8 = undefined;
            if (readExactOrEof(child_out, &hdr) < 4) break;
            const len = parseHex4(&hdr) orelse fatal("invalid rpc pkt header", .{});
            if (len == 0) break;
            if (len < 4) fatal("invalid rpc pkt length {d}", .{len});
            const start = req_buf.items.len;
            try req_buf.resize(gpa, start + len - 4);
            if (readExactOrEof(child_out, req_buf.items[start..]) < len - 4) fatal("truncated rpc pkt payload", .{});
        }
        if (req_buf.items.len == 0) break;
        try postRpc(service, req_buf.items, false, child_in);
    }

    _ = linux.close(child_in);
    child.stdin = null;

    var tmp: [8192]u8 = undefined;
    while (true) {
        const n = readFd(child_out, &tmp);
        if (n == 0) break;
        writeAllFd(1, tmp[0..n]);
    }

    switch (try child.wait(io)) {
        .exited => |code| if (code != 0) std.process.exit(code),
        else => std.process.exit(128),
    }
}

// ------------------------------------------------------------- pkt-line & I/O

fn parseHex4(s: []const u8) ?usize {
    if (s.len < 4) return null;
    return std.fmt.parseInt(usize, s[0..4], 16) catch null;
}

fn appendPktLine(out: *std.ArrayList(u8), line: []const u8) !void {
    var hdr: [4]u8 = undefined;
    _ = std.fmt.bufPrint(&hdr, "{x:0>4}", .{line.len + 5}) catch unreachable;
    try out.appendSlice(gpa, &hdr);
    try out.appendSlice(gpa, line);
    try out.append(gpa, '\n');
}

fn readPktRequest(fd: i32, out: *std.ArrayList(u8)) !bool {
    var any = false;
    while (true) {
        var hdr: [4]u8 = undefined;
        const got = readExactOrEof(fd, &hdr);
        if (got == 0) return any;
        if (got < 4) fatal("truncated pkt-line header", .{});
        any = true;
        try out.appendSlice(gpa, &hdr);
        const len = parseHex4(&hdr) orelse fatal("invalid pkt-line header '{s}'", .{hdr});
        if (len == 0) return true;
        if (len == 1 or len == 2) continue;
        if (len < 4) fatal("invalid pkt-line length {d}", .{len});
        const start = out.items.len;
        try out.resize(gpa, start + len - 4);
        if (readExactOrEof(fd, out.items[start..]) < len - 4) fatal("truncated pkt-line payload", .{});
    }
}

fn readLineFd(fd: i32, out: *std.ArrayList(u8)) !bool {
    out.clearRetainingCapacity();
    var ch: [1]u8 = undefined;
    var any = false;
    while (true) {
        if (readFd(fd, &ch) == 0) return any;
        any = true;
        if (ch[0] == '\n') return true;
        if (ch[0] != '\r') try out.append(gpa, ch[0]);
    }
}

fn readExactOrEof(fd: i32, buf: []u8) usize {
    var got: usize = 0;
    while (got < buf.len) {
        const n = readFd(fd, buf[got..]);
        if (n == 0) break;
        got += n;
    }
    return got;
}

fn readFd(fd: i32, buf: []u8) usize {
    while (true) {
        const rc = linux.read(fd, buf.ptr, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            else => return 0,
        }
    }
}

fn writeAllFd(fd: i32, data: []const u8) void {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.write(fd, data.ptr + off, data.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return;
                off += rc;
            },
            .INTR => continue,
            else => return,
        }
    }
}
