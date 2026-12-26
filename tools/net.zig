//! Networking for the shell in init.zig: joining a Wi-Fi network through
//! wpa_supplicant, a DHCP client, and ping.

const std = @import("std");
const shell = @import("init.zig");
const linux = std.os.linux;
const mem = std.mem;
const print = shell.print;
const ok = shell.ok;

const Args = []const [:0]const u8;
const Ip = [4]u8;
const Name = [linux.IFNAMESIZE]u8;

const control_dir = "/tmp/wpa";
const lease_pid = "/tmp/dhcp.pid";

// ------------------------------------------------------------------- commands

pub fn wifi(args: Args) void {
    const name = wirelessInterface() orelse return print("no Wi-Fi device; `dmesg` may say why\n", .{});
    const control = Control.open(name) orelse return;
    if (args.len == 0) return scan(control);

    var password_buf: [128]u8 = undefined;
    const password = if (args.len > 1) args[1] else readPassword(&password_buf);
    if (password.len != 0 and (password.len < 8 or password.len > 63))
        return print("a Wi-Fi password has 8 to 63 characters\n", .{});
    if (!join(control, args[0], password)) return;

    stopLeaseKeeper();
    var client = Dhcp.init(name) orelse return;
    print("connected; asking for an address...\n", .{});
    const lease = for (0..5) |_| {
        if (client.discover()) |l| break l;
    } else return print("no answer from a DHCP server\n", .{});
    client.apply(lease);
    net(&.{});
    keepLease(&client, lease);
}

pub fn dhcp(args: Args) void {
    const name = if (args.len > 0) args[0] else wiredInterface() orelse return print("no Ethernet device; try `net`\n", .{});
    if (!setUp(name)) return;
    stopLeaseKeeper();
    var client = Dhcp.init(name) orelse return;
    print("asking for an address on {s}...\n", .{name});
    const lease = for (0..5) |_| {
        if (client.discover()) |l| break l;
    } else return print("no answer from a DHCP server\n", .{});
    client.apply(lease);
    net(&.{});
    keepLease(&client, lease);
}

/// Brings up loopback and starts background DHCP on the first wired interface.
pub fn autoStart() void {
    _ = setUp("lo");
    const name = wiredInterface() orelse return;
    const pid = linux.fork();
    if (linux.errno(pid) != .SUCCESS or pid != 0) return;
    _ = linux.setsid();
    // Silence errors so boot output stays clean when no cable/DHCP is present.
    const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(devnull) == .SUCCESS) {
        for (0..3) |i| _ = linux.dup2(@intCast(devnull), @intCast(i));
        if (devnull > 2) _ = linux.close(@intCast(devnull));
    }
    if (!setUp(name)) linux.exit_group(0);
    var client = Dhcp.init(name) orelse linux.exit_group(0);
    const lease = for (0..5) |_| {
        if (client.discover()) |l| break l;
    } else linux.exit_group(0);
    client.apply(lease);
    if (lease.seconds == std.math.maxInt(u32)) linux.exit_group(0);
    var text: [16]u8 = undefined;
    writeFile(lease_pid, std.fmt.bufPrint(&text, "{d}", .{linux.getpid()}) catch "");
    var current = lease;
    while (true) {
        sleep(@as(u64, @max(current.seconds / 2, 10)) * 1000);
        if (client.renew(current)) |fresh| {
            client.apply(fresh);
            current = fresh;
        }
    }
}

/// Lists network interfaces.
pub fn net(_: Args) void {
    const fd = socket(linux.AF.INET, linux.SOCK.DGRAM, 0) orelse return;
    var it: shell.Entries = .{ .fd = shell.openRead("/sys/class/net") orelse return };
    while (it.next("/sys/class/net")) |e| {
        if (e.name[0] == '.') continue;
        print("{s: <10}", .{e.name});
        var path: [128]u8 = undefined;
        var buf: [64]u8 = undefined;
        for ([_][]const u8{ "operstate", "address" }) |attribute| {
            const p = std.fmt.bufPrintSentinel(&path, "/sys/class/net/{s}/{s}", .{ e.name, attribute }, 0) catch continue;
            print("{s: <8}", .{mem.trimEnd(u8, shell.readFile(p, &buf), "\n")});
        }
        var req = request(e.name);
        if (linux.errno(linux.ioctl(fd, linux.SIOCGIFADDR, @intFromPtr(&req))) == .SUCCESS) {
            const address: *align(1) const linux.sockaddr.in = @ptrCast(&req.ifru.addr);
            print("  {f}", .{dotted(@bitCast(address.addr))});
        }
        print("\n", .{});
    }
}

