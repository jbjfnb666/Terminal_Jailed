//
//  PeakSSHServer.m
//  Terminal_Jailed Developer
//
//  In-process SSH/SFTP server built on libssh (ported from the FilzaSlop
//  WQSSHServer design). The server runs entirely inside Terminal_JailedDev, so no
//  external sshd binary or jailbreak is required. Shell sessions execute
//  commands through the embedded a-Shell ios_system runtime; SFTP is served
//  from the app's Documents directory.
//

#import "PeakSSHServer.h"
#include <math.h>
#import <Foundation/Foundation.h>
#import <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/// 终端 help/状态是否使用英文：跟随应用语言（L10n.install() 会写入 TERMINAL_JAILED_UI_LANG）。
static BOOL PeakSSHIsEnglishUI(void)
{
    const char *overrideLang = getenv("TERMINAL_JAILED_UI_LANG");
    if (overrideLang && *overrideLang) {
        return strncmp(overrideLang, "zh", 2) != 0;
    }
    static BOOL english = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *lang = [NSBundle mainBundle].preferredLocalizations.firstObject ?: @"en";
        english = ![lang.lowercaseString hasPrefix:@"zh"];
    });
    return english;
}

extern char *PeakToolchainRunLine(const char *line, const char *cwd, int *status);
extern char *PeakCommandDirsTextC(void);
extern char *TerminalJailedSystemCommandC(const char *line);

// 读写锁：SSH 与含 cd 的命令持有写锁（独占），普通 dash/sh 命令持有读锁，可并发执行。
static pthread_rwlock_t gPeakIOSRuntimeLock = PTHREAD_RWLOCK_INITIALIZER;

void PeakIOSRuntimeLock(void)
{
    pthread_rwlock_wrlock(&gPeakIOSRuntimeLock);
}

void PeakIOSRuntimeUnlock(void)
{
    pthread_rwlock_unlock(&gPeakIOSRuntimeLock);
}

void PeakIOSRuntimeReaderLock(void)
{
    pthread_rwlock_rdlock(&gPeakIOSRuntimeLock);
}

void PeakIOSRuntimeReaderUnlock(void)
{
    pthread_rwlock_unlock(&gPeakIOSRuntimeLock);
}

static _Atomic(int) gPeakToolchainNested = 0;

void PeakIOSRuntimeToolchainEnter(void)
{
    atomic_fetch_add(&gPeakToolchainNested, 1);
}

void PeakIOSRuntimeToolchainExit(void)
{
    atomic_fetch_sub(&gPeakToolchainNested, 1);
}

int PeakIOSRuntimeToolchainActive(void)
{
    return atomic_load(&gPeakToolchainNested) > 0;
}

#ifdef TERMINAL_JAILED_DEVELOPER

#import <dirent.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <limits.h>
#import <poll.h>
#import <string.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/time.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <netinet/in.h>
#import <unistd.h>

#include <libssh/libssh.h>
#include <libssh/server.h>
#include <libssh/sftp.h>

// The vendored header guards these behind WITH_SERVER, while the runtime
// library exposes them. Declare the server entry points explicitly.
extern sftp_session sftp_server_new(ssh_session session, ssh_channel chan);
extern int sftp_server_init(sftp_session sftp);
extern void sftp_server_free(sftp_session sftp);

typedef FILE *(*PeakPopenFn)(const char *, const char *);
typedef int (*PeakGetStatusFn)(void);
typedef int (*PeakKillFn)(void);

// MAIN-linked commands in PeakShellCommands.m, resolved by ios_system via RTLD_DEFAULT.
extern int peak_truncate_main(int argc, char **argv);
extern int peak_umask_main(int argc, char **argv);
extern int peak_xattr_main(int argc, char **argv);
extern int peak_mktemp_main(int argc, char **argv);
extern int peak_install_main(int argc, char **argv);
extern int peak_which_main(int argc, char **argv);
extern int peak_xcodebuild_main(int argc, char **argv);
extern int peak_xcrun_main(int argc, char **argv);
extern int peak_xcode_select_main(int argc, char **argv);
extern int peak_codesign_main(int argc, char **argv);
extern int peak_ldid_main(int argc, char **argv);
extern int peak_zsign_main(int argc, char **argv);
extern int peak_swift_main(int argc, char **argv);
extern int peak_swiftc_main(int argc, char **argv);
extern int peak_actool_main(int argc, char **argv);
extern int peak_bash_main(int argc, char **argv);
extern int peak_zsh_main(int argc, char **argv);
extern int peak_jb_main(int argc, char **argv);
static void *const PeakShellCommandsAnchor[] __attribute__((used)) = {
    (void *)peak_truncate_main,
    (void *)peak_umask_main,
    (void *)peak_xattr_main,
    (void *)peak_mktemp_main,
    (void *)peak_install_main,
    (void *)peak_which_main,
    (void *)peak_xcodebuild_main,
    (void *)peak_xcrun_main,
    (void *)peak_xcode_select_main,
    (void *)peak_codesign_main,
    (void *)peak_ldid_main,
    (void *)peak_zsign_main,
    (void *)peak_swift_main,
    (void *)peak_swiftc_main,
    (void *)peak_actool_main,
    (void *)peak_bash_main,
    (void *)peak_zsh_main,
    (void *)peak_jb_main,
};
static volatile void *gPeakShellCommandsAnchor = NULL;

static ssh_bind gPeakBind;
static ssh_key gPeakHostKey;
static NSString *gPeakHostKeyPath;
static pthread_t gPeakListenerThread;
static BOOL gPeakSSHRunning;
static NSInteger gPeakSSHPort = 2222;
static NSString *gPeakSSHLastError;
static NSObject *gPeakSSHLock;
static PeakPopenFn gPeakPopen;
static PeakGetStatusFn gPeakGetStatus;
static PeakKillFn gPeakKill;

static NSObject *PeakSSHLockObject(void)
{
    if (!gPeakSSHLock) gPeakSSHLock = [NSObject new];
    return gPeakSSHLock;
}

static void PeakSSHLog(NSString *message)
{
    NSLog(@"[PeakSSH] %@", message);
}

