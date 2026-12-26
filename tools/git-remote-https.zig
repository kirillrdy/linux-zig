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

var io: Io = undefined;
var gpa: mem.Allocator = undefined;
var client: http.Client = undefined;
var base_url: []u8 = "";
var saved_discovery: ?[]u8 = null;

var opt_verbosity: i32 = 1;
var opt_progress: bool = false;
var opt_thin: bool = true;
var opt_dry_run: bool = false;
var opt_atomic: bool = false;
var opt_force_if_includes: bool = false;
var opt_cloning: bool = false;
var opt_followtags: bool = false;
var opt_refetch: bool = false;
var opt_filter: ?[]u8 = null;
var opt_depth: ?[]u8 = null;
var opt_deepen_since: ?[]u8 = null;
var opt_deepen_relative: bool = false;
var opt_deepen_not: std.ArrayList([]u8) = .empty;
var opt_push_options: std.ArrayList([]u8) = .empty;

pub fn main(init: std.process.Init) !void {
    io = init.io;
    gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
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
            writeAllFd(1,
                \\stateless-connect
                \\fetch
                \\push
                \\option
                \\check-connectivity
                \\object-format
                \\
                \\
            );
        } else if (mem.startsWith(u8, line, "option ")) {
            const rest = line["option ".len..];
            const sp = mem.indexOfScalar(u8, rest, ' ');
            const key = if (sp) |i| rest[0..i] else rest;
            const val = if (sp) |i| rest[i + 1 ..] else "true";
            if (try handleOption(key, val)) {
                writeAllFd(1, "ok\n");
            } else {
                writeAllFd(1, "unsupported\n");
            }
        } else if (mem.startsWith(u8, line, "stateless-connect ")) {
            const service = line["stateless-connect ".len..];
            if (try statelessConnect(service)) break;
        } else if (mem.eql(u8, line, "list")) {
            try handleList(false);
        } else if (mem.eql(u8, line, "list for-push")) {
            try handleList(true);
        } else if (mem.startsWith(u8, line, "fetch ")) {
            try handleFetch(line, &line_buf);
        } else if (mem.startsWith(u8, line, "push ")) {
            try handlePush(line, &line_buf);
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

fn handleOption(key: []const u8, val: []const u8) !bool {
    if (mem.eql(u8, key, "verbosity")) {
        opt_verbosity = std.fmt.parseInt(i32, val, 10) catch return false;
        return true;
    }
    if (mem.eql(u8, key, "progress")) {
        opt_progress = mem.eql(u8, val, "true");
        return true;
    }
    if (mem.eql(u8, key, "thin")) {
        opt_thin = mem.eql(u8, val, "true");
        return true;
    }
    if (mem.eql(u8, key, "dry-run")) {
        opt_dry_run = mem.eql(u8, val, "true");
        return true;
    }
    if (mem.eql(u8, key, "atomic")) {
        opt_atomic = mem.eql(u8, val, "true");
        return true;
    }
    if (mem.eql(u8, key, "force-if-includes")) {
        opt_force_if_includes = mem.eql(u8, val, "true");
        return true;
    }
    if (mem.eql(u8, key, "cloning")) {
        opt_cloning = mem.eql(u8, val, "true");
        return true;
    }
    if (mem.eql(u8, key, "followtags")) {
        opt_followtags = mem.eql(u8, val, "true");
        return true;
    }
    if (mem.eql(u8, key, "refetch")) {
        opt_refetch = mem.eql(u8, val, "true");
        return true;
    }
    if (mem.eql(u8, key, "deepen-relative")) {
        opt_deepen_relative = mem.eql(u8, val, "true");
        return true;
    }
    if (mem.eql(u8, key, "depth")) {
        if (opt_depth) |old| gpa.free(old);
        opt_depth = try gpa.dupe(u8, val);
        return true;
    }
    if (mem.eql(u8, key, "deepen-since")) {
        if (opt_deepen_since) |old| gpa.free(old);
        opt_deepen_since = try gpa.dupe(u8, val);
        return true;
    }
    if (mem.eql(u8, key, "deepen-not")) {
        try opt_deepen_not.append(gpa, try gpa.dupe(u8, val));
        return true;
    }
    if (mem.eql(u8, key, "filter")) {
        if (opt_filter) |old| gpa.free(old);
        opt_filter = try gpa.dupe(u8, val);
        return true;
    }
    if (mem.eql(u8, key, "push-option")) {
        try opt_push_options.append(gpa, try gpa.dupe(u8, val));
        return true;
    }
    if (mem.eql(u8, key, "object-format")) return true;
    return false;
}

// ------------------------------------------------------------ HTTP discovery

const Discovery = struct {
    payload: []u8,
    is_v2: bool,
};

fn discoverRefs(service: []const u8, request_v2: bool) !Discovery {
    const query_svc = if (mem.eql(u8, service, "git-upload-archive")) "git-upload-pack" else service;
    const url_str = try std.fmt.allocPrint(gpa, "{s}/info/refs?service={s}", .{ base_url, query_svc });
    defer gpa.free(url_str);

    const uri = std.Uri.parse(url_str) catch |err| fatal("invalid url '{s}': {t}", .{ url_str, err });
    const accept_val = try std.fmt.allocPrint(gpa, "application/x-{s}-advertisement", .{query_svc});
    defer gpa.free(accept_val);

    var extra_headers: [3]http.Header = undefined;
    var n_hdr: usize = 0;
    extra_headers[n_hdr] = .{ .name = "Accept", .value = accept_val };
    n_hdr += 1;
    extra_headers[n_hdr] = .{ .name = "User-Agent", .value = "git/2.98.0" };
    n_hdr += 1;
    if (request_v2) {
        extra_headers[n_hdr] = .{ .name = "Git-Protocol", .value = "version=2" };
        n_hdr += 1;
    }

    var req = client.request(.GET, uri, .{
        .extra_headers = extra_headers[0..n_hdr],
        .redirect_behavior = .init(8),
    }) catch |err| fatal("GET {s}: {t}", .{ url_str, err });
    defer req.deinit();

    req.sendBodiless() catch |err| fatal("send GET {s}: {t}", .{ url_str, err });
    var redirect_buf: [8192]u8 = undefined;
    var resp = req.receiveHead(&redirect_buf) catch |err| fatal("receive {s}: {t}", .{ url_str, err });
    if (resp.head.status != .ok) {
        fatal("HTTP {d} from {s}", .{ @intFromEnum(resp.head.status), url_str });
    }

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
    var transfer_buf: [16384]u8 = undefined;
    var decompress: http.Decompress = undefined;
    var decompress_buf: [std.compress.flate.max_window_len]u8 = undefined;
    const reader = resp.readerDecompressing(&transfer_buf, &decompress, &decompress_buf);
    while (true) {
        var chunk: [16384]u8 = undefined;
        const n = reader.readSliceShort(&chunk) catch |err| fatal("read body: {t}", .{err});
        if (n == 0) break;
        try body.appendSlice(gpa, chunk[0..n]);
    }

    // Strip leading `# service=<svc>\n` pkt-line and its `0000` flush-pkt.
    var pos: usize = 0;
    if (body.items.len >= 4) {
        const first_len = parseHex4(body.items[0..4]);
        if (first_len) |fl| {
            if (fl >= 4 and fl <= body.items.len and mem.startsWith(u8, body.items[4..fl], "# service=")) {
                pos = fl;
                if (pos + 4 <= body.items.len and mem.eql(u8, body.items[pos .. pos + 4], "0000")) {
                    pos += 4;
                }
            }
        }
    }

    const payload = try gpa.dupe(u8, body.items[pos..]);
    var is_v2 = false;
    if (payload.len >= 4) {
        if (parseHex4(payload[0..4])) |l| {
            if (l >= 4 and l <= payload.len) {
                const line = mem.trimEnd(u8, payload[4..l], "\n");
                if (mem.eql(u8, line, "version 2")) is_v2 = true;
            }
        }
    }
    return .{ .payload = payload, .is_v2 = is_v2 };
}

// -------------------------------------------------------- Smart HTTP v2 RPC

fn statelessConnect(service: []const u8) !bool {
    const disc = try discoverRefs(service, true);
    defer gpa.free(disc.payload);

    if (!disc.is_v2) {
        writeAllFd(1, "fallback\n");
        return false;
    }

    // Signal established stateless connection, then forward server capabilities.
    writeAllFd(1, "\n");
    if (!mem.eql(u8, service, "git-upload-archive")) {
        writeAllFd(1, disc.payload);
    }

    var req_buf: std.ArrayList(u8) = .empty;
    defer req_buf.deinit(gpa);

    while (true) {
        req_buf.clearRetainingCapacity();
        const got = try readPktRequest(0, &req_buf);
        if (!got) break;
        try postRpc(service, req_buf.items, true, 1);
    }
    return true;
}

fn postRpc(service: []const u8, req_body: []u8, v2: bool, out_fd: i32) !void {
    const url_str = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ base_url, service });
    defer gpa.free(url_str);
    const uri = std.Uri.parse(url_str) catch |err| fatal("invalid url '{s}': {t}", .{ url_str, err });

    const ct = try std.fmt.allocPrint(gpa, "application/x-{s}-request", .{service});
    defer gpa.free(ct);
    const accept = try std.fmt.allocPrint(gpa, "application/x-{s}-result", .{service});
    defer gpa.free(accept);

    var extra_headers: [4]http.Header = undefined;
    var n_hdr: usize = 0;
    extra_headers[n_hdr] = .{ .name = "Content-Type", .value = ct };
    n_hdr += 1;
    extra_headers[n_hdr] = .{ .name = "Accept", .value = accept };
    n_hdr += 1;
    extra_headers[n_hdr] = .{ .name = "User-Agent", .value = "git/2.98.0" };
    n_hdr += 1;
    if (v2) {
        extra_headers[n_hdr] = .{ .name = "Git-Protocol", .value = "version=2" };
        n_hdr += 1;
    }

    var req = client.request(.POST, uri, .{
        .extra_headers = extra_headers[0..n_hdr],
        .redirect_behavior = .init(8),
    }) catch |err| fatal("POST {s}: {t}", .{ url_str, err });
    defer req.deinit();

    req.sendBodyComplete(req_body) catch |err| fatal("send POST {s}: {t}", .{ url_str, err });
    var redirect_buf: [8192]u8 = undefined;
    var resp = req.receiveHead(&redirect_buf) catch |err| fatal("receive POST {s}: {t}", .{ url_str, err });
    if (resp.head.status != .ok) {
        fatal("HTTP {d} from POST {s}", .{ @intFromEnum(resp.head.status), url_str });
    }

    var transfer_buf: [32768]u8 = undefined;
    var decompress: http.Decompress = undefined;
    var decompress_buf: [std.compress.flate.max_window_len]u8 = undefined;
    const reader = resp.readerDecompressing(&transfer_buf, &decompress, &decompress_buf);
    var chunk: [32768]u8 = undefined;
    while (true) {
        const n = reader.readSliceShort(&chunk) catch |err| fatal("read POST response: {t}", .{err});
        if (n == 0) break;
        writeAllFd(out_fd, chunk[0..n]);
    }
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
        const plen = parseHex4(data[pos .. pos + 4]) orelse break;
        if (plen == 0) break;
        if (plen < 4 or pos + plen > data.len) break;
        const pkt = data[pos + 4 .. pos + plen];
        pos += plen;

        const nul = mem.indexOfScalar(u8, pkt, 0);
        const ref_part = mem.trimEnd(u8, if (nul) |i| pkt[0..i] else pkt, "\n");
        const caps = if (nul) |i| mem.trimEnd(u8, pkt[i + 1 ..], "\n") else "";

        if (first and caps.len > 0) {
            first = false;
            var it = mem.tokenizeScalar(u8, caps, ' ');
            while (it.next()) |cap| {
                if (mem.startsWith(u8, cap, "symref=HEAD:")) {
                    const target = cap["symref=HEAD:".len..];
                    var out: [512]u8 = undefined;
                    const s = std.fmt.bufPrint(&out, "@{s} HEAD\n", .{target}) catch continue;
                    writeAllFd(1, s);
                } else if (mem.startsWith(u8, cap, "object-format=")) {
                    const fmt_name = cap["object-format=".len..];
                    var out: [128]u8 = undefined;
                    const s = std.fmt.bufPrint(&out, ":object-format {s}\n", .{fmt_name}) catch continue;
                    writeAllFd(1, s);
                }
            }
        }
        first = false;

        if (mem.indexOfScalar(u8, ref_part, ' ')) |sp| {
            const oid = ref_part[0..sp];
            const name = ref_part[sp + 1 ..];
            if (mem.eql(u8, name, "capabilities^{}")) continue;
            var out: [1024]u8 = undefined;
            const s = std.fmt.bufPrint(&out, "{s} {s}\n", .{ oid, name }) catch continue;
            writeAllFd(1, s);
        }
    }
    writeAllFd(1, "\n");
}

