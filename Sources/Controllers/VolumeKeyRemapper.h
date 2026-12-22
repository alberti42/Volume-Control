//
//  VolumeKeyRemapper.h
//  Volume Control
//
//  Catches the volume keys without an event tap, so Volume Control needs no
//  Accessibility permission (System & App Protection Override on macOS 27.3).
//
//  It adds three entries to the UserKeyMapping of every keyboard and
//  consumer-control HID service: volume up -> F20, volume down -> F19,
//  mute -> F18 (Apple TN2450; available since macOS 10.12, no privileges
//  required). It then registers Carbon hot keys for F18-F20 with every
//  combination of Command, Shift, Option and Control. A hot key needs no
//  permission, and no other app receives the key.
//
//  The mapping applies to all users and lasts until the next restart, so the
//  remapper removes its entries when it stops, when Volume Control quits and
//  while the user's session is not the active one.
//

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// keyCode is NX_KEYTYPE_SOUND_UP, NX_KEYTYPE_SOUND_DOWN or NX_KEYTYPE_MUTE.
/// isRepeat is YES once per held volume up/down key, after the system's
/// key-repeat delay, as the first auto-repeat of a tapped key event.
/// flags holds kCGEventFlagMaskCommand, Shift, Alternate and Control.
typedef void (^VolumeKeyHandler)(int keyCode, BOOL keyDown, BOOL isRepeat, CGEventFlags flags);

@interface VolumeKeyRemapper : NSObject

@property (nonatomic, copy, nullable) VolumeKeyHandler handler;

/// Called on the main thread when an app launches or quits, from KVO on
/// NSWorkspace.runningApplications, which, unlike
/// NSWorkspaceDidLaunchApplicationNotification, includes agent apps such as
/// BetterDisplay and Lunar. Called whether or not the remapper runs.
@property (nonatomic, copy, nullable) void (^runningApplicationsChanged)(void);

/// YES (the default): remap the volume keys and catch them. NO: leave the
/// volume keys to macOS; only the shortcuts below are caught.
@property (nonatomic) BOOL remapsVolumeKeys;

/// Shortcuts the user chose, by NX_KEYTYPE_SOUND_UP, NX_KEYTYPE_SOUND_DOWN or
/// NX_KEYTYPE_MUTE. Each value is @{@"keyCode": virtual key code,
/// @"modifiers": Carbon modifiers (cmdKey, optionKey, controlKey, shiftKey)}.
/// A shortcut acts as the volume key without modifiers: the handler gets
/// flags 0.
@property (nonatomic, copy) NSDictionary<NSNumber *, NSDictionary *> *shortcuts;

/// YES while the user records a shortcut: the shortcuts are unregistered, so
/// the keys reach the recording field.
@property (nonatomic) BOOL shortcutsPaused;

/// Whether macOS accepted the shortcut for this key at the last registration.
- (BOOL)isShortcutRegisteredForKey:(int)keyCode;

/// YES between -start and -stop.
@property (nonatomic, readonly) BOOL running;

/// Applies the mapping and registers the hot keys. Calling it again applies
/// the mapping again, e.g. after wake. Returns NO if the volume keys are to be
/// remapped but none of their hot keys could be registered.
- (BOOL)start;

/// Removes the mapping entries and unregisters the hot keys.
- (void)stop;

/// Removes the mapping entries of every running remapper. Safe to call from
/// an exception handler or atexit().
+ (void)removeAllMappings;

/// Checks the mapping now and writes missing entries. The remapper checks on
/// its own at start, when a HID service appears, on wake, when the session
/// becomes active and when an app launches or quits; call this where the
/// result is shown (the menu, the Keyboard Shortcuts window).
- (void)check;

/// Signs that another app also catches the volume keys, found in the
/// mapping at the last check: a volume key mapped to another key,
/// or another key mapped to F18-F20. Empty unless the volume keys are
/// remapped.
@property (nonatomic, readonly) NSArray<NSString *> *conflicts;

/// Plain-text state for the diagnostics report.
- (NSString *)diagnostics;

@end

NS_ASSUME_NONNULL_END