static NSString *PeakSSHDocumentsDirectory(void)
{
    NSString *documents = [NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    if (!documents.length) documents = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    [[NSFileManager defaultManager] createDirectoryAtPath:documents
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    // getcwd() 与沙盒真实路径使用 /private/var/...，统一解析符号链接，保证提示符 ~ 与 SFTP 根目录一致。
    NSString *resolved = [documents stringByResolvingSymlinksInPath];
    return resolved.length ? resolved : documents;
}

static NSString *PeakSSHHostKeyFilePath(void)
{
    NSString *sshDir = [PeakSSHDocumentsDirectory() stringByAppendingPathComponent:@".ssh"];
    [[NSFileManager defaultManager] createDirectoryAtPath:sshDir
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    return [sshDir stringByAppendingPathComponent:@"terminal_jailed_ssh_host_rsa"];
}

static BOOL PeakSSHLibraryAvailable(void)
{
    return dlsym(RTLD_DEFAULT, "ssh_bind_new") != NULL &&
           dlsym(RTLD_DEFAULT, "ssh_handle_key_exchange") != NULL;
}

static void PeakSSHLoadIOSRuntime(void)
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gPeakPopen = (PeakPopenFn)dlsym(RTLD_DEFAULT, "ios_popen");
        gPeakGetStatus = (PeakGetStatusFn)dlsym(RTLD_DEFAULT, "ios_getCommandStatus");
        gPeakKill = (PeakKillFn)dlsym(RTLD_DEFAULT, "ios_kill");
        if (!gPeakPopen) {
            NSString *framework = [NSBundle.mainBundle.bundlePath
                stringByAppendingPathComponent:@"Frameworks/ios_system.framework/ios_system"];
            void *handle = dlopen(framework.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
            if (handle) {
                gPeakPopen = (PeakPopenFn)dlsym(handle, "ios_popen");
                gPeakGetStatus = (PeakGetStatusFn)dlsym(handle, "ios_getCommandStatus");
                gPeakKill = (PeakKillFn)dlsym(handle, "ios_kill");
                uint8_t *join = (uint8_t *)dlsym(handle, "joinMainThread");
                if (join) *join = 0;
            }
        }
    });
}

#pragma mark - Channel helpers

static BOOL PeakChannelWriteAll(ssh_channel channel, const void *data, size_t length)
{
    const uint8_t *bytes = (const uint8_t *)data;
    while (length > 0) {
        uint32_t chunk = (uint32_t)(length > 65536 ? 65536 : length);
        int sent = ssh_channel_write(channel, bytes, chunk);
        if (sent <= 0) return NO;
        bytes += sent;
        length -= (size_t)sent;
    }
    return YES;
}

static BOOL PeakChannelWriteString(ssh_channel channel, NSString *string)
{
    NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return YES;
    return PeakChannelWriteAll(channel, data.bytes, data.length);
}

/// 终端模式输出：把单独的 \n 转为 \r\n，避免 SSH 客户端出现阶梯状换行。
static BOOL PeakChannelWriteTerminal(ssh_channel channel, const uint8_t *bytes,
                                     size_t length, uint8_t *lastByte)
{
    uint8_t buffer[4096];
    size_t used = 0;
    for (size_t i = 0; i < length; i++) {
        uint8_t c = bytes[i];
        if (c == '\n' && *lastByte != '\r') {
            if (used + 2 > sizeof(buffer)) {
                if (!PeakChannelWriteAll(channel, buffer, used)) return NO;
                used = 0;
            }
            buffer[used++] = '\r';
        }
        if (used + 1 > sizeof(buffer)) {
            if (!PeakChannelWriteAll(channel, buffer, used)) return NO;
            used = 0;
        }
        buffer[used++] = c;
        *lastByte = c;
    }
    if (used > 0) return PeakChannelWriteAll(channel, buffer, used);
    return YES;
}

static BOOL PeakSSHAuthorizedPassword(const char *user, const char *password)
{
    if (!user || !password) return NO;
    NSString *configured = [NSUserDefaults.standardUserDefaults stringForKey:@"TerminalJailedSSHPassword"];
    const char *expected = configured.length ? configured.UTF8String : "alpine";
    if (strcmp(password, expected) != 0) return NO;
    return strcmp(user, "mobile") == 0 || strcmp(user, "root") == 0 || strcmp(user, "terminal_jailed") == 0;
}

#pragma mark - Shell command execution

@interface PeakSSHShellState : NSObject
@property (nonatomic, copy) NSString *cwd;
@property (nonatomic, copy) NSString *previousDirectory;
@property (nonatomic, copy) NSString *user;
@end

@implementation PeakSSHShellState
@end

static NSString *PeakSSHDisplayPath(PeakSSHShellState *state)
{
    NSString *home = PeakSSHDocumentsDirectory();
    NSString *cwd = state.cwd;
    if ([cwd isEqualToString:home]) return @"~";
    NSString *prefix = [home stringByAppendingString:@"/"];
    if ([cwd hasPrefix:prefix]) return [@"~" stringByAppendingString:[cwd substringFromIndex:home.length]];
    return cwd;
}

static NSString *PeakSSHPrompt(PeakSSHShellState *state)
{
    return [NSString stringWithFormat:@"\x1b[1;32m%@@terminal_jailed\x1b[0m:\x1b[1;34m%@\x1b[0m$ ",
            state.user, PeakSSHDisplayPath(state)];
}

static NSString *PeakSSHExpandCDPath(PeakSSHShellState *state, NSString *raw)
{
    NSString *home = PeakSSHDocumentsDirectory();
    NSString *target = raw;
    if (!target.length || [target isEqualToString:@"~"]) target = home;
    else if ([target isEqualToString:@"-"]) target = state.previousDirectory ?: state.cwd;
    else if ([target hasPrefix:@"~/"]) target = [home stringByAppendingPathComponent:[target substringFromIndex:2]];
    if (![target isAbsolutePath]) target = [state.cwd stringByAppendingPathComponent:target];
    return target.stringByStandardizingPath;
}

static BOOL PeakSSHChangeDirectory(PeakSSHShellState *state, NSString *raw)
{
    NSString *target = PeakSSHExpandCDPath(state, raw);
    BOOL isDirectory = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:target isDirectory:&isDirectory] || !isDirectory) {
        return NO;
    }
    if (chdir(target.fileSystemRepresentation) != 0) return NO;
    char resolved[PATH_MAX] = {0};
    if (getcwd(resolved, sizeof(resolved))) {
        NSString *actual = [NSString stringWithUTF8String:resolved];
        if (actual.length) {
            state.previousDirectory = state.cwd;
            state.cwd = actual;
        }
    }
    return YES;
}

/// 判断命令行是否包含 shell 复合语法（此类行交给 ios_system 自己的解析器处理）。
static BOOL PeakSSHHasShellSyntax(NSString *line)
{
    NSArray<NSString *> *operators = @[@"&&", @"||", @";", @"|", @">", @"<", @"`", @"$(", @"$", @"*", @"?", @"~"];
    for (NSString *op in operators) {
        if ([line rangeOfString:op].location != NSNotFound) return YES;
    }
    return NO;
}

