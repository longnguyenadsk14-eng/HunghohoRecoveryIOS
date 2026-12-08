#import "HHRecoveryEngine.h"
#import "HHAdvertisement.h"
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>

static NSString *const kHHSetupKitPath =
    @"/System/Library/PrivateFrameworks/SetupKit.framework/SetupKit";

static const void *kHHClientContextAssocKey = &kHHClientContextAssocKey;
static const NSInteger kHHReadyWindowSeconds = 90;
static const NSTimeInterval kHHPairingTimeoutSeconds = 120.0;
static const NSTimeInterval kHHEraseStatusTimeoutSeconds = 45.0;

#pragma mark - ARM64-Safe Dynamic Obj-C Dispatch Helpers

static char HHStripTypeQualifiers(const char *enc) {
    if (!enc) return '\0';
    while (*enc == 'r' || *enc == 'n' || *enc == 'N' ||
           *enc == 'o' || *enc == 'O' || *enc == 'R' || *enc == 'V') {
        enc++;
    }
    return *enc;
}

static BOOL HHCallVoidObj(id obj, NSString *selName, id _Nullable arg) {
    if (!obj) return NO;
    SEL sel = NSSelectorFromString(selName);
    if (![obj respondsToSelector:sel]) return NO;
    ((void (*)(id, SEL, id))objc_msgSend)(obj, sel, arg);
    return YES;
}

static BOOL HHCallVoidNoArg(id obj, NSString *selName) {
    if (!obj) return NO;
    SEL sel = NSSelectorFromString(selName);
    if (![obj respondsToSelector:sel]) return NO;
    ((void (*)(id, SEL))objc_msgSend)(obj, sel);
    return YES;
}

