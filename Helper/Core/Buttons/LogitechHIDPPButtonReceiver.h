//
// --------------------------------------------------------------------------
// LogitechHIDPPButtonReceiver.h
// Logitech HID++ button support for Mac Mouse Fix
// --------------------------------------------------------------------------
//

#import <Foundation/Foundation.h>
#import <IOKit/hid/IOHIDManager.h>

@class Device;

NS_ASSUME_NONNULL_BEGIN

/// Receives Logitech buttons which are exposed only through HID++ and therefore
/// never become CGEvents. Currently this is used for the MX Vertical top
/// DPI-toggle button.
@interface LogitechHIDPPButtonReceiver : NSObject

+ (nullable instancetype)receiverWithIOHIDDevice:(IOHIDDeviceRef)iohidDevice owner:(Device *)owner;

/// Re-evaluates whether the HID++ button needs to be diverted, based on the
/// current remaps or Add Mode state.
+ (void)remapsDidChange;

/// Keeps HID++ capture in sync with the central button-input event tap. This
/// includes the button kill switch, inactive user sessions, and lockdown.
+ (void)buttonInputReceiverDidChange;

/// Hands any diverted control back to the mouse firmware.
- (void)deconfigure;

@end

NS_ASSUME_NONNULL_END