static NSString *PeakShellQuote(NSString *value)
{
    if (!value.length) return @"''";
    return [NSString stringWithFormat:@"'%@'",
        [value stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
}

static BOOL PeakSSHScanToken(NSString *text, NSUInteger *cursor, NSString **tokenOut)
{
    NSUInteger length = text.length;
    NSUInteger index = *cursor;
    NSCharacterSet *space = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    while (index < length && [space characterIsMember:[text characterAtIndex:index]]) index++;
    if (index >= length) { *cursor = index; return NO; }
    NSMutableString *token = [NSMutableString string];
    unichar quote = 0;
    BOOL escaped = NO;
    while (index < length) {
        unichar c = [text characterAtIndex:index];
        if (escaped) {
            [token appendFormat:@"%C", c];
            escaped = NO;
            index++;
            continue;
        }
        if (c == '\\' && quote != '\'') {
            escaped = YES;
            index++;
            continue;
        }
        if (quote) {
            if (c == quote) quote = 0; else [token appendFormat:@"%C", c];
            index++;
            continue;
        }
        if (c == '\'' || c == '"') {
            quote = c;
            index++;
            continue;
        }
        if ([space characterIsMember:c]) break;
        [token appendFormat:@"%C", c];
        index++;
    }
    *cursor = index;
    if (tokenOut) *tokenOut = token;
    return YES;
}

static BOOL PeakSSHParseTimeoutDuration(NSString *raw, NSTimeInterval *out)
{
    NSString *text = [[raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
    if (!text.length) return NO;
    double multiplier = 1;
    unichar last = [text characterAtIndex:text.length - 1];
    if (last >= 'a' && last <= 'z') {
        switch (last) {
            case 's': multiplier = 1; break;
            case 'm': multiplier = 60; break;
            case 'h': multiplier = 3600; break;
            case 'd': multiplier = 86400; break;
            default: return NO;
        }
        text = [text substringToIndex:text.length - 1];
    }
    if (!text.length) return NO;
    errno = 0;
    char *end = NULL;
    double value = strtod(text.UTF8String, &end);
    if (errno || !end || *end != '\0' || !isfinite(value) || value < 0) return NO;
    double result = value * multiplier;
    if (!isfinite(result) || result < 0) return NO;
    if (out) *out = result;
    return YES;
}

/// 识别行首 timeout 命令，返回 YES 表示该行以 timeout 开头（可能带 timeoutError）。
static BOOL PeakSSHStripTimeoutPrefix(NSString *line, NSString **commandOut,
                                      NSTimeInterval *timeoutOut, NSString **errorOut)
{
    NSUInteger cursor = 0;
    NSString *token = nil;
    if (!PeakSSHScanToken(line, &cursor, &token)) return NO;
    if (![[token lowercaseString] isEqualToString:@"timeout"]) return NO;
    while (PeakSSHScanToken(line, &cursor, &token)) {
        if ([token isEqualToString:@"--help"] || [token isEqualToString:@"-h"]) {
            if (errorOut) *errorOut = @"help";
            return YES;
        }
        if ([token isEqualToString:@"--"]) continue;
        if ([token hasPrefix:@"-"] && token.length > 1) {
            if ([token isEqualToString:@"-s"] || [token isEqualToString:@"--signal"] ||
                [token isEqualToString:@"-k"] || [token isEqualToString:@"--kill-after"]) {
                NSString *ignored = nil;
                if (!PeakSSHScanToken(line, &cursor, &ignored)) {
                    if (errorOut) *errorOut = [NSString stringWithFormat:@"%@ requires an argument", token];
                    return YES;
                }
                continue;
            }
            if ([token isEqualToString:@"-v"] || [token isEqualToString:@"--verbose"] ||
                [token isEqualToString:@"--preserve-status"] || [token isEqualToString:@"--foreground"] ||
                [token hasPrefix:@"--signal="] || [token hasPrefix:@"--kill-after="] ||
                [token hasPrefix:@"-s"] || [token hasPrefix:@"-k"]) {
                continue;
            }
            if (errorOut) *errorOut = [NSString stringWithFormat:@"invalid option '%@'", token];
            return YES;
        }
        NSTimeInterval seconds = 0;
        if (!PeakSSHParseTimeoutDuration(token, &seconds)) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"invalid duration '%@'", token];
            return YES;
        }
        NSString *remaining = [[line substringFromIndex:MIN(cursor, line.length)]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!remaining.length) {
            if (errorOut) *errorOut = @"missing command";
            return YES;
        }
        if (commandOut) *commandOut = remaining;
        if (timeoutOut) *timeoutOut = seconds;
        return YES;
    }
    if (errorOut) *errorOut = @"missing duration and command";
    return YES;
}

static void PeakSSHFinishChannel(ssh_channel channel, int exitStatus);
static void PeakSSHRunLine(ssh_channel channel, PeakSSHShellState *state,
                           NSString *line, BOOL terminalMode)
{
    NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!trimmed.length) return;

    NSTimeInterval sshTimeout = 0; // 0 表示默认不设置 timeout
    NSString *timeoutCommand = nil;
    NSString *timeoutError = nil;
    NSTimeInterval lineTimeout = 0;
    if (PeakSSHStripTimeoutPrefix(trimmed, &timeoutCommand, &lineTimeout, &timeoutError)) {
        if (timeoutError.length) {
            if (![timeoutError isEqualToString:@"help"]) {
                PeakChannelWriteString(channel, [NSString stringWithFormat:@"timeout: %@\r\n", timeoutError]);
            }
            NSString *usage = PeakSSHIsEnglishUI()
                ? @"Usage: timeout [OPTION] <seconds> COMMAND [ARG]...\r\n  Seconds accept decimals and s/m/h/d suffixes with no upper limit; 0 disables timeout. Terminal has no timeout by default.\r\n"
                : @"用法：timeout [选项] <秒数> <命令> [参数...]\r\n  秒数支持小数与 s/m/h/d 后缀，不设上限；0 表示不超时。终端默认不设置 timeout。\r\n";
            PeakChannelWriteString(channel, usage);
            return;
        }
        trimmed = timeoutCommand;
        sshTimeout = lineTimeout > 0 ? lineTimeout : 0;
    }

    NSRange spaceRange = [trimmed rangeOfCharacterFromSet:[NSCharacterSet whitespaceCharacterSet]];
    NSString *command = spaceRange.location == NSNotFound
        ? trimmed : [trimmed substringToIndex:spaceRange.location];
    NSString *rest = spaceRange.location == NSNotFound
        ? @"" : [[trimmed substringFromIndex:spaceRange.location]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    BOOL compound = PeakSSHHasShellSyntax(trimmed);

    if (!compound && [command isEqualToString:@"cd"]) {
        if (!PeakSSHChangeDirectory(state, rest)) {
            PeakChannelWriteString(channel, [NSString stringWithFormat:@"cd: %@: No such file or directory\r\n", rest.length ? rest : @""]);
        }
        return;
    }
    if (!compound && [command isEqualToString:@"pwd"]) {
        PeakChannelWriteString(channel, [state.cwd stringByAppendingString:@"\r\n"]);
        return;
    }
    if (!compound && ([command isEqualToString:@"export"] || [command isEqualToString:@"unset"])) {
        if ([command isEqualToString:@"export"]) {
            if (!rest.length) {
                extern char **environ;
                for (char **entry = environ; entry && *entry; entry++) {
                    PeakChannelWriteString(channel, [NSString stringWithFormat:@"%s\r\n", *entry]);
                }
                return;
            }
            NSRange equal = [rest rangeOfString:@"="];
            if (equal.location != NSNotFound) {
                NSString *name = [rest substringToIndex:equal.location];
                NSString *value = [rest substringFromIndex:equal.location + 1];
                if (name.length && [name rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_"]].location == NSNotFound) {
                    setenv(name.UTF8String, value.UTF8String, 1);
                    return;
                }
            }
            return;
        } else if (rest.length) {
            unsetenv(rest.UTF8String);
            return;
        }
    }
    if (!compound && ([command isEqualToString:@"env"] || [command isEqualToString:@"printenv"])) {
        if (rest.length == 0) {
            extern char **environ;
            for (char **entry = environ; entry && *entry; entry++) {
                PeakChannelWriteString(channel, [NSString stringWithFormat:@"%s\r\n", *entry]);
            }
            return;
        }
        if ([command isEqualToString:@"env"] && ([rest isEqualToString:@"--dirs"] || [rest isEqualToString:@"--paths"])) {
            char *rawDirs = PeakCommandDirsTextC();
            NSString *out = rawDirs ? [NSString stringWithUTF8String:rawDirs] : @"";
            if (rawDirs) free(rawDirs);
            if (out.length) PeakChannelWriteString(channel, [out stringByReplacingOccurrencesOfString:@"\n" withString:@"\r\n"]);
            if (![out hasSuffix:@"\n"]) PeakChannelWriteString(channel, @"\r\n");
            return;
        }
        if ([command isEqualToString:@"printenv"]) {
            NSArray<NSString *> *names = [rest componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            for (NSString *name in names) {
                if (!name.length) continue;
                const char *value = getenv(name.UTF8String);
                if (value) PeakChannelWriteString(channel, [NSString stringWithFormat:@"%s\r\n", value]);
            }
            return;
        }
    }
    if (!compound && ([command isEqualToString:@"help"] || [command isEqualToString:@"?"])) {
        NSString *help;
        if (PeakSSHIsEnglishUI()) {
            help = [NSString stringWithFormat:
                @"Terminal_Jailed Developer SSH (a-Shell 2.4.0)\r\n"
                @"  shell     sh/dash · python3 · perl · vim · clang · wasmkit · ffmpeg · curl\r\n"
                @"  tools     ssh · scp · sftp · gix/lg2 · gawk · zip/unzip · unrar · tar · make\r\n"
                @"            node · lua · jq · sqlite3 · gzip · awk · sed · grep · find\r\n"
                @"  builtins  cd · pwd · export · unset · env [--dirs] · timeout <sec> <cmd> · clear · exit\r\n"
                @"  server    ssh -p %ld mobile@<device-ip>  (password alpine, users mobile/root/terminal_jailed)\r\n"
                @"  sftp      sftp -P %ld mobile@<device-ip>\r\n"
                @"  note      Use interactive full-screen programs (vim editing, top, etc.) in the App; SSH is a line shell + SFTP.\r\n",
                (long)(gPeakSSHRunning ? gPeakSSHPort : PeakSSHServerPort()),
                (long)(gPeakSSHRunning ? gPeakSSHPort : PeakSSHServerPort())];
        } else {
            help = [NSString stringWithFormat:
                @"Terminal_Jailed Developer SSH (a-Shell 2.4.0)\r\n"
                @"  shell     sh/dash · python3 · perl · vim · clang · wasmkit · ffmpeg · curl\r\n"
                @"  tools     ssh · scp · sftp · gix/lg2 · gawk · zip/unzip · unrar · tar · make\r\n"
                @"            node · lua · jq · sqlite3 · gzip · awk · sed · grep · find\r\n"
                @"  builtins  cd · pwd · export · unset · env [--dirs] · timeout <sec> <cmd> · clear · exit\r\n"
                @"  server    ssh -p %ld mobile@<device-ip>  (密码 alpine，用户 mobile/root/terminal_jailed)\r\n"
                @"  sftp      sftp -P %ld mobile@<device-ip>\r\n"
                @"  注意：交互式全屏程序（vim 编辑、top 等）请在 App 内使用；SSH 为行式 shell + SFTP。\r\n",
                (long)(gPeakSSHRunning ? gPeakSSHPort : PeakSSHServerPort()),
                (long)(gPeakSSHRunning ? gPeakSSHPort : PeakSSHServerPort())];
        }
        PeakChannelWriteString(channel, help);
        return;
    }
    if (!compound && [command isEqualToString:@"sshd"]) {
        PeakChannelWriteString(channel, [PeakSSHServerStatusText() stringByAppendingString:@"\r\n"]);
        return;
    }
    if ([trimmed isEqualToString:@"clear"]) {
        PeakChannelWriteString(channel, @"\x1b[2J\x1b[H");
        return;
    }
    if (!compound) {
        char *sysOut = TerminalJailedSystemCommandC(trimmed.UTF8String);
        if (sysOut) {
            NSString *text = [NSString stringWithUTF8String:sysOut] ?: @"";
            free(sysOut);
            NSString *wire = [text stringByReplacingOccurrencesOfString:@"\n" withString:@"\r\n"];
            PeakChannelWriteString(channel, wire);
            if (wire.length && ![wire hasSuffix:@"\r\n"]) PeakChannelWriteString(channel, @"\r\n");
            PeakSSHFinishChannel(channel, 0);
            return;
        }
    }

    // 端侧工具链命令（xcodebuild/clang/codesign/bash/zsh 等）直接交给 Swift 桥，
    // 避免 SSH 写锁与工具链内部 AShellBridge 嵌套调用互相等待。
    NSString *firstWord = [[trimmed componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] firstObject];
    static NSSet<NSString *> *toolchainCommands = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        toolchainCommands = [NSSet setWithArray:@[@"xcodebuild", @"xcrun", @"xcode-select", @"codesign", @"ldid", @"zsign",
                                                   @"swift", @"swiftc", @"actool", @"bash", @"zsh"]];
    });
    if (firstWord && !PeakSSHHasShellSyntax(trimmed) && [toolchainCommands containsObject:firstWord.lowercaseString]) {
        int toolStatus = 0;
        char *out = PeakToolchainRunLine(trimmed.UTF8String, state.cwd.UTF8String, &toolStatus);
        if (out) {
            NSString *text = [NSString stringWithUTF8String:out] ?: @"";
            free(out);
            NSString *wire = [text stringByReplacingOccurrencesOfString:@"\n" withString:@"\r\n"];
            PeakChannelWriteString(channel, wire);
            if (wire.length && ![wire hasSuffix:@"\r\n"]) PeakChannelWriteString(channel, @"\r\n");
        }
        PeakSSHFinishChannel(channel, toolStatus);
        return;
    }

    PeakSSHLoadIOSRuntime();
    if (!gPeakPopen) {
        PeakChannelWriteString(channel, @"ios_system runtime not loaded\r\n");
        return;
    }

    // 复合语法（; && | 重定向 变量/通配符展开）交给 a-Shell 自带的 POSIX dash 执行；
    // 单条命令直接交给 ios_system，以避免 dash 额外开销。
    NSString *shellLine;
    if (PeakSSHHasShellSyntax(trimmed)) {
        shellLine = [NSString stringWithFormat:@"dash -c %@ 2>&1", PeakShellQuote(trimmed)];
    } else {
        shellLine = trimmed;
        if ([shellLine rangeOfString:@">"].location == NSNotFound) {
            shellLine = [shellLine stringByAppendingString:@" 2>&1"];
        }
    }

    // 默认不设置 timeout；仅在行首使用 timeout 命令或显式参数时生效。
    PeakIOSRuntimeLock();
    const char *cwd = state.cwd.fileSystemRepresentation;
    if (cwd) chdir(cwd);
    setenv("PWD", state.cwd.UTF8String, 1);
    setenv("USER", state.user.UTF8String, 1);
    setenv("LOGNAME", state.user.UTF8String, 1);
    setenv("SHELL", [[NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"bin/sh"] UTF8String], 1);

    FILE *file = gPeakPopen(shellLine.UTF8String, "r");
    if (!file) {
        int status = gPeakGetStatus ? gPeakGetStatus() : 0;
        NSString *message;
        if (PeakSSHIsEnglishUI()) {
            message = status != 0
                ? [NSString stringWithFormat:@"command returned status %d: %@\r\n", status, trimmed]
                : [NSString stringWithFormat:@"unable to start command: %@\r\n", trimmed];
        } else {
            message = status != 0
                ? [NSString stringWithFormat:@"命令返回状态 %d: %@\r\n", status, trimmed]
                : [NSString stringWithFormat:@"无法启动命令: %@\r\n", trimmed];
        }
        PeakChannelWriteString(channel, message);
        PeakIOSRuntimeUnlock();
        return;
    }

    int fd = fileno(file);
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    char buffer[8192];
    uint8_t lastByte = 0;
    BOOL eof = NO;
    BOOL timedOut = NO;
    BOOL killed = NO;
    BOOL writeFailed = NO;
    BOOL hasTimeout = sshTimeout > 0;
    NSTimeInterval deadline = hasTimeout ? [NSDate timeIntervalSinceReferenceDate] + sshTimeout : 0;

    while (1) {
        while (1) {
            ssize_t count = read(fd, buffer, sizeof(buffer));
            if (count > 0) {
                BOOL written;
                if (terminalMode) {
                    written = PeakChannelWriteTerminal(channel, (const uint8_t *)buffer, (size_t)count, &lastByte);
                } else {
                    written = PeakChannelWriteAll(channel, buffer, (size_t)count);
                }
                if (!written) {
                    writeFailed = YES;
                    break;
                }
            } else if (count == 0) {
                eof = YES;
                break;
            } else {
                if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                if (errno == EINTR) continue;
                eof = YES;
                break;
            }
        }
        if (eof || writeFailed) break;
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        if (hasTimeout && now >= deadline) {
            timedOut = YES;
            if (!killed) {
                killed = YES;
                if (gPeakKill) gPeakKill();
            }
            break;
        }
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int ready = poll(&pfd, 1, 80);
        if (ready > 0 && (pfd.revents & (POLLHUP | POLLERR | POLLNVAL))) {
            // 下一轮 read 会读到 EOF；若仍有残留数据也会被读走。
            continue;
        }
    }

    if (!eof && (killed || writeFailed)) {
        if (!killed) {
            killed = YES;
            if (gPeakKill) gPeakKill();
        }
        NSTimeInterval graceEnd = [NSDate timeIntervalSinceReferenceDate] + 1.0;
        while ([NSDate timeIntervalSinceReferenceDate] < graceEnd) {
            ssize_t count = read(fd, buffer, sizeof(buffer));
            if (count > 0) {
                if (!writeFailed) {
                    if (terminalMode) {
                        PeakChannelWriteTerminal(channel, (const uint8_t *)buffer, (size_t)count, &lastByte);
                    } else {
                        PeakChannelWriteAll(channel, buffer, (size_t)count);
                    }
                }
            } else if (count == 0) {
                eof = YES;
                break;
            } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                break;
            }
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLIN;
            pfd.revents = 0;
            poll(&pfd, 1, 50);
        }
    }
    if (eof) fclose(file);
    if (timedOut) {
        NSString *notice = PeakSSHIsEnglishUI()
            ? [NSString stringWithFormat:
                @"\r\n⏱ Command timed out (%.0f s), terminated: %@\r\n",
                sshTimeout, trimmed]
            : [NSString stringWithFormat:
                @"\r\n⏱ 命令执行超时（%.0f 秒），已终止：%@\r\n",
                sshTimeout, trimmed];
        PeakChannelWriteString(channel, notice);
    }

    char resolved[PATH_MAX] = {0};
    if (getcwd(resolved, sizeof(resolved)) && resolved[0]) {
        NSString *newCwd = [NSString stringWithUTF8String:resolved];
        if (newCwd.length && ![newCwd isEqualToString:state.cwd]) {
            state.previousDirectory = state.cwd;
            state.cwd = newCwd;
        }
    }
    PeakIOSRuntimeUnlock();
}

static void PeakSSHFinishChannel(ssh_channel channel, int exitStatus)
{
    if (!channel) return;
    ssh_channel_request_send_exit_status(channel, exitStatus);
    ssh_channel_send_eof(channel);
    ssh_channel_close(channel);
}

#pragma mark - SFTP

typedef struct {
    int fd;
    DIR *dir;
    char *path;
} PeakSFTPHandle;

static NSString *PeakSFTPRoot(void)
{
    return PeakSSHDocumentsDirectory();
}

static NSString *PeakSFTPPath(const char *raw)
{
    NSString *path = raw ? [NSString stringWithUTF8String:raw] : @"/";
    if (!path.length) path = @"/";
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *component in path.pathComponents) {
        if (!component.length || [component isEqualToString:@"/"] ||
            [component isEqualToString:@"."]) continue;
        if ([component isEqualToString:@".."]) {
            if (parts.count) [parts removeLastObject];
            continue;
        }
        [parts addObject:component];
    }
    NSString *root = PeakSFTPRoot();
    return parts.count ? [root stringByAppendingPathComponent:
        [parts componentsJoinedByString:@"/"]] : root;
}

