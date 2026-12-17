//
//  PeakShellCommands.m
//  Terminal_Jailed Developer
//
//  MAIN-linked shell commands exposed to a-Shell's ios_system command table
//  (via extraCommandsDictionary.plist: library "MAIN"). Used by the SSH shell
//  and by the Developer terminal fallback for commands a-Shell 2.4.0 lacks.
//

#import <Foundation/Foundation.h>

#ifdef TERMINAL_JAILED_DEVELOPER

#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/xattr.h>
#include <unistd.h>
#include <pthread.h>
#include <signal.h>
#include <mach-o/dyld.h>

static FILE *PeakCmdOut(void)
{
    static FILE *(*fn)(void) = NULL;
    if (!fn) {
        void *sym = dlsym(RTLD_DEFAULT, "ios_stdout");
        memcpy(&fn, &sym, sizeof(sym));
    }
    return fn ? fn() : stdout;
}

static FILE *PeakCmdErr(void)
{
    static FILE *(*fn)(void) = NULL;
    if (!fn) {
        void *sym = dlsym(RTLD_DEFAULT, "ios_stderr");
        memcpy(&fn, &sym, sizeof(sym));
    }
    return fn ? fn() : stderr;
}

static int PeakParseMode(const char *text, mode_t *mode)
{
    if (!text || !*text) return -1;
    char *end = NULL;
    errno = 0;
    unsigned long value = strtoul(text, &end, 8);
    if (errno || !end || *end != '\0' || value > 07777) return -1;
    *mode = (mode_t)value;
    return 0;
}

static int PeakParseSize(const char *text, int *relative, long long *value)
{
    if (!text || !*text) return -1;
    *relative = 0;
    const char *p = text;
    if (*p == '+') { *relative = 1; p++; }
    else if (*p == '-') { *relative = -1; p++; }
    errno = 0;
    char *end = NULL;
    long long number = strtoll(p, &end, 10);
    if (errno || end == p || number < 0) return -1;
    long long multiplier = 1;
    if (*end) {
        switch (*end) {
            case 'K': case 'k': multiplier = 1024LL; end++; break;
            case 'M': case 'm': multiplier = 1024LL * 1024; end++; break;
            case 'G': case 'g': multiplier = 1024LL * 1024 * 1024; end++; break;
            case 'T': case 't': multiplier = 1024LL * 1024 * 1024 * 1024; end++; break;
            default: break;
        }
        if (*end == 'B' || *end == 'b') end++;
    }
    if (*end != '\0') return -1;
    if (number > LLONG_MAX / multiplier) return -1;
    *value = number * multiplier;
    return 0;
}

static int PeakMkdirParents(const char *path, mode_t mode)
{
    char buffer[PATH_MAX];
    size_t length = strlen(path);
    if (length == 0 || length >= sizeof(buffer)) { errno = ENAMETOOLONG; return -1; }
    memcpy(buffer, path, length + 1);
    for (char *p = buffer + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            if (mkdir(buffer, mode) != 0 && errno != EEXIST) return -1;
            *p = '/';
        }
    }
    if (mkdir(buffer, mode) != 0 && errno != EEXIST) return -1;
    return 0;
}

static int PeakCopyRegularFile(const char *source, const char *destination,
                               mode_t mode, int preserveTimes)
{
    int inFD = open(source, O_RDONLY);
    if (inFD < 0) return -1;
    struct stat st;
    if (fstat(inFD, &st) != 0) { close(inFD); return -1; }
    if (!S_ISREG(st.st_mode)) { close(inFD); errno = EINVAL; return -1; }

    int outFD = open(destination, O_WRONLY | O_CREAT | O_TRUNC, mode ? mode : 0755);
    if (outFD < 0) { close(inFD); return -1; }
    char buffer[65536];
    ssize_t got;
    int savedErrno = 0;
    while ((got = read(inFD, buffer, sizeof(buffer))) > 0) {
        ssize_t written = 0;
        while (written < got) {
            ssize_t step = write(outFD, buffer + written, (size_t)(got - written));
            if (step <= 0) { savedErrno = errno; break; }
            written += step;
        }
        if (savedErrno) break;
    }
    if (got < 0 && !savedErrno) savedErrno = errno;
    if (mode) fchmod(outFD, mode);
    if (!savedErrno && preserveTimes) {
        struct timespec times[2] = { st.st_atimespec, st.st_mtimespec };
        futimens(outFD, times);
    }
    close(outFD);
    close(inFD);
    if (savedErrno) { errno = savedErrno; return -1; }
    return 0;
}

