//! The first user process of `zig build run`: a very small shell.
//!
//! It is PID 1, and the kernel panics if that ever exits. So each command runs
//! in a child process, where Ctrl-C and crashes are harmless.

const std = @import("std");
const linux = std.os.linux;
const mem = std.mem;
const net = @import("net.zig");

const max_args = 32;
const Args = []const [:0]const u8;

const Command = struct {
    name: []const u8,
    usage: []const u8,
    run: *const fn (Args) void,
    /// Runs in the shell itself, because it changes the shell's state.
    in_shell: bool = false,
};

const commands = [_]Command{
    .{ .name = "help", .usage = "list commands", .run = help },
    .{ .name = "ls", .usage = "[dir]... list directories", .run = ls },
    .{ .name = "cat", .usage = "file... print files", .run = cat },
    .{ .name = "echo", .usage = "[text]... print text", .run = echo },
    .{ .name = "cd", .usage = "[dir] change directory", .run = cd, .in_shell = true },
    .{ .name = "pwd", .usage = "print the current directory", .run = pwd },
    .{ .name = "mkdir", .usage = "dir... create directories", .run = mkdir },
    .{ .name = "rm", .usage = "file... delete files", .run = rm },
    .{ .name = "ps", .usage = "list processes", .run = ps },
    .{ .name = "id", .usage = "print current user and group ids", .run = id },
    .{ .name = "kill", .usage = "pid... terminate processes", .run = kill },
    .{ .name = "mount", .usage = "[type dir [device]] show or add mounts", .run = mount },
    .{ .name = "uname", .usage = "print the kernel version", .run = uname },
    .{ .name = "uptime", .usage = "time since boot and memory use", .run = uptime },
    .{ .name = "wifi", .usage = "[name [password]] list Wi-Fi networks or join one", .run = net.wifi },
    .{ .name = "dhcp", .usage = "[iface] get an IP address via DHCP", .run = net.dhcp },
    .{ .name = "net", .usage = "list network interfaces", .run = net.net },
    .{ .name = "ping", .usage = "host check a connection", .run = net.ping },
    .{ .name = "desktop", .usage = "[wallpaper] start the desktop-zig compositor", .run = desktop },
    .{ .name = "dmesg", .usage = "print the kernel log", .run = dmesg },
    .{ .name = "reboot", .usage = "restart (ends QEMU under `zig build run`)", .run = restart },
    .{ .name = "poweroff", .usage = "turn the machine off; also exit or Ctrl-D", .run = powerOff },
};

const default_env = [_:null]?[*:0]const u8{ "PATH=/bin:/sbin:/usr/bin", "HOME=/", "TERM=vt100" };
var child_env: [*:null]const ?[*:0]const u8 = &default_env;

const user_uid: linux.uid_t = 1000;
const user_gid: linux.gid_t = 1000;

const UserInfo = struct {
    name: []const u8,
    home: []const u8,
};

fn lookupUser(uid: linux.uid_t, name_buf: []u8, home_buf: []u8) UserInfo {
    var file_buf: [2048]u8 = undefined;
    const text = readFile("/etc/passwd", &file_buf);
    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields = mem.splitScalar(u8, line, ':');
        const name = fields.next() orelse continue;
        _ = fields.next() orelse continue; // x
        const uid_str = fields.next() orelse continue;
        _ = fields.next() orelse continue; // gid
        _ = fields.next() orelse continue; // gecos
        const home = fields.next() orelse continue;
        const parsed = std.fmt.parseInt(linux.uid_t, uid_str, 10) catch continue;
        if (parsed == uid) {
            const nlen = @min(name.len, name_buf.len);
            const hlen = @min(home.len, home_buf.len);
            @memcpy(name_buf[0..nlen], name[0..nlen]);
            @memcpy(home_buf[0..hlen], home[0..hlen]);
            return .{ .name = name_buf[0..nlen], .home = home_buf[0..hlen] };
        }
    }
    if (uid == 0) return .{ .name = "root", .home = "/root" };
    return .{ .name = "user", .home = "/home/user" };
}