static sftp_attributes PeakSFTPAttributes(NSString *path, const struct stat *st)
{
    sftp_attributes attributes = calloc(1, sizeof(struct sftp_attributes_struct));
    if (!attributes) return NULL;
    attributes->flags = SSH_FILEXFER_ATTR_SIZE | SSH_FILEXFER_ATTR_PERMISSIONS |
        SSH_FILEXFER_ATTR_ACMODTIME | SSH_FILEXFER_ATTR_UIDGID;
    attributes->size = (uint64_t)st->st_size;
    attributes->permissions = (uint32_t)st->st_mode;
    attributes->uid = (uint32_t)st->st_uid;
    attributes->gid = (uint32_t)st->st_gid;
    attributes->atime = (uint32_t)st->st_atime;
    attributes->mtime = (uint32_t)st->st_mtime;
    attributes->atime64 = (uint64_t)st->st_atime;
    attributes->mtime64 = (uint64_t)st->st_mtime;
    attributes->type = S_ISDIR(st->st_mode) ? SSH_FILEXFER_TYPE_DIRECTORY :
        S_ISLNK(st->st_mode) ? SSH_FILEXFER_TYPE_SYMLINK :
        S_ISREG(st->st_mode) ? SSH_FILEXFER_TYPE_REGULAR :
        SSH_FILEXFER_TYPE_SPECIAL;
    NSString *name = path.lastPathComponent ?: @"/";
    attributes->name = strdup(name.UTF8String ?: "");
    attributes->longname = strdup(name.UTF8String ?: "");
    return attributes;
}