#pragma mark - which

__attribute__((used, visibility("default")))
int peak_which_main(int argc, char **argv)
{
    FILE *out = PeakCmdOut();
    FILE *err = PeakCmdErr();
    if (argc < 2) {
        fprintf(err, "usage: which command...\n");
        return 1;
    }
    const char *path = getenv("PATH");
    if (!path || !*path) path = "/usr/bin:/bin:/usr/sbin:/sbin";
    int status = 0;
    for (int i = 1; i < argc; i++) {
        const char *name = argv[i];
        if (name[0] == '-' && name[1] != '\0') continue;
        if (strchr(name, '/')) {
            if (access(name, F_OK) == 0) fprintf(out, "%s\n", name);
            else { fprintf(err, "which: no %s in PATH\n", name); status = 1; }
            continue;
        }
        char found[PATH_MAX] = {0};
        char *copy = strdup(path);
        if (copy) {
            char *save = NULL;
            for (char *dir = strtok_r(copy, ":", &save); dir && !found[0]; dir = strtok_r(NULL, ":", &save)) {
                if (!*dir) continue;
                const char *exts[3] = {"", ".wasm3", ".wasm"};
                for (int e = 0; e < 3; e++) {
                    char candidate[PATH_MAX];
                    int written = snprintf(candidate, sizeof(candidate), "%s/%s%s", dir, name, exts[e]);
                    if (written <= 0 || written >= (int)sizeof(candidate)) continue;
                    struct stat st;
                    if (stat(candidate, &st) == 0 && S_ISREG(st.st_mode)) {
                        snprintf(found, sizeof(found), "%s", candidate);
                        break;
                    }
                }
            }
            free(copy);
        }
        if (found[0]) {
            fprintf(out, "%s\n", found);
        } else {
            fprintf(err, "which: no %s in PATH\n", name);
            status = 1;
        }
    }
    return status;
}

#pragma mark - truncate

__attribute__((used, visibility("default")))
int peak_truncate_main(int argc, char **argv)
{
    FILE *err = PeakCmdErr();
    int noCreate = 0;
    int haveSize = 0;
    int relative = 0;
    long long sizeValue = 0;
    int index = 1;
    while (index < argc) {
        const char *arg = argv[index];
        if (strcmp(arg, "--") == 0) { index++; break; }
        if (arg[0] != '-' || arg[1] == '\0') break;
        if (strcmp(arg, "-c") == 0 || strcmp(arg, "--no-create") == 0) {
            noCreate = 1;
            index++;
        } else if (strcmp(arg, "-s") == 0 || strcmp(arg, "--size") == 0) {
            if (index + 1 >= argc) { fprintf(err, "truncate: -s requires an argument\n"); return 1; }
            if (PeakParseSize(argv[index + 1], &relative, &sizeValue) != 0) {
                fprintf(err, "truncate: invalid size '%s'\n", argv[index + 1]);
                return 1;
            }
            haveSize = 1;
            index += 2;
        } else if (strncmp(arg, "-s", 2) == 0 && arg[2]) {
            if (PeakParseSize(arg + 2, &relative, &sizeValue) != 0) {
                fprintf(err, "truncate: invalid size '%s'\n", arg + 2);
                return 1;
            }
            haveSize = 1;
            index++;
        } else if (strcmp(arg, "-o") == 0 || strcmp(arg, "--io-blocks") == 0) {
            index++;
        } else {
            fprintf(err, "truncate: unsupported option %s\n", arg);
            return 1;
        }
    }
    if (!haveSize) {
        fprintf(err, "usage: truncate -s <size[K|M|G|T]> [-c] file...\n");
        return 1;
    }
    if (index >= argc) {
        fprintf(err, "truncate: missing file operand\n");
        return 1;
    }
    int status = 0;
    for (; index < argc; index++) {
        const char *path = argv[index];
        int fd = open(path, O_WRONLY);
        if (fd < 0 && errno == ENOENT) {
            if (noCreate) continue;
            fd = open(path, O_WRONLY | O_CREAT, 0666);
        }
        if (fd < 0) {
            fprintf(err, "truncate: %s: %s\n", path, strerror(errno));
            status = 1;
            continue;
        }
        struct stat st;
        if (fstat(fd, &st) != 0) {
            fprintf(err, "truncate: %s: %s\n", path, strerror(errno));
            close(fd);
            status = 1;
            continue;
        }
        long long target = (long long)st.st_size;
        if (relative > 0) target += sizeValue;
        else if (relative < 0) target -= sizeValue;
        else target = sizeValue;
        if (target < 0) target = 0;
        if (ftruncate(fd, (off_t)target) != 0) {
            fprintf(err, "truncate: %s: %s\n", path, strerror(errno));
            status = 1;
        }
        close(fd);
    }
    return status;
}

