// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  ExptStore.m
//  移植自 WCLab（huami1314/WCLab，GPL-3.0-only）Sources/Core/ExptStore.m。
//

#import "ExptStore.h"
#import "WCSandbox.h"

#include <fcntl.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include <errno.h>

static const NSUInteger kMaxFileSize = 64 * 1024 * 1024;

NSString *const WCExptBackupSourceFile = @"source.txt";

@implementation WCExptStore

#pragma mark - 读写

/// 在 dirfd 下读 name。成功返回数据；失败返回 nil 并置 *errOut 为 errno。
static NSData *_Nullable WCReadAt(int dfd, NSString *name, int *errOut) {
    int fd = openat(dfd, name.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        if (errOut) *errOut = errno;
        return nil;
    }
    NSMutableData *buffer = [NSMutableData data];
    char chunk[65536];
    ssize_t n;
    BOOL ok = YES;
    while ((n = read(fd, chunk, sizeof(chunk))) > 0) {
        [buffer appendBytes:chunk length:(NSUInteger)n];
        if (buffer.length > kMaxFileSize) { ok = NO; break; }
    }
    if (n < 0) ok = NO;
    int saved = errno;
    close(fd);
    if (!ok) {
        if (errOut) *errOut = saved;
        return nil;
    }
    return buffer;
}

/// 在 dirfd 下整文件覆盖写 name。
static BOOL WCWriteAt(int dfd, NSString *name, NSData *data, int *errOut) {
    int fd = openat(dfd, name.fileSystemRepresentation,
                    O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0644);
    if (fd < 0) {
        if (errOut) *errOut = errno;
        return NO;
    }
    const uint8_t *p = (const uint8_t *)data.bytes;
    NSUInteger remaining = data.length;
    BOOL ok = YES;
    while (remaining > 0) {
        ssize_t w = write(fd, p, remaining);
        if (w < 0) {
            if (errno == EINTR) continue;
            ok = NO;
            break;
        }
        if (w == 0) { ok = NO; break; }
        p += w;
        remaining -= (NSUInteger)w;
    }
    if (ok && fsync(fd) != 0) ok = NO;
    int saved = errno;
    close(fd);
    if (!ok && errOut) *errOut = saved;
    return ok;
}

/// 打开 dir 并在其中执行 block；直接打开被沙盒拦下（EPERM）时申请扩展重试一次。
/// block 返回 NO 且 *errOut 为 EPERM 时同样申请扩展重试（目录能开、文件被拦的情况）。
static BOOL WCWithDirectory(NSString *dir,
                            BOOL (^block)(int dfd, int *errOut),
                            NSString *_Nullable *_Nullable diag) {
    int err = 0;
    int dfd = open(dir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dfd >= 0) {
        BOOL ok = block(dfd, &err);
        close(dfd);
        if (ok || err != EPERM) {
            if (!ok && diag) *diag = [NSString stringWithFormat:@"errno=%d (%s)", err, strerror(err)];
            return ok;
        }
    } else if (errno != EPERM) {
        if (diag) *diag = [NSString stringWithFormat:@"couldn't open the folder, errno=%d (%s)",
                           errno, strerror(errno)];
        return NO;
    }

    NSString *method = nil;
    int64_t token = WCGrantAccess(dir, &method);
    if (token < 0) {
        if (diag) *diag = method;
        return NO;
    }
    dfd = open(dir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dfd < 0) {
        int saved = errno;
        WCReleaseAccess(token);
        if (diag) *diag = [NSString stringWithFormat:@"couldn't open the folder, errno=%d (%s)",
                           saved, strerror(saved)];
        return NO;
    }
    err = 0;
    BOOL ok = block(dfd, &err);
    close(dfd);
    WCReleaseAccess(token);
    if (!ok && diag) *diag = [NSString stringWithFormat:@"errno=%d (%s)", err, strerror(err)];
    return ok;
}

+ (nullable NSData *)readFile:(NSString *)path diagnostic:(NSString *_Nullable *_Nullable)diag {
    __block NSData *data = nil;
    BOOL ok = WCWithDirectory(path.stringByDeletingLastPathComponent,
                              ^BOOL(int dfd, int *errOut) {
        data = WCReadAt(dfd, path.lastPathComponent, errOut);
        return data != nil;
    }, diag);
    return ok ? data : nil;
}

+ (BOOL)writeData:(NSData *)data toPath:(NSString *)path diagnostic:(NSString *_Nullable *_Nullable)diag {
    return WCWithDirectory(path.stringByDeletingLastPathComponent,
                           ^BOOL(int dfd, int *errOut) {
        return WCWriteAt(dfd, path.lastPathComponent, data, errOut);
    }, diag);
}

#pragma mark - 备份

+ (NSString *)backupRoot {
    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSString *root = [docs stringByAppendingPathComponent:@"Backups/SealGlass/WeChatExpt"];
    [NSFileManager.defaultManager createDirectoryAtPath:root
                            withIntermediateDirectories:YES attributes:nil error:nil];
    return root;
}

@end
