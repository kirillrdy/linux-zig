//! Minimal D-Bus broker and built-in org.freedesktop.login1 responder for
//! running desktop-zig in the minimal initrd without systemd or dbus-daemon.
//!
//! Listens on both /run/dbus/system_bus_socket (with built-in login1) and
//! /tmp/desktop-session.sock, handles SASL EXTERNAL + UNIX FD negotiation,
//! routes calls/replies/signals between clients, and opens DRM/evdev device
//! nodes for login1.Session.TakeDevice.

const std = @import("std");
const linux = std.os.linux;
const mem = std.mem;

const system_socket_path: [:0]const u8 = "/run/dbus/system_bus_socket";
const session_socket_path: [:0]const u8 = "/tmp/desktop-session.sock";

const bus_name = "org.freedesktop.DBus";
const login_name = "org.freedesktop.login1";

const BusKind = enum { system, session };

const MsgType = struct {
    const method_call: u8 = 1;
    const method_return: u8 = 2;
    const @"error": u8 = 3;
    const signal: u8 = 4;
};

const Field = struct {
    const path: u8 = 1;
    const interface: u8 = 2;
    const member: u8 = 3;
    const error_name: u8 = 4;
    const reply_serial: u8 = 5;
    const destination: u8 = 6;
    const sender: u8 = 7;
    const signature: u8 = 8;
    const unix_fds: u8 = 9;
};

const NameOwner = struct {
    name: []u8,
    client_id: u32,
};

const Client = struct {
    fd: i32,
    bus: BusKind,
    id: u32,
    unique_name_buf: [24]u8 = undefined,
    unique_name_len: usize = 0,
    authed: bool = false,
    saw_nul: bool = false,
    in_buf: std.ArrayList(u8) = .empty,
    in_fds: std.ArrayList(i32) = .empty,

    fn uniqueName(self: *const Client) []const u8 {
        return self.unique_name_buf[0..self.unique_name_len];
    }

    fn deinit(self: *Client, gpa: mem.Allocator) void {
        _ = linux.close(self.fd);
        for (self.in_fds.items) |fd| _ = linux.close(fd);
        self.in_fds.deinit(gpa);
        self.in_buf.deinit(gpa);
    }
};