#pragma mark - umask

__attribute__((used, visibility("default")))
int peak_umask_main(int argc, char **argv)
{
    FILE *out = PeakCmdOut();
    FILE *err = PeakCmdErr();
    if (argc < 2) {
        mode_t current = umask(0);
        umask(current);
        fprintf(out, "%03o\n", current);
        return 0;
    }
    mode_t newMask = 0;
    if (PeakParseMode(argv[1], &newMask) != 0) {
        fprintf(err, "umask: invalid octal mask '%s'\n", argv[1]);
        return 1;
    }
    umask(newMask);
    return 0;
}

#pragma mark - mktemp

__attribute__((used, visibility("default")))
int peak_mktemp_main(int argc, char **argv)
{
    FILE *out = PeakCmdOut();
    FILE *err = PeakCmdErr();
    int makeDirectory = 0;
    const char *tmpPrefix = NULL;
    const char *templateArg = NULL;
    int unsafeNameOnly = 0;
    int index = 1;
    while (index < argc) {
        const char *arg = argv[index];
        if (strcmp(arg, "-d") == 0 || strcmp(arg, "--directory") == 0) {
            makeDirectory = 1;
            index++;
        } else if (strcmp(arg, "-u") == 0 || strcmp(arg, "--dry-run") == 0) {
            unsafeNameOnly = 1;
            index++;
        } else if (strcmp(arg, "-q") == 0 || strcmp(arg, "--quiet") == 0) {
            index++;
        } else if (strcmp(arg, "-t") == 0 || strcmp(arg, "--suffix") == 0) {
            if (index + 1 >= argc) { fprintf(err, "mktemp: -t requires a prefix\n"); return 1; }
            tmpPrefix = argv[index + 1];
            index += 2;
        } else if (arg[0] == '-' && arg[1] != '\0') {
            fprintf(err, "mktemp: unsupported option %s\n", arg);
            return 1;
        } else {
            templateArg = arg;
            index++;
            if (index < argc) {
                fprintf(err, "mktemp: too many templates\n");
                return 1;
            }
        }
    }
    if (tmpPrefix && templateArg) {
        fprintf(err, "mktemp: cannot combine -t with a template\n");
        return 1;
    }
    const char *tmpDir = getenv("TMPDIR");
    if (!tmpDir || !*tmpDir) tmpDir = "/tmp";
    char buffer[PATH_MAX];
    if (tmpPrefix) {
        snprintf(buffer, sizeof(buffer), "%s/%s.XXXXXXXX", tmpDir, tmpPrefix);
    } else if (templateArg) {
        if (strchr(templateArg, '/')) snprintf(buffer, sizeof(buffer), "%s", templateArg);
        else snprintf(buffer, sizeof(buffer), "%s/%s", tmpDir, templateArg);
        size_t length = strlen(buffer);
        if (length < 6 || strcmp(buffer + length - 6, "XXXXXX") != 0) {
            size_t suffix = strspn(buffer + length, "");
            (void)suffix;
            if (length + 8 >= sizeof(buffer)) { fprintf(err, "mktemp: template too long\n"); return 1; }
            if (length == 0 || buffer[length - 1] != '.') strcat(buffer, ".");
            strcat(buffer, "XXXXXX");
        }
    } else {
        snprintf(buffer, sizeof(buffer), "%s/tmp.XXXXXXXX", tmpDir);
    }
    if (unsafeNameOnly) {
        // Replace trailing Xs with pseudo-random characters without creating the file.
        size_t length = strlen(buffer);
        unsigned int seed = (unsigned int)getpid() ^ (unsigned int)time(NULL);
        static const char alphabet[] = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
        for (size_t i = length; i > 0 && buffer[i - 1] == 'X'; i--) {
            seed = seed * 1103515245u + 12345u;
            buffer[i - 1] = alphabet[(seed >> 16) % 62];
        }
        fprintf(out, "%s\n", buffer);
        return 0;
    }
    if (makeDirectory) {
        if (!mkdtemp(buffer)) {
            fprintf(err, "mktemp: %s: %s\n", buffer, strerror(errno));
            return 1;
        }
    } else {
        int fd = mkstemp(buffer);
        if (fd < 0) {
            fprintf(err, "mktemp: %s: %s\n", buffer, strerror(errno));
            return 1;
        }
        close(fd);
    }
    fprintf(out, "%s\n", buffer);
    return 0;
}

