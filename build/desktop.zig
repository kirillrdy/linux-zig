const std = @import("std");
const Build = std.Build;
const LazyPath = Build.LazyPath;

pub const File = struct { []const u8, LazyPath };
pub const Symlink = struct { []const u8, []const u8 };

const ca_bundle_url = "https://curl.se/ca/cacert-2026-12-03.pem";
const ca_bundle_sha256 = "e356a5219f234da64b8589947e3a6f1ed9fc0906358c8d354d804bf3c0ff2f12";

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

pub fn build(b: *Build, target: Build.ResolvedTarget, kbtool: *Build.Step.Compile) Bundle {
    const fonts = b.dependency("adwaita_fonts", .{});
    const liberation = b.dependency("liberation_fonts", .{});

    const desktop = b.dependency("desktop_zig", .{
        .target = target,
        .optimize = .safe,
        .@"vulkan-loader" = false,
        .@"data-dirs" = @as([]const u8, "/usr/share"),
        .keymap = b.path("build/us.xkb"),
    });
    const softvk = b.createModule(.{
        .root_source_file = b.path("tools/softvk.zig"),
        .target = target,
        .optimize = .fast,
    });
    softvk.addImport("vulkan", desktop.module("vulkan"));
    const exe = desktop.artifact("desktop-zig");
    exe.linkage = .static;
    exe.root_module.strip = true;
    exe.root_module.addObject(b.addObject(.{ .name = "softvk", .root_module = softvk }));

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

    const terminal_zig = b.dependency("terminal_zig", .{
        .target = target,
        .optimize = .fast,
    });
    const terminal = terminal_zig.artifact("terminal");

    const browser_zig = b.dependency("browser_zig", .{
        .target = target,
        .optimize = .fast,
    });
    const browser = browser_zig.artifact("browser");

    const editor_zig = b.dependency("editor_zig", .{
        .target = target,
        .optimize = .fast,
    });
    const editor = editor_zig.artifact("editor");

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
    const editor_desktop = assets.add("editor.desktop",
        \\[Desktop Entry]
        \\Type=Application
        \\Name=Editor
        \\Comment=Edit text files
        \\Exec=/bin/editor --gui %f
        \\Icon=editor
        \\Categories=Utility;TextEditor;
        \\MimeType=text/plain;
        \\
    );

    var list: std.ArrayList(File) = .empty;
    list.appendSlice(b.allocator, &.{
        .{ "/bin/desktop-zig", exe.getEmittedBin() },
        .{ "/bin/dbus-broker", dbus_broker.getEmittedBin() },
        .{ "/bin/terminal", terminal.getEmittedBin() },
        .{ "/bin/browser", browser.getEmittedBin() },
        .{ "/bin/editor", editor.getEmittedBin() },
        .{ "/usr/share/wallpaper.png", wallpaper },
        .{ "/usr/share/applications/terminal.desktop", terminal_desktop },
        .{ "/usr/share/applications/browser-zig.desktop", browser_desktop },
        .{ "/usr/share/applications/editor.desktop", editor_desktop },
        .{ "/usr/share/icons/hicolor/scalable/apps/terminal.svg", terminal_zig.path("terminal-zig.svg") },
        .{ "/usr/share/icons/hicolor/scalable/apps/browser.svg", browser_zig.path("browser-zig.svg") },
        .{ "/usr/share/icons/hicolor/scalable/apps/editor.svg", editor_zig.path("editor-zig.svg") },
        .{ "/etc/ssl/certs/ca-certificates.crt", ca_bundle },
    }) catch @panic("OOM");
    for (font_files) |f| list.append(b.allocator, .{ f[1], fonts.path(f[0]) }) catch @panic("OOM");
    for (liberation_font_files) |name| list.append(b.allocator, .{
        b.fmt("/usr/share/fonts/Liberation/{s}", .{name}), liberation.path(name),
    }) catch @panic("OOM");
    for (icon_files) |name| list.append(b.allocator, .{
        b.fmt("/usr/share/icons/hicolor/scalable/status/{s}", .{name}), desktop.path(b.fmt("desktop-icons/{s}", .{name})),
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