pub fn ping(args: Args) void {
    if (args.len != 1) return print("usage: ping host\n", .{});
    const address = parseIp(args[0]) orelse resolve(args[0]) orelse return print("{s}: unknown host\n", .{args[0]});
    const fd = socket(linux.AF.INET, linux.SOCK.RAW, linux.IPPROTO.ICMP) orelse return;
    const id = random(u16);
    for (0..4) |sequence| {
        if (sequence > 0) sleep(1000);
        // Echo request: type, code, checksum, id, sequence number
        var packet: [40]u8 = @splat(0x55);
        packet[0..4].* = .{ 8, 0, 0, 0 };
        mem.writeInt(u16, packet[4..6], id, .big);
        mem.writeInt(u16, packet[6..8], @intCast(sequence), .big);
        mem.writeInt(u16, packet[2..4], checksum(&packet), .big);
        const start = now();
        if (!sendTo(fd, &packet, address, 0)) return;
        while (true) {
            var buf: [1500]u8 = undefined;
            const reply = receive(fd, &buf, start + 2000) orelse {
                print("no answer\n", .{});
                break;
            };
            const header = @as(usize, reply[0] & 0xf) * 4;
            if (reply.len < header + 8) continue;
            const icmp = reply[header..];
            if (icmp[0] != 0 or !mem.eql(u8, icmp[4..8], packet[4..8])) continue;
            print("{f}: {d} ms\n", .{ dotted(reply[12..16].*), now() - start });
            break;
        }
    }
}

// --------------------------------------------------------------- wpa_supplicant

/// wpa_supplicant's control interface: a datagram socket that takes text
/// commands and, after ATTACH, also sends events, which start with "<level>".
const Control = struct {
    fd: i32,

    fn open(name: []const u8) ?Control {
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, control_dir ++ "/{s}", .{name}, 0) catch return null;
        const fd = socket(linux.AF.UNIX, linux.SOCK.DGRAM, 0) orelse return null;
        var own_buf: [64]u8 = undefined;
        const own = std.fmt.bufPrintSentinel(&own_buf, "/tmp/wifi-{d}", .{linux.getpid()}, 0) catch return null;
        _ = linux.unlink(own);
        const address = unixAddress(own);
        if (!ok(own, linux.bind(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.un)))) return null;

        const c: Control = .{ .fd = fd };
        const server = unixAddress(path);
        for (0..60) |i| {
            if (linux.errno(linux.connect(fd, &server, @sizeOf(linux.sockaddr.un))) == .SUCCESS) {
                var buf: [64]u8 = undefined;
                if (mem.startsWith(u8, c.command("ATTACH", &buf), "OK")) return c;
            }
            if (i == 0 and !start(name)) return null;
            sleep(100);
        }
        print("wpa_supplicant does not answer; see /tmp/wifi.log\n", .{});
        return null;
    }

    fn start(name: []const u8) bool {
        var name_buf: [32]u8 = undefined;
        const interface = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{name}, 0) catch return false;
        const pid = linux.fork();
        if (!ok("fork", pid)) return false;
        if (pid != 0) return true;
        _ = linux.setsid();
        const log = linux.open("/tmp/wifi.log", .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        if (linux.errno(log) == .SUCCESS) for (1..3) |i| {
            _ = linux.dup2(@intCast(log), @intCast(i));
        };
        shell.program(&.{ "wpa_supplicant", "-D", "nl80211", "-i", interface, "-C", control_dir });
        linux.exit_group(1);
    }

    fn command(c: Control, text: []const u8, buf: []u8) []const u8 {
        if (linux.errno(linux.write(c.fd, text.ptr, text.len)) != .SUCCESS) return "";
        const end = now() + 5000;
        while (receive(c.fd, buf, end)) |reply| if (reply.len > 0 and reply[0] != '<') return mem.trimEnd(u8, reply, "\n");
        return "";
    }

    fn run(c: Control, comptime format: []const u8, args: anytype) bool {
        var text: [512]u8 = undefined;
        var buf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&text, format, args) catch return false;
        if (mem.eql(u8, c.command(line, &buf), "OK")) return true;
        print("wpa_supplicant refused {s}\n", .{mem.sliceTo(line, ' ')});
        return false;
    }

    /// Waits for one of these events and returns its index.
    fn wait(c: Control, events: []const []const u8, milliseconds: i64) ?usize {
        const end = now() + milliseconds;
        var buf: [4096]u8 = undefined;
        while (receive(c.fd, &buf, end)) |event| for (events, 0..) |e, i| {
            if (mem.indexOf(u8, event, e) != null) return i;
        };
        return null;
    }
};

