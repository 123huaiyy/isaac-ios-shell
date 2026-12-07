#ifndef ISAAC_MOD_PATH_H
#define ISAAC_MOD_PATH_H

#include <stddef.h>

static inline int isaac_path_separator(char c) { return c == '/' || c == '\\'; }

static inline char isaac_ascii_lower(char c) {
    return (c >= 'A' && c <= 'Z') ? (char)(c + ('a' - 'A')) : c;
}

/* Lua files can be labelled with Windows, native or virtual paths. Match
 * the mods component, then extract an actual folder followed by a file. */
static inline const char *isaac_mod_folder(const char *path, size_t *length) {
    if (!path) return NULL;
    if (*path == '@') ++path;
    while (*path) {
        while (isaac_path_separator(*path)) ++path;
        const char *component = path;
        while (*path && !isaac_path_separator(*path)) ++path;
        if (path - component != 4 || isaac_ascii_lower(component[0]) != 'm' ||
            isaac_ascii_lower(component[1]) != 'o' || isaac_ascii_lower(component[2]) != 'd' ||
            isaac_ascii_lower(component[3]) != 's') continue;
        while (isaac_path_separator(*path)) ++path;
        const char *folder = path;
        while (*path && !isaac_path_separator(*path)) ++path;
        const size_t n = (size_t)(path - folder);
        while (isaac_path_separator(*path)) ++path;
        if (n && *path) {
            if (length) *length = n;
            return folder;
        }
    }
    return NULL;
}

#endif
