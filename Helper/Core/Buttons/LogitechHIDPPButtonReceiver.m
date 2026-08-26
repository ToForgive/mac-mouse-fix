//
// --------------------------------------------------------------------------
// LogitechHIDPPButtonReceiver.m
// Logitech HID++ button support for Mac Mouse Fix
// --------------------------------------------------------------------------
//

#import "LogitechHIDPPButtonReceiver.h"

#import "ButtonInputReceiver.h"
#import "Config.h"
#import "Constants.h"
#import "Device.h"
#import "HelperUtility.h"
#import "Logging.h"
#import "Mac_Mouse_Fix_Helper-Swift.h"
#import "Remap.h"
#import "SharedUtility.h"

/// Logitech HID++ 2.0 constants.
static const uint8_t kHIDPPLongReportID = 0x11;
enum { kHIDPPLongReportLength = 20 };
static const uint8_t kHIDPPDirectDeviceIndex = 0xff;
/// G HUB uses 0x0d. Use a different non-zero ID and still match the complete
/// request header, since software IDs are only four bits and aren't globally leased.
static const uint8_t kHIDPPSoftwareID = 0x0f;
static const uint16_t kHIDPPReprogControlsFeatureID = 0x1b04;

/// The normal HID report exposes middle/back/forward as buttons 3/4/5. The
/// HID++-only top button is surfaced to the existing MMF pipeline as button 6.
static const MFMouseButtonNumber kSyntheticDPIToggleButton = 6;

/// Known DPI/ModeShift control IDs from Logitech's ReprogControlsV4 table.
static const uint16_t kDPIModeShiftControlIDs[] = { 0x00c4, 0x00ed, 0x00fd };

static void inputReportCallback(void *context,
                                IOReturn result,
                                void *sender,
                                IOHIDReportType type,
                                uint32_t reportID,
                                uint8_t *report,
                                CFIndex reportLength);

typedef NS_ENUM(uint8_t, MFHIDPPPendingOperation) {
    MFHIDPPPendingOperationNone,
    MFHIDPPPendingOperationGetFeature,
    MFHIDPPPendingOperationGetControlCount,
    MFHIDPPPendingOperationGetControlInfo,
    MFHIDPPPendingOperationGetReporting,
    MFHIDPPPendingOperationSetReporting,
};

@interface LogitechHIDPPButtonReceiver () {
    IOHIDDeviceRef _iohidDevice;
    __weak Device *_owner;
    uint8_t _inputBuffer[64];

    uint8_t _featureIndex;
    uint8_t _controlCount;
    uint8_t _nextControlIndex;
    uint16_t _targetControlID;
    uint16_t _remapControlID;

    BOOL _discoveryComplete;
    BOOL _reportingKnown;
    BOOL _diverted;
    BOOL _baselineDiversionKnown;
    BOOL _baselineDiverted;
    BOOL _desiredCapture;
    BOOL _syntheticButtonDown;
    BOOL _stopping;

    MFHIDPPPendingOperation _pendingOperation;
    BOOL _pendingDiversionValue;
    uint8_t _lastRequest[kHIDPPLongReportLength];
    NSUInteger _retryCount;
    NSUInteger _requestSequence;
    BOOL _retryRequestOnNextInput;
    CFAbsoluteTime _retryNotBefore;
    CFAbsoluteTime _lastInputTime;
}

- (void)pendingRequestDidFail:(MFHIDPPPendingOperation)operation;
- (BOOL)retryFailedRequestIfReadyAtTime:(CFAbsoluteTime)now;
@end

@implementation LogitechHIDPPButtonReceiver

static NSHashTable<LogitechHIDPPButtonReceiver *> *_receivers;

+ (void)initialize {
    if (self == LogitechHIDPPButtonReceiver.class) {
        _receivers = NSHashTable.weakObjectsHashTable;
    }
}

