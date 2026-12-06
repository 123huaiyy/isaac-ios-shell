/* Minimal freestanding Apple iOS ARM64 ABI <setjmp.h> for cross-compiling dispatch_tbl.c.
 * On Apple arm64 (Darwin), _JBLEN = (14 + 8 + 2) * 2 = 48 ints (192 bytes).
 */
#ifndef ISAAC_IOS_CROSS_SETJMP_H
#define ISAAC_IOS_CROSS_SETJMP_H

#ifdef __cplusplus
extern "C" {
#endif

typedef int jmp_buf[48];
int  setjmp(jmp_buf env);
void longjmp(jmp_buf env, int val) __attribute__((noreturn));

#ifdef __cplusplus
}
#endif

#endif /* ISAAC_IOS_CROSS_SETJMP_H */
