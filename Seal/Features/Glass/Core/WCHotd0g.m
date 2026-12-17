// SPDX-License-Identifier: GPL-3.0-only
//
//  WCHotd0g.m
//  hotd0g 通道实现。见 WCHotd0g.h 的说明。
//  移植自 WCLab（huami1314/WCLab，GPL-3.0-only）Sources/Core/WCHotd0g.m，
//  原始实现来自 hotd0g（lostfnm/hotd0g，GPL-3.0-or-later）。
//  Seal 适配：只保留 Containers 子树；失败分类关键词；公共入口串行化。
//

#import "WCHotd0g.h"

#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <string.h>
#import <unistd.h>
#import <limits.h>
#import <libkern/OSByteOrder.h>

static void WCHLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void WCHLog(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    NSLog(@"[hotd0g] %@", message);
}

/// 公共入口串行锁：连接 / 载体 / 退避状态都是进程级静态量。
/// XPC 的 interruption / error handler 在别的队列上只清状态、不取锁，
/// 避免 grant 持锁等回复时与 handler 互等。
static NSLock *WCHLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSString *const WCHServiceName = @"com.apple.siri.VoiceShortcuts.xpc";
static NSString *const WCHContainersRoot = @"/private/var/mobile/Containers";

#pragma mark - 书签结构

static uint32_t WCHRead32(NSData *data, NSUInteger offset, BOOL *ok) {
    if (offset + 4 > data.length) { *ok = NO; return 0; }
    uint32_t value = 0;
    [data getBytes:&value range:NSMakeRange(offset, 4)];
    return OSSwapLittleToHostInt32(value);
}

/// 走 TOC 链找 key 对应的记录偏移。
static uint32_t WCHKeyOffset(NSData *bookmark, NSUInteger header, uint32_t key) {
    BOOL ok = YES;
    uint32_t toc = WCHRead32(bookmark, header, &ok);
    for (int chain = 0; toc && ok && chain < 8; chain++) {
        NSUInteger base = header + toc;
        uint32_t count = WCHRead32(bookmark, base + 16, &ok);
        uint32_t next = WCHRead32(bookmark, base + 12, &ok);
        if (!ok || count > 256) break;
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger entry = base + 20 + i * 12;
            uint32_t found = WCHRead32(bookmark, entry, &ok);
            uint32_t offset = WCHRead32(bookmark, entry + 4, &ok);
            if (!ok) break;
            if (found == key) return offset;
        }
        toc = next;
    }
    return UINT32_MAX;
}

/// key 指向的原始记录内容（FileProvider identifier 就是一串 UTF-8）。
static NSData *_Nullable WCHRecordFor(NSData *bookmark, uint32_t key) {
    BOOL ok = YES;
    uint32_t header = WCHRead32(bookmark, 12, &ok);
    if (!ok || header < 16 || header > bookmark.length) return nil;
    uint32_t offset = WCHKeyOffset(bookmark, header, key);
    if (offset == UINT32_MAX) return nil;
    NSUInteger base = header + offset;
    uint32_t length = WCHRead32(bookmark, base, &ok);
    if (!ok || base + 8 + length > bookmark.length) return nil;
    return [bookmark subdataWithRange:NSMakeRange(base + 8, length)];
}

static uint32_t WCHAppend(NSMutableData *body, uint32_t type, const void *bytes, uint32_t length) {
    while (body.length % 4) { uint8_t zero = 0; [body appendBytes:&zero length:1]; }
    uint32_t offset = (uint32_t)body.length;
    uint32_t swappedLength = OSSwapHostToLittleInt32(length);
    uint32_t swappedType = OSSwapHostToLittleInt32(type);
    [body appendBytes:&swappedLength length:4];
    [body appendBytes:&swappedType length:4];
    if (length) [body appendBytes:bytes length:length];
    while (body.length % 4) { uint8_t zero = 0; [body appendBytes:&zero length:1]; }
    return offset;
}