#pragma mark - xattr

static int PeakXattrList(const char *path, int longFormat, int countPrefix, FILE *out, FILE *err)
{
    ssize_t size = listxattr(path, NULL, 0, 0);
    if (size < 0) {
        fprintf(err, "xattr: %s: %s\n", path, strerror(errno));
        return 1;
    }
    if (size == 0) return 0;
    char *names = malloc((size_t)size);
    if (!names) return 1;
    ssize_t got = listxattr(path, names, (size_t)size, 0);
    if (got < 0) {
        fprintf(err, "xattr: %s: %s\n", path, strerror(errno));
        free(names);
        return 1;
    }
    ssize_t offset = 0;
    while (offset < got) {
        const char *name = names + offset;
        if (countPrefix) fprintf(out, "%s: ", path);
        if (longFormat) {
            ssize_t valueSize = getxattr(path, name, NULL, 0, 0, 0);
            if (valueSize >= 0 && valueSize <= 1024 * 1024) {
                char *value = malloc((size_t)(valueSize + 1));
                if (value) {
                    ssize_t readSize = getxattr(path, name, value, (size_t)valueSize, 0, 0);
                    if (readSize < 0) readSize = 0;
                    value[readSize] = '\0';
                    fprintf(out, "%s: %s\n", name, value);
                    free(value);
                } else {
                    fprintf(out, "%s\n", name);
                }
            } else {
                fprintf(out, "%s\n", name);
            }
        } else {
            fprintf(out, "%s\n", name);
        }
        offset += (ssize_t)strlen(name) + 1;
    }
    free(names);
    return 0;
}

