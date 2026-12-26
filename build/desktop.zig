//! Builds a static desktop-zig compositor and shell for the initrd.
//!
//! All protocol bindings, keysym tables and Vulkan headers are generated from
//! pinned dependencies, and tools/softvk.zig supplies a static Vulkan 1.3
//! software rasterizer so the binary needs no shared libraries or GPU driver.

const std = @import("std");
const Build = std.Build;
const LazyPath = Build.LazyPath;

pub const File = struct { []const u8, LazyPath };
pub const Symlink = struct { []const u8, []const u8 };

const ca_bundle_url = "https://curl.se/ca/cacert-2026-12-03.pem";
const ca_bundle_sha256 = "e356a5219f234da64b8589947e3a6f1ed9fc0906358c8d354d804bf3c0ff2f12";

const wayland_protocol_files = [_][]const u8{
    "unstable/xdg-output/xdg-output-unstable-v1.xml",
    "stable/xdg-shell/xdg-shell.xml",
    "stable/viewporter/viewporter.xml",
    "stable/linux-dmabuf/linux-dmabuf-v1.xml",
    "staging/linux-drm-syncobj/linux-drm-syncobj-v1.xml",
    "staging/fractional-scale/fractional-scale-v1.xml",
    "unstable/xdg-decoration/xdg-decoration-unstable-v1.xml",
    "staging/ext-image-capture-source/ext-image-capture-source-v1.xml",
    "staging/ext-image-copy-capture/ext-image-copy-capture-v1.xml",
    "unstable/primary-selection/primary-selection-unstable-v1.xml",
    "staging/single-pixel-buffer/single-pixel-buffer-v1.xml",
    "staging/xdg-activation/xdg-activation-v1.xml",
    "staging/cursor-shape/cursor-shape-v1.xml",
    "unstable/idle-inhibit/idle-inhibit-unstable-v1.xml",
};

const wlr_protocol_files = [_][]const u8{
    "unstable/wlr-layer-shell-unstable-v1.xml",
    "unstable/wlr-data-control-unstable-v1.xml",
    "unstable/wlr-virtual-pointer-unstable-v1.xml",
    "unstable/wlr-output-management-unstable-v1.xml",
};

const font_files = [_][2][]const u8{
    .{ "sans/AdwaitaSans-Regular.ttf", "/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf" },
    .{ "sans/AdwaitaSans-Italic.ttf", "/usr/share/fonts/Adwaita/AdwaitaSans-Italic.ttf" },
    .{ "mono/AdwaitaMono-Regular.ttf", "/usr/share/fonts/Adwaita/AdwaitaMono-Regular.ttf" },
    .{ "mono/AdwaitaMono-Italic.ttf", "/usr/share/fonts/Adwaita/AdwaitaMono-Italic.ttf" },
    .{ "mono/AdwaitaMono-Bold.ttf", "/usr/share/fonts/Adwaita/AdwaitaMono-Bold.ttf" },
    .{ "mono/AdwaitaMono-BoldItalic.ttf", "/usr/share/fonts/Adwaita/AdwaitaMono-BoldItalic.ttf" },
};

const liberation_font_files = [_][]const u8{
    "LiberationSans-Regular.ttf",
    "LiberationSans-Bold.ttf",
    "LiberationSans-Italic.ttf",
    "LiberationSans-BoldItalic.ttf",
    "LiberationSerif-Regular.ttf",
    "LiberationSerif-Bold.ttf",
    "LiberationSerif-Italic.ttf",
    "LiberationSerif-BoldItalic.ttf",
    "LiberationMono-Regular.ttf",
    "LiberationMono-Bold.ttf",
    "LiberationMono-Italic.ttf",
    "LiberationMono-BoldItalic.ttf",
};

const icon_files = [_][]const u8{
    "antigravity-usage-symbolic.svg",
    "claude-usage-symbolic.svg",
    "file-chooser-folder-search-symbolic.svg",
    "file-chooser-options-symbolic.svg",
    "screenshooter-symbolic.svg",
};

pub const Bundle = struct {
    exe: *Build.Step.Compile,
    dbus: *Build.Step.Compile,
    terminal: *Build.Step.Compile,
    browser: *Build.Step.Compile,
    files: []const File,
    symlinks: []const Symlink,
};