static uint32_t WCHEmit(NSData *source, NSUInteger header, uint32_t oldOffset,
                        NSMutableData *body, NSMutableDictionary *memo,
                        uint32_t leafOffset, NSData *_Nullable replacement,
                        uint32_t leafType, BOOL *bad) {
    if (*bad) return 0;
    if (oldOffset == leafOffset && replacement) {
        return WCHAppend(body, leafType, replacement.bytes, (uint32_t)replacement.length);
    }
    NSNumber *seen = memo[@(oldOffset)];
    if (seen) return seen.unsignedIntValue;

    BOOL ok = YES;
    NSUInteger base = header + oldOffset;
    uint32_t length = WCHRead32(source, base, &ok);
    uint32_t type = WCHRead32(source, base + 4, &ok);
    if (!ok || base + 8 + length > source.length) { *bad = YES; return 0; }

    uint32_t fresh;
    if (type == 0x0601) {
        NSMutableArray<NSNumber *> *children = [NSMutableArray array];
        for (uint32_t i = 0; i + 4 <= length; i += 4) {
            uint32_t child = WCHRead32(source, base + 8 + i, &ok);
            if (!ok) { *bad = YES; return 0; }
            [children addObject:@(WCHEmit(source, header, child, body, memo, leafOffset, replacement, leafType, bad))];
            if (*bad) return 0;
        }
        NSMutableData *offsets = [NSMutableData data];
        for (NSNumber *child in children) {
            uint32_t value = OSSwapHostToLittleInt32(child.unsignedIntValue);
            [offsets appendBytes:&value length:4];
        }
        fresh = WCHAppend(body, 0x0601, offsets.bytes, (uint32_t)offsets.length);
    } else {
        fresh = WCHAppend(body, type, (const uint8_t *)source.bytes + base + 8, length);
    }
    memo[@(oldOffset)] = @(fresh);
    return fresh;
}

