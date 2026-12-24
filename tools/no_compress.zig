//! Stands in for libelf's elf_compress.c, which would need zlib and zstd:
//! compressed sections are reported as errors.

/// ELF_E_UNKNOWN_COMPRESSION_TYPE from libelfP.h
const unknown_compression_type = 48;

extern fn __libelf_seterrno(value: c_int) void;

export fn __libelf_decompress(_: c_int, _: ?*anyopaque, _: usize, _: usize) ?*anyopaque {
    __libelf_seterrno(unknown_compression_type);
    return null;
}

export fn __libelf_decompress_elf(_: ?*anyopaque, _: ?*usize, _: ?*usize) ?*anyopaque {
    __libelf_seterrno(unknown_compression_type);
    return null;
}
