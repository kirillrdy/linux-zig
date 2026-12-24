"""Turns finished ninja builds of QEMU and glib into sources.zon and generate/config.zon.

usage: extract.py QEMU_SOURCE QEMU_BUILD GLIB_SOURCE GLIB_BUILD OUTPUT GENERATED

The files that the builds generated are copied to GENERATED, to compare those of
generate/ with.
"""

import json
import os
import re
import shlex
import shutil
import subprocess
import sys

qemu, qemu_build, glib, glib_build, output, generated = map(os.path.realpath, sys.argv[1:])


def ninja(build, *args):
    return subprocess.run(
        ["ninja", "-C", build, "-t", *args], check=True, capture_output=True, text=True
    ).stdout.splitlines()


def compiles(build, source, target):
    """Maps each object to (is generated, source path, arguments)."""
    result = {}
    for line in ninja(build, "commands", target):
        if " -c " not in line:
            continue
        args = shlex.split(line)
        path = os.path.realpath(os.path.join(build, args[-1]))
        is_generated = path.startswith(build + os.sep)
        rel = os.path.relpath(path, build if is_generated else source)
        result[args[args.index("-o") + 1]] = (is_generated, rel, args)
    return result


def inputs(build, target):
    lines = ninja(build, "query", target)
    out = []
    for line in lines[2:]:
        if not line.startswith("    "):
            break
        out.append(line.strip())
    return [i for i in out if not i.startswith("|")]


def used(build, objects):
    """Generated files that the compiler read for any of the objects."""
    files, keep = set(), False
    for line in ninja(build, "deps"):
        if line and not line.startswith(" "):
            keep = line.split(":")[0] in objects
        elif keep and line.strip():
            path = os.path.realpath(os.path.join(build, line.strip()))
            if path.startswith(build + os.sep):
                files.add(os.path.relpath(path, build))
    return files


def copy(build, files, name):
    for f in sorted(files):
        to = os.path.join(generated, name, f)
        os.makedirs(os.path.dirname(to), exist_ok=True)
        shutil.copyfile(os.path.join(build, f), to)


def profile(args):
    if "-DCOMPILING_PER_TARGET" in args:
        return "target"
    return "system" if "-DCOMPILING_SYSTEM_VS_USER" in args else "common"


def groups(objects, commands):
    """Splits objects into runs with the same flags, keeping the link order."""
    out = []
    for o in objects:
        is_generated, path, args = commands[o]
        key = (profile(args), is_generated)
        if not out or out[-1][0] != key:
            out.append((key, []))
        out[-1][1].append(path)
    return out


def write(f, name, items):
    f.write(f"    .{name} = .{{\n")
    for (flags, is_generated), files in items:
        f.write(f"        .{{ .flags = .{flags}, .generated = {str(is_generated).lower()}, .files = .{{\n")
        for path in files:
            f.write(f"            {json.dumps(path)},\n")
        f.write("        } },\n")
    f.write("    },\n")


def defines(path, skip="$^", strip=""):
    """What a header defines, except for names that match skip."""
    with open(path) as f:
        lines = [line[len("#define "):].strip() for line in f if line.startswith("#define ")]
    return [re.sub(strip, "", line) for line in lines if not re.match(skip, line)]


def write_config(f, lists):
    f.write("// The configuration that QEMU's configure and glib's Meson files arrive at for a\n")
    f.write("// static x86_64-linux-musl build without optional libraries. See config.zig.\n.{\n")
    for name, items in lists.items():
        f.write(f"    .{name} = .{{\n")
        for item in items:
            f.write(f"        {json.dumps(item)},\n")
        f.write("    },\n")
    f.write("}\n")


shutil.rmtree(generated, ignore_errors=True)

exe = "qemu-system-x86_64"
commands = compiles(qemu_build, qemu, exe)
objects = [i for i in inputs(qemu_build, exe) if i in commands]
util = [i for i in inputs(qemu_build, "libqemuutil.a") if i in commands]
missing = set(commands) - set(objects) - set(util)
if missing:
    sys.exit(f"not linked into anything known: {sorted(missing)[:5]}")
copy(qemu_build, used(qemu_build, commands), "qemu")

library = "glib/libglib-2.0.a"
glib_commands = compiles(glib_build, glib, library)
copy(glib_build, {f for f in used(glib_build, glib_commands) if not f.startswith("subprojects")}, "glib")
# QEMU includes gmodule.h, though it calls nothing from it.
copy(glib_build, {"gmodule/gmodule-visibility.h"}, "glib")
config = os.path.join(generated, "glib", "config.h")
with open(config) as f:
    text = f.read()
text = re.sub(r'(#define GLIB_LOCALE_DIR) .*', r'\1 "/usr/share/locale"', text)
text = re.sub(r'(#define GLIB_LOCALSTATEDIR) .*', r'\1 "/var"', text)
with open(config, "w") as f:
    f.write(text)

# generate/ knows the versions.
versions = r"(QEMU|PACKAGE)_VERSION|GLIB_(MAJOR|MINOR|MICRO)_VERSION|GLIB_(BINARY|INTERFACE)_AGE|PACKAGE_STRING"
with open(os.path.join(output, "generate", "config.zon"), "w") as f:
    write_config(f, {
        "host": defines(os.path.join(generated, "qemu/config-host.h"), versions),
        "target": defines(os.path.join(generated, "qemu/x86_64-softmmu-config-target.h")),
        "devices": defines(os.path.join(generated, "qemu/x86_64-softmmu-config-devices.h"), strip="^CONFIG_| 1$"),
        "glib": defines(config, versions),
    })

with open(os.path.join(output, "sources.zon"), "w") as f:
    f.write("// Written by extract.py.\n.{\n")
    write(f, "exe", groups(objects, commands))
    write(f, "util", groups(util, commands))
    f.write("    .glib = .{\n")
    for _, path, _ in glib_commands.values():
        if not path.startswith("subprojects"):
            f.write(f"        {json.dumps(path)},\n")
    f.write("    },\n}\n")