+ (instancetype)receiverWithIOHIDDevice:(IOHIDDeviceRef)iohidDevice owner:(Device *)owner {
    NSNumber *vendorID = (__bridge NSNumber *)IOHIDDeviceGetProperty(iohidDevice, CFSTR(kIOHIDVendorIDKey));
    NSNumber *productID = (__bridge NSNumber *)IOHIDDeviceGetProperty(iohidDevice, CFSTR(kIOHIDProductIDKey));
    NSString *transport = (__bridge NSString *)IOHIDDeviceGetProperty(iohidDevice, CFSTR(kIOHIDTransportKey));

    /// Keep this first implementation deliberately narrow. The MX Vertical's
    /// BLE descriptor contains the 0xFF43/0x0202 HID++ long-report collection.
    if (vendorID.unsignedIntValue != 0x046d ||
        productID.unsignedIntValue != 0xb020 ||
        ![transport isEqualToString:@"Bluetooth Low Energy"]) {
        return nil;
    }

    return [[self alloc] initWithIOHIDDevice:iohidDevice owner:owner];
}

- (instancetype)initWithIOHIDDevice:(IOHIDDeviceRef)iohidDevice owner:(Device *)owner {
    self = [super init];
    if (self) {
        _iohidDevice = iohidDevice;
        CFRetain(_iohidDevice);
        _owner = owner;
        _featureIndex = UINT8_MAX;
        _desiredCapture = self.class.shouldCaptureSyntheticButton;
        _lastInputTime = CFAbsoluteTimeGetCurrent();

        IOHIDDeviceRegisterInputReportCallback(_iohidDevice,
                                               _inputBuffer,
                                               sizeof(_inputBuffer),
                                               inputReportCallback,
                                               (__bridge void *)self);
        [_receivers addObject:self];
        [self startDiscovery];
    }
    return self;
}

- (void)dealloc {
    [self deconfigure];
    if (_iohidDevice != NULL) {
        CFRelease(_iohidDevice);
    }
}

#pragma mark - Public lifecycle

+ (void)remapsDidChange {
    void (^update)(void) = ^{
        for (LogitechHIDPPButtonReceiver *receiver in _receivers.allObjects) {
            [receiver updateDesiredCapture];
        }
    };
    if (NSThread.isMainThread) {
        update();
    } else {
        dispatch_async(dispatch_get_main_queue(), update);
    }
}

+ (void)buttonInputReceiverDidChange {
    [self remapsDidChange];
}

- (void)deconfigure {
    if (_stopping) return;
    _stopping = YES;
    _retryRequestOnNextInput = NO;

    IOHIDDeviceRegisterInputReportCallback(_iohidDevice,
                                           _inputBuffer,
                                           sizeof(_inputBuffer),
                                           NULL,
                                           NULL);

    if (_syntheticButtonDown) {
        [self emitSyntheticButtonDown:NO];
    }
    if (_featureIndex != UINT8_MAX && _targetControlID != 0 && _baselineDiversionKnown) {
        [self sendSetReporting:_baselineDiverted trackResponse:NO];
        _diverted = _baselineDiverted;
    }
}

#pragma mark - Capture decision