static void PeakSFTPReplyStat(sftp_client_message message, NSString *path, BOOL link)
{
    struct stat st;
    int result = link ? lstat(path.fileSystemRepresentation, &st)
                      : stat(path.fileSystemRepresentation, &st);
    if (result != 0) {
        sftp_reply_status(message, errno == ENOENT ? SSH_FX_NO_SUCH_FILE :
            errno == EACCES ? SSH_FX_PERMISSION_DENIED : SSH_FX_FAILURE, NULL);
        return;
    }
    sftp_attributes attributes = PeakSFTPAttributes(path, &st);
    if (!attributes) {
        sftp_reply_status(message, SSH_FX_FAILURE, NULL);
        return;
    }
    sftp_reply_attr(message, attributes);
    sftp_attributes_free(attributes);
}

static PeakSFTPHandle *PeakSFTPGetHandle(sftp_session sftp, ssh_string handle)
{
    if (!handle) return NULL;
    return (PeakSFTPHandle *)sftp_handle(sftp, handle);
}

static int PeakSFTPOpenFlags(uint32_t flags)
{
    int openFlags = 0;
    if ((flags & SSH_FXF_READ) && (flags & SSH_FXF_WRITE))
        openFlags |= O_RDWR;
    else if (flags & SSH_FXF_WRITE)
        openFlags |= O_WRONLY;
    else
        openFlags |= O_RDONLY;
    if (flags & SSH_FXF_APPEND) openFlags |= O_APPEND;
    if (flags & SSH_FXF_CREAT) openFlags |= O_CREAT;
    if (flags & SSH_FXF_TRUNC) openFlags |= O_TRUNC;
    if (flags & SSH_FXF_EXCL) openFlags |= O_EXCL;
    return openFlags;
}

