/* Minimal libc shim for wasm32-freestanding builds of src/vendor/zstddeclib.c (memcpy etc. come from compiler-rt). */
#include <stddef.h>
void *memcpy(void *, const void *, size_t);
void *memmove(void *, const void *, size_t);
void *memset(void *, int, size_t);
int memcmp(const void *, const void *, size_t);
size_t strlen(const char *);