fn handleFetch(first_line: []const u8, line_buf: *std.ArrayList(u8)) !void {
    var wants: std.ArrayList([]u8) = .empty;
    defer {
        for (wants.items) |w| gpa.free(w);
        wants.deinit(gpa);
    }
    try wants.append(gpa, try gpa.dupe(u8, first_line["fetch ".len..]));
    while (try readLineFd(0, line_buf)) {
        if (line_buf.items.len == 0) break;
        if (!mem.startsWith(u8, line_buf.items, "fetch ")) fatal("unexpected fetch line", .{});
        try wants.append(gpa, try gpa.dupe(u8, line_buf.items["fetch ".len..]));
    }

    const heads = saved_discovery orelse blk: {
        const d = try discoverRefs("git-upload-pack", false);
        saved_discovery = d.payload;
        break :blk d.payload;
    };

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "git", "fetch-pack", "--stateless-rpc", "--stdin", "--lock-pack" });
    if (opt_thin) try argv.append(gpa, "--thin");
    if (opt_cloning) try argv.append(gpa, "--cloning");
    if (opt_followtags) try argv.append(gpa, "--include-tag");
    if (opt_refetch) try argv.append(gpa, "--refetch");
    if (opt_deepen_relative) try argv.append(gpa, "--deepen-relative");
    if (opt_verbosity == 0) try argv.append(gpa, "-q") else if (opt_verbosity > 1) try argv.append(gpa, "-v");
    try argv.append(gpa, "--check-self-contained-and-connected");
    if (opt_depth) |d| {
        try argv.append(gpa, "--depth");
        try argv.append(gpa, d);
    }
    if (opt_deepen_since) |d| {
        try argv.append(gpa, "--shallow-since");
        try argv.append(gpa, d);
    }
    for (opt_deepen_not.items) |d| {
        try argv.append(gpa, "--shallow-exclude");
        try argv.append(gpa, d);
    }
    if (opt_filter) |f| try argv.append(gpa, try std.fmt.allocPrint(gpa, "--filter={s}", .{f}));
    try argv.append(gpa, base_url);

    var preamble: std.ArrayList(u8) = .empty;
    defer preamble.deinit(gpa);
    for (wants.items) |w| {
        try appendPktLine(&preamble, w);
    }
    try preamble.appendSlice(gpa, "0000");

    try runStatelessSubprocess(argv.items, "git-upload-pack", preamble.items, heads);
    writeAllFd(1, "\n");
}

