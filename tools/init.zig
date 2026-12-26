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

const default_env = [_:null]?[*:0]const u8{ "PATH=/bin:/sbin", "HOME=/", "TERM=vt100" };
var child_env: [*:null]const ?[*:0]const u8 = &default_env;

pub fn main(init: std.process.Init.Minimal) void {
    const is_pid1 = linux.getpid() == 1;
    if (!is_pid1 and init.environ.block.slice.len > 0) child_env = init.environ.block.slice.ptr;
    if (is_pid1) {
        for ([_][3][:0]const u8{
            .{ "proc", "/proc", "proc" },
            .{ "sysfs", "/sys", "sysfs" },
            .{ "devtmpfs", "/dev", "devtmpfs" },
            .{ "devpts", "/dev/pts", "devpts" },
            .{ "tmpfs", "/tmp", "tmpfs" },
        }) |m| {
            _ = linux.mkdir(m[1], 0o755);
            _ = ok(m[1], linux.mount(m[0], m[1], m[2], 0, 0));
        }
        openTerminal();
        // Only warnings and worse may interrupt the prompt; dmesg has the rest.
        const level = linux.open("/proc/sys/kernel/printk", .{ .ACCMODE = .WRONLY }, 0);
        if (linux.errno(level) == .SUCCESS) {
            _ = linux.write(@intCast(level), "5", 1);
            _ = linux.close(@intCast(level));
        }

        print("\n", .{});
        uname(&.{});
        print("Type 'help' for the commands.\n\n", .{});
        net.autoStart();
    }

    var line: [4096]u8 = undefined;
    var terminal: linux.termios = undefined;
    const has_terminal = linux.errno(linux.tcgetattr(0, &terminal)) == .SUCCESS;
    while (true) {
        // A command may have been interrupted while it had echo turned off.
        if (has_terminal) _ = linux.tcsetattr(0, .NOW, &terminal);
        var dir: [4096]u8 = undefined;
        print("{s} # ", .{cwd(&dir)});
        const n = linux.read(0, &line, line.len - 1);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => if (is_pid1) powerOff(&.{}) else linux.exit_group(0),
        }
        if (n == 0) {
            print("\n", .{});
            if (is_pid1) powerOff(&.{}) else linux.exit_group(0);
        }
        execute(line[0 .. n + 1], is_pid1);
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

/// Runs one line. The last byte of `line` is spare room for a terminator.
fn execute(line: []u8, is_pid1: bool) void {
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

    if (mem.eql(u8, args[0], "exit") and !is_pid1) linux.exit_group(0);

    const command: ?Command = for (commands) |c| {
        if (mem.eql(u8, c.name, args[0])) break c;
    } else if (mem.eql(u8, args[0], "exit")) commands[commands.len - 1] else null;

    if (command) |c| if (c.in_shell) return c.run(args[1..]);

    const pid = linux.fork();
    if (!ok("fork", pid)) return;
    if (pid == 0) {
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
    for ([_][]const u8{ "/bin/", "/sbin/" }) |dir| {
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
    const dir = if (args.len > 0) args[0] else "/";
    _ = ok(dir, linux.chdir(dir));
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
    _ = linux.mkdir("/run", 0o755);
    _ = linux.mkdir("/run/dbus", 0o755);
    _ = linux.mkdir("/tmp/xdg-runtime", 0o700);
    _ = linux.unlink("/run/dbus/system_bus_socket");
    _ = linux.unlink("/tmp/desktop-session.sock");

    const broker_pid = linux.fork();
    if (!ok("fork", broker_pid)) return;
    if (broker_pid == 0) {
        const argv = [_:null]?[*:0]const u8{"/bin/dbus-broker"};
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin:/sbin", "HOME=/" };
        _ = ok("/bin/dbus-broker", linux.execve("/bin/dbus-broker", &argv, &envp));
        linux.exit_group(1);
    }
    defer {
        _ = linux.kill(@intCast(broker_pid), .TERM);
        var st: i32 = 0;
        _ = linux.waitpid(@intCast(broker_pid), &st, 0);
    }

    var ready = false;
    var i: usize = 0;
    while (i < 100) : (i += 1) {
        var st1: linux.Statx = undefined;
        var st2: linux.Statx = undefined;
        const ok1 = linux.errno(linux.statx(linux.AT.FDCWD, "/run/dbus/system_bus_socket", 0, .{ .TYPE = true }, &st1)) == .SUCCESS;
        const ok2 = linux.errno(linux.statx(linux.AT.FDCWD, "/tmp/desktop-session.sock", 0, .{ .TYPE = true }, &st2)) == .SUCCESS;
        if (ok1 and ok2) {
            ready = true;
            break;
        }
        const ts: linux.timespec = .{ .sec = 0, .nsec = 20_000_000 };
        _ = linux.nanosleep(&ts, null);
    }
    if (!ready) {
        print("desktop: dbus-broker did not start\n", .{});
        return;
    }

    const wallpaper: [:0]const u8 = if (args.len > 0) args[0] else "/usr/share/wallpaper.png";
    const child = linux.fork();
    if (!ok("fork", child)) return;
    if (child == 0) {
        const argv = [_:null]?[*:0]const u8{ "/bin/desktop-zig", "compositor", wallpaper.ptr };
        const envp = [_:null]?[*:0]const u8{
            "PATH=/bin:/sbin",
            "HOME=/",
            "SHELL=/bin/sh",
            "TERM=vt100",
            "XDG_RUNTIME_DIR=/tmp/xdg-runtime",
            "DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/desktop-session.sock",
            "DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket",
            "XDG_SESSION_ID=1",
            "XDG_CURRENT_DESKTOP=desktop:wlroots",
            "XDG_SESSION_DESKTOP=desktop",
            "XDG_SESSION_TYPE=wayland",
        };
        _ = ok("/bin/desktop-zig", linux.execve("/bin/desktop-zig", &argv, &envp));
        linux.exit_group(1);
    }
    while (true) {
        var status: i32 = 0;
        const done = linux.waitpid(@intCast(child), &status, 0);
        switch (linux.errno(done)) {
            .SUCCESS => break,
            .INTR => continue,
            else => break,
        }
    }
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