fn scan(control: Control) void {
    var buf: [16384]u8 = undefined;
    // FAIL-BUSY means that a scan is running, which is as good.
    _ = control.command("SCAN", &buf);
    if (control.wait(&.{ "CTRL-EVENT-SCAN-RESULTS", "CTRL-EVENT-SCAN-FAILED" }, 15000) != 0)
        print("the scan failed; these may be old results\n", .{});
    var seen: [64][]const u8 = undefined;
    var count: usize = 0;
    var lines = mem.splitScalar(u8, control.command("SCAN_RESULTS", &buf), '\n');
    _ = lines.next(); // Column names
    print("SIGNAL  MHZ   SECURITY    NAME\n", .{});
    while (lines.next()) |line| {
        // bssid, frequency, signal level, flags, ssid
        var fields = mem.splitScalar(u8, line, '\t');
        _ = fields.next();
        const frequency = fields.next() orelse continue;
        const signal = fields.next() orelse continue;
        const flags = fields.next() orelse continue;
        const ssid = fields.rest();
        // Strongest first, so later ones with the same name are weaker.
        if (ssid.len == 0 or count == seen.len) continue;
        for (seen[0..count]) |s| {
            if (mem.eql(u8, s, ssid)) break;
        } else {
            seen[count] = ssid;
            count += 1;
            const has = struct {
                fn has(text: []const u8, part: []const u8) bool {
                    return mem.indexOf(u8, text, part) != null;
                }
            }.has;
            const security = if (has(flags, "PSK"))
                "WPA2"
            else if (has(flags, "SAE"))
                "WPA3 only"
            else if (has(flags, "EAP"))
                "enterprise"
            else if (has(flags, "WEP") or has(flags, "OWE"))
                "other"
            else
                "open";
            print("{s: <8}{s: <6}{s: <12}{s}\n", .{ signal, frequency, security, ssid });
        }
    }
    print("`wifi name` joins one. WPA3 only and enterprise do not work.\n", .{});
}

fn join(control: Control, ssid: []const u8, password: []const u8) bool {
    var buf: [64]u8 = undefined;
    if (!control.run("REMOVE_NETWORK all", .{})) return false;
    const id = control.command("ADD_NETWORK", &buf);
    _ = std.fmt.parseInt(u32, id, 10) catch return false;
    if (!control.run("SET_NETWORK {s} ssid {x}", .{ id, ssid })) return false;
    // Also find networks that hide their name.
    if (!control.run("SET_NETWORK {s} scan_ssid 1", .{id})) return false;
    if (password.len == 0) {
        if (!control.run("SET_NETWORK {s} key_mgmt NONE", .{id})) return false;
    } else {
        if (!control.run("SET_NETWORK {s} key_mgmt WPA-PSK WPA-PSK-SHA256", .{id})) return false;
        if (!control.run("SET_NETWORK {s} ieee80211w 1", .{id})) return false;
        if (!control.run("SET_NETWORK {s} psk \"{s}\"", .{ id, password })) return false;
    }
    if (!control.run("SELECT_NETWORK {s}", .{id})) return false;
    print("joining {s}...\n", .{ssid});
    switch (control.wait(&.{ "CTRL-EVENT-CONNECTED", "reason=WRONG_KEY" }, 30000) orelse 2) {
        0 => return true,
        1 => print("wrong password\n", .{}),
        else => print("could not join; see `wifi` for the networks and /tmp/wifi.log\n", .{}),
    }
    _ = control.run("REMOVE_NETWORK all", .{});
    return false;
}