/// 整段替换（或新增）一个 TOC key，保留 header 与 TOC 链。
static NSData *_Nullable WCHRewriteKey(NSData *source, uint32_t key, NSData *record, NSString *_Nullable *_Nullable error) {
    BOOL ok = YES;
    uint32_t header = WCHRead32(source, 12, &ok);
    if (!ok || header < 16 || header > source.length) {
        if (error) *error = @"bad bookmark header";
        return nil;
    }
    uint32_t targetOffset = WCHKeyOffset(source, header, key);

    NSMutableArray<NSNumber *> *tocIdentifiers = [NSMutableArray array];
    NSMutableArray<NSMutableArray<NSArray<NSNumber *> *> *> *tocEntries = [NSMutableArray array];
    uint32_t tocOffset = WCHRead32(source, header, &ok);
    int guard = 0;
    while (tocOffset && ok && guard++ < 8) {
        NSUInteger table = header + tocOffset;
        uint32_t identifier = WCHRead32(source, table + 8, &ok);
        uint32_t next = WCHRead32(source, table + 12, &ok);
        uint32_t count = WCHRead32(source, table + 16, &ok);
        if (!ok || count > 256) {
            if (error) *error = @"bad bookmark TOC";
            return nil;
        }
        NSMutableArray<NSArray<NSNumber *> *> *entries = [NSMutableArray array];
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger entry = table + 20 + i * 12;
            uint32_t found = WCHRead32(source, entry, &ok);
            uint32_t offset = WCHRead32(source, entry + 4, &ok);
            if (!ok) {
                if (error) *error = @"bad bookmark TOC entry";
                return nil;
            }
            [entries addObject:@[@(found), @(offset)]];
        }
        [tocIdentifiers addObject:@(identifier)];
        [tocEntries addObject:entries];
        tocOffset = next;
    }
    if (!tocIdentifiers.count) {
        if (error) *error = @"bookmark has no TOC";
        return nil;
    }
    if (targetOffset == UINT32_MAX && record) {
        NSMutableArray<NSArray<NSNumber *> *> *primary = tocEntries.firstObject;
        if (primary.count >= 256) {
            if (error) *error = @"primary TOC full";
            return nil;
        }
        [primary addObject:@[@(key), @(UINT32_MAX)]];
    }

    NSMutableData *body = [NSMutableData data];
    uint32_t zero = 0;
    [body appendBytes:&zero length:4];
    NSMutableDictionary *memo = [NSMutableDictionary dictionary];
    BOOL bad = NO;
    NSMutableArray<NSMutableArray<NSArray<NSNumber *> *> *> *updatedTables = [NSMutableArray array];
    for (NSMutableArray<NSArray<NSNumber *> *> *entries in tocEntries) {
        NSMutableArray<NSArray<NSNumber *> *> *updated = [NSMutableArray array];
        for (NSArray<NSNumber *> *pair in entries) {
            uint32_t fresh = WCHEmit(source, header, pair[1].unsignedIntValue, body, memo,
                                     record ? targetOffset : UINT32_MAX, record, 0x0101, &bad);
            if (bad) {
                if (error) *error = @"bookmark record walk failed";
                return nil;
            }
            [updated addObject:@[pair[0], @(fresh)]];
        }
        [updatedTables addObject:updated];
    }

    // TOC 表本身也要搬进新 body，next 指针随后回填。
    NSMutableArray<NSNumber *> *tableOffsets = [NSMutableArray array];
    for (NSUInteger i = 0; i < updatedTables.count; i++) {
        while (body.length % 4) { uint8_t padding = 0; [body appendBytes:&padding length:1]; }
        [tableOffsets addObject:@(body.length)];
        NSArray<NSArray<NSNumber *> *> *entries = updatedTables[i];
        uint32_t count = (uint32_t)entries.count;
        uint32_t size = OSSwapHostToLittleInt32(20 + count * 12 - 8);
        uint32_t magic = OSSwapHostToLittleInt32(0xfffffffe);
        uint32_t identifier = OSSwapHostToLittleInt32(tocIdentifiers[i].unsignedIntValue);
        uint32_t next = 0;
        uint32_t swappedCount = OSSwapHostToLittleInt32(count);
        [body appendBytes:&size length:4];
        [body appendBytes:&magic length:4];
        [body appendBytes:&identifier length:4];
        [body appendBytes:&next length:4];
        [body appendBytes:&swappedCount length:4];
        for (NSArray<NSNumber *> *pair in entries) {
            uint32_t found = OSSwapHostToLittleInt32(pair[0].unsignedIntValue);
            uint32_t offset = OSSwapHostToLittleInt32(pair[1].unsignedIntValue);
            uint32_t tail = 0;
            [body appendBytes:&found length:4];
            [body appendBytes:&offset length:4];
            [body appendBytes:&tail length:4];
        }
    }
    for (NSUInteger i = 0; i + 1 < tableOffsets.count; i++) {
        uint32_t next = OSSwapHostToLittleInt32(tableOffsets[i + 1].unsignedIntValue);
        [body replaceBytesInRange:NSMakeRange(tableOffsets[i].unsignedIntValue + 12, 4)
                        withBytes:&next length:4];
    }
    uint32_t firstTable = OSSwapHostToLittleInt32(tableOffsets[0].unsignedIntValue);
    [body replaceBytesInRange:NSMakeRange(0, 4) withBytes:&firstTable length:4];

    NSMutableData *output = [NSMutableData dataWithBytes:source.bytes length:header];
    [output appendData:body];
    uint32_t total = OSSwapHostToLittleInt32((uint32_t)output.length);
    [output replaceBytesInRange:NSMakeRange(4, 4) withBytes:&total length:4];
    return output;
}

#pragma mark - 连接

@protocol WCHVoiceShortcutsClient <NSObject>
- (void)resolveBookmarkData:(NSData *)data
                 completion:(void (^)(id wrapper, NSData *bookmark, NSError *error))reply;
@end

static NSXPCConnection *WCHConnection;
static id WCHProxy;
static NSInteger WCHConnectionState;   // 0 未连接 1 就绪 2 失败
static NSDate *WCHNextRetry;           // 整条通道失败后的退避
static NSTimeInterval WCHLastCost;     // 上一次授权花了多久，用于诊断
static NSInteger WCHReplyArity;        // 3: (wrapper, bookmark, error) 2: (wrapper, error)
static BOOL WCHConnectionDropped;      // 这一次调用是不是连接被掐断（而不是 daemon 回了错误）

/// 一台机器上能用的组合不一定只有一种：27.0.1 用"默认协议 + options 0"就能通，
/// 往后的系统可能在连接期就掐断，所以每个组合都试一遍，成功的那个粘住。
typedef struct {
    BOOL privileged;
    BOOL realProtocol;
    NSInteger arity;   // 0 = 从 daemon 协议里读
} WCHStrategy;