fn depRoot(b: *Build, name: []const u8) LazyPath {
    for (b.available_deps) |d| {
        if (std.mem.eql(u8, d[0], name)) {
            const entry = Build.package_map.get(d[1]).?;
            return .{ .cwd_relative = entry.build_root };
        }
    }
    std.debug.panic("missing dependency '{s}'", .{name});
}

pub fn build(b: *Build, target: Build.ResolvedTarget, kbtool: *Build.Step.Compile) Bundle {
    const src_root = depRoot(b, "desktop_zig");
    const wayland = b.dependency("wayland", .{});
    const wp = b.dependency("wayland_protocols", .{});
    const wlr = b.dependency("wlr_protocols", .{});
    const xkb = b.dependency("libxkbcommon", .{});
    const vk_headers = b.dependency("vulkan_headers", .{});
    const fonts = b.dependency("adwaita_fonts", .{});
    const liberation = b.dependency("liberation_fonts", .{});

    const optimize: std.builtin.OptimizeMode = .safe;

    const loop = b.createModule(.{
        .root_source_file = src_root.path(b, "desktop-loop.zig"),
        .target = target,
        .optimize = optimize,
    });
    const xml = b.createModule(.{
        .root_source_file = src_root.path(b, "desktop-xml.zig"),
    });
    const wire = b.createModule(.{
        .root_source_file = src_root.path(b, "desktop-wire.zig"),
        .target = target,
        .optimize = optimize,
    });
    wire.addImport("desktop-loop", loop);
    const wire_server = b.createModule(.{
        .root_source_file = src_root.path(b, "desktop-wire-server.zig"),
        .target = target,
        .optimize = optimize,
    });
    wire_server.addImport("desktop-loop", loop);
    wire_server.addImport("wayland-wire", wire);

    const wayland_gen = b.addExecutable(.{
        .name = "wayland-zig",
        .root_module = b.createModule(.{
            .root_source_file = src_root.path(b, "tools/wayland-zig.zig"),
            .target = b.graph.host,
            .optimize = .fast,
        }),
    });
    wayland_gen.root_module.addImport("xml", xml);

    const client_cmd = b.addRunArtifact(wayland_gen);
    const client_src = client_cmd.addOutputFileArg("wayland-client.zig");
    client_cmd.addFileArg(wayland.path("protocol/wayland.xml"));
    for (wayland_protocol_files) |p| client_cmd.addFileArg(wp.path(p));
    for (wlr_protocol_files) |p| client_cmd.addFileArg(wlr.path(p));
    const wayland_client = b.createModule(.{
        .root_source_file = client_src,
        .target = target,
        .optimize = optimize,
    });
    wayland_client.addImport("wayland-wire", wire);

    const server_cmd = b.addRunArtifact(wayland_gen);
    server_cmd.addArg("--server");
    const server_src = server_cmd.addOutputFileArg("wayland-server.zig");
    server_cmd.addFileArg(wayland.path("protocol/wayland.xml"));
    for (wayland_protocol_files) |p| server_cmd.addFileArg(wp.path(p));
    for (wlr_protocol_files) |p| server_cmd.addFileArg(wlr.path(p));
    const wayland_server = b.createModule(.{
        .root_source_file = server_src,
        .target = target,
        .optimize = optimize,
    });
    wayland_server.addImport("wayland-server-wire", wire_server);

    const keysym_gen = b.addExecutable(.{
        .name = "keysym-tables",
        .root_module = b.createModule(.{
            .root_source_file = src_root.path(b, "tools/keysym-tables.zig"),
            .target = b.graph.host,
            .optimize = .fast,
        }),
    });
    const keysym_cmd = b.addRunArtifact(keysym_gen);
    const keysym_tables = b.createModule(.{
        .root_source_file = keysym_cmd.addOutputFileArg("keysym-tables.zig"),
        .target = target,
        .optimize = optimize,
    });
    keysym_cmd.addFileArg(xkb.path("include/xkbcommon/xkbcommon-keysyms.h"));

    const dbus_mod = b.createModule(.{
        .root_source_file = src_root.path(b, "desktop-dbus.zig"),
        .target = target,
        .optimize = optimize,
    });
    dbus_mod.addImport("desktop-loop", loop);
    dbus_mod.addImport("xml", xml);

    const keymap_files = b.addWriteFiles();
    _ = keymap_files.addCopyFile(b.path("build/us.xkb"), "us.xkb");
    const default_keymap = b.createModule(.{
        .root_source_file = keymap_files.add("default-keymap.zig", "pub const text = @embedFile(\"us.xkb\");\n"),
    });

    const vk_header = b.addWriteFiles().add("vulkan.h", "#include <vulkan/vulkan_core.h>\n");
    const vk_c = b.addTranslateC(.{
        .root_source_file = vk_header,
        .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl, .cpu_model = .baseline }),
        .optimize = optimize,
    });
    vk_c.addIncludePath(vk_headers.path("include"));
    const vk_mod = b.createModule(.{
        .root_source_file = vk_c.getOutput(),
        .target = target,
        .optimize = optimize,
    });

    const softvk_mod = b.createModule(.{
        .root_source_file = b.path("tools/softvk.zig"),
        .target = target,
        .optimize = .fast,
    });
    softvk_mod.addImport("vulkan", vk_mod);
    const softvk = b.addObject(.{ .name = "softvk", .root_module = softvk_mod });

    const options = b.addOptions();
    options.addOption(bool, "integration_tests", false);
    options.addOption([]const u8, "SOUND_FILE", "");
    options.addOption(?[]const u8, "DATA_DIRS", "/usr/share");
    options.addOption(?[]const u8, "EMOJI_FONT", null);
    options.addOption(?[]const u8, "FONT_DIR", "/usr/share/fonts/Adwaita");
    options.addOption(?[]const u8, "XLOCALE_DIR", null);

    const spv_stub = b.addWriteFiles();
    const vert_spv = spv_stub.add("desktop-vulkan.vert.spv", "\x03\x02\x23\x07");
    const frag_spv = spv_stub.add("desktop-vulkan.frag.spv", "\x03\x02\x23\x07");

    const desktop = b.createModule(.{
        .root_source_file = src_root.path(b, "desktop-zig.zig"),
        .target = target,
        .optimize = optimize,
        .strip = true,
    });
    desktop.addImport("desktop-loop", loop);
    desktop.addImport("wayland-wire", wire);
    desktop.addImport("wayland-client", wayland_client);
    desktop.addImport("wayland-server-wire", wire_server);
    desktop.addImport("wayland-server", wayland_server);
    desktop.addImport("default-keymap", default_keymap);
    desktop.addImport("keysym-tables", keysym_tables);
    desktop.addImport("dbus", dbus_mod);
    desktop.addImport("vulkan", vk_mod);
    desktop.addOptions("options", options);
    desktop.addAnonymousImport("desktop-vulkan.vert.spv", .{ .root_source_file = vert_spv });
    desktop.addAnonymousImport("desktop-vulkan.frag.spv", .{ .root_source_file = frag_spv });
    desktop.addObject(softvk);

    const exe = b.addExecutable(.{
        .name = "desktop-zig",
        .root_module = desktop,
        .linkage = .static,
    });

    const dbus_broker = b.addExecutable(.{
        .name = "dbus-broker",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/dbus.zig"),
            .target = target,
            .optimize = .small,
            .strip = true,
        }),
        .linkage = .static,
    });

    const terminal = b.dependency("terminal_zig", .{
        .target = target,
        .optimize = .fast,
    }).artifact("terminal");

    const browser = b.dependency("browser_zig", .{
        .target = target,
        .optimize = .fast,
    }).artifact("browser");

    const wallpaper_gen = b.addExecutable(.{
        .name = "wallpaper",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/wallpaper.zig"),
            .target = b.graph.host,
            .optimize = .fast,
        }),
    });
    const wallpaper_cmd = b.addRunArtifact(wallpaper_gen);
    const wallpaper = wallpaper_cmd.addOutputFileArg("wallpaper.png");

    const fetch_ca = b.addRunArtifact(kbtool);
    fetch_ca.setName("fetch cacert.pem");
    fetch_ca.addArg("fetch");
    const ca_bundle = fetch_ca.addOutputFileArg2("ca-certificates.crt", .{});
    fetch_ca.addArgs(&.{ ca_bundle_url, ca_bundle_sha256 });

    const assets = b.addWriteFiles();
    const terminal_desktop = assets.add("terminal.desktop",
        \\[Desktop Entry]
        \\Type=Application
        \\Name=Terminal
        \\Comment=Run shell commands
        \\Exec=/bin/terminal
        \\Icon=terminal
        \\Categories=System;TerminalEmulator;
        \\
    );
    const browser_desktop = assets.add("browser.desktop",
        \\[Desktop Entry]
        \\Type=Application
        \\Name=Browser
        \\Comment=Browse the web
        \\Exec=/bin/browser
        \\Icon=browser
        \\Categories=Network;WebBrowser;
        \\
    );
    const terminal_icon = assets.add("terminal.svg",
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
        \\  <rect x="4" y="8" width="56" height="48" rx="8" fill="#1e222a" stroke="#4c566a" stroke-width="2"/>
        \\  <path d="M16 24l10 8-10 8" fill="none" stroke="#88c0d0" stroke-width="4" stroke-linecap="round" stroke-linejoin="round"/>
        \\  <line x1="30" y1="40" x2="46" y2="40" stroke="#eceff4" stroke-width="4" stroke-linecap="round"/>
        \\</svg>
        \\
    );
    const browser_icon = assets.add("browser.svg",
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
        \\  <circle cx="32" cy="32" r="26" fill="#2e5984" stroke="#88c0d0" stroke-width="2.5"/>
        \\  <ellipse cx="32" cy="32" rx="12" ry="26" fill="none" stroke="#d8dee9" stroke-width="2.5"/>
        \\  <line x1="6" y1="32" x2="58" y2="32" stroke="#d8dee9" stroke-width="2.5"/>
        \\  <path d="M10 20h44M10 44h44" fill="none" stroke="#d8dee9" stroke-width="2"/>
        \\</svg>
        \\
    );

    var list: std.ArrayList(File) = .empty;
    list.append(b.allocator, .{ "/bin/desktop-zig", exe.getEmittedBin() }) catch @panic("OOM");
    list.append(b.allocator, .{ "/bin/dbus-broker", dbus_broker.getEmittedBin() }) catch @panic("OOM");
    list.append(b.allocator, .{ "/bin/terminal", terminal.getEmittedBin() }) catch @panic("OOM");
    list.append(b.allocator, .{ "/bin/browser", browser.getEmittedBin() }) catch @panic("OOM");
    list.append(b.allocator, .{ "/usr/share/wallpaper.png", wallpaper }) catch @panic("OOM");
    list.append(b.allocator, .{ "/usr/share/applications/terminal.desktop", terminal_desktop }) catch @panic("OOM");
    list.append(b.allocator, .{ "/usr/share/applications/browser.desktop", browser_desktop }) catch @panic("OOM");
    list.append(b.allocator, .{ "/usr/share/icons/hicolor/scalable/apps/terminal.svg", terminal_icon }) catch @panic("OOM");
    list.append(b.allocator, .{ "/usr/share/icons/hicolor/scalable/apps/browser.svg", browser_icon }) catch @panic("OOM");
    list.append(b.allocator, .{ "/etc/ssl/certs/ca-certificates.crt", ca_bundle }) catch @panic("OOM");
    for (font_files) |f| {
        list.append(b.allocator, .{ f[1], fonts.path(f[0]) }) catch @panic("OOM");
    }
    for (liberation_font_files) |name| {
        list.append(b.allocator, .{
            b.fmt("/usr/share/fonts/Liberation/{s}", .{name}),
            liberation.path(name),
        }) catch @panic("OOM");
    }
    for (icon_files) |name| {
        list.append(b.allocator, .{
            b.fmt("/usr/share/icons/hicolor/scalable/status/{s}", .{name}),
            src_root.path(b, b.fmt("desktop-icons/{s}", .{name})),
        }) catch @panic("OOM");
    }

    const symlinks = b.allocator.dupe(Symlink, &.{
        .{ "/bin/sh", "/init" },
        .{ "/bin/ghostty", "/bin/terminal" },
    }) catch @panic("OOM");

    return .{
        .exe = exe,
        .dbus = dbus_broker,
        .terminal = terminal,
        .browser = browser,
        .files = list.items,
        .symlinks = symlinks,
    };
}