fn wirelessInterface() ?[]const u8 {
    const static = struct {
        var name: [linux.IFNAMESIZE]u8 = undefined;
    };
    var it: shell.Entries = .{ .fd = shell.openRead("/sys/class/net") orelse return null };
    while (it.next("/sys/class/net")) |e| {
        var path: [128]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&path, "/sys/class/net/{s}/phy80211", .{e.name}, 0) catch continue;
        if (linux.errno(linux.access(p, 0)) != .SUCCESS) continue;
        @memcpy(static.name[0..e.name.len], e.name);
        return static.name[0..e.name.len];
    }
    return null;
}

fn setUp(name: []const u8) bool {
    const fd = socket(linux.AF.INET, linux.SOCK.DGRAM, 0) orelse return false;
    defer _ = linux.close(fd);
    var req = request(name);
    if (!ok(name, linux.ioctl(fd, linux.SIOCGIFFLAGS, @intFromPtr(&req)))) return false;
    req.ifru.flags.UP = true;
    return ok(name, linux.ioctl(fd, linux.SIOCSIFFLAGS, @intFromPtr(&req)));
}

fn wiredInterface() ?[]const u8 {
    const static = struct {
        var name: Name = undefined;
    };
    const fd = linux.open("/sys/class/net", .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(fd) != .SUCCESS) return null;
    defer _ = linux.close(@intCast(fd));
    var it: shell.Entries = .{ .fd = @intCast(fd) };
    while (it.next("/sys/class/net")) |e| {
        if (e.name[0] == '.' or mem.eql(u8, e.name, "lo") or e.name.len >= static.name.len) continue;
        var path_buf: [128]u8 = undefined;
        const wireless = std.fmt.bufPrintSentinel(&path_buf, "/sys/class/net/{s}/wireless", .{e.name}, 0) catch continue;
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, wireless, 0, .{ .TYPE = true }, &st)) == .SUCCESS) continue;
        @memcpy(static.name[0..e.name.len], e.name);
        return static.name[0..e.name.len];
    }
    return null;
}

fn readPassword(buf: []u8) []const u8 {
    print("password (empty for an open network): ", .{});
    // The shell restores this before its next prompt.
    var terminal: linux.termios = undefined;
    if (linux.errno(linux.tcgetattr(0, &terminal)) == .SUCCESS) {
        terminal.lflag.ECHO = false;
        _ = linux.tcsetattr(0, .NOW, &terminal);
    }
    const n = linux.read(0, buf.ptr, buf.len);
    print("\n", .{});
    return if (linux.errno(n) == .SUCCESS) mem.trimEnd(u8, buf[0..n], "\n") else "";
}

// ------------------------------------------------------------------------ DHCP

const Lease = struct {
    address: Ip,
    server: Ip,
    mask: Ip = .{ 255, 255, 255, 0 },
    router: ?Ip = null,
    dns: ?Ip = null,
    seconds: u32 = 3600,
};

