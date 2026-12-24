//! What glib's Meson build makes: glibconfig.h and config.h, for 64-bit Linux, and
//! the output of tools/gen-visibility-macros.py.

const std = @import("std");
const mem = std.mem;
const common = @import("common.zig");
const Text = common.Text;
const fatal = common.fatal;
const config = @import("config.zig");

const variables: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "gint16", "short" },
    .{ "gint16_modifier", "\"h\"" },
    .{ "gint16_format", "\"hi\"" },
    .{ "guint16_format", "\"hu\"" },
    .{ "gint32", "int" },
    .{ "gint32_modifier", "\"\"" },
    .{ "gint32_format", "\"i\"" },
    .{ "guint32_format", "\"u\"" },
    .{ "glib_extension", "" },
    .{ "gint64", "long" },
    .{ "gint64_constant", "(val##L)" },
    .{ "guint64_constant", "(val##UL)" },
    .{ "gint64_modifier", "\"l\"" },
    .{ "gint64_format", "\"li\"" },
    .{ "guint64_format", "\"lu\"" },
    .{ "glib_void_p", "8" },
    .{ "glib_long", "8" },
    .{ "glib_size_t", "8" },
    .{ "glib_ssize_t", "8" },
    .{ "glib_size_type_define", "long" },
    .{ "gsize_modifier", "\"l\"" },
    .{ "gssize_modifier", "\"l\"" },
    .{ "gsize_format", "\"lu\"" },
    .{ "gssize_format", "\"li\"" },
    .{ "glib_msize_type", "LONG" },
    .{ "g_pollfd_format", "\"%d\"" },
    .{ "glib_gpi_cast", "(glong)" },
    .{ "glib_gpui_cast", "(gulong)" },
    .{ "glib_intptr_type_define", "long" },
    .{ "gintptr_modifier", "\"l\"" },
    .{ "gintptr_format", "\"li\"" },
    .{ "guintptr_format", "\"lu\"" },
    .{ "glib_os", "#define G_OS_UNIX" },
    .{ "glib_vacopy", "\n#define G_VA_COPY_AS_ARRAY 1" },
    .{ "g_threads_impl_def", "POSIX" },
    .{ "g_module_suffix", "so" },
    .{ "g_pid_type", "int" },
    .{ "g_pid_format", "\"i\"" },
    .{ "g_af_unix", "1" },
    .{ "g_af_inet", "2" },
    .{ "g_af_inet6", "10" },
    .{ "g_msg_oob", "1" },
    .{ "g_msg_peek", "2" },
    .{ "g_msg_dontroute", "4" },
    .{ "g_pollin", "1" },
    .{ "g_pollout", "4" },
    .{ "g_pollpri", "2" },
    .{ "g_pollhup", "16" },
    .{ "g_pollerr", "8" },
    .{ "g_pollnval", "32" },
    .{ "g_dir_separator", "/" },
    .{ "g_searchpath_separator", ":" },
    .{ "g_bs_native", "LE" },
    .{ "g_bs_alien", "BE" },
    .{ "glongbits", "64" },
    .{ "gintbits", "32" },
    .{ "gsizebits", "64" },
    .{ "g_byte_order", "G_LITTLE_ENDIAN" },
});

/// For the #mesondefine lines. Others are not defined.
const defines: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "GLIB_HAVE_ALLOCA_H", "" },
    .{ "GLIB_USING_SYSTEM_PRINTF", "" },
    .{ "GLIB_STATIC_COMPILATION", " 1" },
    .{ "GOBJECT_STATIC_COMPILATION", " 1" },
    .{ "GIO_STATIC_COMPILATION", " 1" },
    .{ "GMODULE_STATIC_COMPILATION", " 1" },
    .{ "GI_STATIC_COMPILATION", " 1" },
    .{ "G_HAVE_GROWING_STACK", " 0" },
    .{ "G_ATOMIC_LOCK_FREE", "" },
});

pub fn generate(source: []const u8) void {
    const version = findVersion(common.read(&.{ source, "meson.build" }));
    const all = config.data.glib ++ .{
        common.format("GLIB_MAJOR_VERSION {d}", .{version.major}),
        common.format("GLIB_MINOR_VERSION {d}", .{version.minor}),
        common.format("GLIB_MICRO_VERSION {d}", .{version.patch}),
        common.format("GLIB_BINARY_AGE {d}", .{100 * version.minor + version.patch}),
        common.format("GLIB_INTERFACE_AGE {d}", .{version.patch}),
        common.format("PACKAGE_VERSION \"{f}\"", .{version}),
        common.format("PACKAGE_STRING \"glib {f}\"", .{version}),
    };
    config.write("config.h", all, "");
    writeConfig(common.read(&.{ source, "glib/glibconfig.h.in" }), version);
    writeVersions(common.read(&.{ source, "glib/gversionmacros.h.in" }), version);
    writeVisibility("glib/glib-visibility.h", "GLIB", version);
    writeVisibility("gmodule/gmodule-visibility.h", "GMODULE", version);
}