+ (BOOL)shouldCaptureSyntheticButton {
    /// ButtonInputReceiver is the central switch controlled by SwitchMaster.
    /// Following it keeps HID++ input disabled during the button kill switch,
    /// lockdown, inactive user sessions, and other normal tap shutdowns.
    if (![ButtonInputReceiver isRunning]) return NO;

    if (Remap.addModeIsEnabled) return YES;

    id remapsValue = [Config.shared.config objectForKey:kMFConfigKeyRemaps];
    if (![remapsValue isKindOfClass:NSArray.class]) return NO;

    for (id entryValue in (NSArray *)remapsValue) {
        if (![entryValue isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *entry = entryValue;

        id triggerValue = entry[kMFRemapsKeyTrigger];
        if ([triggerValue isKindOfClass:NSDictionary.class]) {
            NSNumber *button = ((NSDictionary *)triggerValue)[kMFButtonTriggerKeyButtonNumber];
            if (button.intValue == kSyntheticDPIToggleButton) return YES;
        }

        id preconditionValue = entry[kMFRemapsKeyModificationPrecondition];
        if (![preconditionValue isKindOfClass:NSDictionary.class]) continue;
        id buttonsValue = ((NSDictionary *)preconditionValue)[kMFModificationPreconditionKeyButtons];
        if (![buttonsValue isKindOfClass:NSArray.class]) continue;
        for (id buttonValue in (NSArray *)buttonsValue) {
            if (![buttonValue isKindOfClass:NSDictionary.class]) continue;
            NSNumber *button = ((NSDictionary *)buttonValue)[kMFButtonModificationPreconditionKeyButtonNumber];
            if (button.intValue == kSyntheticDPIToggleButton) return YES;
        }
    }
    return NO;
}

- (void)updateDesiredCapture {
    if (_stopping) return;
    _desiredCapture = self.class.shouldCaptureSyntheticButton;
    if (!_desiredCapture && _syntheticButtonDown) {
        [self emitSyntheticButtonDown:NO];
    }
    [self reconcileDiversion];
}

#pragma mark - HID++ discovery

- (void)startDiscovery {
    if (_stopping || _pendingOperation != MFHIDPPPendingOperationNone) return;

    _featureIndex = UINT8_MAX;
    _controlCount = 0;
    _nextControlIndex = 0;
    _targetControlID = 0;
    _remapControlID = 0;
    _discoveryComplete = NO;
    _reportingKnown = NO;
    _diverted = NO;
    _baselineDiversionKnown = NO;
    _baselineDiverted = NO;

    uint8_t payload[16] = {
        (uint8_t)(kHIDPPReprogControlsFeatureID >> 8),
        (uint8_t)kHIDPPReprogControlsFeatureID,
    };
    [self sendFunction:0
           featureIndex:0
                payload:payload
              operation:MFHIDPPPendingOperationGetFeature];
}

- (void)requestNextControlInfo {
    uint8_t payload[16] = { _nextControlIndex };
    [self sendFunction:1
           featureIndex:_featureIndex
                payload:payload
              operation:MFHIDPPPendingOperationGetControlInfo];
}

- (void)finishControlDiscovery {
    _discoveryComplete = YES;
    if (_targetControlID == 0) {
        DDLogInfo("Logitech HID++: MX Vertical exposes no divertable DPI/ModeShift control");
        return;
    }
    [self requestReportingState];
}

- (void)requestReportingState {
    if (_pendingOperation != MFHIDPPPendingOperationNone || _targetControlID == 0) return;
    uint8_t payload[16] = {
        (uint8_t)(_targetControlID >> 8),
        (uint8_t)_targetControlID,
    };
    [self sendFunction:2
           featureIndex:_featureIndex
                payload:payload
              operation:MFHIDPPPendingOperationGetReporting];
}

#pragma mark - HID++ reports

static void inputReportCallback(void *context,
                                IOReturn result,
                                void *sender,
                                IOHIDReportType type,
                                uint32_t reportID,
                                uint8_t *report,
                                CFIndex reportLength) {
    LogitechHIDPPButtonReceiver *receiver = (__bridge LogitechHIDPPButtonReceiver *)context;
    [receiver handleInputReportID:reportID bytes:report length:reportLength result:result];
}

- (void)handleInputReportID:(uint32_t)reportID
                      bytes:(const uint8_t *)report
                     length:(CFIndex)length
                     result:(IOReturn)result {
    if (_stopping || result != kIOReturnSuccess) return;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    CFAbsoluteTime idleTime = now - _lastInputTime;
    _lastInputTime = now;

    /// A normal mouse report after an idle period is also our wake signal. The
    /// device may have forgotten temporary diversion while asleep, so verify it.
    if (reportID != kHIDPPLongReportID) {
        if ([self retryFailedRequestIfReadyAtTime:now]) {
            return;
        } else if (idleTime > 5.0 && _discoveryComplete && _targetControlID != 0 &&
            _pendingOperation == MFHIDPPPendingOperationNone) {
            _reportingKnown = NO;
            [self requestReportingState];
        } else if (!_discoveryComplete && _pendingOperation == MFHIDPPPendingOperationNone) {
            [self startDiscovery];
        }
        return;
    }

    if (length < kHIDPPLongReportLength || report[0] != kHIDPPLongReportID ||
        report[1] != kHIDPPDirectDeviceIndex) {
        return;
    }

    uint8_t featureIndex = report[2];
    uint8_t functionID = report[3] >> 4;
    uint8_t softwareID = report[3] & 0x0f;

    /// Unsolicited diverted-buttons event. The payload is a snapshot containing
    /// up to four currently held CIDs; an all-zero snapshot is the release.
    if (featureIndex == _featureIndex && functionID == 0 && softwareID == 0) {
        BOOL down = NO;
        for (NSUInteger i = 0; i < 4; i++) {
            uint16_t cid = ((uint16_t)report[4 + i * 2] << 8) | report[5 + i * 2];
            if (cid == _targetControlID) {
                down = YES;
                break;
            }
        }
        if (_desiredCapture && down != _syntheticButtonDown) {
            [self emitSyntheticButtonDown:down];
        }
        return;
    }

    /// HID++ 2.0 error response: feature 0xff, followed by the original feature
    /// and function/software byte. This must be matched before interpreting
    /// report[3] as the response's function/software byte.
    if (_pendingOperation != MFHIDPPPendingOperationNone &&
        featureIndex == 0xff && report[3] == _lastRequest[2] && report[4] == _lastRequest[3]) {
        MFHIDPPPendingOperation operation = _pendingOperation;
        DDLogError("Logitech HID++ request failed. Error: 0x%02x", report[5]);
        [self pendingRequestDidFail:operation];
        return;
    }

    /// Normal responses must match the complete feature/function/software
    /// header of our pending request. Never let another HID++ client clear our
    /// state merely because it happened to use the same four-bit software ID.
    if (_pendingOperation == MFHIDPPPendingOperationNone ||
        featureIndex != _lastRequest[2] || report[3] != _lastRequest[3]) {
        return;
    }

    MFHIDPPPendingOperation operation = _pendingOperation;
    _pendingOperation = MFHIDPPPendingOperationNone;
    _retryCount = 0;
    _retryRequestOnNextInput = NO;

    switch (operation) {
        case MFHIDPPPendingOperationGetFeature: {
            if (featureIndex != 0 || functionID != 0) break;
            _featureIndex = report[4];
            uint8_t payload[16] = { 0 };
            [self sendFunction:0
                   featureIndex:_featureIndex
                        payload:payload
                      operation:MFHIDPPPendingOperationGetControlCount];
            break;
        }
        case MFHIDPPPendingOperationGetControlCount: {
            if (featureIndex != _featureIndex || functionID != 0) break;
            _controlCount = report[4];
            _nextControlIndex = 0;
            if (_controlCount == 0) [self finishControlDiscovery];
            else [self requestNextControlInfo];
            break;
        }
        case MFHIDPPPendingOperationGetControlInfo: {
            if (featureIndex != _featureIndex || functionID != 1) break;
            uint16_t cid = ((uint16_t)report[4] << 8) | report[5];
            uint16_t flags = report[8] | ((uint16_t)report[12] << 8);
            if (_targetControlID == 0 && [self isDPIModeShiftControlID:cid] && (flags & (1 << 5))) {
                _targetControlID = cid;
                DDLogInfo("Logitech HID++: MX Vertical DPI button found. CID: 0x%04x, synthetic button: %u",
                          cid, kSyntheticDPIToggleButton);
            }
            _nextControlIndex++;
            if (_nextControlIndex < _controlCount) [self requestNextControlInfo];
            else [self finishControlDiscovery];
            break;
        }
        case MFHIDPPPendingOperationGetReporting: {
            if (featureIndex != _featureIndex || functionID != 2) break;
            _diverted = (report[6] & (1 << 0)) != 0;
            if (!_baselineDiversionKnown) {
                _baselineDiverted = _diverted;
                _baselineDiversionKnown = YES;
            }
            _remapControlID = ((uint16_t)report[7] << 8) | report[8];
            _reportingKnown = YES;
            [self reconcileDiversion];
            break;
        }
        case MFHIDPPPendingOperationSetReporting: {
            if (featureIndex != _featureIndex || functionID != 3) break;
            _diverted = _pendingDiversionValue;
            _reportingKnown = YES;
            DDLogInfo("Logitech HID++: MX Vertical DPI button diversion %@",
                      _diverted ? @"enabled" : @"disabled");
            [self reconcileDiversion];
            break;
        }
        case MFHIDPPPendingOperationNone:
            break;
    }
}

#pragma mark - HID++ request transport

- (void)sendFunction:(uint8_t)functionID
         featureIndex:(uint8_t)featureIndex
              payload:(const uint8_t[16])payload
            operation:(MFHIDPPPendingOperation)operation {
    if (_stopping) return;

    memset(_lastRequest, 0, sizeof(_lastRequest));
    _lastRequest[0] = kHIDPPLongReportID;
    _lastRequest[1] = kHIDPPDirectDeviceIndex;
    _lastRequest[2] = featureIndex;
    _lastRequest[3] = (uint8_t)((functionID << 4) | kHIDPPSoftwareID);
    if (payload != NULL) memcpy(_lastRequest + 4, payload, 16);

    _pendingOperation = operation;
    _retryCount = 0;
    _requestSequence++;
    [self writeLastRequestAndScheduleRetry];
}

- (void)writeLastRequestAndScheduleRetry {
    MFHIDPPPendingOperation operation = _pendingOperation;
    NSUInteger requestSequence = _requestSequence;
    IOReturn result = IOHIDDeviceSetReport(_iohidDevice,
                                           kIOHIDReportTypeOutput,
                                           kHIDPPLongReportID,
                                           _lastRequest,
                                           sizeof(_lastRequest));
    if (result != kIOReturnSuccess) {
        DDLogError("Logitech HID++ SetReport failed. Code: 0x%08x", result);
        [self pendingRequestDidFail:operation];
        return;
    }

    __weak LogitechHIDPPButtonReceiver *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        LogitechHIDPPButtonReceiver *self = weakSelf;
        if (self == nil || self->_stopping || self->_pendingOperation != operation ||
            self->_requestSequence != requestSequence) return;
        if (self->_retryCount < 2) {
            self->_retryCount++;
            [self writeLastRequestAndScheduleRetry];
        } else {
            DDLogError("Logitech HID++ request timed out. Operation: %u", operation);
            [self pendingRequestDidFail:operation];
        }
    });
}

