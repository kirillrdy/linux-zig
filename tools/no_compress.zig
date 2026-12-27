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

export fn __libelf_decompress_elf_wrlock(_: ?*anyopaque, _: ?*usize, _: ?*usize) ?*anyopaque {
    __libelf_seterrno(unknown_compression_type);
    return null;
}
