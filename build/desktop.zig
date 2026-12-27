const std = @import("std");
const Build = std.Build;
const LazyPath = Build.LazyPath;

pub const File = struct { []const u8, LazyPath };
pub const Symlink = struct { []const u8, []const u8 };

const deps = @import("../build.zig.zon").dependencies;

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
    editor: *Build.Step.Compile,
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

/// The apps leave their icon out of `.paths`, so it is missing from the fetched
/// package. Download it from the commit that build.zig.zon pins.
fn fetchIcon(b: *Build, kbtool: *Build.Step.Compile, repo: []const u8, dep_url: []const u8, sha256: []const u8) LazyPath {
    const commit = dep_url[std.mem.indexOfScalar(u8, dep_url, '#').? + 1 ..];
    const cmd = b.addRunArtifact(kbtool);
    cmd.setName(b.fmt("fetch {s}.svg", .{repo}));
    cmd.addArg("fetch");
    const icon = cmd.addOutputFileArg2(b.fmt("{s}.svg", .{repo}), .{});
    cmd.addArgs(&.{ b.fmt("https://raw.githubusercontent.com/kirillrdy/{s}/{s}/{s}.svg", .{ repo, commit, repo }), sha256 });
    return icon;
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

    var wayland_mods: [2]*Build.Module = undefined;
    for ([_]struct { bool, []const u8, []const u8, *Build.Module }{
        .{ false, "wayland-client.zig", "wayland-wire", wire },
        .{ true, "wayland-server.zig", "wayland-server-wire", wire_server },
    }, 0..) |cfg, idx| {
        const cmd = b.addRunArtifact(wayland_gen);
        if (cfg[0]) cmd.addArg("--server");
        const src = cmd.addOutputFileArg(cfg[1]);
        cmd.addFileArg(wayland.path("protocol/wayland.xml"));
        for (wayland_protocol_files) |p| cmd.addFileArg(wp.path(p));
        for (wlr_protocol_files) |p| cmd.addFileArg(wlr.path(p));
        wayland_mods[idx] = b.createModule(.{ .root_source_file = src, .target = target, .optimize = optimize });
        wayland_mods[idx].addImport(cfg[2], cfg[3]);
    }
    const wayland_client = wayland_mods[0];
    const wayland_server = wayland_mods[1];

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

    const editor = b.dependency("editor_zig", .{
        .target = target,
        .optimize = .fast,
    }).artifact("zvi");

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
    const browser_desktop = assets.add("browser-zig.desktop",
        \\[Desktop Entry]
        \\Type=Application
        \\Name=Browser
        \\Comment=Browse the web
        \\Exec=/bin/browser
        \\Icon=browser
        \\Categories=Network;WebBrowser;
        \\
    );
    const editor_desktop = assets.add("zvi.desktop",
        \\[Desktop Entry]
        \\Type=Application
        \\Name=Editor
        \\Comment=Edit text files
        \\Exec=/bin/zvi --gui %f
        \\Icon=editor
        \\Categories=Utility;TextEditor;
        \\MimeType=text/plain;
        \\
    );
    const terminal_icon = fetchIcon(b, kbtool, "terminal-zig", deps.terminal_zig.url, "b9d399e80824252616bab33965d58724b082219b69a5c1b28ba6a38d079db3b1");
    const browser_icon = fetchIcon(b, kbtool, "browser-zig", deps.browser_zig.url, "612508e5a9d926e7b92b6675884b1c6776156c483dabb7198bec9acd47f99be2");
    const editor_icon = fetchIcon(b, kbtool, "editor-zig", deps.editor_zig.url, "25d0faaccb30f71bf302a08b81586d679871cc9d0013ae734e03218027754f78");

    var list: std.ArrayList(File) = .empty;
    list.appendSlice(b.allocator, &.{
        .{ "/bin/desktop-zig", exe.getEmittedBin() },
        .{ "/bin/dbus-broker", dbus_broker.getEmittedBin() },
        .{ "/bin/terminal", terminal.getEmittedBin() },
        .{ "/bin/browser", browser.getEmittedBin() },
        .{ "/bin/zvi", editor.getEmittedBin() },
        .{ "/usr/share/wallpaper.png", wallpaper },
        .{ "/usr/share/applications/terminal.desktop", terminal_desktop },
        .{ "/usr/share/applications/browser-zig.desktop", browser_desktop },
        .{ "/usr/share/applications/zvi.desktop", editor_desktop },
        .{ "/usr/share/icons/hicolor/scalable/apps/terminal.svg", terminal_icon },
        .{ "/usr/share/icons/hicolor/scalable/apps/browser.svg", browser_icon },
        .{ "/usr/share/icons/hicolor/scalable/apps/editor.svg", editor_icon },
        .{ "/etc/ssl/certs/ca-certificates.crt", ca_bundle },
    }) catch @panic("OOM");
    for (font_files) |f| list.append(b.allocator, .{ f[1], fonts.path(f[0]) }) catch @panic("OOM");
    for (liberation_font_files) |name| list.append(b.allocator, .{
        b.fmt("/usr/share/fonts/Liberation/{s}", .{name}), liberation.path(name),
    }) catch @panic("OOM");
    for (icon_files) |name| list.append(b.allocator, .{
        b.fmt("/usr/share/icons/hicolor/scalable/status/{s}", .{name}), src_root.path(b, b.fmt("desktop-icons/{s}", .{name})),
    }) catch @panic("OOM");

    const symlinks = b.allocator.dupe(Symlink, &.{
        .{ "/bin/sh", "/init" },
    }) catch @panic("OOM");

    return .{
        .exe = exe,
        .dbus = dbus_broker,
        .terminal = terminal,
        .browser = browser,
        .editor = editor,
        .files = list.items,
        .symlinks = symlinks,
    };
}