static id _Nullable HHCallGetObj(id obj, NSString *selName) {
    if (!obj) return nil;
    SEL sel = NSSelectorFromString(selName);
    if (![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static BOOL HHCallGetBool(id obj, NSString *selName, BOOL *outValue) {
    if (!obj) return NO;
    SEL sel = NSSelectorFromString(selName);
    Method m = class_getInstanceMethod([obj class], sel);
    if (!m) return NO;
    char *ret = method_copyReturnType(m);
    char code = HHStripTypeQualifiers(ret);
    if (ret) free(ret);

    BOOL val = NO;
    switch (code) {
        case 'B':
            val = ((bool (*)(id, SEL))objc_msgSend)(obj, sel) ? YES : NO;
            break;
        case 'c':
            val = ((signed char (*)(id, SEL))objc_msgSend)(obj, sel) != 0 ? YES : NO;
            break;
        case 'C':
            val = ((unsigned char (*)(id, SEL))objc_msgSend)(obj, sel) != 0 ? YES : NO;
            break;
        case 'i':
            val = ((int (*)(id, SEL))objc_msgSend)(obj, sel) != 0 ? YES : NO;
            break;
        default:
            return NO;
    }
    if (outValue) *outValue = val;
    return YES;
}

static BOOL HHCallVoidBoolAuto(id obj, NSString *selName, BOOL value, NSString * _Nullable *outEncoding) {
    if (!obj) return NO;
    SEL sel = NSSelectorFromString(selName);
    Method m = class_getInstanceMethod([obj class], sel);
    if (!m) return NO;
    char *arg = method_copyArgumentType(m, 2);
    char code = HHStripTypeQualifiers(arg);
    if (outEncoding && arg) *outEncoding = [NSString stringWithUTF8String:arg];
    if (arg) free(arg);

    switch (code) {
        case 'B':
            ((void (*)(id, SEL, bool))objc_msgSend)(obj, sel, value ? true : false);
            return YES;
        case 'c':
            ((void (*)(id, SEL, signed char))objc_msgSend)(obj, sel, value ? 1 : 0);
            return YES;
        case 'C':
            ((void (*)(id, SEL, unsigned char))objc_msgSend)(obj, sel, value ? 1 : 0);
            return YES;
        case 'i':
            ((void (*)(id, SEL, int))objc_msgSend)(obj, sel, value ? 1 : 0);
            return YES;
        default:
            return NO;
    }
}

static BOOL HHCallVoidUnsignedAuto(id obj, NSString *selName, uint64_t value, NSString * _Nullable *outEncoding) {
    if (!obj) return NO;
    SEL sel = NSSelectorFromString(selName);
    Method m = class_getInstanceMethod([obj class], sel);
    if (!m) return NO;
    char *arg = method_copyArgumentType(m, 2);
    char code = HHStripTypeQualifiers(arg);
    if (outEncoding && arg) *outEncoding = [NSString stringWithUTF8String:arg];
    if (arg) free(arg);

    switch (code) {
        case 'Q':
            ((void (*)(id, SEL, unsigned long long))objc_msgSend)(obj, sel, (unsigned long long)value);
            return YES;
        case 'q':
            ((void (*)(id, SEL, long long))objc_msgSend)(obj, sel, (long long)value);
            return YES;
        case 'I':
            ((void (*)(id, SEL, unsigned int))objc_msgSend)(obj, sel, (unsigned int)value);
            return YES;
        case 'i':
            ((void (*)(id, SEL, int))objc_msgSend)(obj, sel, (int)value);
            return YES;
        case 'S':
            ((void (*)(id, SEL, unsigned short))objc_msgSend)(obj, sel, (unsigned short)value);
            return YES;
        case 's':
            ((void (*)(id, SEL, short))objc_msgSend)(obj, sel, (short)value);
            return YES;
        case 'C':
            ((void (*)(id, SEL, unsigned char))objc_msgSend)(obj, sel, (unsigned char)value);
            return YES;
        case 'c':
            ((void (*)(id, SEL, signed char))objc_msgSend)(obj, sel, (signed char)value);
            return YES;
        default:
            return NO;
    }
}

static BOOL HHIsCFBooleanNumber(id _Nullable obj) {
    if (![obj isKindOfClass:[NSNumber class]]) return NO;
    return CFGetTypeID((__bridge CFTypeRef)obj) == CFBooleanGetTypeID();
}

#pragma mark - Guarded Subclass Context

@class HHRecoveryEngine;

@interface HHGuardedClientContext : NSObject
@property (nonatomic, weak) HHRecoveryEngine *engine;
@property (nonatomic, assign) NSUInteger generation;
@end

@implementation HHGuardedClientContext
@end

#pragma mark - Engine Private Interface

@interface HHRecoveryEngine ()
@property (nonatomic, readwrite) HHRecoveryStage stage;
@property (nonatomic, readwrite) BOOL isReadyForErase;
@property (nonatomic, readwrite) BOOL commandSent;
@property (nonatomic, readwrite, copy, nullable) NSString *activeDeviceUUID;
@property (nonatomic, readwrite, copy, nullable) NSDictionary<NSString *, id> *validatedBasicConfig;

@property (nonatomic, strong, nullable) id client;
@property (nonatomic, assign) NSUInteger generation;
@property (nonatomic, assign) BOOL done;
@property (nonatomic, assign) BOOL dryRunOnly;
@property (nonatomic, assign) BOOL prompted;
@property (nonatomic, assign) BOOL codeSubmitted;
@property (nonatomic, assign) BOOL authValidated;
@property (nonatomic, assign) BOOL configValidated;
@property (nonatomic, assign) BOOL eventRegistered;
@property (nonatomic, assign) BOOL eraseAuthorized;
@property (nonatomic, assign) NSUInteger stepCount;
@property (nonatomic, assign) NSInteger readySecondsRemaining;
@property (nonatomic, strong, nullable) NSTimer *readyTimer;
@property (nonatomic, strong, nullable) NSTimer *watchdogTimer;

- (BOOL)handleGuardedAddStep:(id)step forGeneration:(NSUInteger)gen;
- (BOOL)handleGuardedSendEventID:(id)eventID message:(id)message forGeneration:(NSUInteger)gen;
- (BOOL)isCurrentGeneration:(NSUInteger)gen;
- (void)emitLog:(NSString *)line;
- (void)finishSuccess:(BOOL)success cancelled:(BOOL)cancelled summary:(NSString *)summary;
@end

#pragma mark - Dynamic Guarded SKSetupClient Subclass (Registered Once)

static Class sHHBaseSetupClientClass = Nil;
static Class sHHGuardedSetupClientClass = Nil;

static HHGuardedClientContext * _Nullable HHContextForClient(id self) {
    return objc_getAssociatedObject(self, kHHClientContextAssocKey);
}

static void HHGuardedAddStepIMP(id self, SEL sel, id step) {
    HHGuardedClientContext *ctx = HHContextForClient(self);
    HHRecoveryEngine *engine = ctx.engine;
    if (!engine || ![engine handleGuardedAddStep:step forGeneration:ctx.generation]) {
        /* Refuse to forward unexpected steps to super! */
        return;
    }
    struct objc_super superInfo = { self, sHHBaseSetupClientClass };
    ((void (*)(struct objc_super *, SEL, id))objc_msgSendSuper)(&superInfo, sel, step);
}

static void HHGuardedSendEventIMP(id self,
                                  SEL sel,
                                  id eventID,
                                  id message,
                                  id options,
                                  id completion) {
    HHGuardedClientContext *ctx = HHContextForClient(self);
    HHRecoveryEngine *engine = ctx.engine;
    if (!engine || ![engine handleGuardedSendEventID:eventID message:message forGeneration:ctx.generation]) {
        /* Block unauthorized or repeated outgoing command! */
        if (completion) {
            NSError *blocked = [NSError errorWithDomain:@"HHRecoveryEngine.Guard"
                                                   code:403
                                               userInfo:@{NSLocalizedDescriptionKey: @"Đã chặn lệnh ngoài phạm vi cho phép hoặc gửi lặp."}];
            ((void (^)(NSError *))completion)(blocked);
        }
        return;
    }
    struct objc_super superInfo = { self, sHHBaseSetupClientClass };
    ((void (*)(struct objc_super *, SEL, id, id, id, id))objc_msgSendSuper)(
        &superInfo, sel, eventID, message, options, completion);
}

static Class _Nullable HHResolveGuardedClientClass(NSString * _Nullable *outError) {
    static dispatch_once_t onceToken;
    static NSString *sInitError = nil;

    dispatch_once(&onceToken, ^{
        Class base = NSClassFromString(@"SKSetupClient");
        if (!base) {
            sInitError = @"Không tìm thấy lớp SKSetupClient trong SetupKit.";
            return;
        }
        sHHBaseSetupClientClass = base;

        const char *subName = "HHGuardedSetupClient_v1";
        Class existing = objc_getClass(subName);
        if (existing) {
            sHHGuardedSetupClientClass = existing;
            return;
        }

        Class sub = objc_allocateClassPair(base, subName, 0);
        if (!sub) {
            sInitError = @"Không thể tạo lớp bảo vệ HHGuardedSetupClient_v1.";
            return;
        }

        SEL sendSel = NSSelectorFromString(@"sendEventID:eventMessage:options:completionHandler:");
        Method sendMethod = class_getInstanceMethod(base, sendSel);
        if (!sendMethod) {
            objc_disposeClassPair(sub);
            sInitError = @"SKSetupClient thiếu selector sendEventID:eventMessage:options:completionHandler:.";
            return;
        }
        if (!class_addMethod(sub, sendSel, (IMP)HHGuardedSendEventIMP, method_getTypeEncoding(sendMethod))) {
            objc_disposeClassPair(sub);
            sInitError = @"Không thể gắn bộ chặn gửi lệnh lên SKSetupClient.";
            return;
        }

        SEL addStepSel = NSSelectorFromString(@"_addStep:");
        Method addStepMethod = class_getInstanceMethod(base, addStepSel);
        if (addStepMethod) {
            if (!class_addMethod(sub, addStepSel, (IMP)HHGuardedAddStepIMP, method_getTypeEncoding(addStepMethod))) {
                objc_disposeClassPair(sub);
                sInitError = @"Không thể gắn bộ chặn _addStep: lên SKSetupClient.";
                return;
            }
        }

        objc_registerClassPair(sub);
        sHHGuardedSetupClientClass = sub;
    });

    if (outError) *outError = sInitError;
    return sHHGuardedSetupClientClass;
}

#pragma mark - HHRecoveryEngine Implementation

@implementation HHRecoveryEngine

- (void)dealloc {
    [_readyTimer invalidate];
    [_watchdogTimer invalidate];
    if (_client) {
        HHCallVoidNoArg(_client, @"invalidate");
        _client = nil;
    }
}

- (BOOL)isBusy {
    switch (self.stage) {
        case HHRecoveryStageIdle:
        case HHRecoveryStageSucceeded:
        case HHRecoveryStageFailed:
        case HHRecoveryStageCancelled:
            return NO;
        default:
            return YES;
    }
}

- (void)runOnMain:(dispatch_block_t)block {
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

- (BOOL)isCurrentGeneration:(NSUInteger)gen {
    return !self.done && gen == self.generation;
}

- (void)emitLog:(NSString *)line {
    [self runOnMain:^{
        if (self.onLog) {
            self.onLog(line);
        }
    }];
}

- (void)updateStage:(HHRecoveryStage)stage text:(NSString *)text {
    self.stage = stage;
    if (self.onStageChanged) {
        self.onStageChanged(stage, text);
    }
}

- (void)invalidateTimers {
    [self.readyTimer invalidate];
    self.readyTimer = nil;
    [self.watchdogTimer invalidate];
    self.watchdogTimer = nil;
}

- (void)scheduleWatchdogSeconds:(NSTimeInterval)seconds message:(NSString *)message {
    [self.watchdogTimer invalidate];
    NSUInteger gen = self.generation;
    __weak typeof(self) weakSelf = self;
    self.watchdogTimer = [NSTimer scheduledTimerWithTimeInterval:seconds repeats:NO block:^(NSTimer * _Nonnull timer) {
        (void)timer;
        __strong typeof(self) self_ = weakSelf;
        if (!self_ || ![self_ isCurrentGeneration:gen]) return;
        [self_ finishSuccess:NO cancelled:NO summary:message];
    }];
}

- (void)finishSuccess:(BOOL)success cancelled:(BOOL)cancelled summary:(NSString *)summary {
    if (self.done) return;
    self.done = YES;
    self.isReadyForErase = NO;
    [self invalidateTimers];

    if (self.client) {
        id oldClient = self.client;
        self.client = nil;
        HHCallVoidNoArg(oldClient, @"invalidate");
    }

    [self emitLog:summary];

    if (cancelled) {
        [self updateStage:HHRecoveryStageCancelled text:@"Đã dừng"];
    } else if (success) {
        [self updateStage:HHRecoveryStageSucceeded text:@"Hoàn tất"];
    } else {
        [self updateStage:HHRecoveryStageFailed text:@"Thất bại"];
    }

    if (self.onFinished) {
        self.onFinished(success, summary);
    }
}

#pragma mark - Guard Callbacks

- (BOOL)handleGuardedAddStep:(id)step forGeneration:(NSUInteger)gen {
    if (![self isCurrentGeneration:gen]) return NO;
    NSString *stepClass = step ? NSStringFromClass([step class]) : @"(nil)";
    self.stepCount += 1;
    if (![stepClass isEqualToString:@"SKStepBasicConfigClient"] || self.stepCount != 1) {
        NSString *msg = [NSString stringWithFormat:
            @"Đã chặn bước SetupKit ngoài phạm vi (%@, bước #%lu). Phiên dừng an toàn trước khi kích hoạt.",
            stepClass, (unsigned long)self.stepCount];
        [self finishSuccess:NO cancelled:NO summary:msg];
        return NO;
    }
    [self emitLog:@"[GUARD] Cho phép đúng 1 bước SKStepBasicConfigClient."];
    return YES;
}

- (BOOL)handleGuardedSendEventID:(id)eventID message:(id)message forGeneration:(NSUInteger)gen {
    if (![self isCurrentGeneration:gen]) return NO;
    if (!self.authValidated || !self.configValidated || !self.eventRegistered || !self.eraseAuthorized || self.commandSent) {
        [self finishSuccess:NO cancelled:NO summary:@"[GUARD] Đã chặn gửi lệnh khi chưa đủ điều kiện hoặc gửi lặp."];
        return NO;
    }
    if (![HHRecoveryEngine isAllowedCommandEventID:eventID message:message]) {
        [self finishSuccess:NO cancelled:NO summary:@"[GUARD] Đã chặn lệnh không khớp chính xác osrEventID / NeRDCommandEACS."];
        return NO;
    }
    self.commandSent = YES;
    [self emitLog:@"[GUARD] Đã kiểm duyệt: gửi duy nhất 1 lệnh NeRDCommandEACS (không tự gửi lại)."];
    return YES;
}

#pragma mark - Session Entry Points

- (void)startDryRunSelfCheckForUUID:(NSString *)uuidString {
    [self runOnMain:^{
        [self beginSessionForUUID:uuidString dryRun:YES];
    }];
}

- (void)startPairingForUUID:(NSString *)uuidString {
    [self runOnMain:^{
        [self beginSessionForUUID:uuidString dryRun:NO];
    }];
}

- (void)beginSessionForUUID:(NSString *)uuidString dryRun:(BOOL)dryRun {
    /* Clean up any prior session first */
    if (self.client || !self.done) {
        self.done = YES;
        [self invalidateTimers];
        if (self.client) {
            HHCallVoidNoArg(self.client, @"invalidate");
            self.client = nil;
        }
    }

    self.generation += 1;
    NSUInteger gen = self.generation;

    self.done = NO;
    self.dryRunOnly = dryRun;
    self.prompted = NO;
    self.codeSubmitted = NO;
    self.authValidated = NO;
    self.configValidated = NO;
    self.eventRegistered = NO;
    self.eraseAuthorized = NO;
    self.isReadyForErase = NO;
    self.commandSent = NO;
    self.stepCount = 0;
    self.readySecondsRemaining = 0;
    self.validatedBasicConfig = nil;

    NSUUID *parsedUUID = [[NSUUID alloc] initWithUUIDString:uuidString ?: @""];
    if (!parsedUUID) {
        [self finishSuccess:NO cancelled:NO summary:@"UUID thiết bị không hợp lệ; chưa kết nối."];
        return;
    }
    self.activeDeviceUUID = parsedUUID.UUIDString;

    [self updateStage:HHRecoveryStageConnecting text:dryRun ? @"Đang tự kiểm tra" : @"Đang kết nối"];
    [self emitLog:[NSString stringWithFormat:@"① Nạp SetupKit (%@)", dryRun ? @"chế độ tự kiểm tra" : @"ghép đôi BLE"]];

    if (!dlopen(kHHSetupKitPath.UTF8String, RTLD_LAZY | RTLD_LOCAL)) {
        const char *dlErr = dlerror();
        NSString *errText = dlErr ? [NSString stringWithUTF8String:dlErr] : @"không rõ nguyên nhân";
        [self finishSuccess:NO cancelled:NO summary:[NSString stringWithFormat:@"Không nạp được SetupKit: %@", errText]];
        return;
    }

    Class deviceClass = NSClassFromString(@"SKDevice");
    Class configEventClass = NSClassFromString(@"SKEventBasicConfigUpdated");
    if (!deviceClass || !configEventClass) {
        [self finishSuccess:NO cancelled:NO summary:@"Thiếu lớp SKDevice hoặc SKEventBasicConfigUpdated trong SetupKit."];
        return;
    }

    NSString *subErr = nil;
    Class guardedClientClass = HHResolveGuardedClientClass(&subErr);
    if (!guardedClientClass) {
        [self finishSuccess:NO cancelled:NO summary:subErr ?: @"Không khởi tạo được lớp bảo vệ SetupKit."];
        return;
    }

    id client = [[guardedClientClass alloc] init];
    id device = [[deviceClass alloc] init];
    if (!client || !device) {
        [self finishSuccess:NO cancelled:NO summary:@"Không thể khởi tạo SKSetupClient / SKDevice."];
        return;
    }

    HHGuardedClientContext *ctx = [HHGuardedClientContext new];
    ctx.engine = self;
    ctx.generation = gen;
    objc_setAssociatedObject(client, kHHClientContextAssocKey, ctx, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    self.client = client;

    /* Verify essential selectors before configuring */
    NSArray<NSString *> *requiredSelectors = @[
        @"setPeerDevice:",
        @"setDispatchQueue:",
        @"setSetupType:",
        @"setPasswordType:",
        @"setControlFlags:",
        @"setEventHandler:",
        @"setAuthPromptHandler:",
        @"setAuthCompletionHandler:",
        @"registerEventID:options:eventHandler:completionHandler:",
        @"sendEventID:eventMessage:options:completionHandler:",
        @"tryPassword:",
        @"invalidate"
    ];
    for (NSString *selName in requiredSelectors) {
        if (![client respondsToSelector:NSSelectorFromString(selName)]) {
            [self finishSuccess:NO cancelled:NO summary:[NSString stringWithFormat:@"SetupKit trên máy này thiếu selector bắt buộc: %@", selName]];
            return;
        }
    }

    if (!HHCallVoidObj(device, @"setIdentifier:", parsedUUID.UUIDString)) {
        [self finishSuccess:NO cancelled:NO summary:@"SKDevice thiếu selector setIdentifier:."];
        return;
    }

    [self emitLog:@"② Cấu hình tham số SKSetupClient (kiểm tra ABI ARM64)"];
    HHCallVoidObj(client, @"setPeerDevice:", device);
    HHCallVoidObj(client, @"setDispatchQueue:", dispatch_get_main_queue());

    NSString *encSetup = nil, *encPass = nil, *encFlags = nil;
    if (!HHCallVoidUnsignedAuto(client, @"setSetupType:", 1, &encSetup)) {
        [self finishSuccess:NO cancelled:NO summary:@"Kiểu ABI của setSetupType: không tương thích."];
        return;
    }
    if (!HHCallVoidUnsignedAuto(client, @"setPasswordType:", 2, &encPass)) {
        [self finishSuccess:NO cancelled:NO summary:@"Kiểu ABI của setPasswordType: không tương thích."];
        return;
    }
    if (!HHCallVoidUnsignedAuto(client, @"setControlFlags:", 0, &encFlags)) {
        [self finishSuccess:NO cancelled:NO summary:@"Kiểu ABI của setControlFlags: không tương thích."];
        return;
    }
    [self emitLog:[NSString stringWithFormat:@"   ABI setters OK (setupType=%@, passwordType=%@, controlFlags=%@)",
                   encSetup ?: @"?", encPass ?: @"?", encFlags ?: @"?"]];

    /* Optional/modern safety switches: disable Wi-Fi handoff & persistent pairing */
    if ([client respondsToSelector:NSSelectorFromString(@"setSkipWifi:")]) {
        HHCallVoidBoolAuto(client, @"setSkipWifi:", YES, nil);
        BOOL skipWifiReadback = NO;
        if (HHCallGetBool(client, @"skipWifi", &skipWifiReadback) && !skipWifiReadback) {
            [self finishSuccess:NO cancelled:NO summary:@"Kiểm tra lại skipWifi=NO (không như cấu hình); dừng để tránh bước Wi-Fi."];
            return;
        }
    }
    HHCallVoidBoolAuto(client, @"setPersistentPairing:", NO, nil);
    HHCallVoidBoolAuto(client, @"setConditionalPersistent:", NO, nil);
    HHCallVoidBoolAuto(client, @"setReversePairing:", NO, nil);

    NSDictionary *clientConfig = @{
        @"NeRDVersionKey": @2,
        @"NeRDSupportsMessaging": @YES,
        @"NeRDSupportsOOBMessaging": @YES
    };
    if (!HHCallVoidObj(client, @"setClientConfig:", clientConfig)) {
        [self finishSuccess:NO cancelled:NO summary:@"SKSetupClient thiếu setClientConfig:."];
        return;
    }

    __weak typeof(self) weakSelf = self;

    /* Setup event handler (BasicConfig validation) */
    HHCallVoidObj(client, @"setEventHandler:", ^(id event) {
        __strong typeof(self) self_ = weakSelf;
        if (!self_ || ![self_ isCurrentGeneration:gen]) return;
        NSString *cls = event ? NSStringFromClass([event class]) : @"(nil)";
        if ([cls isEqualToString:@"SKEventBasicConfigUpdated"]) {
            id config = HHCallGetObj(event, @"basicConfig");
            [self_ handleBasicConfig:config forGeneration:gen];
        } else {
            [self_ emitLog:[NSString stringWithFormat:@"Sự kiện SetupKit: %@", cls]];
        }
    });

    /* 6-digit PIN prompt handler with strict rate-limit / throttle protection */
    HHCallVoidObj(client, @"setAuthPromptHandler:", ^(int passwordType, unsigned int flags, int throttleSeconds) {
        (void)flags;
        __strong typeof(self) self_ = weakSelf;
        if (!self_ || ![self_ isCurrentGeneration:gen]) return;

        if (throttleSeconds > 0) {
            NSString *msg = [NSString stringWithFormat:
                @"Thiết bị đang giới hạn thử mã (throttle=%d giây). Dừng ngay và chờ 5–10 phút rồi thử lại.",
                throttleSeconds];
            [self_ finishSuccess:NO cancelled:NO summary:msg];
            return;
        }
        if (self_.prompted || throttleSeconds < -1 || passwordType != 2) {
            NSString *msg = [NSString stringWithFormat:
                @"Yêu cầu xác thực bất thường (passwordType=%d, throttle=%d, lặp=%@); dừng an toàn.",
                passwordType, throttleSeconds, self_.prompted ? @"YES" : @"NO"];
            [self_ finishSuccess:NO cancelled:NO summary:msg];
            return;
        }

        self_.prompted = YES;
        [self_ updateStage:HHRecoveryStageAwaitingCode text:@"Chờ nhập mã 6 số"];
        [self_ emitLog:@"③ Thiết bị đã hiện mã 6 số trên màn hình. Nhập mã chỉ để ghép đôi (chưa xóa máy)."];
        if (self_.onPairingPrompt) {
            self_.onPairingPrompt(passwordType, throttleSeconds);
        }
    });

    /* Pairing authentication result handler */
    HHCallVoidObj(client, @"setAuthCompletionHandler:", ^(NSError * _Nullable error) {
        __strong typeof(self) self_ = weakSelf;
        if (!self_ || ![self_ isCurrentGeneration:gen]) return;
        if (error) {
            NSString *msg = [NSString stringWithFormat:
                @"Ghép đôi thất bại (%@ %ld): %@. Không tự thử lại để tránh khóa tạm thời.",
                error.domain ?: @"?", (long)error.code, error.localizedDescription ?: @"-"];
            [self_ finishSuccess:NO cancelled:NO summary:msg];
        } else {
            if (!self_.codeSubmitted) {
                [self_ finishSuccess:NO cancelled:NO summary:@"Nhận xác thực thành công dù chưa gửi mã 6 số; dừng để kiểm tra."];
                return;
            }
            self_.authValidated = YES;
            [self_ updateStage:HHRecoveryStageValidatingConfig text:@"Đang kiểm tra BasicConfig"];
            [self_ emitLog:@"④ Ghép đôi thành công! Đang chờ BasicConfig từ thiết bị…"];
            [self_ evaluateReadyStateForGeneration:gen];
        }
    });

    /* Overall completion handler */
    HHCallVoidObj(client, @"setOverallCompletionHandler:", ^(NSError * _Nullable error) {
        __strong typeof(self) self_ = weakSelf;
        if (!self_ || ![self_ isCurrentGeneration:gen]) return;
        if (error) {
            NSString *note = self_.commandSent
                ? @"Kết nối Setup kết thúc sau khi đã gửi lệnh xóa; KHÔNG gửi lại tự động, hãy quan sát thiết bị."
                : @"Phiên Setup kết thúc do lỗi; chưa gửi lệnh xóa.";
            NSString *msg = [NSString stringWithFormat:@"%@ (%@ %ld: %@)",
                note, error.domain ?: @"?", (long)error.code, error.localizedDescription ?: @"-"];
            [self_ finishSuccess:NO cancelled:NO summary:msg];
        } else if (!self_.configValidated) {
            [self_ finishSuccess:NO cancelled:NO summary:@"Setup kết thúc nhưng chưa nhận được BasicConfig hợp lệ; chưa gửi lệnh xóa."];
        } else {
            [self_ emitLog:@"Các bước cấu hình cục bộ đã xong; kết nối vẫn mở để chờ xác nhận xóa hoặc trạng thái thiết bị."];
        }
    });

    /* Optional invalidation handler so unexpected disconnects disarm readyForErase immediately */
    HHCallVoidObj(client, @"setInvalidationHandler:", ^{
        __strong typeof(self) self_ = weakSelf;
        if (!self_ || ![self_ isCurrentGeneration:gen]) return;
        if (self_.commandSent) {
            [self_ finishSuccess:NO cancelled:NO summary:@"Kết nối đã ngắt sau khi gửi lệnh xóa. Kiểm tra màn hình thiết bị (không tự gửi lại)."];
        } else {
            [self_ finishSuccess:NO cancelled:NO summary:@"Thiết bị đã ngắt kết nối Bluetooth trước khi xóa. Phiên đã đóng an toàn."];
        }
    });

    /* Register osrEventID status listener BEFORE activating */
    void (^messageHandler)(id, id, id) = ^(id eventID, id message, id options) {
        (void)options;
        __strong typeof(self) self_ = weakSelf;
        if (!self_ || ![self_ isCurrentGeneration:gen]) return;
        if (![eventID isEqual:@"osrEventID"] || ![message isKindOfClass:[NSDictionary class]]) return;

        id stateVal = message[@"NeRDState"];
        if (![stateVal isKindOfClass:[NSString class]]) return;
        NSString *nerdState = (NSString *)stateVal;
        [self_ emitLog:[NSString stringWithFormat:@"Thiết bị phản hồi NeRDState = %@", nerdState]];

        if ([nerdState isEqualToString:@"NeRDStateEACSSuccess"]) {
            if (!self_.commandSent) {
                [self_ finishSuccess:NO cancelled:NO summary:@"Nhận NeRDStateEACSSuccess trước khi gửi lệnh; dừng bất thường."];
                return;
            }
            [self_ emitLog:@"Thiết bị xác nhận đã đánh dấu xóa (NeRDStateEACSSuccess). Chờ 3 giây để hoàn tất xả gói tin…"];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                __strong typeof(self) inner = weakSelf;
                if (!inner || ![inner isCurrentGeneration:gen]) return;
                [inner finishSuccess:YES cancelled:NO summary:
                    @"THÀNH CÔNG: Thiết bị báo NeRDStateEACSSuccess. Chờ máy tự khởi động lại, chạy thanh xóa dữ liệu rồi kiểm tra phiên bản iOS & màn hình Kích hoạt (iCloud giữ nguyên)."];
            });
        } else if ([nerdState isEqualToString:@"NeRDStateEACSFailed"]) {
            [self_ finishSuccess:NO cancelled:NO summary:@"Thiết bị phản hồi NeRDStateEACSFailed (từ chối hoặc lỗi đánh dấu xóa). Không gửi lệnh dự phòng."];
        } else {
            [self_ finishSuccess:NO cancelled:NO summary:[NSString stringWithFormat:@"Trạng thái NeRDState không xác định (%@); dừng an toàn.", nerdState]];
        }
    };

    void (^registeredHandler)(NSError * _Nullable) = ^(NSError * _Nullable error) {
        __strong typeof(self) self_ = weakSelf;
        if (!self_ || ![self_ isCurrentGeneration:gen]) return;
        if (error) {
            [self_ finishSuccess:NO cancelled:NO summary:[NSString stringWithFormat:@"Không đăng ký được kênh nhận trạng thái osrEventID (%@).", error.localizedDescription ?: @"-"]];
            return;
        }
        self_.eventRegistered = YES;
        [self_ emitLog:@"   Đã đăng ký kênh nhận trạng thái osrEventID."];
        [self_ evaluateReadyStateForGeneration:gen];
    };

    ((void (*)(id, SEL, id, id, id, id))objc_msgSend)(
        client,
        NSSelectorFromString(@"registerEventID:options:eventHandler:completionHandler:"),
        @"osrEventID",
        nil,
        messageHandler,
        registeredHandler);

    /* Prepare steps and verify exactly 1 SKStepBasicConfigClient step when _prepareSteps exists */
    BOOL hasAddStep = [client respondsToSelector:NSSelectorFromString(@"_addStep:")];
    if ([client respondsToSelector:NSSelectorFromString(@"_prepareSteps")]) {
        [self emitLog:@"③ Chuẩn bị bước cấu hình (_prepareSteps)…"];
        HHCallVoidNoArg(client, @"_prepareSteps");
        if (![self isCurrentGeneration:gen]) return;
        if (hasAddStep && self.stepCount != 1) {
            [self finishSuccess:NO cancelled:NO summary:[NSString stringWithFormat:@"Số bước SetupKit sau _prepareSteps là %lu (kỳ vọng đúng 1 bước BasicConfig); dừng an toàn.", (unsigned long)self.stepCount]];
            return;
        }
    }

    NSString *activationSel = [client respondsToSelector:NSSelectorFromString(@"_activateBLEWithCompletion:")]
        ? @"_activateBLEWithCompletion:"
        : @"activateWithCompletion:";

    if (![client respondsToSelector:NSSelectorFromString(activationSel)]) {
        [self finishSuccess:NO cancelled:NO summary:@"SKSetupClient không có phương thức kích hoạt BLE."];
        return;
    }

    if (dryRun) {
        [self emitLog:[NSString stringWithFormat:@"✓ Tự kiểm tra hoàn tất (kênh kích hoạt sẵn sàng: %@). Chưa mở kết nối BLE.", activationSel]];
        [self finishSuccess:YES cancelled:NO summary:@"Tự kiểm tra SetupKit ĐẠT! Máy iPhone này hỗ trợ đầy đủ API cần thiết."];
        return;
    }

    [self emitLog:[NSString stringWithFormat:@"④ Kích hoạt kết nối BLE tới %@ (%@)…", parsedUUID.UUIDString, activationSel]];
    [self scheduleWatchdogSeconds:kHHPairingTimeoutSeconds
                          message:@"Hết thời gian chờ ghép đôi (120 giây); phiên đã tự ngắt."];

    HHCallVoidObj(client, activationSel, ^(NSError * _Nullable error) {
        __strong typeof(self) self_ = weakSelf;
        if (!self_ || ![self_ isCurrentGeneration:gen]) return;
        if (error) {
            NSString *msg = [NSString stringWithFormat:
                @"Kích hoạt BLE thất bại (%@ %ld): %@",
                error.domain ?: @"?", (long)error.code, error.localizedDescription ?: @"-"];
            [self_ finishSuccess:NO cancelled:NO summary:msg];
        } else {
            [self_ emitLog:@"   Kênh BLE đã kích hoạt; đang chờ thiết bị hiển thị mã 6 số…"];
        }
    });
}

- (void)handleBasicConfig:(id)config forGeneration:(NSUInteger)gen {
    if (![self isCurrentGeneration:gen]) return;
    if (![config isKindOfClass:[NSDictionary class]]) {
        [self finishSuccess:NO cancelled:NO summary:@"BasicConfig trả về không đúng định dạng từ điển; dừng an toàn."];
        return;
    }

    NSDictionary *raw = (NSDictionary *)config;
    NSMutableDictionary<NSString *, id> *summary = [NSMutableDictionary dictionary];
    NSArray<NSString *> *keys = @[
        @"NeRDIntent",
        @"NeRDVersionKey",
        @"NeRDSupportsMessaging",
        @"NeRDSupportsOOBMessaging",
        @"NeRDSupportsEACS"
    ];
    for (NSString *k in keys) {
        id v = raw[k];
        if ([v isKindOfClass:[NSString class]] || [v isKindOfClass:[NSNumber class]]) {
            summary[k] = v;
        }
    }

    [self emitLog:[NSString stringWithFormat:@"   BasicConfig nhận được: Intent=%@ | Version=%@ | Msg=%@ | OOB=%@ | EACS=%@",
                   summary[@"NeRDIntent"] ?: @"(trống)",
                   summary[@"NeRDVersionKey"] ?: @"(trống)",
                   summary[@"NeRDSupportsMessaging"] ?: @"(trống)",
                   summary[@"NeRDSupportsOOBMessaging"] ?: @"(trống)",
                   summary[@"NeRDSupportsEACS"] ?: @"(trống)"]];

    if (![HHRecoveryEngine isReviewedBasicConfig:raw]) {
        [self finishSuccess:NO cancelled:NO summary:
            @"BasicConfig KHÔNG khớp điều kiện an toàn (yêu cầu NeRDIntentRecoveryMenu, Version=2, Messaging=true, OOB=true). Đã dừng và KHÔNG gửi lệnh xóa."];
        return;
    }

    self.configValidated = YES;
    self.validatedBasicConfig = [summary copy];
    [self emitLog:@"⑤ BasicConfig hợp lệ! Chưa gửi lệnh xóa — chờ bạn bấm XÓA THIẾT BỊ và gõ XOA."];
    [self evaluateReadyStateForGeneration:gen];
}

- (void)evaluateReadyStateForGeneration:(NSUInteger)gen {
    if (![self isCurrentGeneration:gen]) return;
    if (self.isReadyForErase || self.commandSent) return;
    if (!self.authValidated || !self.configValidated || !self.eventRegistered) return;

    /* Cancel pairing watchdog and start explicit 90-second ready-for-erase countdown */
    [self invalidateTimers];
    self.isReadyForErase = YES;
    self.readySecondsRemaining = kHHReadyWindowSeconds;

    [self updateStage:HHRecoveryStageReadyForErase
                 text:[NSString stringWithFormat:@"Đã ghép đôi · Còn %ld giây", (long)self.readySecondsRemaining]];
    [self emitLog:[NSString stringWithFormat:
        @"★ SẴN SÀNG XÓA: Bạn có %ld giây để bấm nút XÓA THIẾT BỊ và nhập XOA.",
        (long)self.readySecondsRemaining]];

    if (self.onReadyForErase) {
        self.onReadyForErase(self.validatedBasicConfig ?: @{}, self.readySecondsRemaining);
    }

    __weak typeof(self) weakSelf = self;
    self.readyTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer * _Nonnull timer) {
        __strong typeof(self) self_ = weakSelf;
        if (!self_ || ![self_ isCurrentGeneration:gen] || !self_.isReadyForErase) {
            [timer invalidate];
            return;
        }
        self_.readySecondsRemaining -= 1;
        if (self_.readySecondsRemaining <= 0) {
            [timer invalidate];
            [self_ finishSuccess:NO cancelled:YES summary:
                @"Hết thời gian chờ xác nhận xóa (90 giây). Phiên đã tự đóng an toàn, chưa gửi lệnh xóa."];
            return;
        }
        [self_ updateStage:HHRecoveryStageReadyForErase
                      text:[NSString stringWithFormat:@"Đã ghép đôi · Còn %ld giây", (long)self_.readySecondsRemaining]];
        if (self_.onReadyCountdown) {
            self_.onReadyCountdown(self_.readySecondsRemaining);
        }
    }];
}

- (void)submitPairingCode:(NSString *)code {
    [self runOnMain:^{
        if (self.done || !self.client || self.stage != HHRecoveryStageAwaitingCode) return;
        NSString *trimmed = [code stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![HHRecoveryEngine isValidSixDigitCode:trimmed]) {
            [self finishSuccess:NO cancelled:NO summary:@"Mã ghép đôi không hợp lệ (bắt buộc đúng 6 chữ số 0-9). Phiên đã dừng."];
            return;
        }
        self.codeSubmitted = YES;
        [self updateStage:HHRecoveryStageAuthenticating text:@"Đang xác thực mã 6 số"];
        [self emitLog:@"   Đang gửi mã ghép đôi 6 số (chưa gửi lệnh xóa)…"];
        HHCallVoidObj(self.client, @"tryPassword:", trimmed);
    }];
}

- (BOOL)authorizeAndSendEraseWithConfirmation:(NSString *)confirmationText {
    if (![NSThread isMainThread]) {
        __block BOOL result = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{
            result = [self authorizeAndSendEraseWithConfirmation:confirmationText];
        });
        return result;
    }

    if (self.done || !self.client || !self.isReadyForErase || self.commandSent) {
        [self emitLog:@"Phiên ghép đôi không còn sẵn sàng hoặc đã hết hạn. Chưa gửi lệnh xóa."];
        return NO;
    }
    if (![HHRecoveryEngine isValidEraseConfirmation:confirmationText]) {
        [self emitLog:@"Chuỗi xác nhận không khớp chính xác 'XOA'. Chưa gửi lệnh xóa."];
        return NO;
    }

    NSUInteger gen = self.generation;
    [self invalidateTimers];
    self.isReadyForErase = NO;
    self.eraseAuthorized = YES;

    [self updateStage:HHRecoveryStageSendingErase text:@"Đang gửi lệnh xóa EACS"];
    [self emitLog:@"⑥ Đã xác nhận XOA — gửi duy nhất 1 lệnh NeRDCommandEACS…"];
    [self scheduleWatchdogSeconds:kHHEraseStatusTimeoutSeconds
                          message:@"Hết 45 giây chờ phản hồi trạng thái từ thiết bị sau khi gửi lệnh. KHÔNG tự gửi lại — kiểm tra màn hình thiết bị."];

    __weak typeof(self) weakSelf = self;
    void (^completion)(NSError * _Nullable) = ^(NSError * _Nullable error) {
        __strong typeof(self) self_ = weakSelf;
        if (!self_ || ![self_ isCurrentGeneration:gen]) return;
        if (error) {
            NSString *msg = [NSString stringWithFormat:
                @"Lỗi truyền lệnh EACS (%@ %ld): %@. Kết quả chưa chắc chắn — KHÔNG gửi lại tự động, hãy quan sát thiết bị.",
                error.domain ?: @"?", (long)error.code, error.localizedDescription ?: @"-"];
            [self_ finishSuccess:NO cancelled:NO summary:msg];
        } else {
            [self_ updateStage:HHRecoveryStageAwaitingDeviceStatus text:@"Chờ thiết bị phản hồi"];
            [self_ emitLog:@"   Thiết bị đã nhận gói lệnh EACS; đang chờ phản hồi NeRDState…"];
        }
    };

    ((void (*)(id, SEL, id, id, id, id))objc_msgSend)(
        self.client,
        NSSelectorFromString(@"sendEventID:eventMessage:options:completionHandler:"),
        @"osrEventID",
        @{@"NeRDCommand": @"NeRDCommandEACS"},
        nil,
        completion);

    return YES;
}