fn runInit() noreturn {
    for ([_][4][:0]const u8{
        .{ "proc", "/proc", "proc", "" },
        .{ "sysfs", "/sys", "sysfs", "" },
        .{ "devtmpfs", "/dev", "devtmpfs", "" },
        .{ "devpts", "/dev/pts", "devpts", "mode=0620,ptmxmode=0666" },
        .{ "tmpfs", "/tmp", "tmpfs", "" },
        .{ "tmpfs", "/run", "tmpfs", "" },
    }) |m| {
        _ = linux.mkdir(m[1], 0o755);
        const data: usize = if (m[3].len > 0) @intFromPtr(m[3].ptr) else 0;
        _ = ok(m[1], linux.mount(m[0], m[1], m[2], 0, data));
    }
    _ = linux.chmod("/tmp", 0o1777);
    _ = linux.chmod("/dev/ptmx", 0o666);

    var name_buf: [64]u8 = undefined;
    var home_buf: [128]u8 = undefined;
    const u = lookupUser(user_uid, &name_buf, &home_buf);
    var home_z_buf: [130]u8 = undefined;
    const home_z = std.fmt.bufPrintSentinel(&home_z_buf, "{s}", .{u.home}, 0) catch "/home/user";

    _ = linux.mkdir("/root", 0o700);
    _ = linux.mkdir("/home", 0o755);
    _ = linux.mkdir(home_z, 0o755);
    _ = linux.chown(home_z, user_uid, user_gid);
    _ = linux.mkdir("/run/dbus", 0o755);
    _ = linux.mkdir("/run/user", 0o755);
    _ = linux.mkdir("/run/user/1000", 0o700);
    _ = linux.chown("/run/user/1000", user_uid, user_gid);

    openTerminal();
    // Only warnings and worse may interrupt the prompt; dmesg has the rest.
    const level = linux.open("/proc/sys/kernel/printk", .{ .ACCMODE = .WRONLY }, 0);
    if (linux.errno(level) == .SUCCESS) {
        _ = linux.write(@intCast(level), "5", 1);
        _ = linux.close(@intCast(level));
    }

    print("\n", .{});
    uname(&.{});
    print("Type 'help' for the commands. Running as '{s}'; use 'sudo' for root.\n\n", .{u.name});

    net.autoStart();
    const broker_pid = startDbusBroker();

    const ign: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.INT, &ign, null);

    const shell_pid = linux.fork();
    if (linux.errno(shell_pid) == .SUCCESS and shell_pid == 0) {
        _ = linux.setsid();
        _ = linux.ioctl(0, linux.T.IOCSCTTY, 1);
        _ = linux.fchown(0, user_uid, user_gid);
        const groups = [_]linux.gid_t{ user_gid, 10, 26, 97 };
        _ = linux.setgroups(groups.len, &groups);
        _ = linux.setresgid(user_gid, user_gid, user_gid);
        _ = linux.setresuid(user_uid, user_uid, user_uid);
        _ = linux.chdir(home_z);

        var env_user: [96]u8 = undefined;
        var env_logname: [96]u8 = undefined;
        var env_home: [160]u8 = undefined;
        const e_user = std.fmt.bufPrintSentinel(&env_user, "USER={s}", .{u.name}, 0) catch "USER=user";
        const e_logname = std.fmt.bufPrintSentinel(&env_logname, "LOGNAME={s}", .{u.name}, 0) catch "LOGNAME=user";
        const e_home = std.fmt.bufPrintSentinel(&env_home, "HOME={s}", .{u.home}, 0) catch "HOME=/home/user";
        const argv = [_:null]?[*:0]const u8{"/bin/sh"};
        const envp = [_:null]?[*:0]const u8{
            e_user.ptr,
            e_logname.ptr,
            e_home.ptr,
            "SHELL=/bin/sh",
            "PATH=/bin:/sbin:/usr/bin",
            "TERM=vt100",
            "XDG_RUNTIME_DIR=/run/user/1000",
            "DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/desktop-session.sock",
            "DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket",
        };
        _ = ok("/bin/sh", linux.execve("/bin/sh", &argv, &envp));
        linux.exit_group(1);
    }

    if (linux.errno(shell_pid) == .SUCCESS) {
        while (true) {
            var status: i32 = 0;
            const done = linux.waitpid(-1, &status, 0);
            switch (linux.errno(done)) {
                .SUCCESS => if (done == shell_pid) break,
                .INTR => continue,
                else => break,
            }
        }
    }

    if (broker_pid) |bp| _ = linux.kill(bp, .TERM);
    powerOff(&.{});
    linux.exit_group(0);
}

