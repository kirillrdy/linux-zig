# linux-zig

Linux 7.4 (`x86_64`) and a self-hosted live image built entirely with `zig build` (Zig 0.17.1) using Zig's bundled Clang and LLD. Only requires Zig, `sh`, `awk`, and `sed` — no make, gcc, binutils, flex, bison, perl, or openssl.

## Usage

```sh
zig build             # kernel + modules -> zig-out/boot/, zig-out/lib/modules/
zig build run         # build QEMU (or pass -Dqemu=...) and boot into shell
zig build usb         # bootable UEFI USB image -> zig-out/usb.img
zig build desktop     # static desktop-zig, dbus-broker, terminal, browser, zvi
zig build defconfig   # write .config (one is included); also olddefconfig/oldconfig/allnoconfig
```

Run `zig build --help` for options (`-Dqemu=`, `-Ddisplay=`, `-Dappend=`).

## Guest Environment

Boots into a shell as `user` (UID 1000) with DHCP and `dbus-broker` running. Bundles static `desktop-zig` (software Vulkan), `terminal-zig`, `browser-zig`, `editor-zig` (`zvi`), `zig` 0.17.1, and `git` 2.98.0.

The root filesystem is a read-only EROFS image: a virtio disk in QEMU, the second partition on USB (keep the stick plugged in). `/home`, `/root`, `/run` and `/tmp` are in RAM. The only initrd is the Wi-Fi firmware on USB.

- `desktop` — start the Wayland compositor (in QEMU, connect VNC to `127.0.0.1:5900`, or pass `-Dqemu=/path/to/qemu -Ddisplay=gtk`)
- `sudo <cmd>` — privileged commands (`wifi`, `dhcp`, `mount`, `poweroff`, `reboot`)
- `exit` / Ctrl-D ends the VM; Ctrl-A X kills QEMU

## USB Stick

UEFI `x86_64` image (disable Secure Boot; Wi-Fi supports open/WPA2 on Intel BE201):

```sh
sudo dd if=zig-out/usb.img of=/dev/sdX bs=4M conv=fsync status=progress
```

## Limits

- `x86_64` and gzip compression only.
- Unsupported (rejected): LTO, Rust, BTF, module signing, `MODVERSIONS`, Xen, embedded certs/initramfs.
- Config or generated-header changes rebuild everything; check-only Kbuild targets are skipped.