- (void)pendingRequestDidFail:(MFHIDPPPendingOperation)operation {
    if (operation == MFHIDPPPendingOperationNone || _pendingOperation != operation) return;

    _pendingOperation = MFHIDPPPendingOperationNone;
    _retryCount = 0;

    /// A reporting read/write failure leaves the actual diversion state
    /// unknown. Read it back before trying to reconcile again.
    if (operation == MFHIDPPPendingOperationGetReporting ||
        operation == MFHIDPPPendingOperationSetReporting) {
        _reportingKnown = NO;
    }

    /// Retry on subsequent physical input instead of spinning while the mouse
    /// is asleep or disconnected. The small delay also bounds retries while a
    /// device continuously reports input but rejects HID++ writes.
    _retryRequestOnNextInput = YES;
    _retryNotBefore = CFAbsoluteTimeGetCurrent() + 1.0;
}

- (BOOL)retryFailedRequestIfReadyAtTime:(CFAbsoluteTime)now {
    if (!_retryRequestOnNextInput || now < _retryNotBefore ||
        _pendingOperation != MFHIDPPPendingOperationNone) {
        return NO;
    }

    _retryRequestOnNextInput = NO;
    if (_discoveryComplete && _targetControlID != 0) {
        [self requestReportingState];
    } else {
        [self startDiscovery];
    }
    return YES;
}