fn startDbusBroker() ?linux.pid_t {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, "/bin/dbus-broker", 0, .{ .TYPE = true }, &st)) != .SUCCESS) return null;
    _ = linux.unlink("/run/dbus/system_bus_socket");
    _ = linux.unlink("/tmp/desktop-session.sock");
    const pid = linux.fork();
    if (linux.errno(pid) != .SUCCESS) return null;
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{"/bin/dbus-broker"};
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin:/sbin", "HOME=/root" };
        _ = linux.execve("/bin/dbus-broker", &argv, &envp);
        linux.exit_group(1);
    }
    var i: usize = 0;
    while (i < 50) : (i += 1) {
        var st1: linux.Statx = undefined;
        var st2: linux.Statx = undefined;
        const ok1 = linux.errno(linux.statx(linux.AT.FDCWD, "/run/dbus/system_bus_socket", 0, .{ .TYPE = true }, &st1)) == .SUCCESS;
        const ok2 = linux.errno(linux.statx(linux.AT.FDCWD, "/tmp/desktop-session.sock", 0, .{ .TYPE = true }, &st2)) == .SUCCESS;
        if (ok1 and ok2) break;
        const ts: linux.timespec = .{ .sec = 0, .nsec = 20_000_000 };
        _ = linux.nanosleep(&ts, null);
    }
    return @intCast(pid);
}

pub fn main(init: std.process.Init.Minimal) void {
    if (linux.getpid() == 1) runInit();
    if (init.environ.block.slice.len > 0) child_env = init.environ.block.slice.ptr;

    // `init --exec cmd [args...]` runs a single command (used by /bin/sudo).
    var arg_it = init.args.iterate();
    _ = arg_it.skip();
    if (arg_it.next()) |first| {
        if (mem.eql(u8, first, "--exec")) {
            var words: [max_args][:0]const u8 = undefined;
            var count: usize = 0;
            while (arg_it.next()) |a| {
                if (count >= words.len) break;
                words[count] = a;
                count += 1;
            }
            if (count == 0) linux.exit_group(0);
            runCommand(words[0..count]);
            linux.exit_group(0);
        }
    }

    const ign: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.INT, &ign, null);

    var name_buf: [64]u8 = undefined;
    var home_buf: [128]u8 = undefined;
    const uid = linux.getuid();
    const u = lookupUser(uid, &name_buf, &home_buf);

    var line: [4096]u8 = undefined;
    var terminal: linux.termios = undefined;
    const has_terminal = linux.errno(linux.tcgetattr(0, &terminal)) == .SUCCESS;
    while (true) {
        // A command may have been interrupted while it had echo turned off.
        if (has_terminal) _ = linux.tcsetattr(0, .NOW, &terminal);
        var dir: [4096]u8 = undefined;
        if (uid == 0) {
            print("{s} # ", .{cwd(&dir)});
        } else {
            print("{s} {s} $ ", .{ u.name, cwd(&dir) });
        }
        const n = linux.read(0, &line, line.len - 1);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => linux.exit_group(0),
        }
        if (n == 0) {
            print("\n", .{});
            linux.exit_group(0);
        }
        execute(line[0 .. n + 1]);
    }
}

