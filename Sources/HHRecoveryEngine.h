#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, HHRecoveryStage) {
    HHRecoveryStageIdle = 0,
    HHRecoveryStageConnecting,
    HHRecoveryStageAwaitingCode,
    HHRecoveryStageAuthenticating,
    HHRecoveryStageValidatingConfig,
    HHRecoveryStageReadyForErase,
    HHRecoveryStageSendingErase,
    HHRecoveryStageAwaitingDeviceStatus,
    HHRecoveryStageSucceeded,
    HHRecoveryStageFailed,
    HHRecoveryStageCancelled
};

/// Guarded two-stage Nearby Recovery (NeRD) engine for iOS 16+.
/// Stage 1: Pair using the 6-digit PIN displayed on the target device and inspect BasicConfig.
/// Stage 2: Only after explicit user confirmation ("XOA"), transmit ONE NeRDCommandEACS event.
/// Never bypasses Activation Lock / iCloud ownership verification.
@interface HHRecoveryEngine : NSObject

@property (nonatomic, readonly) HHRecoveryStage stage;
@property (nonatomic, readonly) BOOL isBusy;
@property (nonatomic, readonly) BOOL isReadyForErase;
@property (nonatomic, readonly) BOOL commandSent;
@property (nonatomic, readonly, copy, nullable) NSString *activeDeviceUUID;
@property (nonatomic, readonly, copy, nullable) NSDictionary<NSString *, id> *validatedBasicConfig;

@property (nonatomic, copy, nullable) void (^onLog)(NSString *line);
@property (nonatomic, copy, nullable) void (^onStageChanged)(HHRecoveryStage stage, NSString *statusText);
@property (nonatomic, copy, nullable) void (^onPairingPrompt)(int passwordType, int throttleSeconds);
@property (nonatomic, copy, nullable) void (^onReadyForErase)(NSDictionary<NSString *, id> *configSummary, NSInteger secondsRemaining);
@property (nonatomic, copy, nullable) void (^onReadyCountdown)(NSInteger secondsRemaining);
@property (nonatomic, copy, nullable) void (^onFinished)(BOOL success, NSString *summary);

/// Dry-run compatibility check (loads SetupKit, inspects ABI/selectors, allocates client,
/// validates readbacks and _prepareSteps guard, stops BEFORE activating BLE).
- (void)startDryRunSelfCheckForUUID:(NSString *)uuidString NS_SWIFT_NAME(startDryRunSelfCheck(forUUID:));

/// Stage 1: Connects to the explicitly selected peripheral UUID, requests 6-digit PIN,
/// validates BasicConfig, and pauses in HHRecoveryStageReadyForErase WITHOUT sending EACS.
- (void)startPairingForUUID:(NSString *)uuidString NS_SWIFT_NAME(startPairing(forUUID:));

/// Submits the 6-digit numeric PIN displayed on the target device screen.
- (void)submitPairingCode:(NSString *)code NS_SWIFT_NAME(submitPairingCode(_:));

/// Stage 2: Requires exact trimmed confirmation @"XOA" while in HHRecoveryStageReadyForErase.
/// Sends ONE NeRDCommandEACS command with no automatic retry or fallback command.
- (BOOL)authorizeAndSendEraseWithConfirmation:(NSString *)confirmationText NS_SWIFT_NAME(authorizeAndSendErase(withConfirmation:));

/// Cancels an active session (or stops monitoring if EACS was already transmitted).
- (void)cancelWithReason:(nullable NSString *)reason NS_SWIFT_NAME(cancel(withReason:));

#pragma mark - Deterministic Offline Validators & Self-Tests

+ (BOOL)isReviewedBasicConfig:(nullable id)config;
+ (BOOL)isAllowedCommandEventID:(nullable id)eventID message:(nullable id)message;
+ (BOOL)isValidEraseConfirmation:(nullable NSString *)text;
+ (BOOL)isValidSixDigitCode:(nullable NSString *)code;

/// Runs all offline C & Obj-C unit tests without touching Bluetooth or SetupKit.
/// Returns nil on success, or an error description string on failure.
+ (nullable NSString *)runOfflineSelfTests;

@end

NS_ASSUME_NONNULL_END