- (void)sendSetReporting:(BOOL)diverted trackResponse:(BOOL)trackResponse {
    uint8_t payload[16] = {
        (uint8_t)(_targetControlID >> 8),
        (uint8_t)_targetControlID,
        /// Bits 1/0: diverted valid/value. Bits 5/4: raw-XY valid/value.
        /// The DPI button is a plain button, so raw XY is explicitly disabled.
        (uint8_t)(diverted ? 0x23 : 0x22),
        (uint8_t)(_remapControlID >> 8),
        (uint8_t)_remapControlID,
    };

    if (trackResponse) {
        _pendingDiversionValue = diverted;
        [self sendFunction:3
               featureIndex:_featureIndex
                    payload:payload
                  operation:MFHIDPPPendingOperationSetReporting];
    } else {
        uint8_t report[kHIDPPLongReportLength] = { 0 };
        report[0] = kHIDPPLongReportID;
        report[1] = kHIDPPDirectDeviceIndex;
        report[2] = _featureIndex;
        report[3] = (uint8_t)((3 << 4) | kHIDPPSoftwareID);
        memcpy(report + 4, payload, sizeof(payload));
        IOReturn result = IOHIDDeviceSetReport(_iohidDevice,
                                               kIOHIDReportTypeOutput,
                                               kHIDPPLongReportID,
                                               report,
                                               sizeof(report));
        if (result != kIOReturnSuccess) {
            DDLogError("Logitech HID++ cleanup SetReport failed. Code: 0x%08x", result);
        }
    }
}

