/* Minimal freestanding Apple iOS ARM64 ABI <stdlib.h> for cross-compiling lifted TUs. */
#ifndef ISAAC_IOS_CROSS_STDLIB_H
#define ISAAC_IOS_CROSS_STDLIB_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

void  abort(void) __attribute__((noreturn));
void  exit(int status) __attribute__((noreturn));
void *malloc(size_t size);
void *calloc(size_t count, size_t size);
void *realloc(void *ptr, size_t size);
void  free(void *ptr);
char *getenv(const char *name);
int   abs(int j);
int   atoi(const char *str);
long  strtol(const char *restrict str, char **restrict endptr, int base);
unsigned long strtoul(const char *restrict str, char **restrict endptr, int base);

#ifdef __cplusplus
}
#endif

#endif /* ISAAC_IOS_CROSS_STDLIB_H */
