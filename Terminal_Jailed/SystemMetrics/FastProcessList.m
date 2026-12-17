#import "FastProcessList.h"
#include <stdlib.h>
#include <string.h>

static NSString *ProcessName(struct peak_proc_bsdinfo *info, const char *path, pid_t pid) {
    if (info != NULL && info->pbi_name[0] != '\0') {
        return [NSString stringWithUTF8String:info->pbi_name];
    }
    if (info != NULL && info->pbi_comm[0] != '\0') {
        return [NSString stringWithUTF8String:info->pbi_comm];
    }
    if (path != NULL && path[0] != '\0') {
        NSString *value = [NSString stringWithUTF8String:path];
        return value.lastPathComponent;
    }
    return [NSString stringWithFormat:@"pid-%d", pid];
}

NSArray<NSDictionary<NSString *, id> *> *FastProcessList(void) {
    int estimated = proc_listallpids(NULL, 0);
    if (estimated <= 0) return @[];

    int capacity = estimated + 128;
    pid_t *pids = calloc((size_t)capacity, sizeof(pid_t));
    if (pids == NULL) return @[];

    int bytes = proc_listallpids(pids, capacity * (int)sizeof(pid_t));
    if (bytes <= 0) {
        free(pids);
        return @[];
    }

    int count = bytes / (int)sizeof(pid_t);
    NSMutableArray<NSDictionary<NSString *, id> *> *rows =
        [NSMutableArray arrayWithCapacity:(NSUInteger)count];

    for (int index = 0; index < count; index++) {
        pid_t pid = pids[index];
        if (pid <= 0) continue;

        struct peak_proc_taskinfo taskInfo;
        memset(&taskInfo, 0, sizeof(taskInfo));
        int taskBytes = proc_pidinfo(pid, PEAK_PROC_PIDTASKINFO, 0, &taskInfo, sizeof(taskInfo));

        struct peak_proc_bsdinfo bsdInfo;
        memset(&bsdInfo, 0, sizeof(bsdInfo));
        int bsdBytes = proc_pidinfo(pid, PEAK_PROC_PIDTBSDINFO, 0, &bsdInfo, sizeof(bsdInfo));

        char path[PEAK_PROC_PIDPATHINFO_MAXSIZE];
        memset(path, 0, sizeof(path));
        proc_pidpath(pid, path, sizeof(path));

        NSString *name = ProcessName(bsdBytes == sizeof(bsdInfo) ? &bsdInfo : NULL,
                                     path,
                                     pid);
        uint64_t resident = taskBytes == sizeof(taskInfo) ? taskInfo.pti_resident_size : 0;
        uint32_t threads = taskBytes == sizeof(taskInfo) ? taskInfo.pti_threadnum : 0;
        uint64_t userTime = taskBytes == sizeof(taskInfo) ? taskInfo.pti_total_user : 0;
        uint64_t systemTime = taskBytes == sizeof(taskInfo) ? taskInfo.pti_total_system : 0;
        int32_t ppid = bsdBytes == sizeof(bsdInfo) ? (int32_t)bsdInfo.pbi_ppid : 0;

        [rows addObject:@{
            @"pid": @(pid),
            @"ppid": @(ppid),
            @"name": name ?: @"",
            @"path": path[0] != '\0' ? [NSString stringWithUTF8String:path] : @"",
            @"threads": @(threads),
            @"resident": @(resident),
            @"userTime": @(userTime),
            @"systemTime": @(systemTime)
        }];
    }

    free(pids);
    return rows;
}