- (void)reconcileDiversion {
    if (_stopping || !_discoveryComplete || !_reportingKnown ||
        _targetControlID == 0 || _pendingOperation != MFHIDPPPendingOperationNone) {
        return;
    }

    BOOL targetDiversion = _desiredCapture ? YES : _baselineDiverted;
    if (targetDiversion != _diverted) {
        [self sendSetReporting:targetDiversion trackResponse:YES];
    }
}

#pragma mark - Synthetic input

- (void)emitSyntheticButtonDown:(BOOL)down {
    Device *owner = _owner;
    if (owner == nil || down == _syntheticButtonDown) return;

    _syntheticButtonDown = down;
    CGEventType eventType = [SharedUtility CGEventTypeForButtonNumber:kSyntheticDPIToggleButton
                                                         isMouseDown:down];
    CGMouseButton cgButton = [SharedUtility CGMouseButtonFromMFMouseButtonNumber:kSyntheticDPIToggleButton];
    CGEventRef event = CGEventCreateMouseEvent(NULL, eventType, getPointerLocation(), cgButton);
    if (event == NULL) return;
    CGEventSetIntegerValueField(event, kCGMouseEventPressure, down ? 1 : 0);
    CGEventSetFlags(event, CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState));

    HelperState.shared.activeDevice = owner;

    (void)[Buttons handleInputWithDevice:owner
                                  button:@(kSyntheticDPIToggleButton)
                               downNotUp:down
                                   event:event];
    CFRelease(event);
}

- (BOOL)isDPIModeShiftControlID:(uint16_t)cid {
    for (NSUInteger i = 0; i < sizeof(kDPIModeShiftControlIDs) / sizeof(kDPIModeShiftControlIDs[0]); i++) {
        if (kDPIModeShiftControlIDs[i] == cid) return YES;
    }
    return NO;
}

@end
