/* Minimal freestanding Apple iOS ARM64 ABI <math.h> for cross-compiling lifted TUs. */
#ifndef ISAAC_IOS_CROSS_MATH_H
#define ISAAC_IOS_CROSS_MATH_H

#ifdef __cplusplus
extern "C" {
#endif

double sqrt(double x);
float  sqrtf(float x);
double ceil(double x);
float  ceilf(float x);
double floor(double x);
float  floorf(float x);
double nearbyint(double x);
float  nearbyintf(float x);
double round(double x);
float  roundf(float x);
double fabs(double x);
float  fabsf(float x);
double trunc(double x);
float  truncf(float x);

#ifdef __cplusplus
}
#endif

#endif /* ISAAC_IOS_CROSS_MATH_H */