const Dhcp = struct {
    fd: i32,
    name: Name,
    mac: [6]u8,
    transaction: u32 = 0,

    const Kind = enum(u8) { discover = 1, offer, request, decline, ack, nak, _ };
    const cookie = [_]u8{ 99, 130, 83, 99 };

    fn init(interface: []const u8) ?Dhcp {
        const fd = socket(linux.AF.INET, linux.SOCK.DGRAM, 0) orelse return null;
        var req = request(interface);
        if (!ok(interface, linux.ioctl(fd, linux.SIOCGIFHWADDR, @intFromPtr(&req)))) return null;
        const d: Dhcp = .{ .fd = fd, .name = req.ifrn.name, .mac = req.ifru.hwaddr.data[0..6].* };
        const on: [4]u8 = @bitCast(@as(i32, 1));
        _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, &on, on.len);
        if (!ok("broadcast", linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.BROADCAST, &on, on.len))) return null;
        // Without an address or routes, only this selects the interface.
        if (!ok(interface, linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.BINDTODEVICE, &d.name, d.name.len))) return null;
        const local = inetAddress(.{ 0, 0, 0, 0 }, 68);
        if (!ok("DHCP port", linux.bind(fd, @ptrCast(&local), @sizeOf(linux.sockaddr.in)))) return null;
        return d;
    }

    /// Gets a new lease.
    fn discover(d: *Dhcp) ?Lease {
        d.transaction = random(u32);
        if (!d.send(.discover, null, null)) return null;
        const offer = d.reply(.offer) orelse return null;
        if (!d.send(.request, offer, null)) return null;
        return d.reply(.ack);
    }

    fn renew(d: *Dhcp, lease: Lease) ?Lease {
        d.transaction = random(u32);
        if (!d.send(.request, null, lease.address)) return null;
        return d.reply(.ack);
    }

    fn send(d: *Dhcp, kind: Kind, offer: ?Lease, current: ?Ip) bool {
        var p: [300]u8 = @splat(0);
        p[0..4].* = .{ 1, 1, 6, 0 }; // request, Ethernet, address length, hops
        mem.writeInt(u32, p[4..8], d.transaction, .big);
        p[10] = 0x80; // Broadcast the answer, as there is no address yet.
        if (current) |address| p[12..16].* = address;
        p[28..34].* = d.mac;
        p[236..240].* = cookie;
        var at: usize = 240;
        const add = struct {
            fn add(packet: []u8, position: *usize, code: u8, value: []const u8) void {
                packet[position.*] = code;
                packet[position.* + 1] = @intCast(value.len);
                @memcpy(packet[position.* + 2 ..][0..value.len], value);
                position.* += 2 + value.len;
            }
        }.add;
        add(&p, &at, 53, &.{@backingInt(kind)});
        if (offer) |o| {
            add(&p, &at, 50, &o.address);
            add(&p, &at, 54, &o.server);
        }
        add(&p, &at, 55, &.{ 1, 3, 6, 51, 54 }); // the options that `reply` reads
        p[at] = 255;
        return sendTo(d.fd, &p, .{ 255, 255, 255, 255 }, 67);
    }

    fn reply(d: *Dhcp, wanted: Kind) ?Lease {
        const end = now() + 3000;
        var buf: [1500]u8 = undefined;
        while (receive(d.fd, &buf, end)) |p| {
            if (p.len < 240 or p[0] != 2 or mem.readInt(u32, p[4..8], .big) != d.transaction or
                !mem.eql(u8, p[28..34], &d.mac) or !mem.eql(u8, p[236..240], &cookie)) continue;
            var lease: Lease = .{ .address = p[16..20].*, .server = p[20..24].* };
            var kind: Kind = @fromBackingInt(@as(u8, 0));
            var at: usize = 240;
            while (at + 1 < p.len and p[at] != 255) {
                if (p[at] == 0) {
                    at += 1;
                    continue;
                }
                const value = p[at + 2 ..][0..@min(p[at + 1], p.len - at - 2)];
                if (p[at] == 53 and value.len == 1) kind = @fromBackingInt(value[0]);
                if (value.len >= 4) switch (p[at]) {
                    1 => lease.mask = value[0..4].*,
                    3 => lease.router = value[0..4].*,
                    6 => lease.dns = value[0..4].*,
                    51 => lease.seconds = mem.readInt(u32, value[0..4], .big),
                    54 => lease.server = value[0..4].*,
                    else => {},
                };
                at += 2 + value.len;
            }
            if (kind == wanted) return lease;
            if (kind == .nak) return null;
        }
        return null;
    }

    fn apply(d: *Dhcp, lease: Lease) void {
        for ([_]struct { u32, Ip }{ .{ linux.SIOCSIFADDR, lease.address }, .{ linux.SIOCSIFNETMASK, lease.mask } }) |set| {
            var req = request(mem.sliceTo(&d.name, 0));
            req.ifru.addr = generic(set[1]);
            _ = ok("address", linux.ioctl(d.fd, set[0], @intFromPtr(&req)));
        }
        if (lease.router) |router| {
            var route: Route = .{
                .destination = generic(.{ 0, 0, 0, 0 }),
                .gateway = generic(router),
                .mask = generic(.{ 0, 0, 0, 0 }),
                .device = &d.name,
            };
            const err = linux.errno(linux.ioctl(d.fd, linux.SIOCADDRT, @intFromPtr(&route)));
            if (err != .SUCCESS and err != .EXIST) print("default route: {t}\n", .{err});
        }
        if (lease.dns) |dns| {
            _ = linux.mkdir("/etc", 0o755);
            var text: [64]u8 = undefined;
            writeFile("/etc/resolv.conf", std.fmt.bufPrint(&text, "nameserver {f}\n", .{dotted(dns)}) catch return);
        }
    }
};