fn findVersion(meson: []const u8) std.SemanticVersion {
    const key = "version : '";
    const start = (mem.indexOf(u8, meson, key) orelse fatal("glib: no version in meson.build", .{})) + key.len;
    const text = meson[start..mem.indexOfScalarPos(u8, meson, start, '\'').?];
    return std.SemanticVersion.parse(text) catch fatal("glib: bad version {s}", .{text});
}

fn writeConfig(template: []const u8, version: std.SemanticVersion) void {
    var text: Text = .{};
    var lines = mem.splitScalar(u8, template, '\n');
    while (lines.next()) |line| {
        if (mem.startsWith(u8, line, "#mesondefine ")) {
            const name = line["#mesondefine ".len..];
            if (defines.get(name)) |value| text.print("#define {s}{s}", .{ name, value }) else text.print("#undef {s}", .{name});
        } else {
            var parts = mem.splitScalar(u8, line, '@');
            var in_name = false;
            while (parts.next()) |part| : (in_name = !in_name) {
                if (!in_name) {
                    text.add(part);
                } else if (variables.get(part)) |value| {
                    text.add(value);
                } else if (mem.eql(u8, part, "GLIB_MAJOR_VERSION")) {
                    text.print("{d}", .{version.major});
                } else if (mem.eql(u8, part, "GLIB_MINOR_VERSION")) {
                    text.print("{d}", .{version.minor});
                } else if (mem.eql(u8, part, "GLIB_MICRO_VERSION")) {
                    text.print("{d}", .{version.patch});
                } else fatal("glibconfig.h.in: unknown variable {s}", .{part});
            }
        }
        if (lines.peek() != null) text.add("\n");
    }
    common.write("glib/glibconfig.h", text.list.items);
}

fn writeVersions(template: []const u8, version: std.SemanticVersion) void {
    const marker = "@GLIB_VERSIONS@\n";
    const at = mem.indexOf(u8, template, marker) orelse fatal("gversionmacros.h.in: no {s}", .{marker});
    var text: Text = .{};
    text.add(template[0..at]);
    var minor: usize = 2;
    while (minor < version.minor + 2) : (minor += 2) text.emit(
        \\/**
        \\* GLIB_VERSION_2_$(minor):
        \\*
        \\* A macro that evaluates to the 2.$(minor) version of GLib, in a format
        \\* that can be used by the C pre-processor.
        \\*
        \\* Since: 2.$(since)
        \\*/
        \\#define GLIB_VERSION_2_$(minor)       (G_ENCODE_VERSION (2, $(minor)))
        \\
    , .{ .minor = common.format("{d}", .{minor}), .since = common.format("{d}", .{@max(minor, 32)}) });
    text.add(template[at + marker.len ..]);
    common.write("glib/gversionmacros.h", text.list.items);
}