/// /dev/console cannot be a controlling terminal, and without one Ctrl-C does
/// nothing. So use the device behind it.
fn openTerminal() void {
    _ = linux.setsid();
    var buf: [256]u8 = undefined;
    const active = mem.trim(u8, readFile("/sys/class/tty/console/active", &buf), " \n");
    const name = active[if (mem.lastIndexOfScalar(u8, active, ' ')) |i| i + 1 else 0..];
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/dev/{s}", .{name}, 0) catch return;
    const fd = linux.open(path, .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(fd) != .SUCCESS) return;
    _ = linux.ioctl(@intCast(fd), linux.T.IOCSCTTY, 0);
    for (0..3) |i| _ = linux.dup2(@intCast(fd), @intCast(i));
    if (fd > 2) _ = linux.close(@intCast(fd));
}

fn runCommand(args: Args) void {
    const command: ?Command = for (commands) |c| {
        if (mem.eql(u8, c.name, args[0])) break c;
    } else null;
    if (command) |c| c.run(args[1..]) else program(args);
}

/// Runs one line. The last byte of `line` is spare room for a terminator.
fn execute(line: []u8) void {
    var words: [max_args][:0]const u8 = undefined;
    var args = split(line, &words) orelse return;

    // `command > file` and `command >> file`
    var target: ?[:0]const u8 = null;
    var append = false;
    if (args.len >= 2) {
        const op = args[args.len - 2];
        append = mem.eql(u8, op, ">>");
        if (append or mem.eql(u8, op, ">")) {
            target = args[args.len - 1];
            args = args[0 .. args.len - 2];
        }
    }
    if (args.len == 0) return;

    if (mem.eql(u8, args[0], "exit")) linux.exit_group(0);

    const command: ?Command = for (commands) |c| {
        if (mem.eql(u8, c.name, args[0])) break c;
    } else null;

    if (command) |c| if (c.in_shell) return c.run(args[1..]);

    const pid = linux.fork();
    if (!ok("fork", pid)) return;
    if (pid == 0) {
        const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
        _ = linux.sigaction(.INT, &dfl, null);
        if (target) |path| {
            const fd = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = !append, .APPEND = append }, 0o644);
            if (!ok(path, fd)) linux.exit_group(1);
            _ = linux.dup2(@intCast(fd), 1);
        }
        if (command) |c| c.run(args[1..]) else program(args);
        linux.exit_group(0);
    }

    // Orphans end up as children of PID 1, so reap those as well.
    while (true) {
        var status: i32 = 0;
        const done = linux.waitpid(-1, &status, 0);
        switch (linux.errno(done)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return,
        }
        if (done != pid) continue;
        const signal = status & 0x7f;
        if (signal == 2) print("\n", .{}) else if (signal != 0) print("killed by signal {d}\n", .{signal});
        return;
    }
}

/// Splits a line into words in place. Quotes group; there are no escapes.
fn split(line: []u8, words: *[max_args][:0]const u8) ?Args {
    var count: usize = 0;
    var i: usize = 0;
    var end: usize = 0;
    const len = line.len - 1;
    while (true) {
        while (i < len and std.ascii.isWhitespace(line[i])) i += 1;
        if (i == len) return words[0..count];
        if (count == words.len) {
            print("too many words\n", .{});
            return null;
        }
        end = @min(i, end + @intFromBool(count > 0));
        const start = end;
        var quote: ?u8 = null;
        while (i < len) : (i += 1) {
            const c = line[i];
            if (quote) |q| {
                if (c == q) {
                    quote = null;
                    continue;
                }
            } else if (c == '"' or c == '\'') {
                quote = c;
                continue;
            } else if (std.ascii.isWhitespace(c)) break;
            line[end] = c;
            end += 1;
        }
        if (quote != null) {
            print("missing quote\n", .{});
            return null;
        }
        if (i < len) i += 1;
        line[end] = 0;
        words[count] = line[start..end :0];
        count += 1;
    }
}

