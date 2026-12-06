/* Minimal freestanding Apple iOS ARM64 ABI <string.h> for cross-compiling lifted TUs. */
#ifndef ISAAC_IOS_CROSS_STRING_H
#define ISAAC_IOS_CROSS_STRING_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

void  *memcpy(void *restrict dst, const void *restrict src, size_t n);
void  *memmove(void *dst, const void *src, size_t n);
void  *memset(void *b, int c, size_t len);
int    memcmp(const void *s1, const void *s2, size_t n);
size_t strlen(const char *s);
int    strcmp(const char *s1, const char *s2);
int    strncmp(const char *s1, const char *s2, size_t n);

#ifdef __cplusplus
}
#endif

#endif /* ISAAC_IOS_CROSS_STRING_H */