__attribute__((used, visibility("default")))
int peak_xattr_main(int argc, char **argv)
{
    FILE *out = PeakCmdOut();
    FILE *err = PeakCmdErr();
    int longFormat = 0;
    int clearAll = 0;
    const char *printName = NULL;
    const char *writeName = NULL;
    const char *writeValue = NULL;
    const char *deleteName = NULL;
    int index = 1;
    while (index < argc) {
        const char *arg = argv[index];
        if (strcmp(arg, "-l") == 0 || strcmp(arg, "--long") == 0) {
            longFormat = 1; index++;
        } else if (strcmp(arg, "-c") == 0 || strcmp(arg, "--clear") == 0) {
            clearAll = 1; index++;
        } else if (strcmp(arg, "-p") == 0 || strcmp(arg, "--print") == 0) {
            if (index + 1 >= argc) { fprintf(err, "xattr: -p requires an attribute name\n"); return 1; }
            printName = argv[index + 1]; index += 2;
        } else if (strcmp(arg, "-w") == 0 || strcmp(arg, "--write") == 0) {
            if (index + 2 >= argc) { fprintf(err, "xattr: -w requires name and value\n"); return 1; }
            writeName = argv[index + 1]; writeValue = argv[index + 2]; index += 3;
        } else if (strcmp(arg, "-d") == 0 || strcmp(arg, "--delete") == 0) {
            if (index + 1 >= argc) { fprintf(err, "xattr: -d requires an attribute name\n"); return 1; }
            deleteName = argv[index + 1]; index += 2;
        } else if (strcmp(arg, "--") == 0) {
            index++; break;
        } else if (arg[0] == '-' && arg[1] != '\0') {
            fprintf(err, "xattr: unsupported option %s\n", arg); return 1;
        } else {
            break;
        }
    }
    if (index >= argc) {
        fprintf(err, "usage: xattr [-l] [-c] [-p name] [-w name value] [-d name] file...\n");
        return 1;
    }
    int status = 0;
    int fileCount = argc - index;
    for (; index < argc; index++) {
        const char *path = argv[index];
        if (writeName) {
            if (setxattr(path, writeName, writeValue, strlen(writeValue), 0, 0) != 0) {
                fprintf(err, "xattr: %s: %s\n", path, strerror(errno));
                status = 1;
            }
        } else if (printName) {
            ssize_t valueSize = getxattr(path, printName, NULL, 0, 0, 0);
            if (valueSize < 0) {
                fprintf(err, "xattr: %s: %s: %s\n", path, printName, strerror(errno));
                status = 1;
                continue;
            }
            char *value = malloc((size_t)valueSize + 1);
            if (!value) { status = 1; continue; }
            ssize_t got = getxattr(path, printName, value, (size_t)valueSize, 0, 0);
            if (got < 0) {
                fprintf(err, "xattr: %s: %s: %s\n", path, printName, strerror(errno));
                status = 1;
            } else {
                fwrite(value, 1, (size_t)got, out);
                if (got == 0 || value[got - 1] != '\n') fputc('\n', out);
            }
            free(value);
        } else if (deleteName) {
            if (removexattr(path, deleteName, 0) != 0) {
                fprintf(err, "xattr: %s: %s\n", path, strerror(errno));
                status = 1;
            }
        } else if (clearAll) {
            ssize_t size = listxattr(path, NULL, 0, 0);
            if (size <= 0) continue;
            char *names = malloc((size_t)size);
            if (!names) { status = 1; continue; }
            ssize_t got = listxattr(path, names, (size_t)size, 0);
            if (got > 0) {
                ssize_t offset = 0;
                while (offset < got) {
                    const char *name = names + offset;
                    removexattr(path, name, 0);
                    offset += (ssize_t)strlen(name) + 1;
                }
            }
            free(names);
        } else {
            if (PeakXattrList(path, longFormat, fileCount > 1, out, err) != 0) status = 1;
        }
    }
    return status;
}

#pragma mark - install

__attribute__((used, visibility("default")))
int peak_install_main(int argc, char **argv)
{
    FILE *err = PeakCmdErr();
    int directoryMode = 0;
    int preserveTimes = 0;
    int createLeadingDirs = 0;
    int haveMode = 0;
    mode_t mode = 0755;
    int index = 1;
    while (index < argc) {
        const char *arg = argv[index];
        if (strcmp(arg, "-d") == 0) { directoryMode = 1; index++; }
        else if (strcmp(arg, "-p") == 0) { preserveTimes = 1; index++; }
        else if (strcmp(arg, "-D") == 0) { createLeadingDirs = 1; index++; }
        else if (strcmp(arg, "-v") == 0) { index++; }
        else if (strcmp(arg, "-m") == 0) {
            if (index + 1 >= argc || PeakParseMode(argv[index + 1], &mode) != 0) {
                fprintf(err, "install: invalid mode\n"); return 1;
            }
            haveMode = 1; index += 2;
        } else if (strncmp(arg, "-m", 2) == 0 && arg[2]) {
            if (PeakParseMode(arg + 2, &mode) != 0) { fprintf(err, "install: invalid mode\n"); return 1; }
            haveMode = 1; index++;
        } else if (strcmp(arg, "--") == 0) {
            index++; break;
        } else if (arg[0] == '-' && arg[1] != '\0') {
            fprintf(err, "install: unsupported option %s\n", arg); return 1;
        } else {
            break;
        }
    }
    if (index >= argc) {
        fprintf(err, "usage: install [-d] [-m mode] [-p] [-D] source... destination\n");
        return 1;
    }
    int status = 0;
    if (directoryMode) {
        mode_t dirMode = haveMode ? mode : 0755;
        for (; index < argc; index++) {
            if (PeakMkdirParents(argv[index], dirMode) != 0) {
                fprintf(err, "install: %s: %s\n", argv[index], strerror(errno));
                status = 1;
            } else if (chmod(argv[index], dirMode) != 0) {
                fprintf(err, "install: %s: %s\n", argv[index], strerror(errno));
                status = 1;
            }
        }
        return status;
    }
    if (argc - index < 2) {
        fprintf(err, "install: missing destination\n");
        return 1;
    }
    const char *destination = argv[argc - 1];
    int sourceCount = argc - index - 1;
    struct stat dstStat;
    int destinationIsDir = (stat(destination, &dstStat) == 0 && S_ISDIR(dstStat.st_mode));
    if (sourceCount > 1 && !destinationIsDir) {
        fprintf(err, "install: target '%s' is not a directory\n", destination);
        return 1;
    }
    if (createLeadingDirs && !destinationIsDir) {
        char parent[PATH_MAX];
        snprintf(parent, sizeof(parent), "%s", destination);
        char *slash = strrchr(parent, '/');
        if (slash && slash != parent) {
            *slash = '\0';
            PeakMkdirParents(parent, 0755);
        }
    }
    for (int i = index; i < argc - 1; i++) {
        const char *source = argv[i];
        char target[PATH_MAX];
        if (destinationIsDir) {
            const char *base = strrchr(source, '/');
            base = base ? base + 1 : source;
            snprintf(target, sizeof(target), "%s/%s", destination, base);
        } else {
            snprintf(target, sizeof(target), "%s", destination);
        }
        if (PeakCopyRegularFile(source, target, haveMode ? mode : 0755, preserveTimes) != 0) {
            fprintf(err, "install: %s -> %s: %s\n", source, target, strerror(errno));
            status = 1;
        }
    }
    return status;
}