fn handlePush(first_line: []const u8, line_buf: *std.ArrayList(u8)) !void {
    var specs: std.ArrayList([]u8) = .empty;
    defer {
        for (specs.items) |s| gpa.free(s);
        specs.deinit(gpa);
    }
    try specs.append(gpa, try gpa.dupe(u8, first_line["push ".len..]));
    while (try readLineFd(0, line_buf)) {
        if (line_buf.items.len == 0) break;
        if (!mem.startsWith(u8, line_buf.items, "push ")) fatal("unexpected push line", .{});
        try specs.append(gpa, try gpa.dupe(u8, line_buf.items["push ".len..]));
    }

    const heads = saved_discovery orelse blk: {
        const d = try discoverRefs("git-receive-pack", false);
        saved_discovery = d.payload;
        break :blk d.payload;
    };

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "git", "send-pack", "--stateless-rpc", "--helper-status" });
    if (opt_thin) try argv.append(gpa, "--thin");
    if (opt_dry_run) try argv.append(gpa, "--dry-run");
    if (opt_atomic) try argv.append(gpa, "--atomic");
    if (opt_force_if_includes) try argv.append(gpa, "--force-if-includes");
    if (opt_verbosity == 0) try argv.append(gpa, "--quiet") else if (opt_verbosity > 1) try argv.append(gpa, "--verbose");
    try argv.append(gpa, if (opt_progress) "--progress" else "--no-progress");
    for (opt_push_options.items) |po| try argv.append(gpa, try std.fmt.allocPrint(gpa, "--push-option={s}", .{po}));
    try argv.append(gpa, base_url);
    try argv.append(gpa, "--stdin");

    var preamble: std.ArrayList(u8) = .empty;
    defer preamble.deinit(gpa);
    for (specs.items) |s| try appendPktLine(&preamble, s);
    try preamble.appendSlice(gpa, "0000");

    try runStatelessSubprocess(argv.items, "git-receive-pack", preamble.items, heads);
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

    // Both fetch-pack and send-pack with --stateless-rpc wrap each RPC request
    // body in outer pkt-lines (stripped here) terminated by an outer 0000, and
    // terminate the RPC loop with an empty 0000 before printing helper status.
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
            const payload_len = len - 4;
            const start = req_buf.items.len;
            try req_buf.resize(gpa, start + payload_len);
            if (readExactOrEof(child_out, req_buf.items[start..]) < payload_len) fatal("truncated rpc pkt payload", .{});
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

/// Reads one pkt-line-framed stateless RPC request (ending at flush-pkt `0000`).
/// Returns false on clean EOF before any bytes.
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
        if (len == 0) return true; // flush-pkt terminates this RPC request
        if (len == 1 or len == 2) continue; // delim-pkt or response-end-pkt
        if (len < 4) fatal("invalid pkt-line length {d}", .{len});
        const payload_len = len - 4;
        const start = out.items.len;
        try out.resize(gpa, start + payload_len);
        if (readExactOrEof(fd, out.items[start..]) < payload_len) fatal("truncated pkt-line payload", .{});
    }
}

fn readLineFd(fd: i32, out: *std.ArrayList(u8)) !bool {
    out.clearRetainingCapacity();
    var ch: [1]u8 = undefined;
    var any = false;
    while (true) {
        const n = readFd(fd, &ch);
        if (n == 0) return any;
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