/// Macros to mark functions as public, and as deprecated or new in some version.
fn writeVisibility(path: []const u8, namespace: []const u8, version: std.SemanticVersion) void {
    var text: Text = .{};
    text.emit(
        \\#pragma once
        \\
        \\#if (defined(_WIN32) || defined(__CYGWIN__)) && !defined($(ns)_STATIC_COMPILATION)
        \\#  define _$(ns)_EXPORT __declspec(dllexport)
        \\#  define _$(ns)_IMPORT __declspec(dllimport)
        \\#elif __GNUC__ >= 4
        \\#  define _$(ns)_EXPORT __attribute__((visibility("default")))
        \\#  define _$(ns)_IMPORT
        \\#else
        \\#  define _$(ns)_EXPORT
        \\#  define _$(ns)_IMPORT
        \\#endif
        \\#ifdef $(ns)_COMPILATION
        \\#  define _$(ns)_API _$(ns)_EXPORT
        \\#else
        \\#  define _$(ns)_API _$(ns)_IMPORT
        \\#endif
        \\
        \\#define _$(ns)_EXTERN _$(ns)_API extern
        \\
        \\#define $(ns)_VAR _$(ns)_EXTERN
        \\#define $(ns)_AVAILABLE_IN_ALL _$(ns)_EXTERN
        \\
        \\#ifdef GLIB_DISABLE_DEPRECATION_WARNINGS
        \\#define $(ns)_DEPRECATED _$(ns)_EXTERN
        \\#define $(ns)_DEPRECATED_FOR(f) _$(ns)_EXTERN
        \\#define $(ns)_UNAVAILABLE(maj,min) _$(ns)_EXTERN
        \\#define $(ns)_UNAVAILABLE_STATIC_INLINE(maj,min)
        \\#else
        \\#define $(ns)_DEPRECATED G_DEPRECATED _$(ns)_EXTERN
        \\#define $(ns)_DEPRECATED_FOR(f) G_DEPRECATED_FOR(f) _$(ns)_EXTERN
        \\#define $(ns)_UNAVAILABLE(maj,min) G_UNAVAILABLE(maj,min) _$(ns)_EXTERN
        \\#define $(ns)_UNAVAILABLE_STATIC_INLINE(maj,min) G_UNAVAILABLE(maj,min)
        \\#endif
        \\
    , .{ .ns = namespace });
    var minor: usize = 26;
    while (minor < version.minor + 2) : (minor += 2) text.emit(
        \\
        \\#if GLIB_VERSION_MIN_REQUIRED >= GLIB_VERSION_2_$(minor)
        \\#define $(ns)_DEPRECATED_IN_2_$(minor) $(ns)_DEPRECATED
        \\#define $(ns)_DEPRECATED_IN_2_$(minor)_FOR(f) $(ns)_DEPRECATED_FOR (f)
        \\#define $(ns)_DEPRECATED_MACRO_IN_2_$(minor) GLIB_DEPRECATED_MACRO
        \\#define $(ns)_DEPRECATED_MACRO_IN_2_$(minor)_FOR(f) GLIB_DEPRECATED_MACRO_FOR (f)
        \\#define $(ns)_DEPRECATED_ENUMERATOR_IN_2_$(minor) GLIB_DEPRECATED_ENUMERATOR
        \\#define $(ns)_DEPRECATED_ENUMERATOR_IN_2_$(minor)_FOR(f) GLIB_DEPRECATED_ENUMERATOR_FOR (f)
        \\#define $(ns)_DEPRECATED_TYPE_IN_2_$(minor) GLIB_DEPRECATED_TYPE
        \\#define $(ns)_DEPRECATED_TYPE_IN_2_$(minor)_FOR(f) GLIB_DEPRECATED_TYPE_FOR (f)
        \\#else
        \\#define $(ns)_DEPRECATED_IN_2_$(minor) _$(ns)_EXTERN
        \\#define $(ns)_DEPRECATED_IN_2_$(minor)_FOR(f) _$(ns)_EXTERN
        \\#define $(ns)_DEPRECATED_MACRO_IN_2_$(minor)
        \\#define $(ns)_DEPRECATED_MACRO_IN_2_$(minor)_FOR(f)
        \\#define $(ns)_DEPRECATED_ENUMERATOR_IN_2_$(minor)
        \\#define $(ns)_DEPRECATED_ENUMERATOR_IN_2_$(minor)_FOR(f)
        \\#define $(ns)_DEPRECATED_TYPE_IN_2_$(minor)
        \\#define $(ns)_DEPRECATED_TYPE_IN_2_$(minor)_FOR(f)
        \\#endif
        \\
        \\#if GLIB_VERSION_MAX_ALLOWED < GLIB_VERSION_2_$(minor)
        \\#define $(ns)_AVAILABLE_IN_2_$(minor) $(ns)_UNAVAILABLE (2, $(minor))
        \\#define $(ns)_AVAILABLE_STATIC_INLINE_IN_2_$(minor) GLIB_UNAVAILABLE_STATIC_INLINE (2, $(minor))
        \\#define $(ns)_AVAILABLE_MACRO_IN_2_$(minor) GLIB_UNAVAILABLE_MACRO (2, $(minor))
        \\#define $(ns)_AVAILABLE_ENUMERATOR_IN_2_$(minor) GLIB_UNAVAILABLE_ENUMERATOR (2, $(minor))
        \\#define $(ns)_AVAILABLE_TYPE_IN_2_$(minor) GLIB_UNAVAILABLE_TYPE (2, $(minor))
        \\#else
        \\#define $(ns)_AVAILABLE_IN_2_$(minor) _$(ns)_EXTERN
        \\#define $(ns)_AVAILABLE_STATIC_INLINE_IN_2_$(minor)
        \\#define $(ns)_AVAILABLE_MACRO_IN_2_$(minor)
        \\#define $(ns)_AVAILABLE_ENUMERATOR_IN_2_$(minor)
        \\#define $(ns)_AVAILABLE_TYPE_IN_2_$(minor)
        \\#endif
        \\
    , .{ .ns = namespace, .minor = common.format("{d}", .{minor}) });
    common.write(path, text.list.items);
}
