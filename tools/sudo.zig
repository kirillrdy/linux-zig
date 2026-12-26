//! Minimal setuid-root helper for running privileged commands from the user shell.

const std = @import("std");
const linux = std.os.linux;

pub fn main(init: std.process.Init.Minimal) void {
    const uid = linux.getuid();
    if (uid != 0 and uid != 1000) {
        const msg = "sudo: not allowed\n";
        _ = linux.write(2, msg, msg.len);
        linux.exit_group(1);
    }

    if (linux.errno(linux.setresgid(0, 0, 0)) != .SUCCESS or
        linux.errno(linux.setresuid(0, 0, 0)) != .SUCCESS)
    {
        const msg = "sudo: cannot gain root privileges\n";
        _ = linux.write(2, msg, msg.len);
        linux.exit_group(1);
    }

    var argv: [36]?[*:0]const u8 = @splat(null);
    var count: usize = 0;
    argv[count] = "/init";
    count += 1;

    var it = init.args.iterate();
    _ = it.skip(); // argv[0]
    var has_cmd = false;
    while (it.next()) |arg| {
        if (!has_cmd) {
            argv[count] = "--exec";
            count += 1;
            has_cmd = true;
        }
        if (count >= argv.len - 1) {
            const msg = "sudo: too many arguments\n";
            _ = linux.write(2, msg, msg.len);
            linux.exit_group(1);
        }
        argv[count] = arg.ptr;
        count += 1;
    }

    const envp = init.environ.block.slice.ptr;
    _ = linux.execve("/init", argv[0..count :null], envp);
    const msg = "sudo: exec /init failed\n";
    _ = linux.write(2, msg, msg.len);
    linux.exit_group(1);
}