/// Executes a program that someone added to the initrd.
pub fn program(args: Args) void {
    var argv: [max_args + 1]?[*:0]const u8 = @splat(null);
    for (args, argv[0..args.len]) |a, *p| p.* = a.ptr;
    const has_slash = mem.indexOfScalar(u8, args[0], '/') != null;
    for ([_][]const u8{ "/bin/", "/sbin/", "/usr/bin/" }) |dir| {
        var buf: [4096]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ if (has_slash) "" else dir, args[0] }, 0) catch break;
        const err = linux.errno(linux.execve(path, argv[0..max_args :null], child_env));
        if (err != .NOENT) return print("{s}: {t}\n", .{ args[0], err });
    }
    print("{s}: not found; try 'help'\n", .{args[0]});
}

// ---------------------------------------------------------------- commands

fn help(_: Args) void {
    for (commands) |c| print("  {s: <10}{s}\n", .{ c.name, c.usage });
    print("Output can go to a file with > or >>.\n", .{});
}

fn ls(args: Args) void {
    if (args.len == 0) return list(".");
    for (args) |dir| {
        if (args.len > 1) print("{s}:\n", .{dir});
        list(dir);
    }
}

fn list(path: [:0]const u8) void {
    var it: Entries = .{ .fd = openRead(path) orelse return };
    while (it.next(path)) |e| {
        if (mem.eql(u8, e.name, ".") or mem.eql(u8, e.name, "..")) continue;
        print("{s}{s}\n", .{ e.name, switch (e.type) {
            linux.DT.DIR => "/",
            linux.DT.LNK => "@",
            else => "",
        } });
    }
}

pub const Entries = struct {
    fd: i32,
    buf: [4096]u8 align(8) = undefined,
    at: usize = 0,
    len: usize = 0,

    pub fn next(it: *Entries, path: []const u8) ?struct { name: []const u8, type: u8 } {
        if (it.at == it.len) {
            const n = linux.getdents64(it.fd, &it.buf, it.buf.len);
            if (!ok(path, n) or n == 0) return null;
            it.at = 0;
            it.len = n;
        }
        // u64 inode, u64 offset, u16 record length, u8 type, name
        const entry = it.buf[it.at..it.len];
        it.at += mem.readInt(u16, entry[16..18], .little);
        return .{ .name = mem.sliceTo(entry[19..], 0), .type = entry[18] };
    }
};

fn cat(args: Args) void {
    for (args) |path| {
        const fd = openRead(path) orelse continue;
        defer _ = linux.close(fd);
        var buf: [16384]u8 = undefined;
        while (true) {
            const n = linux.read(fd, &buf, buf.len);
            if (!ok(path, n) or n == 0) break;
            writeAll(buf[0..n]);
        }
    }
}

fn echo(args: Args) void {
    for (args, 0..) |a, i| print("{s}{s}", .{ if (i > 0) " " else "", a });
    print("\n", .{});
}

fn cd(args: Args) void {
    if (args.len > 0) {
        _ = ok(args[0], linux.chdir(args[0]));
        return;
    }
    var name_buf: [64]u8 = undefined;
    var home_buf: [128]u8 = undefined;
    const u = lookupUser(linux.getuid(), &name_buf, &home_buf);
    var z_buf: [130]u8 = undefined;
    const home = std.fmt.bufPrintSentinel(&z_buf, "{s}", .{u.home}, 0) catch "/";
    _ = ok(home, linux.chdir(home));
}

fn pwd(_: Args) void {
    var buf: [4096]u8 = undefined;
    print("{s}\n", .{cwd(&buf)});
}

fn mkdir(args: Args) void {
    for (args) |a| _ = ok(a, linux.mkdir(a, 0o755));
}

fn rm(args: Args) void {
    for (args) |a| _ = ok(a, linux.unlink(a));
}