- (void)cancelWithReason:(nullable NSString *)reason {
    [self runOnMain:^{
        if (self.done) return;
        NSString *defaultMsg = self.commandSent
            ? @"Đã dừng theo dõi sau khi gửi lệnh. Việc ngắt kết nối không hủy được yêu cầu xóa đã gửi."
            : @"Đã dừng phiên và ngắt kết nối an toàn; chưa gửi lệnh xóa.";
        [self finishSuccess:NO cancelled:YES summary:(reason.length > 0 ? reason : defaultMsg)];
    }];
}

#pragma mark - Deterministic Offline Validators & Self-Tests

+ (BOOL)isReviewedBasicConfig:(nullable id)config {
    if (![config isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *c = (NSDictionary *)config;

    id intent = c[@"NeRDIntent"];
    id msg = c[@"NeRDSupportsMessaging"];
    id oob = c[@"NeRDSupportsOOBMessaging"];
    id ver = c[@"NeRDVersionKey"];
    id eacs = c[@"NeRDSupportsEACS"];

    if (![intent isKindOfClass:[NSString class]] || ![intent isEqualToString:@"NeRDIntentRecoveryMenu"]) {
        return NO;
    }
    if (!HHIsCFBooleanNumber(msg) || ![msg boolValue]) {
        return NO;
    }
    if (!HHIsCFBooleanNumber(oob) || ![oob boolValue]) {
        return NO;
    }
    if (![ver isKindOfClass:[NSNumber class]] || HHIsCFBooleanNumber(ver) || [ver integerValue] != 2) {
        return NO;
    }
    if (!HHIsCFBooleanNumber(eacs)) {
        return NO;
    }
    return YES;
}

+ (BOOL)isAllowedCommandEventID:(nullable id)eventID message:(nullable id)message {
    if (![eventID isKindOfClass:[NSString class]] || ![eventID isEqualToString:@"osrEventID"]) {
        return NO;
    }
    if (![message isKindOfClass:[NSDictionary class]]) {
        return NO;
    }
    NSDictionary *dict = (NSDictionary *)message;
    if (dict.count != 1) return NO;
    id cmd = dict[@"NeRDCommand"];
    return [cmd isKindOfClass:[NSString class]] && [cmd isEqualToString:@"NeRDCommandEACS"];
}

+ (BOOL)isValidEraseConfirmation:(nullable NSString *)text {
    if (![text isKindOfClass:[NSString class]]) return NO;
    NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return [trimmed isEqualToString:@"XOA"];
}

+ (BOOL)isValidSixDigitCode:(nullable NSString *)code {
    if (![code isKindOfClass:[NSString class]] || code.length != 6) return NO;
    for (NSUInteger i = 0; i < 6; i++) {
        unichar ch = [code characterAtIndex:i];
        if (ch < '0' || ch > '9') return NO;
    }
    return YES;
}

+ (nullable NSString *)runOfflineSelfTests {
    /* 1. C BLE Advertisement parser self-tests */
    int advFail = HHAdvertisementRunSelfTests();
    if (advFail != 0) {
        return [NSString stringWithFormat:@"HHAdvertisementRunSelfTests failed at case %d", advFail];
    }

    /* 2. BasicConfig validation tests */
    NSMutableDictionary *valid = [@{
        @"NeRDIntent": @"NeRDIntentRecoveryMenu",
        @"NeRDSupportsMessaging": @YES,
        @"NeRDSupportsOOBMessaging": @YES,
        @"NeRDVersionKey": @2,
        @"NeRDSupportsEACS": @NO
    } mutableCopy];

    if (![self isReviewedBasicConfig:valid]) return @"Valid BasicConfig (EACS=NO) rejected";
    NSMutableDictionary *validTrue = [valid mutableCopy];
    validTrue[@"NeRDSupportsEACS"] = @YES;
    if (![self isReviewedBasicConfig:validTrue]) return @"Valid BasicConfig (EACS=YES) rejected";

    if ([self isReviewedBasicConfig:nil]) return @"nil BasicConfig accepted";
    if ([self isReviewedBasicConfig:@"bad"]) return @"Non-dict BasicConfig accepted";

    for (NSString *key in valid.allKeys) {
        NSMutableDictionary *missing = [valid mutableCopy];
        [missing removeObjectForKey:key];
        if ([self isReviewedBasicConfig:missing]) {
            return [NSString stringWithFormat:@"BasicConfig missing %@ accepted", key];
        }
    }

    NSMutableDictionary *wrongIntent = [valid mutableCopy];
    wrongIntent[@"NeRDIntent"] = @"NeRDIntentRecovery";
    if ([self isReviewedBasicConfig:wrongIntent]) return @"Wrong NeRDIntentRecovery accepted";

    NSMutableDictionary *wrongVer = [valid mutableCopy];
    wrongVer[@"NeRDVersionKey"] = @3;
    if ([self isReviewedBasicConfig:wrongVer]) return @"Wrong NeRDVersionKey accepted";

    NSMutableDictionary *boolVer = [valid mutableCopy];
    boolVer[@"NeRDVersionKey"] = @YES;
    if ([self isReviewedBasicConfig:boolVer]) return @"Boolean NeRDVersionKey accepted";

    NSMutableDictionary *strEacs = [valid mutableCopy];
    strEacs[@"NeRDSupportsEACS"] = @"false";
    if ([self isReviewedBasicConfig:strEacs]) return @"String NeRDSupportsEACS accepted";

    /* 3. Command whitelist tests */
    if (![self isAllowedCommandEventID:@"osrEventID" message:@{@"NeRDCommand": @"NeRDCommandEACS"}]) {
        return @"Allowed NeRDCommandEACS rejected";
    }
    for (NSString *cmd in @[@"NeRDCommandRecover", @"NeRDCommandReboot", @"NeRDOOBCommandSelectSU", @""]) {
        if ([self isAllowedCommandEventID:@"osrEventID" message:@{@"NeRDCommand": cmd}]) {
            return [NSString stringWithFormat:@"Disallowed command %@ accepted", cmd];
        }
    }
    if ([self isAllowedCommandEventID:@"otherEvent" message:@{@"NeRDCommand": @"NeRDCommandEACS"}]) {
        return @"Wrong eventID accepted";
    }
    if ([self isAllowedCommandEventID:@"osrEventID" message:@{@"NeRDCommand": @"NeRDCommandEACS", @"extra": @YES}]) {
        return @"Extra key in command message accepted";
    }

    /* 4. Confirmation string tests */
    if (![self isValidEraseConfirmation:@"XOA"]) return @"Exact XOA rejected";
    if (![self isValidEraseConfirmation:@"  XOA\n"]) return @"Trimmed XOA rejected";
    for (NSString *bad in @[@"", @"xoa", @"Xoa", @"XOAA", @"XOA 1", @"YES"]) {
        if ([self isValidEraseConfirmation:bad]) {
            return [NSString stringWithFormat:@"Invalid confirmation '%@' accepted", bad];
        }
    }

    /* 5. Six-digit PIN validator tests */
    if (![self isValidSixDigitCode:@"012345"]) return @"Valid 6-digit PIN rejected";
    for (NSString *bad in @[@"", @"12345", @"1234567", @"12345a", @"12 345", @"١٢٣٤٥٦"]) {
        if ([self isValidSixDigitCode:bad]) {
            return [NSString stringWithFormat:@"Invalid PIN '%@' accepted", bad];
        }
    }

    return nil;
}

@end