const Broker = struct {
    gpa: mem.Allocator,
    sys_listen: i32,
    ses_listen: i32,
    clients: std.ArrayList(*Client) = .empty,
    sys_names: std.ArrayList(NameOwner) = .empty,
    ses_names: std.ArrayList(NameOwner) = .empty,
    next_id: u32 = 1,
    next_serial: u32 = 1,

    fn namesFor(self: *Broker, bus: BusKind) *std.ArrayList(NameOwner) {
        return if (bus == .system) &self.sys_names else &self.ses_names;
    }

    fn nextSerial(self: *Broker) u32 {
        const s = self.next_serial;
        self.next_serial +%= 1;
        if (self.next_serial == 0) self.next_serial = 1;
        return s;
    }

    fn acceptClient(self: *Broker, listen_fd: i32, bus: BusKind) void {
        const rc = linux.accept4(listen_fd, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK);
        if (linux.errno(rc) != .SUCCESS) return;
        const fd: i32 = @intCast(rc);
        const client = self.gpa.create(Client) catch {
            _ = linux.close(fd);
            return;
        };
        const id = self.next_id;
        self.next_id += 1;
        client.* = .{ .fd = fd, .bus = bus, .id = id };
        const uname = std.fmt.bufPrint(&client.unique_name_buf, ":1.{d}", .{id}) catch unreachable;
        client.unique_name_len = uname.len;
        self.clients.append(self.gpa, client) catch {
            client.deinit(self.gpa);
            self.gpa.destroy(client);
            return;
        };
    }

    fn removeClient(self: *Broker, idx: usize) void {
        const client = self.clients.orderedRemove(idx);
        const names = self.namesFor(client.bus);
        var i: usize = 0;
        while (i < names.items.len) {
            if (names.items[i].client_id == client.id) {
                self.gpa.free(names.items[i].name);
                _ = names.orderedRemove(i);
            } else i += 1;
        }
        client.deinit(self.gpa);
        self.gpa.destroy(client);
    }

    fn findClientById(self: *Broker, bus: BusKind, id: u32) ?*Client {
        for (self.clients.items) |c| {
            if (c.bus == bus and c.id == id) return c;
        }
        return null;
    }

    fn findOwner(self: *Broker, bus: BusKind, name: []const u8) ?*Client {
        if (name.len > 0 and name[0] == ':') {
            for (self.clients.items) |c| {
                if (c.bus == bus and mem.eql(u8, c.uniqueName(), name)) return c;
            }
            return null;
        }
        const names = self.namesFor(bus);
        for (names.items) |entry| {
            if (mem.eql(u8, entry.name, name)) return self.findClientById(bus, entry.client_id);
        }
        return null;
    }

    fn handleReadable(self: *Broker, idx: usize) bool {
        const client = self.clients.items[idx];
        var buf: [16384]u8 = undefined;
        var cmsg_buf: [256]u8 align(8) = undefined;
        var iov = [_]std.posix.iovec{.{ .base = &buf, .len = buf.len }};
        var msg = linux.msghdr{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &cmsg_buf,
            .controllen = cmsg_buf.len,
            .flags = 0,
        };
        const rc = linux.recvmsg(client.fd, &msg, linux.MSG.CMSG_CLOEXEC);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .AGAIN, .INTR => return true,
            else => {
                self.removeClient(idx);
                return false;
            },
        }
        if (rc == 0) {
            self.removeClient(idx);
            return false;
        }
        client.in_buf.appendSlice(self.gpa, buf[0..rc]) catch {
            self.removeClient(idx);
            return false;
        };
        extractCmsgFds(self.gpa, &cmsg_buf, msg.controllen, &client.in_fds);

        if (!client.authed) {
            if (!processAuth(client)) {
                self.removeClient(idx);
                return false;
            }
        }
        if (client.authed) {
            self.processMessages(client);
        }
        return true;
    }

    fn processAuth(client: *Client) bool {
        while (!client.authed) {
            if (!client.saw_nul) {
                if (client.in_buf.items.len == 0) return true;
                if (client.in_buf.items[0] == 0) {
                    consume(&client.in_buf, 1);
                }
                client.saw_nul = true;
            }
            const nl = mem.indexOf(u8, client.in_buf.items, "\r\n") orelse return true;
            const line = client.in_buf.items[0..nl];
            var reply: ?[]const u8 = null;
            if (mem.startsWith(u8, line, "AUTH")) {
                reply = "OK 0123456789abcdef0123456789abcdef\r\n";
            } else if (mem.eql(u8, line, "NEGOTIATE_UNIX_FD")) {
                reply = "AGREE_UNIX_FD\r\n";
            } else if (mem.eql(u8, line, "BEGIN")) {
                client.authed = true;
            } else {
                reply = "ERROR\r\n";
            }
            consume(&client.in_buf, nl + 2);
            if (reply) |r| {
                if (!sendAll(client.fd, r, &.{})) return false;
            }
        }
        return true;
    }

    fn processMessages(self: *Broker, client: *Client) void {
        while (client.in_buf.items.len >= 16) {
            const data = client.in_buf.items;
            const body_len = mem.readInt(u32, data[4..8], .little);
            const fields_len = mem.readInt(u32, data[12..16], .little);
            const header_len = align8(16 + @as(usize, fields_len));
            const total_len = header_len + @as(usize, body_len);
            if (data.len < total_len) return;

            const raw = self.gpa.dupe(u8, data[0..total_len]) catch return;
            defer self.gpa.free(raw);
            consume(&client.in_buf, total_len);

            const parsed = parseMessage(raw, header_len) orelse continue;
            var msg_fds: [32]i32 = undefined;
            const n_fds: usize = @min(parsed.unix_fds, @min(client.in_fds.items.len, msg_fds.len));
            for (0..n_fds) |i| msg_fds[i] = client.in_fds.items[i];
            if (n_fds > 0) {
                const remain = client.in_fds.items.len - n_fds;
                if (remain > 0) mem.copyForwards(i32, client.in_fds.items[0..remain], client.in_fds.items[n_fds..]);
                client.in_fds.items.len = remain;
            }
            defer {
                for (msg_fds[0..n_fds]) |fd| _ = linux.close(fd);
            }

            self.dispatch(client, parsed, raw[header_len..total_len], msg_fds[0..n_fds]);
        }
    }

    fn dispatch(self: *Broker, client: *Client, msg: ParsedMsg, body: []const u8, fds: []const i32) void {
        if (msg.msg_type == MsgType.method_call) {
            const dest = msg.destination orelse "";
            if (mem.eql(u8, dest, bus_name)) {
                self.handleBusCall(client, msg, body);
                return;
            }
            if (client.bus == .system and mem.eql(u8, dest, login_name)) {
                self.handleLoginCall(client, msg, body);
                return;
            }
            if (self.findOwner(client.bus, dest)) |target| {
                self.forward(target, client.uniqueName(), msg, body, fds);
            } else if ((msg.flags & 1) == 0) {
                self.sendError(client, msg.serial, "org.freedesktop.DBus.Error.ServiceUnknown", "Service not available");
            }
            return;
        }
        if (msg.msg_type == MsgType.method_return or msg.msg_type == MsgType.@"error") {
            const dest = msg.destination orelse return;
            if (self.findOwner(client.bus, dest)) |target| {
                self.forward(target, client.uniqueName(), msg, body, fds);
            }
            return;
        }
        if (msg.msg_type == MsgType.signal) {
            if (msg.destination) |dest| {
                if (self.findOwner(client.bus, dest)) |target| {
                    self.forward(target, client.uniqueName(), msg, body, fds);
                }
            } else {
                for (self.clients.items) |other| {
                    if (other.bus == client.bus and other.authed and other != client) {
                        self.forward(other, client.uniqueName(), msg, body, fds);
                    }
                }
            }
        }
    }

    fn handleBusCall(self: *Broker, client: *Client, msg: ParsedMsg, body: []const u8) void {
        const member = msg.member orelse return;
        var out: Encoder = .{ .gpa = self.gpa };
        defer out.deinit();

        if (mem.eql(u8, member, "Hello")) {
            out.writeString(client.uniqueName());
            self.sendReply(client, msg.serial, "s", out.buf.items, &.{});
            return;
        }
        if (mem.eql(u8, member, "RequestName")) {
            var dec: Decoder = .{ .data = body };
            const name = dec.readString() orelse return self.sendError(client, msg.serial, "org.freedesktop.DBus.Error.InvalidArgs", "bad args");
            const names = self.namesFor(client.bus);
            var code: u32 = 1; // DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER
            for (names.items) |entry| {
                if (mem.eql(u8, entry.name, name)) {
                    code = if (entry.client_id == client.id) 4 else 3;
                    break;
                }
            } else {
                const owned = self.gpa.dupe(u8, name) catch return;
                names.append(self.gpa, .{ .name = owned, .client_id = client.id }) catch {
                    self.gpa.free(owned);
                    return;
                };
            }
            out.writeU32(code);
            self.sendReply(client, msg.serial, "u", out.buf.items, &.{});
            return;
        }
        if (mem.eql(u8, member, "ReleaseName")) {
            var dec: Decoder = .{ .data = body };
            const name = dec.readString() orelse return self.sendError(client, msg.serial, "org.freedesktop.DBus.Error.InvalidArgs", "bad args");
            const names = self.namesFor(client.bus);
            var code: u32 = 2; // NON_EXISTENT
            for (names.items, 0..) |entry, i| {
                if (mem.eql(u8, entry.name, name)) {
                    if (entry.client_id == client.id) {
                        self.gpa.free(entry.name);
                        _ = names.orderedRemove(i);
                        code = 1;
                    } else code = 3;
                    break;
                }
            }
            out.writeU32(code);
            self.sendReply(client, msg.serial, "u", out.buf.items, &.{});
            return;
        }
        if (mem.eql(u8, member, "AddMatch") or mem.eql(u8, member, "RemoveMatch")) {
            self.sendReply(client, msg.serial, "", &.{}, &.{});
            return;
        }
        if (mem.eql(u8, member, "NameHasOwner")) {
            var dec: Decoder = .{ .data = body };
            const name = dec.readString() orelse return self.sendError(client, msg.serial, "org.freedesktop.DBus.Error.InvalidArgs", "bad args");
            const owned = (client.bus == .system and mem.eql(u8, name, login_name)) or
                mem.eql(u8, name, bus_name) or
                self.findOwner(client.bus, name) != null;
            out.writeU32(@intFromBool(owned));
            self.sendReply(client, msg.serial, "b", out.buf.items, &.{});
            return;
        }
        if (mem.eql(u8, member, "GetNameOwner")) {
            var dec: Decoder = .{ .data = body };
            const name = dec.readString() orelse return self.sendError(client, msg.serial, "org.freedesktop.DBus.Error.InvalidArgs", "bad args");
            if (mem.eql(u8, name, bus_name)) {
                out.writeString(bus_name);
                return self.sendReply(client, msg.serial, "s", out.buf.items, &.{});
            }
            if (client.bus == .system and mem.eql(u8, name, login_name)) {
                out.writeString(login_name);
                return self.sendReply(client, msg.serial, "s", out.buf.items, &.{});
            }
            if (self.findOwner(client.bus, name)) |owner| {
                out.writeString(owner.uniqueName());
                return self.sendReply(client, msg.serial, "s", out.buf.items, &.{});
            }
            self.sendError(client, msg.serial, "org.freedesktop.DBus.Error.NameHasNoOwner", "Name has no owner");
            return;
        }
        if (mem.eql(u8, member, "ListNames")) {
            out.alignTo(4);
            const len_pos = out.buf.items.len;
            out.writeU32(0);
            const start = out.buf.items.len;
            out.writeString(bus_name);
            if (client.bus == .system) out.writeString(login_name);
            for (self.clients.items) |c| {
                if (c.bus == client.bus and c.authed) out.writeString(c.uniqueName());
            }
            for (self.namesFor(client.bus).items) |entry| out.writeString(entry.name);
            mem.writeInt(u32, out.buf.items[len_pos..][0..4], @intCast(out.buf.items.len - start), .little);
            self.sendReply(client, msg.serial, "as", out.buf.items, &.{});
            return;
        }
        self.sendError(client, msg.serial, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown method");
    }

    fn handleLoginCall(self: *Broker, client: *Client, msg: ParsedMsg, body: []const u8) void {
        const member = msg.member orelse return;
        const iface = msg.interface orelse "";
        var out: Encoder = .{ .gpa = self.gpa };
        defer out.deinit();

        if (mem.eql(u8, iface, "org.freedesktop.DBus.Properties") and mem.eql(u8, member, "Get")) {
            var dec: Decoder = .{ .data = body };
            _ = dec.readString(); // interface
            const prop = dec.readString() orelse return self.sendError(client, msg.serial, "org.freedesktop.DBus.Error.InvalidArgs", "bad args");
            if (mem.eql(u8, prop, "Seat")) {
                out.writeSig("(so)");
                out.alignTo(8);
                out.writeString("seat0");
                out.writeString("/org/freedesktop/login1/seat/seat0");
                return self.sendReplyFrom(client, login_name, msg.serial, "v", out.buf.items, &.{});
            }
            if (mem.eql(u8, prop, "Display")) {
                out.writeSig("(so)");
                out.alignTo(8);
                out.writeString("1");
                out.writeString("/org/freedesktop/login1/session/1");
                return self.sendReplyFrom(client, login_name, msg.serial, "v", out.buf.items, &.{});
            }
            if (mem.eql(u8, prop, "Active")) {
                out.writeSig("b");
                out.writeU32(1);
                return self.sendReplyFrom(client, login_name, msg.serial, "v", out.buf.items, &.{});
            }
            return self.sendError(client, msg.serial, "org.freedesktop.DBus.Error.UnknownProperty", "Unknown property");
        }

        if (mem.eql(u8, member, "GetSession") or mem.eql(u8, member, "GetSessionByPID")) {
            out.writeString("/org/freedesktop/login1/session/1");
            return self.sendReplyFrom(client, login_name, msg.serial, "o", out.buf.items, &.{});
        }
        if (mem.eql(u8, member, "GetUser")) {
            var dec: Decoder = .{ .data = body };
            const uid = dec.readU32() orelse 1000;
            var path_buf: [64]u8 = undefined;
            const user_path = std.fmt.bufPrint(&path_buf, "/org/freedesktop/login1/user/{d}", .{uid}) catch "/org/freedesktop/login1/user/1000";
            out.writeString(user_path);
            return self.sendReplyFrom(client, login_name, msg.serial, "o", out.buf.items, &.{});
        }
        if (mem.eql(u8, member, "TakeControl") or mem.eql(u8, member, "ReleaseControl") or
            mem.eql(u8, member, "ReleaseDevice") or mem.eql(u8, member, "SwitchTo"))
        {
            if ((msg.flags & 1) == 0) self.sendReplyFrom(client, login_name, msg.serial, "", &.{}, &.{});
            return;
        }
        if (mem.eql(u8, member, "TakeDevice")) {
            var dec: Decoder = .{ .data = body };
            const major = dec.readU32() orelse return self.sendError(client, msg.serial, "org.freedesktop.DBus.Error.InvalidArgs", "bad args");
            const minor = dec.readU32() orelse return self.sendError(client, msg.serial, "org.freedesktop.DBus.Error.InvalidArgs", "bad args");
            const dev_fd = openCharDevice(major, minor) orelse {
                return self.sendError(client, msg.serial, "org.freedesktop.DBus.Error.Failed", "Device not found");
            };
            defer _ = linux.close(dev_fd);
            out.writeU32(0); // fd index 0
            out.writeU32(0); // paused = false
            self.sendReplyFrom(client, login_name, msg.serial, "hb", out.buf.items, &.{dev_fd});
            return;
        }
        if (mem.eql(u8, member, "Inhibit")) {
            var fds: [2]i32 = undefined;
            if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) {
                return self.sendError(client, msg.serial, "org.freedesktop.DBus.Error.Failed", "pipe failed");
            }
            _ = linux.close(fds[1]);
            defer _ = linux.close(fds[0]);
            out.writeU32(0);
            self.sendReplyFrom(client, login_name, msg.serial, "h", out.buf.items, &.{fds[0]});
            return;
        }
        if ((msg.flags & 1) == 0) {
            self.sendError(client, msg.serial, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown method");
        }
    }

    fn sendReply(self: *Broker, client: *Client, reply_serial: u32, sig: []const u8, body: []const u8, fds: []const i32) void {
        self.sendReplyFrom(client, bus_name, reply_serial, sig, body, fds);
    }

    fn sendReplyFrom(self: *Broker, client: *Client, sender_name: []const u8, reply_serial: u32, sig: []const u8, body: []const u8, fds: []const i32) void {
        var enc: Encoder = .{ .gpa = self.gpa };
        defer enc.deinit();
        enc.writeHeader(MsgType.method_return, 0, self.nextSerial(), body.len, .{
            .reply_serial = reply_serial,
            .destination = client.uniqueName(),
            .sender = sender_name,
            .signature = if (sig.len > 0) sig else null,
            .unix_fds = @intCast(fds.len),
        });
        enc.buf.appendSlice(self.gpa, body) catch return;
        _ = sendAll(client.fd, enc.buf.items, fds);
    }

    fn sendError(self: *Broker, client: *Client, reply_serial: u32, err_name: []const u8, err_text: []const u8) void {
        var body: Encoder = .{ .gpa = self.gpa };
        defer body.deinit();
        body.writeString(err_text);
        var enc: Encoder = .{ .gpa = self.gpa };
        defer enc.deinit();
        enc.writeHeader(MsgType.@"error", 0, self.nextSerial(), body.buf.items.len, .{
            .error_name = err_name,
            .reply_serial = reply_serial,
            .destination = client.uniqueName(),
            .sender = bus_name,
            .signature = "s",
        });
        enc.buf.appendSlice(self.gpa, body.buf.items) catch return;
        _ = sendAll(client.fd, enc.buf.items, &.{});
    }

    fn forward(self: *Broker, target: *Client, sender_name: []const u8, msg: ParsedMsg, body: []const u8, fds: []const i32) void {
        var enc: Encoder = .{ .gpa = self.gpa };
        defer enc.deinit();
        enc.writeHeader(msg.msg_type, msg.flags, msg.serial, body.len, .{
            .path = msg.path,
            .interface = msg.interface,
            .member = msg.member,
            .error_name = msg.error_name,
            .reply_serial = msg.reply_serial,
            .destination = msg.destination,
            .sender = sender_name,
            .signature = msg.signature,
            .unix_fds = @intCast(fds.len),
        });
        enc.buf.appendSlice(self.gpa, body) catch return;
        _ = sendAll(target.fd, enc.buf.items, fds);
    }
};