// MARK: - /var/jb 转换后的原生存取命令加载器（Main 命令 peak_jb_main）

typedef struct {
    void *entry;
    int argc;
    char **argv;
    int status;
} PeakJBInvoke;

static void *PeakJBWorker(void *raw)
{
    PeakJBInvoke *invoke = (PeakJBInvoke *)raw;
    int (*fn)(int, char **) = (int (*)(int, char **))invoke->entry;
    invoke->status = fn(invoke->argc, invoke->argv);
    return NULL;
}

static pthread_mutex_t gPeakJBFdMutex = PTHREAD_MUTEX_INITIALIZER;

__attribute__((used, visibility("default")))
int peak_jb_main(int argc, char **argv)
{
    if (argc < 1 || !argv[0]) return 2;
    static NSDictionary *meta = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [[NSBundle mainBundle] pathForResource:@"JBCommands" ofType:@"plist"];
        if (path) {
            meta = [NSDictionary dictionaryWithContentsOfFile:path];
        }
    });
    FILE *err = PeakCmdErr();
    NSString *name = [NSString stringWithUTF8String:argv[0]] ?: @"";
    NSString *base = name.lastPathComponent;
    NSDictionary *entry = meta[base] ?: meta[name] ?: meta[base.lowercaseString];
    if (![entry isKindOfClass:[NSDictionary class]]) {
        fprintf(err, "%s: command not found\n", argv[0]);
        fflush(err);
        return 127;
    }
    NSString *file = entry[@"file"];
    unsigned long long entryOff = [entry[@"entry"] unsignedLongLongValue];
    NSString *full = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:
                      [@"Frameworks/JB" stringByAppendingPathComponent:file]];
    if (!file.length || ![[NSFileManager defaultManager] fileExistsAtPath:full]) {
        fprintf(err, "%s: converted dylib missing\n", argv[0]);
        fflush(err);
        return 127;
    }
    pthread_mutex_lock(&gPeakJBFdMutex);
    struct sigaction savedPipe;
    memset(&savedPipe, 0, sizeof(savedPipe));
    sigaction(SIGPIPE, NULL, &savedPipe);
    signal(SIGPIPE, SIG_IGN);
    void *handle = dlopen(full.fileSystemRepresentation, RTLD_LAZY | RTLD_LOCAL);
    if (!handle) {
        const char *e = dlerror();
        fprintf(err, "%s: %s\n", argv[0], e ? e : "dlopen failed");
        fflush(err);
        sigaction(SIGPIPE, &savedPipe, NULL);
        pthread_mutex_unlock(&gPeakJBFdMutex);
        return 127;
    }
    uintptr_t baseAddr = 0;
    NSString *suffix = [@"/JB/" stringByAppendingString:file];
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *iname = _dyld_get_image_name(i);
        if (iname && strstr(iname, suffix.UTF8String)) {
            baseAddr = (uintptr_t)_dyld_get_image_header(i);
            break;
        }
    }
    if (!baseAddr) {
        void *sym = dlsym(handle, "main");
        if (sym) baseAddr = (uintptr_t)sym - (uintptr_t)entryOff;
    }
    if (!baseAddr) {
        fprintf(err, "%s: cannot locate loaded image\n", argv[0]);
        fflush(err);
        sigaction(SIGPIPE, &savedPipe, NULL);
        pthread_mutex_unlock(&gPeakJBFdMutex);
        return 127;
    }
    int outFd = fileno(PeakCmdOut());
    int errFd = fileno(PeakCmdErr());
    fflush(stdout);
    fflush(stderr);
    int savedOut = dup(STDOUT_FILENO);
    int savedErr = dup(STDERR_FILENO);
    if (outFd >= 0) dup2(outFd, STDOUT_FILENO);
    if (errFd >= 0) dup2(errFd, STDERR_FILENO);
    PeakJBInvoke invoke;
    invoke.entry = (void *)(baseAddr + (uintptr_t)entryOff);
    invoke.argc = argc;
    invoke.argv = argv;
    invoke.status = 0;
    pthread_t thread;
    int code = 127;
    if (pthread_create(&thread, NULL, PeakJBWorker, &invoke) == 0) {
        void *retval = NULL;
        pthread_join(thread, &retval);
        if (retval != NULL) code = (int)(intptr_t)retval;
        else code = invoke.status;
    }
    fflush(NULL);
    if (savedOut >= 0) { dup2(savedOut, STDOUT_FILENO); close(savedOut); }
    if (savedErr >= 0) { dup2(savedErr, STDERR_FILENO); close(savedErr); }
    sigaction(SIGPIPE, &savedPipe, NULL);
    pthread_mutex_unlock(&gPeakJBFdMutex);
    return code;
}