static void PeakSFTPRunSession(ssh_session session, ssh_channel channel)
{
    sftp_session sftp = sftp_server_new(session, channel);
    if (!sftp) {
        PeakSSHLog(@"sftp_server_new failed");
        return;
    }
    if (sftp_server_init(sftp) != SSH_OK) {
        PeakSSHLog(@"sftp_server_init failed");
        sftp_server_free(sftp);
        return;
    }
    PeakSSHLog(@"sftp session started");

    while (gPeakSSHRunning && ssh_channel_is_open(channel)) {
        sftp_client_message message = sftp_get_client_message(sftp);
        if (!message) break;
        uint8_t type = sftp_client_message_get_type(message);
        const char *rawPath = sftp_client_message_get_filename(message);
        NSString *path = PeakSFTPPath(rawPath);

        switch (type) {
            case SSH_FXP_REALPATH: {
                struct stat st;
                if (stat(path.fileSystemRepresentation, &st) != 0) {
                    sftp_reply_status(message, SSH_FX_NO_SUCH_FILE, NULL);
                    break;
                }
                sftp_attributes attributes = PeakSFTPAttributes(path, &st);
                NSString *requested = rawPath ? @(rawPath) : @"/";
                sftp_reply_name(message, requested.UTF8String, attributes);
                break;
            }
            case SSH_FXP_STAT:
                PeakSFTPReplyStat(message, path, NO);
                break;
            case SSH_FXP_LSTAT:
                PeakSFTPReplyStat(message, path, YES);
                break;
            case SSH_FXP_OPEN: {
                int fd = open(path.fileSystemRepresentation,
                    PeakSFTPOpenFlags(message->flags), 0644);
                if (fd < 0) {
                    sftp_reply_status(message, errno == ENOENT ? SSH_FX_NO_SUCH_FILE :
                        errno == EACCES ? SSH_FX_PERMISSION_DENIED : SSH_FX_FAILURE, NULL);
                    break;
                }
                PeakSFTPHandle *handle = calloc(1, sizeof(PeakSFTPHandle));
                handle->fd = fd;
                handle->dir = NULL;
                ssh_string value = sftp_handle_alloc(sftp, handle);
                if (!value) {
                    close(fd);
                    free(handle);
                    sftp_reply_status(message, SSH_FX_FAILURE, NULL);
                } else {
                    sftp_reply_handle(message, value);
                }
                break;
            }
            case SSH_FXP_READ: {
                PeakSFTPHandle *handle = PeakSFTPGetHandle(sftp, message->handle);
                if (!handle || handle->fd < 0) {
                    sftp_reply_status(message, SSH_FX_INVALID_HANDLE, NULL);
                    break;
                }
                NSUInteger length = message->len;
                if (length > 256 * 1024) length = 256 * 1024;
                void *buffer = malloc(length ?: 1);
                ssize_t got = pread(handle->fd, buffer, length, (off_t)message->offset);
                if (got > 0) {
                    sftp_reply_data(message, buffer, (int)got);
                } else if (got == 0) {
                    sftp_reply_status(message, SSH_FX_EOF, NULL);
                } else {
                    sftp_reply_status(message, SSH_FX_FAILURE, NULL);
                }
                free(buffer);
                break;
            }
            case SSH_FXP_WRITE: {
                PeakSFTPHandle *handle = PeakSFTPGetHandle(sftp, message->handle);
                if (!handle || handle->fd < 0 || !message->data) {
                    sftp_reply_status(message, SSH_FX_INVALID_HANDLE, NULL);
                    break;
                }
                const void *bytes = ssh_string_data(message->data);
                size_t length = ssh_string_len(message->data);
                ssize_t written = pwrite(handle->fd, bytes, length, (off_t)message->offset);
                sftp_reply_status(message, written == (ssize_t)length ?
                    SSH_FX_OK : SSH_FX_FAILURE, NULL);
                break;
            }
            case SSH_FXP_CLOSE: {
                PeakSFTPHandle *handle = PeakSFTPGetHandle(sftp, message->handle);
                if (!handle) {
                    sftp_reply_status(message, SSH_FX_INVALID_HANDLE, NULL);
                    break;
                }
                if (handle->fd >= 0) close(handle->fd);
                if (handle->dir) closedir(handle->dir);
                free(handle->path);
                sftp_handle_remove(sftp, handle);
                free(handle);
                sftp_reply_status(message, SSH_FX_OK, NULL);
                break;
            }
            case SSH_FXP_OPENDIR: {
                DIR *dir = opendir(path.fileSystemRepresentation);
                if (!dir) {
                    sftp_reply_status(message, errno == ENOENT ? SSH_FX_NO_SUCH_FILE :
                        errno == EACCES ? SSH_FX_PERMISSION_DENIED : SSH_FX_FAILURE, NULL);
                    break;
                }
                PeakSFTPHandle *handle = calloc(1, sizeof(PeakSFTPHandle));
                handle->fd = -1;
                handle->dir = dir;
                handle->path = strdup(path.UTF8String ?: "/");
                ssh_string value = sftp_handle_alloc(sftp, handle);
                if (!value) {
                    closedir(dir);
                    free(handle->path);
                    free(handle);
                    sftp_reply_status(message, SSH_FX_FAILURE, NULL);
                } else {
                    sftp_reply_handle(message, value);
                }
                break;
            }
            case SSH_FXP_READDIR: {
                PeakSFTPHandle *handle = PeakSFTPGetHandle(sftp, message->handle);
                if (!handle || !handle->dir) {
                    sftp_reply_status(message, SSH_FX_INVALID_HANDLE, NULL);
                    break;
                }
                NSUInteger count = 0;
                NSString *dirPath = handle->path ? @(handle->path) : path;
                while (count < 128) {
                    struct dirent *entry = readdir(handle->dir);
                    if (!entry) break;
                    NSString *name = @(entry->d_name);
                    if ([name isEqualToString:@"."] || [name isEqualToString:@".."])
                        continue;
                    NSString *child = [dirPath stringByAppendingPathComponent:name];
                    struct stat st;
                    if (lstat(child.fileSystemRepresentation, &st) != 0) continue;
                    sftp_attributes attributes = PeakSFTPAttributes(child, &st);
                    if (!attributes) continue;
                    sftp_reply_names_add(message, name.UTF8String,
                        name.UTF8String, attributes);
                    count++;
                }
                if (count == 0) sftp_reply_status(message, SSH_FX_EOF, NULL);
                else sftp_reply_names(message);
                break;
            }
            case SSH_FXP_REMOVE: {
                int result = unlink(path.fileSystemRepresentation);
                sftp_reply_status(message, result == 0 ? SSH_FX_OK :
                    errno == ENOENT ? SSH_FX_NO_SUCH_FILE :
                    errno == EACCES ? SSH_FX_PERMISSION_DENIED : SSH_FX_FAILURE, NULL);
                break;
            }
            case SSH_FXP_MKDIR: {
                int result = mkdir(path.fileSystemRepresentation, 0755);
                sftp_reply_status(message, result == 0 ? SSH_FX_OK :
                    errno == EEXIST ? SSH_FX_FILE_ALREADY_EXISTS :
                    errno == EACCES ? SSH_FX_PERMISSION_DENIED : SSH_FX_FAILURE, NULL);
                break;
            }
            case SSH_FXP_RMDIR: {
                int result = rmdir(path.fileSystemRepresentation);
                sftp_reply_status(message, result == 0 ? SSH_FX_OK :
                    errno == ENOENT ? SSH_FX_NO_SUCH_PATH :
                    errno == EACCES ? SSH_FX_PERMISSION_DENIED : SSH_FX_FAILURE, NULL);
                break;
            }
            case SSH_FXP_RENAME: {
                const char *rawNew = sftp_client_message_get_data(message);
                if (!rawNew) rawNew = message->str_data;
                NSString *newPath = PeakSFTPPath(rawNew);
                int result = rename(path.fileSystemRepresentation, newPath.fileSystemRepresentation);
                sftp_reply_status(message, result == 0 ? SSH_FX_OK :
                    errno == ENOENT ? SSH_FX_NO_SUCH_FILE :
                    errno == EACCES ? SSH_FX_PERMISSION_DENIED : SSH_FX_FAILURE, NULL);
                break;
            }
            case SSH_FXP_SYMLINK: {
                const char *target = sftp_client_message_get_data(message);
                if (!target) target = message->str_data;
                int result = target ? symlink(target, path.fileSystemRepresentation) : -1;
                sftp_reply_status(message, result == 0 ? SSH_FX_OK : SSH_FX_FAILURE, NULL);
                break;
            }
            case SSH_FXP_READLINK: {
                char target[PATH_MAX] = {0};
                ssize_t length = readlink(path.fileSystemRepresentation, target, sizeof(target) - 1);
                if (length <= 0) {
                    sftp_reply_status(message, SSH_FX_NO_SUCH_FILE, NULL);
                } else {
                    struct stat st;
                    lstat(path.fileSystemRepresentation, &st);
                    sftp_attributes attributes = PeakSFTPAttributes(path, &st);
                    sftp_reply_name(message, target, attributes);
                }
                break;
            }
            case SSH_FXP_SETSTAT:
            case SSH_FXP_FSETSTAT: {
                sftp_attributes attr = message->attr;
                PeakSFTPHandle *handle = type == SSH_FXP_FSETSTAT
                    ? PeakSFTPGetHandle(sftp, message->handle) : NULL;
                int fd = handle ? handle->fd : -1;
                if (fd < 0) fd = open(path.fileSystemRepresentation, O_RDONLY);
                if (attr && (attr->flags & SSH_FILEXFER_ATTR_SIZE) && fd >= 0)
                    ftruncate(fd, (off_t)attr->size);
                if (attr && (attr->flags & SSH_FILEXFER_ATTR_PERMISSIONS)) {
                    if (fd >= 0) fchmod(fd, attr->permissions & 07777);
                    else chmod(path.fileSystemRepresentation, attr->permissions & 07777);
                }
                if (fd >= 0 && !handle) close(fd);
                sftp_reply_status(message, SSH_FX_OK, NULL);
                break;
            }
            case SSH_FXP_FSTAT: {
                PeakSFTPHandle *handle = PeakSFTPGetHandle(sftp, message->handle);
                if (!handle || handle->fd < 0) {
                    sftp_reply_status(message, SSH_FX_INVALID_HANDLE, NULL);
                    break;
                }
                struct stat st;
                if (fstat(handle->fd, &st) != 0) {
                    sftp_reply_status(message, SSH_FX_FAILURE, NULL);
                    break;
                }
                sftp_attributes attributes = PeakSFTPAttributes(path, &st);
                sftp_reply_attr(message, attributes);
                sftp_attributes_free(attributes);
                break;
            }
            default:
                sftp_reply_status(message, SSH_FX_OP_UNSUPPORTED, NULL);
                break;
        }
        sftp_client_message_free(message);
    }

    sftp_server_free(sftp);
    PeakSSHLog(@"sftp session ended");
}

#pragma mark - SSH client thread

typedef NS_ENUM(NSInteger, PeakSSHSessionMode) {
    PeakSSHSessionModeNone = 0,
    PeakSSHSessionModeShell,
    PeakSSHSessionModeExec,
    PeakSSHSessionModeSFTP,
};