static const WCHStrategy WCHStrategies[] = {
    {NO,  YES, 0},
    {NO,  NO,  3},
    {NO,  NO,  2},
    {YES, YES, 0},
    {YES, NO,  3},
    {YES, NO,  2},
};
static const NSInteger WCHStrategyCount = sizeof(WCHStrategies) / sizeof(WCHStrategies[0]);
static NSInteger WCHStrategyIndex;

static NSInteger WCHProxyArity(Protocol *real, BOOL useReal) {
    if (!useReal || !real) return WCHStrategies[WCHStrategyIndex].arity ?: 3;
    struct objc_method_description description =
        protocol_getMethodDescription(real, NSSelectorFromString(@"resolveBookmarkData:completion:"), YES, YES);
    const char *block = description.types ? strstr(description.types, "@?<") : NULL;
    if (!block) return 3;
    block += 3;
    if (*block == 'v') block++;
    NSInteger objects = 0;
    for (; *block && *block != '>'; block++) if (*block == '@') objects++;
    NSInteger arity = objects - 1;   // 第一个 @ 是块自身，其余是参数
    return (arity == 2 || arity == 3) ? arity : 3;
}

static void WCHDropConnection(NSString *_Nullable reason) {
    if (WCHConnection) [WCHConnection invalidate];
    WCHConnection = nil;
    WCHProxy = nil;
    WCHConnectionState = 0;
    if (reason) WCHLog(@"%@", reason);
}

static BOOL WCHConnect(void) {
    if (WCHConnectionState == 1 && WCHProxy) return YES;
    // 状态 2（上次创建连接失败）不粘死：守护进程冷启动等瞬时失败
    // 不能让通道在进程生命周期内永久不可用，下一次调用重新创建，
    // 频率由 grant 退避控制。
    if (WCHConnectionState == 2) WCHConnectionState = 0;

    static dispatch_once_t loadOnce;
    dispatch_once(&loadOnce, ^{
        dlopen("/System/Library/PrivateFrameworks/VoiceShortcuts.framework/VoiceShortcuts", RTLD_NOW);
    });

    const WCHStrategy strategy = WCHStrategies[WCHStrategyIndex];
    Protocol *real = objc_getProtocol("VCVoiceShortcutManagerXPCInterface");
    BOOL useReal = strategy.realProtocol && real != NULL;
    NSXPCInterface *interface = useReal ? [NSXPCInterface interfaceWithProtocol:real]
                                        : [NSXPCInterface interfaceWithProtocol:@protocol(WCHVoiceShortcutsClient)];
    NSUInteger options = strategy.privileged ? 0x1000 : 0;
    // -initWithMachServiceName:options: 在 iOS SDK 里被标成不可用，但运行时还在。
    NSXPCConnection *connection = ((id (*)(id, SEL, NSString *, NSUInteger))objc_msgSend)(
        [NSXPCConnection alloc], NSSelectorFromString(@"initWithMachServiceName:options:"), WCHServiceName, options);
    if (!interface || !connection) {
        WCHLog(@"cannot open %@ (interface=%d)", WCHServiceName, interface != nil);
        WCHConnectionState = 2;
        return NO;
    }
    WCHReplyArity = WCHProxyArity(real, useReal);
    connection.remoteObjectInterface = interface;
    connection.interruptionHandler = ^{
        WCHConnectionDropped = YES;
        WCHLog(@"connection interrupted");
        WCHConnection = nil; WCHProxy = nil; WCHConnectionState = 0;
    };
    connection.invalidationHandler = ^{
        WCHLog(@"connection invalidated");
        WCHConnection = nil; WCHProxy = nil; WCHConnectionState = 0;
    };
    [connection resume];
    id proxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        WCHConnectionDropped = YES;
        WCHLog(@"xpc error %@ %ld %@", error.domain, (long)error.code, error.localizedDescription);
        WCHConnectionState = 0;
    }];
    if (!proxy) {
        [connection invalidate];
        WCHConnectionState = 2;
        return NO;
    }
    WCHConnection = connection;
    WCHProxy = proxy;
    WCHConnectionState = 1;
    WCHLog(@"connected (strategy=%ld options=0x%lx arity=%ld realInterface=%d)",
           (long)WCHStrategyIndex, (unsigned long)options, (long)WCHReplyArity, useReal);
    return YES;
}