// ------------------------------------------------------------------ device open

fn openCharDevice(major: u32, minor: u32) ?i32 {
    for ([_][:0]const u8{ "/dev/dri", "/dev/input", "/dev" }) |dir_path| {
        if (findInDir(dir_path, major, minor)) |fd| return fd;
    }
    return null;
}

fn findInDir(dir_path: [:0]const u8, major: u32, minor: u32) ?i32 {
    const dfd_rc = linux.open(dir_path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(dfd_rc) != .SUCCESS) return null;
    const dfd: i32 = @intCast(dfd_rc);
    defer _ = linux.close(dfd);

    var buf: [4096]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(dfd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const reclen = mem.readInt(u16, buf[off + 16 ..][0..2], .little);
            const name = mem.sliceTo(buf[off + 19 ..], 0);
            off += reclen;
            if (mem.eql(u8, name, ".") or mem.eql(u8, name, "..")) continue;
            var path_buf: [256]u8 = undefined;
            const full = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ dir_path, name }, 0) catch continue;
            var st: linux.Statx = undefined;
            if (linux.errno(linux.statx(linux.AT.FDCWD, full, 0, .{ .TYPE = true }, &st)) != .SUCCESS) continue;
            if ((st.mode & linux.S.IFMT) != linux.S.IFCHR) continue;
            if (st.rdev_major == major and st.rdev_minor == minor) {
                const fd_rc = linux.open(full, .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, 0);
                if (linux.errno(fd_rc) != .SUCCESS) return null;
                const fd: i32 = @intCast(fd_rc);
                if (major == 226) {
                    const drm_set_master = linux.IOCTL.IO('d', 0x1e);
                    _ = linux.ioctl(fd, drm_set_master, 0);
                }
                return fd;
            }
        }
    }
    return null;
}

