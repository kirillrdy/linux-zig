# Linux, built by `zig build`

Builds Linux 7.4 for x86_64 with the Zig build system in place of Kbuild, and
with the clang and LLD inside Zig 0.17.1 as the only compiler and linker.

    zig build defconfig   # write .config (one is already included)
    zig build             # kernel and modules in zig-out/
    zig build run         # boot it in QEMU into a small shell

`run` first builds QEMU (below); `-Dqemu=/path/to/it` uses another one. The shell
is `tools/init.zig`; type `help` in it. `poweroff` or Ctrl-D ends the VM, and
Ctrl-A X kills QEMU.

The first build downloads the kernel and elfutils sources, pinned by hash in
`build.zig.zon`. Besides Zig it needs `sh`, `awk` and `sed`. It does not need
make, gcc, binutils, flex, bison, bc, perl, openssl or libelf.

`zig build` installs:

- `zig-out/boot/`: `bzImage`, `vmlinux`, `System.map`, `config`, `Module.symvers`
- `zig-out/lib/modules/7.4.0/`: the modules

## Configuration

Edit `.config`, then run `zig build olddefconfig`. `oldconfig` and `allnoconfig`
exist too. `zig build --help` lists the options, such as `-Dconfig=`,
`-Dsource=` for another kernel tree, and `-Dtimestamp=`, which is fixed by
default so that builds are reproducible.

## How it works

- `build/make.zig` evaluates makefiles; `build/kbuild.zig` uses it to walk the
  kernel's own ones and collect every object with its flags.
- `build.zig` turns those into build steps and adds what Kbuild does with custom
  rules: generated headers, host tools, vDSO, real mode code, kallsyms, bzImage.
- `tools/kbtool.zig` replaces nm, objcopy, strip, gzip and some kernel scripts.
- `kconfig/` holds flex and bison output for the kernel's Kconfig parser.

## QEMU

`qemu/` is a package of its own that builds a static `qemu-system-x86_64` 11.2.0
with glib, pcre2 and zlib. `zig build qemu` builds it from here, and in `qemu/`:

    zig build run -- -M q35 -nographic ...

It has KVM, TCG and all default x86 devices, but no graphical display, VNC,
audio or user networking (slirp). QEMU describes its build in Meson and generates
code with Python, so `qemu/sources.zon` and `qemu/generated/` hold the result of
both for this configuration. `qemu/regenerate.sh` recreates them.

## Limits

- x86_64 and gzip compression only.
- These are rejected with a message: LTO, Rust, BTF, module signing,
  MODVERSIONS, Xen, embedded certificates or initramfs sources.
- Changing an option or a generated header recompiles everything; Kbuild tracks
  options per file.
- Kbuild steps that only check the source, such as checksyscalls, are skipped.
