//! Builds a static wpa_supplicant for WPA2 personal and open networks.
//!
//! The file list and macros are what its makefile selects for this .config:
//! CONFIG_DRIVER_NL80211, CONFIG_LIBNL32, CONFIG_CTRL_IFACE, CONFIG_IEEE80211AC,
//! AX and BE, CONFIG_NO_CONFIG_WRITE and CONFIG_NO_CONFIG_BLOBS, with
//! CONFIG_BACKEND=none, CONFIG_TLS=internal and CONFIG_INTERNAL_LIBTOMMATH.
//! WPA3 and enterprise networks would need a larger crypto library.

const std = @import("std");
const Build = std.Build;

pub fn build(b: *Build, target: Build.ResolvedTarget) *Build.Step.Compile {
    const wpa = b.dependency("wpa_supplicant", .{});
    const nl = b.dependency("libnl", .{});
    const mod = b.createModule(.{
        .target = target,
        .optimize = .small,
        .link_libc = true,
        .sanitize_c = .off,
        .strip = true,
    });

    const nl_config = b.addWriteFiles();
    _ = nl_config.add("config.h",
        \\#define HAVE_DECL_GETPROTOBYNAME_R 0
        \\#define HAVE_DECL_GETPROTOBYNUMBER_R 0
        \\#define HAVE_INTTYPES_H 1
        \\#define HAVE_STDINT_H 1
        \\#define HAVE_STRERROR_L 1
        \\#define HAVE_UNISTD_H 1
        \\#define NL_DEBUG 0
        \\#define PACKAGE_STRING "libnl"
        \\#define PACKAGE_VERSION "3.12.0"
        \\#define _GNU_SOURCE 1
        \\#define SYSCONFDIR "/etc/libnl"
        \\
    );
    const nl_lib = b.addLibrary(.{ .name = "nl", .root_module = b.createModule(.{
        .target = target,
        .optimize = .small,
        .link_libc = true,
        .sanitize_c = .off,
    }) });
    nl_lib.root_module.addIncludePath(nl_config.getDirectory());
    nl_lib.root_module.addIncludePath(nl.path("include/linux-private"));
    nl_lib.root_module.addIncludePath(nl.path("include"));
    nl_lib.root_module.addIncludePath(nl.path("lib"));
    nl_lib.root_module.addCSourceFiles(.{
        .root = nl.path("lib"),
        .files = &.{
            "addr.c",      "attr.c",    "cache.c",     "cache_mngr.c",  "cache_mngt.c",
            "data.c",      "error.c",   "handlers.c",  "hash.c",        "hashtable.c",
            "mpls.c",      "msg.c",     "nl.c",        "object.c",      "socket.c",
            "utils.c",     "version.c", "genl/ctrl.c", "genl/family.c", "genl/genl.c",
            "genl/mngt.c",
        },
        .flags = &.{ "-std=gnu11", "-w" },
    });

    mod.linkLibrary(nl_lib);
    mod.addIncludePath(nl.path("include"));
    mod.addIncludePath(wpa.path("src"));
    mod.addIncludePath(wpa.path("src/utils"));
    mod.addCSourceFiles(.{ .root = wpa.path("."), .files = &sources, .flags = &.{
        "-std=gnu11",
        "-w",
        "-DCONFIG_CRYPTO_INTERNAL",
        "-DCONFIG_CTRL_IFACE",
        "-DCONFIG_CTRL_IFACE_UNIX",
        "-DCONFIG_DRIVER_NL80211",
        "-DCONFIG_INTERNAL_LIBTOMMATH",
        "-DCONFIG_INTERNAL_SHA384",
        "-DCONFIG_INTERNAL_SHA512",
        "-DCONFIG_NO_CONFIG_BLOBS",
        "-DCONFIG_NO_CONFIG_WRITE",
        "-DCONFIG_SHA256",
        "-DCONFIG_SME",
    } });
    return b.addExecutable(.{ .name = "wpa_supplicant", .root_module = mod, .linkage = .static });
}

const sources = [_][]const u8{
    "src/common/ctrl_iface_common.c",
    "src/common/hw_features_common.c",
    "src/common/ieee802_11_common.c",
    "src/common/ptksa_cache.c",
    "src/common/wpa_common.c",
    "src/crypto/aes-internal.c",
    "src/crypto/aes-internal-dec.c",
    "src/crypto/aes-internal-enc.c",
    "src/crypto/aes-omac1.c",
    "src/crypto/aes-unwrap.c",
    "src/crypto/crypto_internal.c",
    "src/crypto/md5.c",
    "src/crypto/md5-internal.c",
    "src/crypto/random.c",
    "src/crypto/rc4.c",
    "src/crypto/sha1.c",
    "src/crypto/sha1-internal.c",
    "src/crypto/sha1-pbkdf2.c",
    "src/crypto/sha1-prf.c",
    "src/crypto/sha256.c",
    "src/crypto/sha256-internal.c",
    "src/crypto/sha256-prf.c",
    "src/crypto/sha384-internal.c",
    "src/crypto/sha512-internal.c",
    "src/crypto/tls_none.c",
    "src/drivers/driver_common.c",
    "src/drivers/driver_nl80211.c",
    "src/drivers/driver_nl80211_capa.c",
    "src/drivers/driver_nl80211_event.c",
    "src/drivers/driver_nl80211_monitor.c",
    "src/drivers/driver_nl80211_scan.c",
    "src/drivers/drivers.c",
    "src/drivers/linux_ioctl.c",
    "src/drivers/netlink.c",
    "src/drivers/rfkill.c",
    "src/l2_packet/l2_packet_linux.c",
    "src/rsn_supp/pmksa_cache.c",
    "src/rsn_supp/preauth.c",
    "src/rsn_supp/wpa.c",
    "src/rsn_supp/wpa_ie.c",
    "src/utils/bitfield.c",
    "src/utils/common.c",
    "src/utils/config.c",
    "src/utils/crc32.c",
    "src/utils/eloop.c",
    "src/utils/ip_addr.c",
    "src/utils/os_unix.c",
    "src/utils/radiotap.c",
    "src/utils/wpabuf.c",
    "src/utils/wpa_debug.c",
    "wpa_supplicant/bss.c",
    "wpa_supplicant/bssid_ignore.c",
    "wpa_supplicant/config.c",
    "wpa_supplicant/config_none.c",
    "wpa_supplicant/ctrl_iface.c",
    "wpa_supplicant/ctrl_iface_unix.c",
    "wpa_supplicant/eap_register.c",
    "wpa_supplicant/events.c",
    "wpa_supplicant/main.c",
    "wpa_supplicant/notify.c",
    "wpa_supplicant/op_classes.c",
    "wpa_supplicant/robust_av.c",
    "wpa_supplicant/rrm.c",
    "wpa_supplicant/scan.c",
    "wpa_supplicant/sme.c",
    "wpa_supplicant/twt.c",
    "wpa_supplicant/wmm_ac.c",
    "wpa_supplicant/wpas_glue.c",
    "wpa_supplicant/wpa_supplicant.c",
};