// ------------------------------------------------------------------ D-Bus wire

const ParsedMsg = struct {
    msg_type: u8,
    flags: u8,
    serial: u32,
    path: ?[]const u8 = null,
    interface: ?[]const u8 = null,
    member: ?[]const u8 = null,
    error_name: ?[]const u8 = null,
    reply_serial: ?u32 = null,
    destination: ?[]const u8 = null,
    sender: ?[]const u8 = null,
    signature: ?[]const u8 = null,
    unix_fds: u32 = 0,
};

fn parseMessage(raw: []const u8, header_len: usize) ?ParsedMsg {
    if (raw.len < 16 or raw[0] != 'l') return null;
    var msg: ParsedMsg = .{
        .msg_type = raw[1],
        .flags = raw[2],
        .serial = mem.readInt(u32, raw[8..12], .little),
    };
    const fields_len = mem.readInt(u32, raw[12..16], .little);
    const end = 16 + @as(usize, fields_len);
    if (end > header_len or end > raw.len) return null;
    var dec: Decoder = .{ .data = raw[0..end], .pos = 16 };
    while (dec.pos < end) {
        dec.alignTo(8);
        if (dec.pos >= end) break;
        const code = dec.readU8() orelse return null;
        const sig = dec.readSig() orelse return null;
        if (mem.eql(u8, sig, "o") or mem.eql(u8, sig, "s")) {
            const val = dec.readString() orelse return null;
            switch (code) {
                Field.path => msg.path = val,
                Field.interface => msg.interface = val,
                Field.member => msg.member = val,
                Field.error_name => msg.error_name = val,
                Field.destination => msg.destination = val,
                Field.sender => msg.sender = val,
                else => {},
            }
        } else if (mem.eql(u8, sig, "g")) {
            const val = dec.readSig() orelse return null;
            if (code == Field.signature) msg.signature = val;
        } else if (mem.eql(u8, sig, "u")) {
            const val = dec.readU32() orelse return null;
            switch (code) {
                Field.reply_serial => msg.reply_serial = val,
                Field.unix_fds => msg.unix_fds = val,
                else => {},
            }
        } else return null;
    }
    return msg;
}

