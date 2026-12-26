# Linux, built by `zig build`

Builds Linux 7.4 for x86_64 with the Zig build system in place of Kbuild, and
with the clang and LLD inside Zig 0.17.1 as the only compiler and linker.

    zig build defconfig   # write .config (one is already included)
    zig build             # kernel and modules in zig-out/
    zig build run         # boot it in QEMU into a small shell
    zig build desktop     # static desktop-zig, dbus-broker, terminal and browser

`run` first builds QEMU (below); `-Dqemu=/path/to/it` uses another one, and
`-Ddisplay=` picks the QEMU display (default `vnc=127.0.0.1:0`, or `none`).
PID 1 mounts the base filesystems, starts background DHCP and `dbus-broker`,
and drops privileges into an interactive shell as `user` (UID 1000, configurable
with `-Duser=`). Use `sudo` for privileged commands (`wifi`, `dhcp`, `mount`,
`poweroff`, `reboot`). Type `help` in the shell, or `desktop` to start
`desktop-zig`. `exit` or Ctrl-D ends the VM, and Ctrl-A X kills QEMU.

The first build downloads the sources of the kernel, elfutils, wpa_supplicant,
libnl, `desktop-zig`, `terminal-zig`, `browser-zig`, Wayland protocols,
libxkbcommon, Vulkan headers, Adwaita/Liberation fonts, `git`, `zlib`, and the
static Linux x86_64 Zig 0.17.1 toolchain, pinned by hash in `build.zig.zon`.
Besides Zig it needs `sh`, `awk` and `sed`. It does not need make, gcc,
binutils, flex, bison, bc, perl, openssl or libelf.

`zig build` installs:

- `zig-out/boot/`: `bzImage`, `vmlinux`, `System.map`, `config`, `Module.symvers`
- `zig-out/lib/modules/7.4.0/`: the modules

## Configuration

Edit `.config`, then run `zig build olddefconfig`. `oldconfig` and `allnoconfig`
exist too. `zig build --help` lists the options, such as `-Dconfig=`,
`-Dsource=` for another kernel tree, and `-Dtimestamp=`, which is fixed by
default so that builds are reproducible.

## USB stick

`zig build usb` writes `zig-out/usb.img`, which boots into the same shell on
x86_64 machines with UEFI. The first target is the ThinkPad X1 Carbon Gen 13.
Copy it to a stick, which erases everything on it. Check the name with `lsblk`:

    sudo dd if=zig-out/usb.img of=/dev/sdX bs=4M conv=fsync status=progress

Nothing is signed, so turn off Secure Boot in the firmware setup (F1 on a
ThinkPad), then choose the stick in the boot menu (F12).

The kernel command line is `CMDLINE.TXT` on the stick; `-Dappend=` adds to it.
The display is the firmware's framebuffer, without a GPU driver. To keep the
kernel log, save it to the stick (`ls /sys/block` shows its name):

    mkdir /mnt
    mount vfat /mnt /dev/sda1
    dmesg > /mnt/dmesg.txt
    poweroff

`tools/usbimage.zig` writes the partition table and FAT32 file system, and
`tools/usbloader.zig` is the boot loader that hands the kernel its initrd.

### Wi-Fi

    sudo wifi              # list networks
    sudo wifi "Name"       # join one; asks for the password
    sudo ping example.com

This works with open and WPA2 networks, including those that offer both WPA2 and
WPA3. WPA3 only and enterprise networks do not work. The image has a driver and
firmware for the Intel BE201 only. `wifi` runs wpa_supplicant, which logs to
`/tmp/wifi.log`, and gets an address with DHCP. Nothing is saved to the stick.

### Desktop

    desktop             # start desktop-zig with the bundled wallpaper
    desktop /path.png   # start desktop-zig with another image

`desktop` runs `desktop-zig compositor` as the current user (UID 1000) against
the root `tools/dbus.zig` broker started at boot (which handles
`org.freedesktop.login1` DRM and evdev device opens). Because the image carries no
GPU driver or Mesa, `tools/softvk.zig` links a static Vulkan 1.3 software
rasterizer directly into `desktop-zig` and draws into DRM dumb buffers
(`efidrm` on UEFI hardware, `virtio-gpu` in QEMU).

`terminal-zig` (`/bin/terminal`, also linked as `/bin/ghostty` for
`Super+Return`) and `browser-zig` (`/bin/browser`, with Mozilla CA root
certificates at `/etc/ssl/certs/ca-certificates.crt`) are bundled with
`.desktop` entries in `/usr/share/applications/` so both appear in the desktop
overview launcher. Inside `terminal`, `/bin/sh` runs `tools/init.zig` in
non-PID-1 shell mode on a PTY. The static Zig 0.17.1 compiler (`/usr/bin/zig`,
linked at `/bin/zig`, with standard library in `/usr/lib/zig`) and static `git`
2.56.1 (`/usr/bin/git`, linked at `/bin/git`, with pure-Zig Smart HTTP/HTTPS
remote helper `tools/git-remote-https.zig`) are included in the initrd for
cloning, building, and running Zig and C programs directly inside the guest.

In `zig build run`, connect a VNC viewer to `127.0.0.1:5900` (or pass
`-Dqemu=/path/to/qemu -Ddisplay=gtk`).

## How it works

- `build/make.zig` evaluates makefiles; `build/kbuild.zig` uses it to walk the
  kernel's own ones and collect every object with its flags.
- `build.zig` turns those into build steps and adds what Kbuild does with custom
  rules: generated headers, host tools, vDSO, real mode code, kallsyms, bzImage.
- `tools/kbtool.zig` replaces nm, objcopy, strip, gzip and some kernel scripts.
- `build/wpa.zig` builds wpa_supplicant and libnl for the USB image, and
  `tools/net.zig` is the network part of the shell, `tools/init.zig`.
- `build/desktop.zig` builds static `desktop-zig`, `terminal-zig` and
  `browser-zig` from the pinned repositories with `tools/softvk.zig`,
  `tools/dbus.zig`, `build/us.xkb` and Adwaita fonts.
- `build/git.zig` builds static `git` 2.56.1 (with `zlib` and
  `tools/gitgen.zig`) and `tools/git-remote-https.zig` for Smart HTTP/HTTPS
  cloning, fetching, and pushing without libcurl or OpenSSL.
- `tools/kconfig.zig` parses Kconfig files, which the kernel does with flex and
  bison. The rest of Kconfig is the kernel's own code.

## QEMU

`qemu/` is a package of its own that builds a static `qemu-system-x86_64` 11.2.0
with glib, pcre2, pixman, libslirp and zlib. `zig build qemu` builds it from
here, and in `qemu/`:

    zig build run -- -M q35 -nographic ...

It has KVM, TCG, VNC, user networking (slirp) and all default x86 devices, but
no local graphical window or audio. QEMU describes its build in Meson and generates
code with Python. `qemu/generate/` is a Zig version of those generators, and
`qemu/sources.zon` and `qemu/generate/config.zon` hold what Meson decides for this
configuration. `qemu/regenerate.sh` recreates the last two, with Python and Meson.

## Limits

- x86_64 and gzip compression only.
- These are rejected with a message: LTO, Rust, BTF, module signing,
  MODVERSIONS, Xen, embedded certificates or initramfs sources.
- Changing an option or a generated header recompiles everything; Kbuild tracks
  options per file.
- Kbuild steps that only check the source, such as checksyscalls, are skipped.
