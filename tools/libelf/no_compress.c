/* Stand-ins for elf_compress.c: compressed sections are reported as errors. */
#include <config.h>
#include <stddef.h>
#include "libelfP.h"

void *internal_function
__libelf_decompress(int chtype, void *buf_in, size_t size_in, size_t size_out)
{
	__libelf_seterrno(ELF_E_UNKNOWN_COMPRESSION_TYPE);
	return NULL;
}

void *internal_function
__libelf_decompress_elf(Elf_Scn *scn, size_t *size_out, size_t *addralign)
{
	__libelf_seterrno(ELF_E_UNKNOWN_COMPRESSION_TYPE);
	return NULL;
}