const Decoder = struct {
    data: []const u8,
    pos: usize = 0,

    fn alignTo(self: *Decoder, n: usize) void {
        self.pos = (self.pos + n - 1) & ~(n - 1);
    }

    fn readU8(self: *Decoder) ?u8 {
        if (self.pos >= self.data.len) return null;
        const v = self.data[self.pos];
        self.pos += 1;
        return v;
    }

    fn readU32(self: *Decoder) ?u32 {
        self.alignTo(4);
        if (self.pos + 4 > self.data.len) return null;
        const v = mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    fn readString(self: *Decoder) ?[]const u8 {
        const len = self.readU32() orelse return null;
        if (self.pos + len + 1 > self.data.len) return null;
        const s = self.data[self.pos..][0..len];
        self.pos += len + 1;
        return s;
    }

    fn readSig(self: *Decoder) ?[]const u8 {
        const len = self.readU8() orelse return null;
        if (self.pos + len + 1 > self.data.len) return null;
        const s = self.data[self.pos..][0..len];
        self.pos += len + 1;
        return s;
    }
};

const HeaderFields = struct {
    path: ?[]const u8 = null,
    interface: ?[]const u8 = null,
    member: ?[]const u8 = null,
    error_name: ?[]const u8 = null,
    reply_serial: ?u32 = null,
    destination: ?[]const u8 = null,
    sender: ?[]const u8 = null,
    signature: ?[]const u8 = null,
    unix_fds: u32 = 0,
};

const Encoder = struct {
    gpa: mem.Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn deinit(self: *Encoder) void {
        self.buf.deinit(self.gpa);
    }

    fn alignTo(self: *Encoder, n: usize) void {
        const pad = ((self.buf.items.len + n - 1) & ~(n - 1)) - self.buf.items.len;
        for (0..pad) |_| self.buf.append(self.gpa, 0) catch {};
    }

    fn writeU8(self: *Encoder, v: u8) void {
        self.buf.append(self.gpa, v) catch {};
    }

    fn writeU32(self: *Encoder, v: u32) void {
        self.alignTo(4);
        var b: [4]u8 = undefined;
        mem.writeInt(u32, &b, v, .little);
        self.buf.appendSlice(self.gpa, &b) catch {};
    }

    fn writeString(self: *Encoder, s: []const u8) void {
        self.writeU32(@intCast(s.len));
        self.buf.appendSlice(self.gpa, s) catch {};
        self.writeU8(0);
    }

    fn writeSig(self: *Encoder, s: []const u8) void {
        self.writeU8(@intCast(s.len));
        self.buf.appendSlice(self.gpa, s) catch {};
        self.writeU8(0);
    }

    fn writeFieldStr(self: *Encoder, code: u8, sig: []const u8, val: []const u8) void {
        self.alignTo(8);
        self.writeU8(code);
        self.writeSig(sig);
        self.writeString(val);
    }

    fn writeFieldU32(self: *Encoder, code: u8, val: u32) void {
        self.alignTo(8);
        self.writeU8(code);
        self.writeSig("u");
        self.writeU32(val);
    }

    fn writeFieldSig(self: *Encoder, code: u8, val: []const u8) void {
        self.alignTo(8);
        self.writeU8(code);
        self.writeSig("g");
        self.writeSig(val);
    }

    fn writeHeader(self: *Encoder, msg_type: u8, flags: u8, serial: u32, body_len: usize, f: HeaderFields) void {
        self.writeU8('l');
        self.writeU8(msg_type);
        self.writeU8(flags);
        self.writeU8(1);
        self.writeU32(@intCast(body_len));
        self.writeU32(serial);
        const len_pos = self.buf.items.len;
        self.writeU32(0);
        const start = self.buf.items.len;
        if (f.path) |v| self.writeFieldStr(Field.path, "o", v);
        if (f.interface) |v| self.writeFieldStr(Field.interface, "s", v);
        if (f.member) |v| self.writeFieldStr(Field.member, "s", v);
        if (f.error_name) |v| self.writeFieldStr(Field.error_name, "s", v);
        if (f.reply_serial) |v| self.writeFieldU32(Field.reply_serial, v);
        if (f.destination) |v| self.writeFieldStr(Field.destination, "s", v);
        if (f.sender) |v| self.writeFieldStr(Field.sender, "s", v);
        if (f.signature) |v| self.writeFieldSig(Field.signature, v);
        if (f.unix_fds > 0) self.writeFieldU32(Field.unix_fds, f.unix_fds);
        mem.writeInt(u32, self.buf.items[len_pos..][0..4], @intCast(self.buf.items.len - start), .little);
        self.alignTo(8);
    }
};

// ------------------------------------------------------------------ sockets

fn align8(n: usize) usize {
    return (n + 7) & ~@as(usize, 7);
}

fn cmsgAlign(n: usize) usize {
    return (n + @sizeOf(usize) - 1) & ~@as(usize, @sizeOf(usize) - 1);
}

const CmsgHdr = extern struct {
    len: usize,
    level: i32,
    type: i32,
};

fn extractCmsgFds(gpa: mem.Allocator, buf: []const u8, controllen: usize, out: *std.ArrayList(i32)) void {
    var off: usize = 0;
    while (off + @sizeOf(CmsgHdr) <= controllen) {
        const hdr: *const CmsgHdr = @ptrCast(@alignCast(buf.ptr + off));
        if (hdr.len < @sizeOf(CmsgHdr) or off + hdr.len > controllen) break;
        if (hdr.level == linux.SOL.SOCKET and hdr.type == 1) { // SCM_RIGHTS
            const data_start = off + cmsgAlign(@sizeOf(CmsgHdr));
            const data_end = off + hdr.len;
            var p = data_start;
            while (p + @sizeOf(i32) <= data_end) : (p += @sizeOf(i32)) {
                const fd = mem.readInt(i32, buf[p..][0..4], .little);
                out.append(gpa, fd) catch {
                    _ = linux.close(fd);
                };
            }
        }
        off += cmsgAlign(hdr.len);
    }
}

fn sendAll(fd: i32, data: []const u8, fds: []const i32) bool {
    var sent: usize = 0;
    var fds_sent = false;
    while (sent < data.len) {
        var iov = [_]std.posix.iovec_const{.{ .base = data.ptr + sent, .len = data.len - sent }};
        var cmsg_buf: [256]u8 align(8) = @splat(0);
        var msg = linux.msghdr_const{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = null,
            .controllen = 0,
            .flags = 0,
        };
        if (!fds_sent and fds.len > 0) {
            const hdr_len = cmsgAlign(@sizeOf(CmsgHdr));
            const data_len = fds.len * @sizeOf(i32);
            const total = hdr_len + data_len;
            if (total <= cmsg_buf.len) {
                const hdr: *CmsgHdr = @ptrCast(@alignCast(&cmsg_buf));
                hdr.* = .{ .len = total, .level = linux.SOL.SOCKET, .type = 1 };
                for (fds, 0..) |f, i| {
                    mem.writeInt(i32, cmsg_buf[hdr_len + i * 4 ..][0..4], f, .little);
                }
                msg.control = &cmsg_buf;
                msg.controllen = @intCast(cmsgAlign(total));
            }
        }
        const rc = linux.sendmsg(fd, &msg, linux.MSG.NOSIGNAL);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return false;
                sent += rc;
                fds_sent = true;
            },
            .INTR => continue,
            .AGAIN => {
                var pfd = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.OUT, .revents = 0 }};
                _ = linux.poll(&pfd, 1, 1000);
            },
            else => return false,
        }
    }
    return true;
}