fn ps(_: Args) void {
    print("  PID NAME\n", .{});
    var it: Entries = .{ .fd = openRead("/proc") orelse return };
    while (it.next("/proc")) |e| {
        const pid = std.fmt.parseInt(u32, e.name, 10) catch continue;
        var path: [64]u8 = undefined;
        var name: [64]u8 = undefined;
        const comm = readFile(std.fmt.bufPrintSentinel(&path, "/proc/{d}/comm", .{pid}, 0) catch continue, &name);
        print("{d: >5} {s}\n", .{ pid, mem.trimEnd(u8, comm, "\n") });
    }
}

fn id(_: Args) void {
    const uid = linux.getuid();
    const gid = linux.getgid();
    var name_buf: [64]u8 = undefined;
    var home_buf: [128]u8 = undefined;
    const u = lookupUser(uid, &name_buf, &home_buf);
    print("uid={d}({s}) gid={d}({s})\n", .{ uid, u.name, gid, u.name });
}

fn kill(args: Args) void {
    for (args) |a| {
        const pid = std.fmt.parseInt(i32, a, 10) catch {
            print("{s}: not a process id\n", .{a});
            continue;
        };
        _ = ok(a, linux.kill(pid, .TERM));
    }
}

fn mount(args: Args) void {
    if (args.len == 0) return cat(&.{"/proc/mounts"});
    if (args.len == 1) return print("usage: mount type dir [device]\n", .{});
    const device = if (args.len > 2) args[2] else args[0];
    _ = ok(args[1], linux.mount(device, args[1], args[0], 0, 0));
}

fn uname(_: Args) void {
    var u: linux.utsname = undefined;
    _ = linux.uname(&u);
    print("{s} {s} {s} {s}\n", .{
        mem.sliceTo(&u.sysname, 0), mem.sliceTo(&u.release, 0),
        mem.sliceTo(&u.version, 0), mem.sliceTo(&u.machine, 0),
    });
}

fn uptime(_: Args) void {
    var s: linux.Sysinfo = undefined;
    if (!ok("sysinfo", linux.sysinfo(&s))) return;
    const unit: u64 = s.mem_unit;
    print("up {d} s, {d} MiB of {d} MiB memory free, {d} processes\n", .{
        s.uptime, s.freeram * unit >> 20, s.totalram * unit >> 20, s.procs,
    });
}

fn desktop(args: Args) void {
    var st1: linux.Statx = undefined;
    var st2: linux.Statx = undefined;
    const ok1 = linux.errno(linux.statx(linux.AT.FDCWD, "/run/dbus/system_bus_socket", 0, .{ .TYPE = true }, &st1)) == .SUCCESS;
    const ok2 = linux.errno(linux.statx(linux.AT.FDCWD, "/tmp/desktop-session.sock", 0, .{ .TYPE = true }, &st2)) == .SUCCESS;
    var own_broker: ?linux.pid_t = null;
    if (!ok1 or !ok2) {
        if (linux.getuid() != 0) {
            print("desktop: dbus-broker is not running\n", .{});
            return;
        }
        own_broker = startDbusBroker();
        if (own_broker == null) {
            print("desktop: dbus-broker did not start\n", .{});
            return;
        }
    }
    defer if (own_broker) |bp| {
        _ = linux.kill(bp, .TERM);
        var st: i32 = 0;
        _ = linux.waitpid(bp, &st, 0);
    };

    const uid = linux.getuid();
    var name_buf: [64]u8 = undefined;
    var home_buf: [128]u8 = undefined;
    const u = lookupUser(uid, &name_buf, &home_buf);

    var rt_buf: [64]u8 = undefined;
    const rt_dir = if (uid == 0) "/tmp/xdg-runtime" else std.fmt.bufPrintSentinel(&rt_buf, "/run/user/{d}", .{uid}, 0) catch "/tmp/xdg-runtime";
    _ = linux.mkdir(rt_dir, 0o700);

    var env_user: [96]u8 = undefined;
    var env_home: [160]u8 = undefined;
    var env_rt: [96]u8 = undefined;
    const e_user = std.fmt.bufPrintSentinel(&env_user, "USER={s}", .{u.name}, 0) catch "USER=user";
    const e_home = std.fmt.bufPrintSentinel(&env_home, "HOME={s}", .{u.home}, 0) catch "HOME=/home/user";
    const e_rt = std.fmt.bufPrintSentinel(&env_rt, "XDG_RUNTIME_DIR={s}", .{rt_dir}, 0) catch "XDG_RUNTIME_DIR=/run/user/1000";

    const wallpaper: [:0]const u8 = if (args.len > 0) args[0] else "/usr/share/wallpaper.png";
    const argv = [_:null]?[*:0]const u8{ "/bin/desktop-zig", "compositor", wallpaper.ptr };
    const envp = [_:null]?[*:0]const u8{
        e_user.ptr,
        e_home.ptr,
        "PATH=/bin:/sbin:/usr/bin",
        "SHELL=/bin/sh",
        "TERM=vt100",
        e_rt.ptr,
        "DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/desktop-session.sock",
        "DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket",
        "XDG_SESSION_ID=1",
        "XDG_CURRENT_DESKTOP=desktop:wlroots",
        "XDG_SESSION_DESKTOP=desktop",
        "XDG_SESSION_TYPE=wayland",
    };
    _ = ok("/bin/desktop-zig", linux.execve("/bin/desktop-zig", &argv, &envp));
}

