/* Minimal Win32 <dirent.h> shim for local Windows host verification builds. */
#ifndef ISAAC_WIN_DIRENT_H
#define ISAAC_WIN_DIRENT_H

#include <windows.h>
#include <stdlib.h>
#include <string.h>

struct dirent {
    char d_name[MAX_PATH];
};

typedef struct DIR {
    HANDLE hFind;
    WIN32_FIND_DATAA fd;
    int first;
    struct dirent ent;
} DIR;

static inline DIR *opendir(const char *path) {
    char pat[MAX_PATH + 4];
    size_t len = strlen(path);
    if (len + 3 >= sizeof(pat)) return NULL;
    memcpy(pat, path, len);
    if (len > 0 && pat[len - 1] != '/' && pat[len - 1] != '\\') pat[len++] = '\\';
    pat[len++] = '*';
    pat[len] = '\0';
    DIR *d = (DIR *)calloc(1, sizeof(DIR));
    if (!d) return NULL;
    d->hFind = FindFirstFileA(pat, &d->fd);
    if (d->hFind == INVALID_HANDLE_VALUE) { free(d); return NULL; }
    d->first = 1;
    return d;
}

static inline struct dirent *readdir(DIR *d) {
    if (!d) return NULL;
    if (d->first) {
        d->first = 0;
    } else {
        if (!FindNextFileA(d->hFind, &d->fd)) return NULL;
    }
    strncpy(d->ent.d_name, d->fd.cFileName, sizeof(d->ent.d_name) - 1);
    d->ent.d_name[sizeof(d->ent.d_name) - 1] = '\0';
    return &d->ent;
}

static inline int closedir(DIR *d) {
    if (!d) return -1;
    if (d->hFind != INVALID_HANDLE_VALUE) FindClose(d->hFind);
    free(d);
    return 0;
}

#endif