static int64_t WCHConsumeToken(NSData *scope) {
    typedef int64_t (*consume_fn)(const char *);
    static consume_fn consume;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *sandbox = dlopen("/usr/lib/system/libsystem_sandbox.dylib", RTLD_NOW);
        consume = sandbox ? (consume_fn)dlsym(sandbox, "sandbox_extension_consume") : NULL;
    });
    if (!consume || !scope.length) return -1;
    NSMutableData *token = [scope mutableCopy];
    uint8_t nul = 0;
    [token appendBytes:&nul length:1];
    return consume((const char *)token.bytes);
}

/// 一次 resolveBookmarkData:request。连接被掐断就换下一个组合重试；daemon 明确
/// 回了错误说明组合没问题，直接返回，不再折腾。
static BOOL WCHResolveWithin(NSData *bookmark, NSString *_Nullable *_Nullable outURL, NSData *_Nullable *_Nullable outScope,
                             NSString *_Nullable *_Nullable outError, NSTimeInterval timeout, NSTimeInterval budget) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:budget];
    // siriactionsd 是按需启动的：它没起来的时候，第一次连接必然 4099/4097。
    // 先把已知能用的组合重试几轮（每轮之间等一下，给 launchd 时间把它拉起来），
    // 再退到其它组合各试一次。
    for (NSInteger round = 0; round < WCHStrategyCount; round++) {
        const NSInteger retries = WCHStrategyIndex == 0 ? 4 : 1;
        for (NSInteger retry = 0; retry < retries; retry++) {
        if (!WCHConnect()) {
            WCHLog(@"connection unavailable (daemon starting?), retry %ld", (long)retry + 1);
            usleep(200 * 1000);
            continue;
        }
        WCHConnectionDropped = NO;
        __block NSString *url = nil;
        __block NSData *scope = nil;
        __block NSString *failure = nil;
        __block BOOL timedOut = NO;
        dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);

        if (WCHReplyArity == 2) {
            void (^reply)(id, NSError *) = ^(id wrapper, NSError *error) {
                if (wrapper) {
                    @try {
                        scope = [wrapper valueForKey:@"scope"];
                        url = [[wrapper valueForKey:@"url"] path];
                    } @catch (NSException *exception) { failure = exception.reason; }
                }
                if (error) {
                    failure = [NSString stringWithFormat:@"%@ %ld %@",
                               error.domain, (long)error.code, error.localizedDescription];
                    if ([error.domain isEqualToString:NSCocoaErrorDomain] &&
                        (error.code == 4097 || error.code == 4099)) WCHConnectionDropped = YES;
                }
                dispatch_semaphore_signal(semaphore);
            };
            @try {
                ((void (*)(id, SEL, id, id))objc_msgSend)(WCHProxy,
                    NSSelectorFromString(@"resolveBookmarkData:completion:"), bookmark, reply);
            } @catch (NSException *exception) {
                failure = exception.reason;
                WCHConnectionDropped = YES;
            }
        } else {
            void (^reply)(id, NSData *, NSError *) = ^(id wrapper, NSData *bookmarkReply, NSError *error) {
                (void)bookmarkReply;
                if (wrapper) {
                    @try {
                        scope = [wrapper valueForKey:@"scope"];
                        url = [[wrapper valueForKey:@"url"] path];
                    } @catch (NSException *exception) { failure = exception.reason; }
                }
                if (error) {
                    failure = [NSString stringWithFormat:@"%@ %ld %@",
                               error.domain, (long)error.code, error.localizedDescription];
                    if ([error.domain isEqualToString:NSCocoaErrorDomain] &&
                        (error.code == 4097 || error.code == 4099)) WCHConnectionDropped = YES;
                }
                dispatch_semaphore_signal(semaphore);
            };
            @try {
                ((void (*)(id, SEL, id, id))objc_msgSend)(WCHProxy,
                    NSSelectorFromString(@"resolveBookmarkData:completion:"), bookmark, reply);
            } @catch (NSException *exception) {
                failure = exception.reason;
                WCHConnectionDropped = YES;
            }
        }

        NSTimeInterval left = [deadline timeIntervalSinceNow];
        if (left <= 0.2) break;
        NSTimeInterval attemptTimeout = MIN(retry == 0 ? timeout : 1.0, left);
        if (dispatch_semaphore_wait(semaphore,
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(attemptTimeout * NSEC_PER_SEC))) != 0) {
            timedOut = YES;
            failure = [NSString stringWithFormat:@"no reply in %.1fs", timeout];
        }

        if (scope.length) {
            if (outURL) *outURL = url;
            if (outScope) *outScope = scope;
            if (outError) *outError = nil;
            return YES;
        }
        if (WCHConnectionDropped || timedOut) {
            WCHLog(@"strategy %ld attempt %ld failed (%@)", (long)WCHStrategyIndex, (long)retry + 1, failure ?: @"?");
            WCHDropConnection(nil);
            usleep(200 * 1000);
            continue;
        }
        if (outURL) *outURL = url;
        if (outScope) *outScope = nil;
        if (outError) *outError = failure;
        return NO;
        }
        WCHStrategyIndex = (WCHStrategyIndex + 1) % WCHStrategyCount;
    }
    if (outError) *outError = @"every connection strategy was refused";
    return NO;
}