static void PeakSSHShellLoop(ssh_session session, ssh_channel channel, const char *user)
{
    PeakSSHShellState *state = [PeakSSHShellState new];
    state.cwd = PeakSSHDocumentsDirectory();
    state.previousDirectory = state.cwd;
    state.user = user ? [NSString stringWithUTF8String:user] : @"mobile";

    NSString *banner = [NSString stringWithFormat:
        @"Terminal_Jailed Developer SSH · a-Shell 2.4.0\r\n"
        @"user %@ · cwd %@ · type 'help' for commands\r\n",
        state.user, PeakSSHDisplayPath(state)];
    PeakChannelWriteString(channel, banner);
    PeakChannelWriteString(channel, PeakSSHPrompt(state));

    NSMutableData *lineData = [NSMutableData data];
    char buffer[2048];
    while (gPeakSSHRunning && ssh_channel_is_open(channel)) {
        int count = ssh_channel_read(channel, buffer, sizeof(buffer), 0);
        if (count <= 0) break;
        for (int i = 0; i < count; i++) {
            uint8_t c = (uint8_t)buffer[i];
            if (c == '\r' || c == '\n') {
                PeakChannelWriteString(channel, @"\r\n");
                NSString *line = lineData.length
                    ? [[NSString alloc] initWithData:lineData encoding:NSUTF8StringEncoding] : @"";
                if (!line) line = [[NSString alloc] initWithData:lineData encoding:NSISOLatin1StringEncoding];
                [lineData setLength:0];
                NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if ([trimmed isEqualToString:@"exit"] || [trimmed isEqualToString:@"logout"] ||
                    [trimmed isEqualToString:@"quit"]) {
                    PeakSSHFinishChannel(channel, 0);
                    return;
                }
                if (trimmed.length) {
                    PeakSSHRunLine(channel, state, trimmed, YES);
                }
                if (!gPeakSSHRunning || !ssh_channel_is_open(channel)) return;
                PeakChannelWriteString(channel, PeakSSHPrompt(state));
            } else if (c == 0x7f || c == 0x08) {
                if (lineData.length > 0) {
                    NSUInteger index = lineData.length - 1;
                    const uint8_t *bytes = lineData.bytes;
                    while (index > 0 && (bytes[index] & 0xC0) == 0x80) index--;
                    NSUInteger removed = lineData.length - index;
                    [lineData setLength:index];
                    NSString *erase = [@"" stringByPaddingToLength:removed * 3
                        withString:@"\b \b" startingAtIndex:0];
                    PeakChannelWriteString(channel, erase);
                }
            } else if (c == 0x03) {
                [lineData setLength:0];
                PeakChannelWriteString(channel, @"^C\r\n");
                PeakChannelWriteString(channel, PeakSSHPrompt(state));
            } else if (c == 0x04) {
                if (lineData.length == 0) {
                    PeakSSHFinishChannel(channel, 0);
                    return;
                }
            } else if (c == 0x0c) {
                PeakChannelWriteString(channel, @"\x1b[2J\x1b[H");
                PeakChannelWriteString(channel, PeakSSHPrompt(state));
                if (lineData.length) PeakChannelWriteAll(channel, lineData.bytes, lineData.length);
            } else if (c == 0x15) {
                NSUInteger removed = lineData.length;
                if (removed) {
                    [lineData setLength:0];
                    NSString *erase = [@"" stringByPaddingToLength:removed * 3
                        withString:@"\b \b" startingAtIndex:0];
                    PeakChannelWriteString(channel, erase);
                }
            } else if (c >= 0x20) {
                [lineData appendBytes:&c length:1];
                PeakChannelWriteAll(channel, &c, 1);
            }
        }
    }
    ssh_channel_send_eof(channel);
    ssh_channel_close(channel);
}

static void *PeakSSHClientThread(void *argument)
{
    ssh_session session = (ssh_session)argument;
    @autoreleasepool {
        if (!session) return NULL;
        if (ssh_handle_key_exchange(session) != SSH_OK) {
            PeakSSHLog([NSString stringWithFormat:@"key exchange failed: %s", ssh_get_error(session)]);
            ssh_disconnect(session);
            ssh_free(session);
            return NULL;
        }

        ssh_channel channel = NULL;
        char authenticatedUser[64] = {0};
        BOOL authenticated = NO;
        PeakSSHSessionMode mode = PeakSSHSessionModeNone;
        NSString *execCommand = nil;

        while (gPeakSSHRunning) {
            ssh_message message = ssh_message_get(session);
            if (!message) break;
            int type = ssh_message_type(message);
            int subtype = ssh_message_subtype(message);

            if (type == SSH_REQUEST_AUTH && !authenticated) {
                if (subtype == SSH_AUTH_METHOD_PASSWORD) {
                    const char *user = ssh_message_auth_user(message);
                    const char *password = ssh_message_auth_password(message);
                    if (PeakSSHAuthorizedPassword(user, password)) {
                        ssh_message_auth_reply_success(message, 0);
                        authenticated = YES;
                        strncpy(authenticatedUser, user, sizeof(authenticatedUser) - 1);
                        PeakSSHLog([NSString stringWithFormat:@"login user=%s", user]);
                        ssh_message_free(message);
                        continue;
                    }
                }
                ssh_message_auth_set_methods(message, SSH_AUTH_METHOD_PASSWORD);
                ssh_message_reply_default(message);
            } else if (authenticated && type == SSH_REQUEST_CHANNEL_OPEN &&
                       subtype == SSH_CHANNEL_SESSION) {
                channel = ssh_message_channel_request_open_reply_accept(message);
            } else if (authenticated && type == SSH_REQUEST_CHANNEL && channel) {
                if (subtype == SSH_CHANNEL_REQUEST_PTY ||
                    subtype == SSH_CHANNEL_REQUEST_WINDOW_CHANGE) {
                    ssh_message_channel_request_reply_success(message);
                } else if (subtype == SSH_CHANNEL_REQUEST_ENV) {
                    const char *name = ssh_message_channel_request_env_name(message);
                    const char *value = ssh_message_channel_request_env_value(message);
                    if (name && value && strncmp(name, "LC_", 3) == 0) {
                        setenv(name, value, 1);
                    }
                    ssh_message_channel_request_reply_success(message);
                } else if (subtype == SSH_CHANNEL_REQUEST_SHELL) {
                    ssh_message_channel_request_reply_success(message);
                    mode = PeakSSHSessionModeShell;
                    ssh_message_free(message);
                    break;
                } else if (subtype == SSH_CHANNEL_REQUEST_EXEC) {
                    const char *command = ssh_message_channel_request_command(message);
                    execCommand = command ? [NSString stringWithUTF8String:command] : @"";
                    ssh_message_channel_request_reply_success(message);
                    mode = PeakSSHSessionModeExec;
                    ssh_message_free(message);
                    break;
                } else if (subtype == SSH_CHANNEL_REQUEST_SUBSYSTEM) {
                    const char *subsystem = ssh_message_channel_request_subsystem(message);
                    if (subsystem && strcmp(subsystem, "sftp") == 0) {
                        ssh_message_channel_request_reply_success(message);
                        mode = PeakSSHSessionModeSFTP;
                        ssh_message_free(message);
                        break;
                    }
                    ssh_message_reply_default(message);
                } else {
                    ssh_message_reply_default(message);
                }
            } else {
                ssh_message_reply_default(message);
            }
            ssh_message_free(message);
        }

        if (!authenticated || !channel) {
            ssh_disconnect(session);
            ssh_free(session);
            return NULL;
        }

        setenv("USER", authenticatedUser, 1);
        setenv("LOGNAME", authenticatedUser, 1);
        setenv("HOME", NSHomeDirectory().UTF8String, 1);

        if (mode == PeakSSHSessionModeSFTP) {
            PeakSFTPRunSession(session, channel);
            PeakSSHFinishChannel(channel, 0);
        } else if (mode == PeakSSHSessionModeExec) {
            PeakSSHLoadIOSRuntime();
            PeakSSHShellState *state = [PeakSSHShellState new];
            state.cwd = PeakSSHDocumentsDirectory();
            state.previousDirectory = state.cwd;
            state.user = [NSString stringWithUTF8String:authenticatedUser];
            if (execCommand.length) {
                PeakSSHRunLine(channel, state, execCommand, NO);
            }
            PeakSSHFinishChannel(channel, 0);
        } else if (mode == PeakSSHSessionModeShell) {
            PeakSSHShellLoop(session, channel, authenticatedUser);
        }

        ssh_channel_free(channel);
        ssh_disconnect(session);
        ssh_free(session);
    }
    return NULL;
}

#pragma mark - Listener / lifecycle

static void *PeakSSHListener(void *argument)
{
    @autoreleasepool {
        while (gPeakSSHRunning) {
            ssh_session session = ssh_new();
            if (!session) break;
            if (ssh_bind_accept(gPeakBind, session) != SSH_OK) {
                ssh_free(session);
                if (!gPeakSSHRunning) break;
                usleep(20000);
                continue;
            }
            pthread_t thread;
            if (pthread_create(&thread, NULL, PeakSSHClientThread, session) == 0) {
                pthread_detach(thread);
            } else {
                ssh_disconnect(session);
                ssh_free(session);
            }
        }
    }
    return NULL;
}

static BOOL PeakSSHTryPort(NSInteger port, NSString **error)
{
    gPeakBind = ssh_bind_new();
    if (!gPeakBind) {
        if (error) *error = @"ssh_bind_new failed";
        return NO;
    }
    unsigned int bindPort = (unsigned int)port;
    ssh_bind_options_set(gPeakBind, SSH_BIND_OPTIONS_BINDADDR, "0.0.0.0");
    ssh_bind_options_set(gPeakBind, SSH_BIND_OPTIONS_BINDPORT, &bindPort);
    int keyResult = SSH_ERROR;
    if (gPeakHostKeyPath.length) {
        keyResult = ssh_bind_options_set(gPeakBind, SSH_BIND_OPTIONS_HOSTKEY,
            gPeakHostKeyPath.UTF8String);
    }
    if (keyResult != SSH_OK && gPeakHostKey) {
        keyResult = ssh_bind_options_set(gPeakBind, SSH_BIND_OPTIONS_IMPORT_KEY, gPeakHostKey);
    }
    if (ssh_bind_listen(gPeakBind) != SSH_OK) {
        if (error) *error = [NSString stringWithFormat:@"listen failed on port %ld: %s",
            (long)port, ssh_get_error(gPeakBind)];
        ssh_bind_free(gPeakBind);
        gPeakBind = NULL;
        return NO;
    }
    gPeakSSHPort = port;
    return YES;
}