/// struct rtentry
const Route = extern struct {
    pad1: usize = 0,
    destination: linux.sockaddr,
    gateway: linux.sockaddr,
    mask: linux.sockaddr,
    flags: u16 = 1 | 2, // up, gateway
    pad2: i16 = 0,
    pad3: usize = 0,
    pad4: usize = 0,
    metric: i16 = 0,
    device: *const Name,
    mtu: usize = 0,
    window: usize = 0,
    irtt: u16 = 0,
};

/// Leaves a process behind that renews the lease halfway through.
fn keepLease(client: *Dhcp, first: Lease) void {
    if (first.seconds == std.math.maxInt(u32)) return; // Forever
    const pid = linux.fork();
    if (!ok("fork", pid)) return;
    if (pid != 0) {
        var text: [16]u8 = undefined;
        return writeFile(lease_pid, std.fmt.bufPrint(&text, "{d}", .{pid}) catch return);
    }
    _ = linux.setsid();
    var lease = first;
    while (true) {
        sleep(@as(u64, @max(lease.seconds, 20)) * 500);
        lease = client.renew(lease) orelse while (true) {
            if (client.discover()) |l| break l;
            sleep(10_000);
        };
        client.apply(lease);
    }
}

fn stopLeaseKeeper() void {
    var buf: [16]u8 = undefined;
    const pid = std.fmt.parseInt(i32, shell.readFile(lease_pid, &buf), 10) catch return;
    _ = linux.kill(pid, .KILL);
    _ = linux.unlink(lease_pid);
}

// ------------------------------------------------------------------------- DNS

fn resolve(host: []const u8) ?Ip {
    var file: [128]u8 = undefined;
    const config = shell.readFile("/etc/resolv.conf", &file);
    if (!mem.startsWith(u8, config, "nameserver ")) return null;
    const server = parseIp(mem.trimEnd(u8, config["nameserver ".len..], "\n")) orelse return null;
    const fd = socket(linux.AF.INET, linux.SOCK.DGRAM, 0) orelse return null;

    // id, flags (recursion desired), one question
    var query: [300]u8 = @splat(0);
    const id = random(u16);
    mem.writeInt(u16, query[0..2], id, .big);
    query[2] = 1;
    query[5] = 1;
    var at: usize = 12;
    if (host.len > 253) return null;
    var labels = mem.tokenizeScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len > 63) return null;
        query[at] = @intCast(label.len);
        @memcpy(query[at + 1 ..][0..label.len], label);
        at += 1 + label.len;
    }
    query[at..][0..5].* = .{ 0, 0, 1, 0, 1 }; // end of name, type A, class IN
    at += 5;

    for (0..3) |_| {
        if (!sendTo(fd, query[0..at], server, 53)) return null;
        const end = now() + 2000;
        var buf: [1500]u8 = undefined;
        while (receive(fd, &buf, end)) |answer| {
            if (answer.len < at or mem.readInt(u16, answer[0..2], .big) != id) continue;
            // The answers follow a copy of the question.
            var i = at;
            while (skipName(answer, i)) |record| {
                if (record + 10 > answer.len) break;
                const length = mem.readInt(u16, answer[record + 8 ..][0..2], .big);
                const data = record + 10;
                if (data + length > answer.len) break;
                if (mem.eql(u8, answer[record..][0..4], &.{ 0, 1, 0, 1 }) and length == 4) return answer[data..][0..4].*;
                i = data + length;
            }
            return null;
        }
    }
    return null;
}