fn consume(list: *std.ArrayList(u8), n: usize) void {
    const remain = list.items.len - n;
    if (remain > 0) mem.copyForwards(u8, list.items[0..remain], list.items[n..]);
    list.items.len = remain;
}

fn listenUnix(path: [:0]const u8) !i32 {
    _ = linux.unlink(path);
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len + 1);
    if (linux.errno(linux.bind(fd, @ptrCast(&addr), len)) != .SUCCESS) return error.BindFailed;
    _ = linux.chmod(path, 0o666);
    if (linux.errno(linux.listen(fd, 16)) != .SUCCESS) return error.ListenFailed;
    return fd;
}

var stop_requested: bool = false;

fn onSignal(_: linux.SIG) callconv(.c) void {
    stop_requested = true;
}

pub fn main() void {
    _ = linux.mkdir("/run", 0o755);
    _ = linux.mkdir("/run/dbus", 0o755);
    _ = linux.mkdir("/tmp", 0o755);

    const sa: linux.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(.TERM, &sa, null);
    _ = linux.sigaction(.INT, &sa, null);

    const sys_fd = listenUnix(system_socket_path) catch linux.exit_group(1);
    const ses_fd = listenUnix(session_socket_path) catch linux.exit_group(1);
    defer {
        _ = linux.close(sys_fd);
        _ = linux.close(ses_fd);
        _ = linux.unlink(system_socket_path);
        _ = linux.unlink(session_socket_path);
    }

    var broker: Broker = .{
        .gpa = std.heap.page_allocator,
        .sys_listen = sys_fd,
        .ses_listen = ses_fd,
    };

    var pfds: std.ArrayList(linux.pollfd) = .empty;
    while (!stop_requested) {
        pfds.clearRetainingCapacity();
        pfds.append(broker.gpa, .{ .fd = sys_fd, .events = linux.POLL.IN, .revents = 0 }) catch break;
        pfds.append(broker.gpa, .{ .fd = ses_fd, .events = linux.POLL.IN, .revents = 0 }) catch break;
        for (broker.clients.items) |c| {
            pfds.append(broker.gpa, .{ .fd = c.fd, .events = linux.POLL.IN, .revents = 0 }) catch break;
        }
        const rc = linux.poll(pfds.items.ptr, pfds.items.len, 500);
        if (linux.errno(rc) != .SUCCESS or rc == 0) continue;

        if (pfds.items[0].revents & linux.POLL.IN != 0) broker.acceptClient(sys_fd, .system);
        if (pfds.items[1].revents & linux.POLL.IN != 0) broker.acceptClient(ses_fd, .session);

        var i: usize = broker.clients.items.len;
        while (i > 0) {
            i -= 1;
            const pfd_idx = i + 2;
            if (pfd_idx >= pfds.items.len) continue;
            const rev = pfds.items[pfd_idx].revents;
            if (rev & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR) != 0) {
                _ = broker.handleReadable(i);
            }
        }
    }
}