static BOOL WCHResolve(NSData *bookmark, NSString *_Nullable *_Nullable outURL, NSData *_Nullable *_Nullable outScope,
                       NSString *_Nullable *_Nullable outError, NSTimeInterval timeout) {
    return WCHResolveWithin(bookmark, outURL, outScope, outError, timeout, timeout + 1.0);
}

#pragma mark - 载体

static NSDictionary *WCHCarrier;   // @{@"bookmark", @"blob"}
static NSInteger WCHCarrierState;  // 0 未试 1 就绪 2 失败
static NSString *WCHCarrierFailure; // 失败时的分类 method（含 carrier / hotd0g-unavailable）

static NSData *_Nullable WCHBookmarkFor(NSString *path, NSString *_Nullable *_Nullable error) {
    NSError *bookmarkError = nil;
    NSData *bookmark = [[NSURL fileURLWithPath:path] bookmarkDataWithOptions:0
                                             includingResourceValuesForKeys:nil
                                                              relativeToURL:nil error:&bookmarkError];
    if (!bookmark.length && error) {
        *error = [NSString stringWithFormat:@"%@ %ld %@", bookmarkError.domain,
                  (long)bookmarkError.code, bookmarkError.localizedDescription];
    }
    return bookmark;
}

/// 普通文件书签里没有 FileProvider identifier，补一条也没人看。真正的 blob 只能
/// 从 provider 自己的书签里取：先让 daemon 解析 Mobile Documents 的书签、消费返回的
/// 只读 scope，再 bookmark iCloud Drive 根目录，读它自带的 0x2070。
/// 失败分类：daemon 不解析 / scope 消费不了是通道问题（hotd0g-unavailable）；
/// 拿不到真实 provider 书签 / identifier 是载体缺失（carrier）。
static BOOL WCHLoadCarrier(void) {
    if (WCHCarrierState == 1 && WCHCarrier) return YES;
    // 载体失败不粘死：iCloud 未就绪/守护进程冷启动都是瞬时状态，
    // 列表刷新时失败一次不能让之后每次开关都报载体缺失直到杀进程。
    // 失败原因保留在 WCHCarrierFailure 供诊断，下一次 grant 重新尝试，
    // 频率由 grant 退避控制（用户主动开关会清退避）。
    WCHCarrierState = 2;

    NSString *root = @"/private/var/mobile/Library/Mobile Documents";
    NSString *cloud = [root stringByAppendingPathComponent:@"com~apple~CloudDocs"];

    NSString *failure = nil;
    NSData *bootstrap = WCHBookmarkFor(root, &failure);
    if (!bootstrap.length) {
        WCHCarrierFailure = [NSString stringWithFormat:@"carrier: bootstrap bookmark failed (%@)", failure ?: @"?"];
        WCHLog(@"%@", WCHCarrierFailure);
        WCHCarrierState = 0;
        return NO;
    }
    NSData *scope = nil;
    NSString *url = nil;
    if (!WCHResolveWithin(bootstrap, &url, &scope, &failure, 1.6, 2.5) || !scope.length) {
        WCHCarrierFailure = [NSString stringWithFormat:@"hotd0g-unavailable: bootstrap resolve failed (%@)",
                             failure ?: @"no scope"];
        WCHLog(@"%@", WCHCarrierFailure);
        WCHCarrierState = 0;
        return NO;
    }
    int64_t handle = WCHConsumeToken(scope);
    if (handle < 0) {
        WCHCarrierFailure = @"hotd0g-unavailable: bootstrap scope would not consume";
        WCHLog(@"%@", WCHCarrierFailure);
        WCHCarrierState = 0;
        return NO;
    }
    WCHLog(@"bootstrap ok (%@, handle=%lld)", url, (long long)handle);

    NSData *bookmark = WCHBookmarkFor(cloud, &failure);
    if (!bookmark.length) {
        WCHCarrierFailure = [NSString stringWithFormat:@"carrier: iCloud Drive bookmark failed (%@)", failure ?: @"?"];
        WCHLog(@"%@", WCHCarrierFailure);
        WCHCarrierState = 0;
        return NO;
    }
    NSData *record = WCHRecordFor(bookmark, 0x2070);
    if (!record.length) {
        WCHCarrierFailure = @"carrier: iCloud Drive bookmark has no FileProvider identifier";
        WCHLog(@"%@", WCHCarrierFailure);
        WCHCarrierState = 0;
        return NO;
    }
    NSString *identifier = [[NSString alloc] initWithData:record encoding:NSUTF8StringEncoding];
    NSArray<NSString *> *parts = [identifier componentsSeparatedByString:@"/"];
    if (parts.count < 5 || !parts[1].length) {
        WCHCarrierFailure = [NSString stringWithFormat:@"carrier: unexpected provider identifier (%@)",
                             identifier ?: @"(unreadable)"];
        WCHLog(@"%@", WCHCarrierFailure);
        WCHCarrierState = 0;
        return NO;
    }
    WCHCarrier = @{@"bookmark": bookmark, @"blob": parts[1]};
    WCHCarrierState = 1;
    WCHCarrierFailure = nil;
    WCHLog(@"carrier ready (blob %lu chars)", (unsigned long)parts[1].length);
    return YES;
}