fn dmesg(_: Args) void {
    const fd = linux.open("/dev/kmsg", .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0);
    if (!ok("/dev/kmsg", fd)) return;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = linux.read(@intCast(fd), &buf, buf.len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .PIPE => continue, // Overwritten while reading.
            else => return, // AGAIN: that was the last one.
        }
        // priority,sequence,microseconds,flags;text\n KEY=value...
        const record = buf[0..n];
        const text = record[(mem.indexOfScalar(u8, record, ';') orelse continue) + 1 ..];
        var fields = mem.splitScalar(u8, record, ',');
        _ = fields.next();
        _ = fields.next();
        const us = std.fmt.parseInt(u64, fields.next() orelse continue, 10) catch continue;
        print("[{d: >5}.{d:0>6}] {s}\n", .{ us / 1_000_000, us % 1_000_000, mem.sliceTo(text, '\n') });
    }
}

fn restart(_: Args) void {
    linux.sync();
    _ = ok("reboot", linux.reboot(.MAGIC1, .MAGIC2, .RESTART, null));
}

fn powerOff(_: Args) void {
    linux.sync();
    _ = ok("poweroff", linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null));
}

// ----------------------------------------------------------------- helpers

/// Reports a failed system call.
pub fn ok(what: []const u8, result: usize) bool {
    const err = linux.errno(result);
    if (err != .SUCCESS) print("{s}: {t}\n", .{ what, err });
    return err == .SUCCESS;
}

pub fn openRead(path: [:0]const u8) ?i32 {
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    return if (ok(path, fd)) @intCast(fd) else null;
}

pub fn readFile(path: [:0]const u8, buf: []u8) []const u8 {
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(fd) != .SUCCESS) return "";
    defer _ = linux.close(@intCast(fd));
    const n = linux.read(@intCast(fd), buf.ptr, buf.len);
    return if (linux.errno(n) == .SUCCESS) buf[0..n] else "";
}

fn cwd(buf: []u8) []const u8 {
    if (linux.errno(linux.getcwd(buf.ptr, buf.len)) != .SUCCESS) return "?";
    return mem.sliceTo(buf, 0);
}

pub fn print(comptime format: []const u8, args: anytype) void {
    var buf: [8192]u8 = undefined;
    writeAll(std.fmt.bufPrint(&buf, format, args) catch "(line too long)\n");
}

fn writeAll(data: []const u8) void {
    var rest = data;
    while (rest.len > 0) {
        const n = linux.write(1, rest.ptr, rest.len);
        switch (linux.errno(n)) {
            .SUCCESS => rest = rest[n..],
            .INTR => {},
            else => return,
        }
    }
}
