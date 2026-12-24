#!/bin/sh
# Recreates sources.zon and generate/config.zon by building QEMU and glib the usual
# way. Only needed after changing a version in build.zig.zon or an option below.
# Also leaves the files that they generated in WORK_DIR/generated. Those that
# generate/ makes, in .zig-cache/o/*/{qemu,glib}, should only differ in comments,
# undefined names and order.
#
# usage: regenerate.sh QEMU_SOURCE GLIB_SOURCE WORK_DIR
# needs: zig, python3 (with packaging), meson, ninja, pkg-config, make and
# llvm-nm, llvm-strip, llvm-objcopy. glib's build downloads libffi and pcre2.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
qemu=$(cd "$1" && pwd)
glib=$(cd "$2" && pwd)
mkdir -p "$3"
work=$(cd "$3" && pwd)
target=x86_64-linux-musl

mkdir -p "$work/bin" "$work/qemu"
wrap() {
	printf '#!/bin/sh\nexec %s\n' "$2" > "$work/bin/$1"
	chmod +x "$work/bin/$1"
}
# zig defines NDEBUG when optimizing, which QEMU refuses.
wrap target-cc "zig cc -target $target \"\$@\" -UNDEBUG"
wrap target-c++ "zig c++ -target $target \"\$@\" -UNDEBUG"
wrap cc 'zig cc "$@"'
wrap ar 'zig ar "$@"'
wrap ranlib 'zig ranlib "$@"'
PATH=$work/bin:$PATH
export PATH PKG_CONFIG_LIBDIR="$work/prefix/lib/pkgconfig" PKG_CONFIG=pkg-config

cat > "$work/cross.ini" <<END
[binaries]
c = '$work/bin/target-cc'
cpp = '$work/bin/target-c++'
ar = '$work/bin/ar'
ranlib = '$work/bin/ranlib'
nm = 'llvm-nm'
strip = 'llvm-strip'
objcopy = 'llvm-objcopy'
pkg-config = 'pkg-config'
[host_machine]
system = 'linux'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
END

meson setup "$work/glib" "$glib" --cross-file "$work/cross.ini" --prefix="$work/prefix" \
	--libdir=lib -Ddefault_library=static -Dbuildtype=release -Dtests=false \
	-Dintrospection=disabled -Dselinux=disabled -Dlibmount=disabled -Dxattr=false \
	-Dnls=disabled -Dman-pages=disabled -Dsysprof=disabled \
	--force-fallback-for=zlib,libffi,pcre2
ninja -C "$work/glib" install

cd "$work/qemu"
AR=ar RANLIB=ranlib NM=llvm-nm STRIP=llvm-strip OBJCOPY=llvm-objcopy \
	"$qemu/configure" --target-list=x86_64-softmmu --without-default-features \
	--enable-system --enable-kvm --enable-tcg --enable-hmp \
	--enable-trace-backends=nop --static --disable-pie --disable-werror \
	--disable-download --cc=target-cc --cxx=target-c++ --host-cc=cc \
	--cross-prefix= --prefix=/usr
ninja qemu-system-x86_64
python3 "$here/extract.py" "$qemu" "$work/qemu" "$glib" "$work/glib" "$here" "$work/generated"