extern char *PeakToolchainRunArgv(int argc, char **argv, const char *cwd, int *status);

static int peak_toolchain_main(int argc, char **argv)
{
    char cwd[PATH_MAX];
    if (!getcwd(cwd, sizeof(cwd))) {
        snprintf(cwd, sizeof(cwd), "%s", "/");
    }
    int status = 0;
    char *output = PeakToolchainRunArgv(argc, argv, cwd, &status);
    FILE *out = PeakCmdOut();
    if (output) {
        size_t length = strlen(output);
        if (length > 0) fwrite(output, 1, length, out);
        if (length == 0 || output[length - 1] != '\n') fputc('\n', out);
        fflush(out);
        free(output);
    }
    return status;
}

__attribute__((used, visibility("default")))
int peak_xcodebuild_main(int argc, char **argv) { return peak_toolchain_main(argc, argv); }
__attribute__((used, visibility("default")))
int peak_xcrun_main(int argc, char **argv) { return peak_toolchain_main(argc, argv); }
__attribute__((used, visibility("default")))
int peak_xcode_select_main(int argc, char **argv) { return peak_toolchain_main(argc, argv); }
__attribute__((used, visibility("default")))
int peak_codesign_main(int argc, char **argv) { return peak_toolchain_main(argc, argv); }
__attribute__((used, visibility("default")))
int peak_ldid_main(int argc, char **argv) { return peak_toolchain_main(argc, argv); }
__attribute__((used, visibility("default")))
int peak_zsign_main(int argc, char **argv) { return peak_toolchain_main(argc, argv); }
__attribute__((used, visibility("default")))
int peak_swift_main(int argc, char **argv) { return peak_toolchain_main(argc, argv); }
__attribute__((used, visibility("default")))
int peak_swiftc_main(int argc, char **argv) { return peak_toolchain_main(argc, argv); }
__attribute__((used, visibility("default")))
int peak_actool_main(int argc, char **argv) { return peak_toolchain_main(argc, argv); }
__attribute__((used, visibility("default")))
int peak_bash_main(int argc, char **argv) { return peak_toolchain_main(argc, argv); }
__attribute__((used, visibility("default")))
int peak_zsh_main(int argc, char **argv) { return peak_toolchain_main(argc, argv); }

#else

// Public build: nothing exported (the runtime is not embedded).
typedef int PeakShellCommandsPublicStub;

#endif