#pragma mark - 目标映射

BOOL WCHotd0gCanReach(NSString *path) {
    if (!path.length) return NO;
    return [path isEqualToString:WCHContainersRoot] ||
           [path hasPrefix:[WCHContainersRoot stringByAppendingString:@"/"]];
}

/// 微信 / QQ 容器这类路径走 PhotosFileProvider 的相对穿越。
static NSDictionary<NSString *, NSString *> *_Nullable WCHMappingForPath(NSString *path) {
    NSString *provider = @"com.apple.mobileslideshow.PhotosFileProvider";
    if ([path isEqualToString:WCHContainersRoot]) {
        // 整棵容器树：拿到它之后下面的每一条路径都能直接走，枚举微信容器也靠这个。
        return @{@"provider": provider, @"item": @"../../../../"};
    }
    if ([path hasPrefix:[WCHContainersRoot stringByAppendingString:@"/"]]) {
        NSString *suffix = [path substringFromIndex:WCHContainersRoot.length + 1];
        return @{@"provider": provider, @"item": [@"../../../../" stringByAppendingString:suffix]};
    }
    return nil;
}

#pragma mark - 对外

static int64_t WCHotd0gGrantLocked(NSString *path, NSString *_Nullable *_Nullable method) {
    if (method) *method = nil;
    if (!WCHotd0gCanReach(path)) {
        if (method) *method = @"hotd0g-unavailable: outside reach (/private/var/mobile/Containers)";
        return -9;
    }
    NSDictionary<NSString *, NSString *> *mapping = WCHMappingForPath(path);
    if (!mapping) {
        if (method) *method = @"hotd0g-unavailable: no mapping";
        return -9;
    }
    if (!WCHLoadCarrier()) {
        if (method) *method = WCHCarrierFailure ?: @"carrier: no provider carrier";
        return -10;
    }

    NSString *identifier = [NSString stringWithFormat:@"fp:/%@/%@/%@/%@",
                            WCHCarrier[@"blob"], mapping[@"provider"], @"", mapping[@"item"]];
    NSString *rewriteError = nil;
    NSData *forged = WCHRewriteKey(WCHCarrier[@"bookmark"], 0x2070,
                                   [identifier dataUsingEncoding:NSUTF8StringEncoding], &rewriteError);
    if (!forged) {
        if (method) *method = [NSString stringWithFormat:@"carrier: rewrite failed (%@)", rewriteError ?: @"?"];
        return -11;
    }

    NSData *scope = nil;
    NSString *url = nil;
    NSString *failure = nil;
    if (!WCHResolve(forged, &url, &scope, &failure, 5.0) || !scope.length) {
        if (method) *method = [NSString stringWithFormat:@"hotd0g-unavailable: %@",
                               failure ?: @"no scope token"];
        return -12;
    }
    int64_t handle = WCHConsumeToken(scope);
    if (handle < 0) {
        if (method) *method = @"hotd0g-unavailable: token would not consume";
        return -13;
    }

    // 只认真能打开目标：daemon 回的是"解析到我们自己容器"的 token 也算失败。
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0 && errno == ENOTDIR) fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        int saved = errno;
        typedef int (*release_fn)(int64_t);
        release_fn release = (release_fn)dlsym(RTLD_DEFAULT, "sandbox_extension_release");
        if (release) release(handle);
        if (method) *method = [NSString stringWithFormat:@"hotd0g-unavailable: token does not open target (errno=%d %s)",
                               saved, strerror(saved)];
        return -14;
    }
    close(fd);
    if (method) *method = @"ok";
    WCHLog(@"granted %@ (handle=%lld, resolved=%@)", path, (long long)handle, url ?: @"?");
    return handle;
}

