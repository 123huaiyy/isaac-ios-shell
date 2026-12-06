#ifndef ISAAC_WIN_UNISTD_H
#define ISAAC_WIN_UNISTD_H
#include <io.h>
#include <direct.h>
#ifndef F_OK
#define F_OK 0
#endif
#ifndef access
#define access _access
#endif
#ifndef getcwd
#define getcwd _getcwd
#endif
#endif