/// Returns the position after a name, which can end with a pointer elsewhere.
fn skipName(packet: []const u8, start: usize) ?usize {
    var i = start;
    while (i < packet.len) {
        if (packet[i] == 0) return i + 1;
        if (packet[i] >= 0xc0) return i + 2;
        i += 1 + @as(usize, packet[i]);
    }
    return null;
}

// --------------------------------------------------------------------- helpers

fn socket(domain: u32, kind: u32, protocol: u32) ?i32 {
    const fd = linux.socket(domain, kind | linux.SOCK.CLOEXEC, protocol);
    return if (ok("socket", fd)) @intCast(fd) else null;
}

fn sendTo(fd: i32, data: []const u8, address: Ip, port: u16) bool {
    const to = inetAddress(address, port);
    return ok("send", linux.sendto(fd, data.ptr, data.len, 0, @ptrCast(&to), @sizeOf(linux.sockaddr.in)));
}

/// Receives one datagram, or null after the time `end`.
fn receive(fd: i32, buf: []u8, end: i64) ?[]u8 {
    while (true) {
        const left = end - now();
        if (left <= 0) return null;
        var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        const ready = linux.poll(&fds, 1, @intCast(left));
        if (linux.errno(ready) == .INTR) continue;
        if (linux.errno(ready) != .SUCCESS or ready == 0) return null;
        const n = linux.read(fd, buf.ptr, buf.len);
        if (linux.errno(n) == .SUCCESS) return buf[0..n];
        if (linux.errno(n) != .INTR) return null;
    }
}

fn request(name: []const u8) linux.ifreq {
    var req = mem.zeroes(linux.ifreq);
    const n = @min(name.len, linux.IFNAMESIZE - 1);
    @memcpy(req.ifrn.name[0..n], name[0..n]);
    return req;
}

fn inetAddress(address: Ip, port: u16) linux.sockaddr.in {
    return .{ .port = mem.nativeToBig(u16, port), .addr = @bitCast(address) };
}

fn generic(address: Ip) linux.sockaddr {
    const in = inetAddress(address, 0);
    return @as(*align(4) const linux.sockaddr, @ptrCast(&in)).*;
}

fn unixAddress(path: []const u8) linux.sockaddr.un {
    var address: linux.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(address.path[0..path.len], path);
    return address;
}

fn parseIp(text: []const u8) ?Ip {
    var ip: Ip = undefined;
    var parts = mem.splitScalar(u8, text, '.');
    for (&ip) |*byte| byte.* = std.fmt.parseInt(u8, parts.next() orelse return null, 10) catch return null;
    return if (parts.next() == null) ip else null;
}

const Dotted = struct {
    ip: Ip,
    pub fn format(d: Dotted, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d}.{d}.{d}.{d}", .{ d.ip[0], d.ip[1], d.ip[2], d.ip[3] });
    }
};

fn dotted(ip: Ip) Dotted {
    return .{ .ip = ip };
}

fn checksum(data: []const u8) u16 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i < data.len) : (i += 2) sum += mem.readInt(u16, data[i..][0..2], .big);
    while (sum > 0xffff) sum = (sum & 0xffff) + (sum >> 16);
    return ~@as(u16, @intCast(sum));
}

fn writeFile(path: [:0]const u8, text: []const u8) void {
    const fd = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    if (!ok(path, fd)) return;
    _ = ok(path, linux.write(@intCast(fd), text.ptr, text.len));
    _ = linux.close(@intCast(fd));
}

fn random(T: type) T {
    var value: [@sizeOf(T)]u8 = undefined;
    _ = linux.getrandom(&value, value.len, 0);
    return @bitCast(value);
}

/// Milliseconds since boot
fn now() i64 {
    var t: linux.timespec = undefined;
    _ = linux.clock_gettime(.BOOTTIME, &t);
    return t.sec * 1000 + @divTrunc(t.nsec, 1_000_000);
}

fn sleep(milliseconds: u64) void {
    const t: linux.timespec = .{ .sec = @intCast(milliseconds / 1000), .nsec = @intCast(milliseconds % 1000 * 1_000_000) };
    _ = linux.nanosleep(&t, null);
}