static NSInteger PeakSSHConfiguredPort(void)
{
    id value = [NSUserDefaults.standardUserDefaults objectForKey:@"Terminal_JailedSSHPort"];
    NSInteger port = [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 2222;
    if (port < 1024 || port > 65535) port = 2222;
    return port;
}

BOOL PeakSSHServerStart(void)
{
    @synchronized (PeakSSHLockObject()) {
        if (gPeakSSHRunning) return YES;
        // 保持 PeakShellCommands.m 中的 MAIN 命令符号不被链接器裁剪。
        gPeakShellCommandsAnchor = (const void *)PeakShellCommandsAnchor;
        if (gPeakShellCommandsAnchor == NULL) return NO;
        if (!PeakSSHLibraryAvailable()) {
            gPeakSSHLastError = @"libssh is not linked in this build";
            return NO;
        }
        ssh_init();

        gPeakHostKeyPath = PeakSSHHostKeyFilePath();
        if (![[NSFileManager defaultManager] fileExistsAtPath:gPeakHostKeyPath]) {
            ssh_key key = NULL;
            if (ssh_pki_generate(SSH_KEYTYPE_RSA, 2048, &key) != SSH_OK || !key) {
                gPeakSSHLastError = @"failed to generate SSH host key";
                return NO;
            }
            if (ssh_pki_export_privkey_file(key, NULL, NULL, NULL,
                    gPeakHostKeyPath.fileSystemRepresentation) == SSH_OK) {
                chmod(gPeakHostKeyPath.fileSystemRepresentation, 0600);
            }
            gPeakHostKey = key;
        }

        gPeakSSHRunning = YES;
        BOOL bound = NO;
        NSString *lastError = nil;
        NSInteger requested = PeakSSHConfiguredPort();
        for (NSInteger port = requested; port < requested + 12 && port <= 65535; port++) {
            if (PeakSSHTryPort(port, &lastError)) { bound = YES; break; }
        }
        if (!bound) {
            gPeakSSHRunning = NO;
            gPeakSSHLastError = lastError ?: @"unable to bind SSH port";
            PeakSSHLog([NSString stringWithFormat:@"start failed: %@", gPeakSSHLastError]);
            return NO;
        }
        if (pthread_create(&gPeakListenerThread, NULL, PeakSSHListener, NULL) != 0) {
            gPeakSSHRunning = NO;
            if (gPeakBind) { ssh_bind_free(gPeakBind); gPeakBind = NULL; }
            gPeakSSHLastError = @"failed to create SSH listener thread";
            return NO;
        }
        gPeakSSHLastError = nil;
        PeakSSHLog([NSString stringWithFormat:@"started port=%ld url=%@",
            (long)gPeakSSHPort, PeakSSHServerURL()]);
        return YES;
    }
}

void PeakSSHServerStop(void)
{
    @synchronized (PeakSSHLockObject()) {
        if (!gPeakSSHRunning && !gPeakBind) return;
        gPeakSSHRunning = NO;
        if (gPeakBind) {
            socket_t listener = ssh_bind_get_fd(gPeakBind);
            if (listener != SSH_INVALID_SOCKET) shutdown(listener, SHUT_RDWR);
        }
        if (gPeakListenerThread) {
            pthread_join(gPeakListenerThread, NULL);
            gPeakListenerThread = 0;
        }
        if (gPeakBind) {
            ssh_bind_free(gPeakBind);
            gPeakBind = NULL;
        }
        if (gPeakHostKey) {
            ssh_key_free(gPeakHostKey);
            gPeakHostKey = NULL;
        }
        PeakSSHLog(@"stopped");
    }
}

BOOL PeakSSHServerIsRunning(void)
{
    return gPeakSSHRunning;
}

NSInteger PeakSSHServerPort(void)
{
    if (gPeakSSHRunning) return gPeakSSHPort;
    return PeakSSHConfiguredPort();
}

void PeakSSHServerSetPort(NSInteger port)
{
    if (port < 1024 || port > 65535) port = 2222;
    [NSUserDefaults.standardUserDefaults setInteger:port forKey:@"Terminal_JailedSSHPort"];
}

NSString *PeakSSHServerURL(void)
{
    struct ifaddrs *interfaces = NULL;
    NSString *ip = nil;
    if (getifaddrs(&interfaces) == 0) {
        for (struct ifaddrs *cursor = interfaces; cursor; cursor = cursor->ifa_next) {
            if (!cursor->ifa_addr || cursor->ifa_addr->sa_family != AF_INET) continue;
            NSString *name = [NSString stringWithUTF8String:cursor->ifa_name ?: ""];
            if ([name isEqualToString:@"lo0"]) continue;
            char address[INET_ADDRSTRLEN] = {0};
            struct sockaddr_in *sin = (struct sockaddr_in *)cursor->ifa_addr;
            if (!inet_ntop(AF_INET, &sin->sin_addr, address, sizeof(address))) continue;
            NSString *candidate = [NSString stringWithUTF8String:address];
            if ([name isEqualToString:@"en0"] || [name isEqualToString:@"en1"]) {
                ip = candidate;
                break;
            }
            if (!ip) ip = candidate;
        }
        freeifaddrs(interfaces);
    }
    return [NSString stringWithFormat:@"ssh -p %ld mobile@%@",
        (long)PeakSSHServerPort(), ip ?: @"127.0.0.1"];
}

NSString *PeakSSHServerLastError(void)
{
    return gPeakSSHLastError;
}

NSString *PeakSSHServerStatusText(void)
{
    NSInteger port = PeakSSHServerPort();
    BOOL english = PeakSSHIsEnglishUI();
    if (PeakSSHServerIsRunning()) {
        if (english) {
            return [NSString stringWithFormat:
                @"sshd: running (in-process libssh SSH/SFTP server)\n"
                @"  Port: %ld\n"
                @"  Users: mobile / root / terminal_jailed   Default password: alpine\n"
                @"  SSH:  %@\n"
                @"  SFTP: sftp -P %ld mobile@<device-ip>\n"
                @"  Root: App Documents (~)",
                (long)port, PeakSSHServerURL(), (long)port];
        }
        return [NSString stringWithFormat:
            @"sshd: 运行中（libssh 进程内 SSH/SFTP 服务）\n"
            @"  端口: %ld\n"
            @"  用户: mobile / root / terminal_jailed   默认密码: alpine\n"
            @"  SSH:  %@\n"
            @"  SFTP: sftp -P %ld mobile@<device-ip>\n"
            @"  根目录: App Documents（~）",
            (long)port, PeakSSHServerURL(), (long)port];
    }
    if (english) {
        NSString *error = gPeakSSHLastError.length ? [@"\n  Last error: " stringByAppendingString:gPeakSSHLastError] : @"";
        return [NSString stringWithFormat:
            @"sshd: not running\n"
            @"  Configured port: %ld\n"
            @"  Usage: sshd start | stop | restart | status | port <n> | url%@",
            (long)port, error];
    }
    NSString *error = gPeakSSHLastError.length ? [@"\n  上次错误: " stringByAppendingString:gPeakSSHLastError] : @"";
    return [NSString stringWithFormat:
        @"sshd: 未运行\n"
        @"  配置端口: %ld\n"
        @"  用法: sshd start | stop | restart | status | port <n> | url%@",
        (long)port, error];
}

#else

BOOL PeakSSHServerStart(void) { return NO; }
void PeakSSHServerStop(void) {}
BOOL PeakSSHServerIsRunning(void) { return NO; }
NSInteger PeakSSHServerPort(void) { return 0; }
void PeakSSHServerSetPort(NSInteger port) { (void)port; }
NSString *PeakSSHServerURL(void) { return @""; }
NSString *PeakSSHServerLastError(void) { return @"only available in Developer build"; }
NSString *PeakSSHServerStatusText(void) { return @"sshd: only available in Developer build"; }

#endif
