/* Minimal freestanding Apple iOS ARM64 ABI <stdio.h> for cross-compiling lifted TUs. */
#ifndef ISAAC_IOS_CROSS_STDIO_H
#define ISAAC_IOS_CROSS_STDIO_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct __sFILE FILE;
extern FILE *__stdinp;
extern FILE *__stdoutp;
extern FILE *__stderrp;

#define stdin  __stdinp
#define stdout __stdoutp
#define stderr __stderrp

int fprintf(FILE *restrict stream, const char *restrict fmt, ...);
int printf(const char *restrict fmt, ...);
int snprintf(char *restrict str, size_t size, const char *restrict fmt, ...);
int fflush(FILE *stream);

#ifdef __cplusplus
}
#endif

#endif /* ISAAC_IOS_CROSS_STDIO_H */