int64_t WCHotd0gGrant(NSString *path, NSString *_Nullable *_Nullable method) {
    if (method) *method = nil;
    [WCHLock() lock];
    NSDate *began = [NSDate date];
    int64_t result;
    if (WCHNextRetry && [WCHNextRetry timeIntervalSinceNow] > 0) {
        if (method) *method = @"hotd0g-backoff: backing off after an earlier failure";
        result = -15;
    } else {
        result = WCHotd0gGrantLocked(path, method);
        WCHLastCost = -[began timeIntervalSinceNow];
        // -9（路径不在可达范围）与 -14（token 打不开这个目标，如容器
        // UUID 已变、缓存指向旧容器）是路径问题不是通道问题，不进退避：
        // 否则调用方清缓存重定位后还要被 60 秒退避挡住，二次操作必失败。
        if (result < 0 && result != -9 && result != -14) {
            WCHNextRetry = [NSDate dateWithTimeIntervalSinceNow:60];
        }
    }
    [WCHLock() unlock];
    return result;
}

void WCHotd0gRelease(int64_t handle) {
    if (handle < 0) return;
    typedef int (*release_fn)(int64_t);
    static release_fn release;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *sandbox = dlopen("/usr/lib/system/libsystem_sandbox.dylib", RTLD_NOW);
        release = sandbox ? (release_fn)dlsym(sandbox, "sandbox_extension_release") : NULL;
    });
    if (release) release(handle);
}

void WCHotd0gClearBackoff(void) {
    [WCHLock() lock];
    WCHNextRetry = nil;
    [WCHLock() unlock];
}

void WCHotd0gReset(void) {
    [WCHLock() lock];
    if (WCHConnection) [WCHConnection invalidate];
    WCHConnection = nil;
    WCHProxy = nil;
    WCHConnectionState = 0;
    WCHCarrier = nil;
    WCHCarrierState = 0;
    WCHCarrierFailure = nil;
    WCHNextRetry = nil;
    [WCHLock() unlock];
}

NSString *WCHotd0gDiagnostics(void) {
    [WCHLock() lock];
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"service: %@\n", WCHServiceName];
    [out appendFormat:@"connection: %@\n",
        WCHConnectionState == 1 ? @"ready" : (WCHConnectionState == 2 ? @"failed" : @"not tried")];
    [out appendFormat:@"strategy: %ld/%ld\n", (long)WCHStrategyIndex + 1, (long)WCHStrategyCount];
    [out appendFormat:@"reply arity: %ld\n", (long)WCHReplyArity];
    [out appendFormat:@"last grant cost: %.2fs%@\n", WCHLastCost,
        (WCHNextRetry && [WCHNextRetry timeIntervalSinceNow] > 0) ? @" (backing off)" : @""];
    [out appendFormat:@"carrier: %@\n",
        WCHCarrierState == 1 ? @"ready (real provider blob)"
                             : (WCHCarrierFailure.length
                                    ? [NSString stringWithFormat:@"last attempt failed, will retry (%@)", WCHCarrierFailure]
                                    : @"not tried")];
    [out appendString:@"reach: /private/var/mobile/Containers\n"];
    [WCHLock() unlock];
    return out;
}
