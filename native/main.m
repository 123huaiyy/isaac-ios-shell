#import <UIKit/UIKit.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

void isaac_trace_write(const char *tag) {
    if (!tag || !tag[0]) return;
    const char *home = getenv("HOME");
    if (!home || !home[0]) return;

    char docs[1024];
    snprintf(docs, sizeof(docs), "%s/Documents", home);
    mkdir(docs, 0755);

    char path[1088];
    snprintf(path, sizeof(path), "%s/isaac_trace.log", docs);
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        char line[512];
        int n = snprintf(line, sizeof(line), "[v5 pid=%d] %s\n", (int)getpid(), tag);
        if (n > 0) {
            (void)write(fd, line, (size_t)n);
        }
        close(fd);
    }
}

__attribute__((constructor))
static void isaac_early_posix_ctor(void) {
    isaac_trace_write("STEP 1: ctor_enter");
}

int main(int argc, char *argv[]) {
    isaac_trace_write("STEP 2: main_enter");
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, @"IsaacAppDelegate");
    }
}
