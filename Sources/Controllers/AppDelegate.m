//
//
//  AppDelegate.m
//  iTunes Volume Control
//
//  Created by Andrea Alberti on 25.12.12.
//  Copyright (c) 2012 Andrea Alberti. All rights reserved.
//

#import "AppDelegate.h"
#import "SystemVolume.h"
#import "SpotifastApplication.h"
#import "AccessibilityDialog.h"
#import "VolumeKeyRemapper.h"
#import "KeyboardShortcutsWindowController.h"
#import "TahoeVolumeHUD.h"

#import <IOKit/hidsystem/ev_keymap.h>
#import <ServiceManagement/ServiceManagement.h>
#import <stdatomic.h>
#import <CoreServices/CoreServices.h>
#import <sys/sysctl.h>
#import <libproc.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#import "OSD.h"

//This will handle signals for us, specifically SIGTERM.
void handleSIGTERM(int sig) {
	[NSApp terminate:nil];
}

static void removeVolumeKeyMappingsOnException(NSException *exception) {
	[VolumeKeyRemapper removeAllMappings];
}

#define USE_APPLE_CMD_MODIFIER_MENU_ID 3
#define LOCK_SYSTEM_AND_PLAYER_VOLUME_ID 9
#define START_AT_LOGIN_ID 4
#define AUTOMATIC_UPDATES_ID 8
#define PLAY_SOUND_FEEDBACK_ID 7
#define TAPPING_ID 1
#define HIDE_FROM_STATUS_BAR_ID 5
#define HIDE_VOLUME_WINDOW_ID 6
#define STAY_AHEAD_ID 10
#define CONTROL_DISPLAY_VOLUME_ID 11
#define KEYBOARD_SHORTCUTS_ID 12

// "Stay ahead of other apps": how often the tap order is checked,
// and the race rule. If Volume Control has to move its tap back in front
// kStayAheadRaceCount times within kStayAheadRaceWindow, another app is doing
// the same, and the option turns itself off.
static const NSTimeInterval kStayAheadCheckInterval = 1.0;
static const NSUInteger     kStayAheadRaceCount     = 3;
static const NSTimeInterval kStayAheadRaceWindow    = 10.0;

#pragma mark - Tapping key stroke events

// Marks an event as one the tap should let pass through untouched rather than
// intercept and process. We stamp it onto the system-defined volume keys we
// re-post ourselves (see -repostSystemDefinedKey:keyDown:) when the active
// output device exposes no controllable volume and we want macOS to handle the
// key natively. The tag currently rides in the event's data2 field; real
// hardware volume-key events carry data2 == -1, so this distinct value cannot
// collide with them.
static const NSInteger kPassThroughEventTag = 0x0056434B; // 'VCK'

// KVO context for -[NSWorkspace runningApplications].
static char kRunningApplicationsContext;

// An app may write its key mapping a moment after it starts: the remapper
// checks again after this delay (-runningApplicationsChanged).
static const NSTimeInterval kCheckAfterAppLaunchDelay = 2.0;

// The background app of Logi Options+ (logioptionsplus_agent). It can take the
// volume keys from a Logitech keyboard and post its own volume key events.
// macOS applies UserKeyMapping only to keys that come from a keyboard, so
// posted keys are not turned into F18-F20 and VolumeKeyRemapper does not
// receive them (issue #63).
static NSString * const kLogiOptionsBundleID = @"com.logi.cp-dev-mgr";
static NSString * const kLogiOptionsHelpURL = @"https://github.com/alberti42/Volume-Control#logi-options";

// Keycode of a volume/mute key we have currently handed off to macOS (or -1 if
// none). While a key is handed off, the tap lets that key's auto-repeat events
// and its release flow straight through so macOS ramps natively; without this we
// would consume every repeat and only single presses would work. Written by the
// main thread on key-down and cleared by either thread on key-up, so it is
// accessed atomically across the tap and main threads.
static _Atomic(int) gPassThroughKeyCode = -1;

// Makes Volume Control the active app before it shows a window: Sparkle's
// update window, an alert or the About panel. Since macOS 14,
// -[NSApplication activate] is a request that macOS can decline while another
// app is active; the window then opens behind that app.
// -activateFromApplication:options: with the frontmost app was accepted where
// -activate was declined (SpaceJumper, macOS 27.0.1).
static void activateVolumeControl(void)
{
	if (@available(macOS 14.0, *)) {
		NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
		NSRunningApplication *current = [NSRunningApplication currentApplication];
		if (front && ![front isEqual:current])
			[current activateFromApplication:front options:0];
		else
			[NSApp activate];
	} else {
		[NSApp activateIgnoringOtherApps:YES];
	}
}

// When the tap last received a media key (volume, brightness, play, ...), as
// CFAbsoluteTime, or 0 if never. For the diagnostics report: unlike
// CGEventTapIsEnabled, it shows whether keys actually reach the tap.
static _Atomic(CFAbsoluteTime) gLastTapKeyTime = 0;

CGEventRef event_tap_callback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon)
{
    // Keep track of how many consecutive timeouts we’ve seen.
    // macOS fires kCGEventTapDisabledByTimeout when it thinks the tap is “hung”
    // (e.g. if the app is suspended by TCC while showing an Apple Events dialog).
    // We auto-resume a few times, then give up and alert the user if it persists.
    static int timeout_count = 0;
    
    // macOS can also disable the tap "by user input". That says nothing about
    // our responsiveness, so re-enable without counting it as a timeout.
    if (type == kCGEventTapDisabledByUserInput) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AppDelegate *app = (__bridge AppDelegate *)refcon;
            if ([app Tapping]) {
                [app setTapping:YES];
            }
        });
        return event;
    }

    if (type == kCGEventTapDisabledByTimeout) {
        if (timeout_count < 5) {
            // This handles “false positives” that occur when macOS temporarily
            // suspends the app for Apple Events permission prompts.
            timeout_count++;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                // Try to resume tapping automatically.
                AppDelegate *app = (__bridge AppDelegate *)refcon;
                if ([app Tapping]) { // guard if user disabled it manually
                    [app setTapping:YES]; // attempt to re-enable tap
                }
            });
        } else {
            // After 5 consecutive timeouts, assume it’s a real problem
            // (e.g. the tap logic is genuinely unresponsive).
            // Disable tapping and inform the user instead of looping forever.
            timeout_count = 0; // reset counter for next time
            dispatch_async(dispatch_get_main_queue(), ^{
                AppDelegate *app = (__bridge AppDelegate *)refcon;
                [app setTapping:NO];
                
                NSAlert *alert = [[NSAlert alloc] init];
                alert.messageText = @"Tapping Disabled";
                alert.informativeText = @"Volume Control lost its ability to monitor volume keys because it became unresponsive. "
                                        @"Tapping has been turned off. You can re-enable it from the menu.";
                
                [alert addButtonWithTitle:@"OK"];
                [alert addButtonWithTitle:@"Report Issue on GitHub"];
                
                NSModalResponse response = [alert runModal];
                if (response == NSAlertSecondButtonReturn) {
                    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:
                                                            @"https://github.com/alberti42/Volume-Control/issues"]];
                }
            });
        }
        return event; // always return quickly so system input isn’t blocked
    }

    // Pass through events we don't care about
    if (type != NX_SYSDEFINED) return event;

    // An event arrived, so the timeouts counted above are no longer consecutive.
    timeout_count = 0;

    NSEvent *sysEvent = [NSEvent eventWithCGEvent:event];
    if ([sysEvent subtype] != NX_SUBTYPE_AUX_CONTROL_BUTTONS) return event;

    // Let our own re-posted volume keys flow straight through to macOS, so it can
    // perform its native handling. Without this guard we would re-catch and
    // re-process them, defeating the passthrough (and looping).
    if ([sysEvent data2] == kPassThroughEventTag) return event;

    atomic_store(&gLastTapKeyTime, CFAbsoluteTimeGetCurrent());

    // Extract key info
    int keyFlags   = ([sysEvent data1] & 0x0000FFFF);
    int keyCode    = (([sysEvent data1] & 0xFFFF0000) >> 16);
    int keyState   = (((keyFlags & 0xFF00) >> 8)) == 0xA;
    bool keyIsRepeat = (keyFlags & 0x1);
    CGEventFlags keyModifier = [sysEvent modifierFlags] | 0xFFFF;
    // The modifiers held on the keyboard at this moment, independent of the
    // flags the system stored on the event. Recorded for the diagnostics report.
    CGEventFlags keyboardModifier = CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState);

    // If this key is currently handed off to macOS (because the output device
    // has no controllable volume), let its auto-repeat events and its release
    // flow straight through until the key is released, so macOS ramps natively.
    if (atomic_load(&gPassThroughKeyCode) == keyCode) {
        if (keyState == 0) { // key up ends the hand-off
            atomic_store(&gPassThroughKeyCode, -1);
        }
        return event;
    }

    // Decide here if it's a volume/mute event
    BOOL isMediaKey = (keyCode == NX_KEYTYPE_MUTE ||
                       keyCode == NX_KEYTYPE_SOUND_UP ||
                       keyCode == NX_KEYTYPE_SOUND_DOWN);

    // With Option held, macOS opens the Sound settings (Option + volume or mute
    // key) or changes the volume in fine steps (Option + Shift + volume key).
    // Hand such a press to macOS, with its auto-repeats and release. Option
    // counts as held if either the event or the keyboard says so, as Command
    // does in -handleAsynchronouslyTappedEventWithKeyCode:.
    BOOL optionHeld = (CGEventGetFlags(event) & kCGEventFlagMaskAlternate) != 0 ||
                      (keyboardModifier & kCGEventFlagMaskAlternate) != 0;
    if (isMediaKey && keyState == 1 && optionHeld) {
        atomic_store(&gPassThroughKeyCode, keyCode);
        return event;
    }

    if(isMediaKey /*&& keyModifier==1114111*/) {
        // Hand off all actual logic to main thread
        dispatch_async(dispatch_get_main_queue(), ^{
            AppDelegate *app = (__bridge AppDelegate *)refcon;
            [app handleAsynchronouslyTappedEventWithKeyCode:keyCode
                                                   keyState:keyState
                                                keyIsRepeat:keyIsRepeat
                                                keyModifier:keyModifier
                                           keyboardModifier:keyboardModifier];
        });
        
        return NULL;
    } else {
        // Always return immediately to keep the system input flowing
        return event;
    }
}


#pragma mark - Class extension for status menu

@class BetterDisplayClient, LunarClient, DisplayVolumeTarget;

@interface AppDelegate () <NSMenuDelegate, KeyboardShortcutsDelegate>
{
	// Last initial volume key press, for the diagnostics report.
	NSDate*   _lastKeyPressDate;
	int       _lastKeyPressCode;
	BOOL      _lastKeyPressEventCmd;     // ⌘ bit on the event's flags
	BOOL      _lastKeyPressKeyboardCmd;  // ⌘ held on the keyboard (HID state)
	NSString* _lastKeyPressTarget;
	NSDate*   _eventTapCreatedDate;      // nil while there is no tap
	NSTimer*  _stayAheadTimer;           // checks the tap order while "Stay ahead of other apps" is on
	NSUInteger _stayAheadRecreations;    // taps re-created since the option was turned on
	NSDate*   _stayAheadFirstRecreation; // nil until the first re-creation
	NSMutableArray<NSDictionary *> *_stayAheadRecent; // last re-creations: @{@"date", @"app"}, newest last
	NSString* _stayAheadStopReason;      // why the option turned itself off; nil otherwise
	BetterDisplayClient* _betterDisplay;
	LunarClient* _lunar;
	DisplayVolumeTarget* _displayTarget;  // nil unless the display app controls the output display
	NSString* _displayTargetDeviceUID;    // output device the lookup below was made for
	NSDate*   _displayLookupDate;         // when that lookup finished; nil while none
	BOOL      _displayLookupInFlight;
	NSString* _displayMatchNote;          // how the display was found, or why not; for diagnostics
	BOOL      _handlingFreshKeyPress;     // YES while a key press that is not an auto-repeat is handled
	BOOL      _displayAppAlertOpen;       // the "not running" alert is scheduled or on screen
	NSDate*   _displayAppAlertClosed;     // when that alert last closed; nil if never
	BOOL      _displayVolumeJustRead;     // set while acting on a key press right after reading the display's volume
	//StatusItemView* _statusBarItemView;
	NSTimer* _statusBarHideTimer;
	NSPopover* _hideFromStatusBarHintPopover;
	NSTextField* _hideFromStatusBarHintLabel;
	NSTimer *_hideFromStatusBarHintPopoverUpdateTimer;

	NSView* _hintView;
	NSViewController* _hintVC;
    
    NSTimer* accessibilityCheckTimer;
    NSTimer* volumeRampTimer;
    NSTimer* timerImgSpeaker;
    NSTimer* checkPlayerTimer;
    NSTimer* updateSystemVolumeTimer;
    NSTimeInterval waitOverlayPanel;
    bool fadeInAnimationReady;
    
    // Event tap state
    int _previousKeyCode;
    BOOL _muteDown;

    // Catches the volume keys without an event tap (see VolumeKeyRemapper.h);
    // nil while the event tap is used.
    VolumeKeyRemapper* _volumeKeyRemapper;
    // YES while Shift + Option + a volume key is held: steps are a quarter of
    // the chosen step, as macOS does for the system volume.
    BOOL _fineStepKeyHeld;
    // Whether the selected display app ran at the last change of the running
    // applications (-runningApplicationsChanged).
    BOOL _displayAppWasRunning;
    KeyboardShortcutsWindowController* _keyboardShortcutsWindow;
}

// Forward declare private methods
- (id)runningPlayer;
- (void)completeInitialization;
- (void)setVolumeUp:(bool)increase;
- (void)repostSystemDefinedKey:(int)keyCode keyDown:(BOOL)keyDown;
- (void) setItunesVolume:(NSInteger)volume;
- (void) setSpotifyVolume:(NSInteger)volume;
- (void) setDopplerVolume:(NSInteger)volume;
- (void) setSwinsianVolume:(NSInteger)volume;
- (void) setSpotifastVolume:(NSInteger)volume;
- (void) setSystemVolume:(NSInteger)volume;
- (void)stopVolumeRampTimer;
- (void)updatePercentages;
- (bool)createEventTap;
- (void)handleEventTapDisabledByUser;
- (BOOL)usesEventTap;
- (void)runningApplicationsChanged;
- (void)handleRemappedVolumeKey:(int)keyCode keyDown:(BOOL)keyDown isRepeat:(BOOL)isRepeat flags:(CGEventFlags)flags;

@end

#pragma mark - Extention music applications

// Records whether an Apple Event sent through an SBApplication failed. The
// probe gives its own SBApplication one of these, so its result cannot mix
// with events that the main thread and the write queue send meanwhile.
@interface SBFailureRecorder : NSObject <SBApplicationDelegate>
@property (atomic, assign) BOOL failed;
@end

@implementation SBFailureRecorder
- (id)eventDidFail:(const AppleEvent *)event withError:(NSError *)error
{
    self.failed = YES;
    return nil;
}
@end

#pragma mark - Dialog views

// A link in a dialog: opens url when clicked, and shows the pointing-hand
// cursor while the mouse is over it.
@interface LinkButton : NSButton
- (instancetype)initWithURL:(NSString *)url title:(NSString *)title font:(NSFont *)font;
@end

@implementation LinkButton {
    NSString *_url;
}

- (instancetype)initWithURL:(NSString *)url title:(NSString *)title font:(NSFont *)font
{
    if (self = [super initWithFrame:NSZeroRect]) {
        _url = [url copy];
        self.bordered = NO;
        self.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:@{
            NSFontAttributeName: font,
            NSForegroundColorAttributeName: [NSColor linkColor],
            NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle)}];
        self.toolTip = url;
        self.target = self;
        self.action = @selector(openURL:);
        [self sizeToFit];
    }
    return self;
}

- (void)openURL:(id)sender
{
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:_url]];
}

- (void)resetCursorRects
{
    [self addCursorRect:self.bounds cursor:[NSCursor pointingHandCursor]];
}

@end

// Lays out its subviews from the top.
@interface FlippedView : NSView
@end

@implementation FlippedView
- (BOOL)isFlipped { return YES; }
@end

#pragma mark - Display volume apps (BetterDisplay, Lunar)

// For a display's audio device, macOS builds the UID from the display's EDID,
// e.g. "1D742532-0000-0000-1523-0104C5462778": vendor (1D74), product with its
// two bytes swapped (2532 = 0x3225), serial number (0000-0000), week (15 hex)
// and year (23 hex, + 1990). Returns nil if the UID does not have this form.
static NSDictionary *EDIDFieldsFromAudioDeviceUID(NSString *uid)
{
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"^([0-9A-F]{4})([0-9A-F]{2})([0-9A-F]{2})-([0-9A-F]{2})([0-9A-F]{2})-([0-9A-F]{2})([0-9A-F]{2})-([0-9A-F]{2})([0-9A-F]{2})-"
        options:NSRegularExpressionCaseInsensitive error:NULL];
    NSTextCheckingResult *m = [re firstMatchInString:uid options:0 range:NSMakeRange(0, uid.length)];
    if (!m)
        return nil;
    unsigned v[10] = {0};
    for (NSUInteger i = 1; i <= 9; i++)
        [[NSScanner scannerWithString:[uid substringWithRange:[m rangeAtIndex:i]]] scanHexInt:&v[i]];
    unsigned serialLE = v[4] | (v[5] << 8) | (v[6] << 16) | ((unsigned)v[7] << 24);
    unsigned serialBE = ((unsigned)v[4] << 24) | (v[5] << 16) | (v[6] << 8) | v[7];
    return @{@"vendor": @(v[1]),
             @"model": @(v[2] | (v[3] << 8)),
             @"serials": @[@(serialLE), @(serialBE)],
             @"week": @(v[8]),
             @"year": @(v[9] + 1990)};
}

// LaunchServices also finds an app that is in the Trash, which does not
// count as installed.
static BOOL AppIsInstalled(NSString *bundleID)
{
    NSString *path = [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:bundleID].path;
    return path && ![path containsString:@"/.Trash/"] && ![path containsString:@"/.Trashes/"];
}

static BOOL BoolPreferenceOfApp(NSString *bundleID, NSString *key, BOOL missing)
{
    CFStringRef app = (__bridge CFStringRef)bundleID;
    CFPreferencesAppSynchronize(app);
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)key, app);
    BOOL result = missing;
    if (value) {
        if (CFGetTypeID(value) == CFBooleanGetTypeID())
            result = CFBooleanGetValue((CFBooleanRef)value);
        else if (CFGetTypeID(value) == CFNumberGetTypeID())
            result = [(__bridge NSNumber *)value boolValue];
        CFRelease(value);
    }
    return result;
}

// A third-party app that changes the volume of a display's speakers (DDC),
// which macOS cannot. Volume Control uses it when the volume keys act on the
// system volume and the output device has no software volume control.
// Volumes are 0-100. Completions run on the main thread.
@protocol DisplayVolumeApp <NSObject>
@property (readonly, nonatomic) NSString *name;
@property (readonly, nonatomic) NSString *bundleID;
@property (readonly, nonatomic) NSString *webURL;
// The app's setting that makes it handle the volume keys itself.
@property (readonly, nonatomic) NSString *volumeKeysSetting;
// What to do when the app runs but does not answer.
@property (readonly, nonatomic) NSString *notAnsweringAdvice;
- (BOOL)isInstalled;
- (BOOL)isRunning;
- (BOOL)listensToVolumeKeys;
- (void)checkAnswers:(void (^)(BOOL answered))completion;
// Finds the display whose audio device has this UID. displayID is nil if
// there is none; note says how the display was found, or why not.
- (void)findDisplayForDeviceUID:(NSString *)uid name:(NSString *)deviceName
                     completion:(void (^)(NSString *displayID, NSString *displayName, NSString *note))completion;
- (void)readVolumeOfDisplay:(NSString *)displayID completion:(void (^)(BOOL ok, double volume))completion;
- (void)setVolume:(double)volume ofDisplay:(NSString *)displayID;
@end

static NSString * const kBetterDisplayBundleID = @"pro.betterdisplay.BetterDisplay";

// Debug aid: set to 1 to make -isInstalled report NO, so the dialog for users
// without BetterDisplay can be shown on a Mac that has it. MUST be 0 in
// shipping builds.
#define FAKE_BETTERDISPLAY_NOT_INSTALLED 0

// Sends requests to BetterDisplay through its notification-based integration
// (https://betterdisplay.pro/guide/integration/third-party-apps/): a JSON
// object with uuid, commands and parameters, posted as the object of
// pro.betterdisplay.BetterDisplay.request. BetterDisplay answers on
// pro.betterdisplay.BetterDisplay.response with the same uuid, a result and a
// payload. The integration is on by default and works in the free version.
@interface BetterDisplayClient : NSObject <DisplayVolumeApp>
// Calls completion on the main thread: answered = NO if BetterDisplay did not
// answer within timeout. A parameter value of NSNull is sent as a flag.
- (void)send:(NSString *)command
  parameters:(NSDictionary<NSString *, id> *)parameters
     timeout:(NSTimeInterval)timeout
  completion:(void (^)(BOOL answered, BOOL result, NSString *payload))completion;
@end

@implementation BetterDisplayClient {
    NSMutableDictionary<NSString *, void (^)(BOOL, BOOL, NSString *)> *_pending;
    id _observer;
}

- (instancetype)init
{
    if (self = [super init]) {
        _pending = [NSMutableDictionary dictionary];
        __weak BetterDisplayClient *weakSelf = self;
        _observer = [[NSDistributedNotificationCenter defaultCenter]
            addObserverForName:@"pro.betterdisplay.BetterDisplay.response" object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) { [weakSelf handleResponse:note]; }];
    }
    return self;
}

- (void)dealloc
{
    [[NSDistributedNotificationCenter defaultCenter] removeObserver:_observer];
}

- (NSString *)name { return @"BetterDisplay"; }
- (NSString *)bundleID { return kBetterDisplayBundleID; }
- (NSString *)webURL { return @"https://github.com/waydabber/BetterDisplay"; }
- (NSString *)volumeKeysSetting { return @"Listen to native audio keys"; }

- (NSString *)notAnsweringAdvice
{
    return @"In BetterDisplay's settings, turn on \"CLI access and notification based integration\", "
           @"then choose \"Control display volume\" again.";
}

- (BOOL)isInstalled
{
#if FAKE_BETTERDISPLAY_NOT_INSTALLED
    return NO;
#else
    return AppIsInstalled(kBetterDisplayBundleID);
#endif
}

- (BOOL)isRunning
{
    return [NSRunningApplication runningApplicationsWithBundleIdentifier:kBetterDisplayBundleID].count > 0;
}

// BetterDisplay's "Listen to native audio keys", read from its user defaults
// (BetterDisplay is not sandboxed). The setting is stored inverted as
// audioMediaKeyDisabled; the key is missing until the user changes the
// setting, and then the setting is on.
- (BOOL)listensToVolumeKeys
{
    return !BoolPreferenceOfApp(kBetterDisplayBundleID, @"audioMediaKeyDisabled", NO);
}

- (void)checkAnswers:(void (^)(BOOL))completion
{
    [self send:@"get" parameters:@{@"identifiers": [NSNull null]} timeout:1.0
    completion:^(BOOL answered, BOOL result, NSString *payload) {
        completion(answered);
    }];
}

- (void)findDisplayForDeviceUID:(NSString *)uid name:(NSString *)deviceName
                     completion:(void (^)(NSString *, NSString *, NSString *))completion
{
    [self send:@"get" parameters:@{@"identifiers": [NSNull null]} timeout:1.0
    completion:^(BOOL answered, BOOL result, NSString *payload) {
        if (!answered || !result || payload.length == 0) {
            completion(nil, nil, @"BetterDisplay did not answer");
            return;
        }

        // The payload lists one JSON object per display, separated by commas.
        NSData *json = [[NSString stringWithFormat:@"[%@]", payload] dataUsingEncoding:NSUTF8StringEncoding];
        NSArray *items = [NSJSONSerialization JSONObjectWithData:json options:0 error:NULL];
        NSMutableArray<NSDictionary *> *displays = [NSMutableArray array];
        for (id item in ([items isKindOfClass:[NSArray class]] ? items : @[]))
            if ([item isKindOfClass:[NSDictionary class]] && [item[@"deviceType"] isEqual:@"Display"] && item[@"tagID"])
                [displays addObject:item];

        NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
        NSString *how = @"EDID";
        NSDictionary *edid = EDIDFieldsFromAudioDeviceUID(uid);
        if (edid) {
            for (NSDictionary *d in displays) {
                if ([d[@"vendor"] integerValue] == [edid[@"vendor"] integerValue] &&
                    [d[@"model"] integerValue] == [edid[@"model"] integerValue] &&
                    [edid[@"serials"] containsObject:@([d[@"serial"] longLongValue])] &&
                    [d[@"weekOfManufacture"] integerValue] == [edid[@"week"] integerValue] &&
                    [d[@"yearOfManufacture"] integerValue] == [edid[@"year"] integerValue])
                    [matches addObject:d];
            }
        }
        if (matches.count == 0) {
            how = @"name";
            for (NSDictionary *d in displays)
                if ([d[@"name"] isEqual:deviceName] || [d[@"originalName"] isEqual:deviceName] || [d[@"productName"] isEqual:deviceName])
                    [matches addObject:d];
        }
        if (matches.count == 0) {
            completion(nil, nil, [NSString stringWithFormat:@"BetterDisplay controls no display matching \"%@\"", deviceName]);
            return;
        }

        NSDictionary *d = matches.firstObject;
        NSString *tagID = [NSString stringWithFormat:@"%@", d[@"tagID"]];
        NSString *name = d[@"name"] ?: deviceName;
        NSString *note = [NSString stringWithFormat:@"\"%@\" (tagID %@), matched by %@", name, tagID, how];
        if (matches.count > 1)
            note = [note stringByAppendingFormat:@"; %lu displays match, the first is used", (unsigned long)matches.count];
        completion(tagID, name, note);
    }];
}

- (void)readVolumeOfDisplay:(NSString *)displayID completion:(void (^)(BOOL, double))completion
{
    [self send:@"get" parameters:@{@"tagID": displayID, @"volume": [NSNull null]} timeout:0.25
    completion:^(BOOL answered, BOOL result, NSString *payload) {
        BOOL ok = answered && result && payload.length > 0;
        completion(ok, ok ? [payload doubleValue] * 100.0 : 0);
    }];
}

// BetterDisplay takes the volume as 0-1.
- (void)setVolume:(double)volume ofDisplay:(NSString *)displayID
{
    NSString *value = [NSString stringWithFormat:@"%.4f", volume / 100.0];
    [self send:@"set" parameters:@{@"tagID": displayID, @"volume": value} timeout:1.0 completion:nil];
}

- (void)send:(NSString *)command
  parameters:(NSDictionary<NSString *, id> *)parameters
     timeout:(NSTimeInterval)timeout
  completion:(void (^)(BOOL, BOOL, NSString *))completion
{
    NSString *uuid = [[NSUUID UUID] UUIDString];
    NSDictionary *request = @{@"uuid": uuid, @"commands": @[command], @"parameters": parameters ?: @{}};
    NSData *data = [NSJSONSerialization dataWithJSONObject:request options:0 error:NULL];
    if (!data) {
        if (completion) completion(NO, NO, nil);
        return;
    }
    if (completion)
        _pending[uuid] = [completion copy];

    [[NSDistributedNotificationCenter defaultCenter]
        postNotificationName:@"pro.betterdisplay.BetterDisplay.request"
                      object:[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
                    userInfo:nil
          deliverImmediately:YES];

    if (!completion)
        return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        void (^pending)(BOOL, BOOL, NSString *) = self->_pending[uuid];
        if (pending) {
            [self->_pending removeObjectForKey:uuid];
            pending(NO, NO, nil);
        }
    });
}

- (void)handleResponse:(NSNotification *)note
{
    if (![note.object isKindOfClass:[NSString class]])
        return;
    NSDictionary *response = [NSJSONSerialization JSONObjectWithData:[note.object dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
    if (![response isKindOfClass:[NSDictionary class]] || ![response[@"uuid"] isKindOfClass:[NSString class]])
        return;
    void (^completion)(BOOL, BOOL, NSString *) = _pending[response[@"uuid"]];
    if (!completion)
        return;
    [_pending removeObjectForKey:response[@"uuid"]];
    id payload = response[@"payload"];
    completion(YES, [response[@"result"] boolValue], [payload isKindOfClass:[NSString class]] ? payload : nil);
}

@end

static NSString * const kLunarBundleID = @"fyi.lunar.Lunar";
static const uint16_t kLunarCLIPort = 23803; // LUNAR_CLI_PORT in Lunar's source

// Debug aid: set to 1 to make -isInstalled report NO, so the dialog for users
// without Lunar can be shown on a Mac that has it. MUST be 0 in shipping
// builds.
#define FAKE_LUNAR_NOT_INSTALLED 0

// Sends commands to the server that Lunar runs on 127.0.0.1:23803 for its
// command-line interface (https://github.com/alin23/Lunar, Lunar/Data/CLI.swift).
// A request is Lunar's API key followed by the arguments of a `lunar` command,
// separated by U+0001. Lunar compares the key with the apiKey entry of its
// user defaults (Lunar is not sandboxed, so Volume Control reads it there, as
// Lunar's own command-line client does), runs the command and writes its
// output. Lunar then waits for the next request on the same connection, so
// the client shuts down its side after the request and reads until Lunar
// closes the connection. The command-line interface works in the free version.
@interface LunarClient : NSObject <DisplayVolumeApp>
@end

@implementation LunarClient {
    dispatch_queue_t _queue;                         // serial: one request at a time
    NSMutableDictionary<NSString *, NSNumber *> *_pendingVolume; // latest volume to set, per display
    NSMutableSet<NSString *> *_settingVolume;        // displays with a set request in flight
}

- (instancetype)init
{
    if (self = [super init]) {
        _queue = dispatch_queue_create("io.alberti42.VolumeControl.lunar", DISPATCH_QUEUE_SERIAL);
        _pendingVolume = [NSMutableDictionary dictionary];
        _settingVolume = [NSMutableSet set];
    }
    return self;
}

- (NSString *)name { return @"Lunar"; }
- (NSString *)bundleID { return kLunarBundleID; }
- (NSString *)webURL { return @"https://github.com/alin23/Lunar"; }
- (NSString *)volumeKeysSetting { return @"Listen for volume keys"; }

- (NSString *)notAnsweringAdvice
{
    return @"Lunar did not answer on its command-line port (23803). Quit and reopen Lunar, "
           @"then choose \"Control display volume\" again.";
}

- (BOOL)isInstalled
{
#if FAKE_LUNAR_NOT_INSTALLED
    return NO;
#else
    return AppIsInstalled(kLunarBundleID);
#endif
}

- (BOOL)isRunning
{
    return [NSRunningApplication runningApplicationsWithBundleIdentifier:kLunarBundleID].count > 0;
}

// Lunar's "Listen for volume keys", read from its user defaults. The key is
// missing until the user changes the setting; the setting is on by default.
- (BOOL)listensToVolumeKeys
{
    return BoolPreferenceOfApp(kLunarBundleID, @"volumeKeysEnabled", YES);
}

// Runs one request on _queue. output is nil if Lunar did not answer within
// timeout, rejected the key, or reported a non-zero exit status.
- (void)run:(NSArray<NSString *> *)arguments
    timeout:(NSTimeInterval)timeout
 completion:(void (^)(NSString *output))completion
{
    dispatch_async(_queue, ^{
        CFPreferencesAppSynchronize((__bridge CFStringRef)kLunarBundleID);
        NSString *key = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("apiKey"), (__bridge CFStringRef)kLunarBundleID));
        NSString *output = nil;
        if ([key isKindOfClass:[NSString class]] && key.length > 0) {
            NSArray *parts = [@[key] arrayByAddingObjectsFromArray:arguments];
            output = [self exchange:[parts componentsJoinedByString:@"\001"] timeout:timeout];
        }
        if ([output hasPrefix:@"Unauthorized"] || [output hasPrefix:@"Status-Code:"])
            output = nil;
        if (completion)
            dispatch_async(dispatch_get_main_queue(), ^{ completion(output); });
    });
}

- (NSString *)exchange:(NSString *)request timeout:(NSTimeInterval)timeout
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0)
        return nil;
    struct timeval tv = { (time_t)timeout, (suseconds_t)((timeout - floor(timeout)) * 1e6) };
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);

    struct sockaddr_in addr = {0};
    addr.sin_len = sizeof addr;
    addr.sin_family = AF_INET;
    addr.sin_port = htons(kLunarCLIPort);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    NSMutableData *received = nil;
    NSData *data = [request dataUsingEncoding:NSUTF8StringEncoding];
    if (connect(fd, (struct sockaddr *)&addr, sizeof addr) == 0 &&
        send(fd, data.bytes, data.length, 0) == (ssize_t)data.length &&
        shutdown(fd, SHUT_WR) == 0) {
        received = [NSMutableData data];
        char buffer[4096];
        ssize_t n;
        while ((n = recv(fd, buffer, sizeof buffer, 0)) > 0)
            [received appendBytes:buffer length:(NSUInteger)n];
        if (n < 0) // timed out
            received = nil;
    }
    close(fd);
    return received ? ([[NSString alloc] initWithData:received encoding:NSUTF8StringEncoding] ?: @"") : nil;
}

// `lunar displays --quiet` writes nothing and exits with 0 if Lunar has a
// display, so an empty answer means Lunar accepted the key.
- (void)checkAnswers:(void (^)(BOOL))completion
{
    [self run:@[@"displays", @"--quiet"] timeout:1.0 completion:^(NSString *output) {
        completion(output != nil);
    }];
}

// Lunar names a display by its CGDirectDisplayID, which Volume Control finds
// itself: the EDID fields in the audio device's UID against CoreGraphics'
// vendor, model and serial number of each display, then the name.
- (void)findDisplayForDeviceUID:(NSString *)uid name:(NSString *)deviceName
                     completion:(void (^)(NSString *, NSString *, NSString *))completion
{
    CGDirectDisplayID ids[16];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(16, ids, &count) != kCGErrorSuccess)
        count = 0;

    NSMutableDictionary<NSNumber *, NSString *> *names = [NSMutableDictionary dictionary];
    for (NSScreen *screen in [NSScreen screens])
        names[screen.deviceDescription[@"NSScreenNumber"]] = screen.localizedName;

    NSMutableArray<NSNumber *> *matches = [NSMutableArray array];
    NSString *how = @"EDID";
    NSDictionary *edid = EDIDFieldsFromAudioDeviceUID(uid);
    if (edid) {
        for (uint32_t i = 0; i < count; i++) {
            if (CGDisplayVendorNumber(ids[i]) == [edid[@"vendor"] unsignedIntValue] &&
                CGDisplayModelNumber(ids[i]) == [edid[@"model"] unsignedIntValue] &&
                [edid[@"serials"] containsObject:@(CGDisplaySerialNumber(ids[i]))])
                [matches addObject:@(ids[i])];
        }
    }
    if (matches.count == 0) {
        how = @"name";
        for (uint32_t i = 0; i < count; i++)
            if ([names[@(ids[i])] isEqual:deviceName])
                [matches addObject:@(ids[i])];
    }
    if (matches.count == 0) {
        completion(nil, nil, [NSString stringWithFormat:@"no display matches \"%@\"", deviceName]);
        return;
    }

    NSNumber *displayID = matches.firstObject;
    NSString *name = names[displayID] ?: deviceName;
    NSString *note = [NSString stringWithFormat:@"\"%@\" (display ID %@), matched by %@", name, displayID, how];
    if (matches.count > 1)
        note = [note stringByAppendingFormat:@"; %lu displays match, the first is used", (unsigned long)matches.count];
    completion(displayID.stringValue, name, note);
}

// `lunar displays <id> volume` writes the display's name, then the volume:
// "0: <name>\n\tvolume: 50".
- (void)readVolumeOfDisplay:(NSString *)displayID completion:(void (^)(BOOL, double))completion
{
    [self run:@[@"displays", displayID, @"volume"] timeout:0.5 completion:^(NSString *output) {
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@":\\s*([0-9.]+)\\s*$" options:0 error:NULL];
        NSTextCheckingResult *m = output ? [re firstMatchInString:output options:0 range:NSMakeRange(0, output.length)] : nil;
        completion(m != nil, m ? [[output substringWithRange:[m rangeAtIndex:1]] doubleValue] : 0);
    }];
}

// Each request opens a connection, and Lunar writes the volume to the display
// (DDC) before it answers. While one is in flight, only the latest of the
// volumes set meanwhile is sent next, so a key held down does not queue up
// requests.
- (void)setVolume:(double)volume ofDisplay:(NSString *)displayID
{
    _pendingVolume[displayID] = @(volume);
    if (![_settingVolume containsObject:displayID])
        [self sendPendingVolumeOfDisplay:displayID];
}

- (void)sendPendingVolumeOfDisplay:(NSString *)displayID
{
    NSNumber *volume = _pendingVolume[displayID];
    if (!volume) {
        [_settingVolume removeObject:displayID];
        return;
    }
    [_pendingVolume removeObjectForKey:displayID];
    [_settingVolume addObject:displayID];
    NSString *value = [NSString stringWithFormat:@"%ld", lround(volume.doubleValue)];
    [self run:@[@"displays", displayID, @"volume", value] timeout:1.0 completion:^(NSString *output) {
        [self sendPendingVolumeOfDisplay:displayID];
    }];
}

@end

// A volume target, like a player or the system volume, for a display whose
// volume BetterDisplay or Lunar controls (DDC). Both apps answer
// asynchronously, so the volume cannot be read synchronously like a player's.
// Instead AppDelegate calls -refreshVolume: before each key press and acts in
// its completion; currentVolume (0-100) holds the value read or last set.
// Each change is sent as an absolute value.
@interface DisplayVolumeTarget : NSObject
- (instancetype)initWithApp:(id<DisplayVolumeApp>)app displayID:(NSString *)displayID name:(NSString *)name icon:(NSImage *)icon;
- (void)refreshVolume:(void (^)(BOOL ok))completion;
@property (assign, nonatomic) double currentVolume;
@property (assign, nonatomic) double oldVolume;
@property (strong, nonatomic) NSImage *icon;
@property (strong, nonatomic, readonly) id<DisplayVolumeApp> app;
@property (copy, nonatomic, readonly) NSString *displayID;
@property (copy, nonatomic, readonly) NSString *name;
@property (assign, nonatomic, readonly) BOOL lastReadOK; // NO until a read succeeds, and after a failed one
@end

@implementation DisplayVolumeTarget

- (instancetype)initWithApp:(id<DisplayVolumeApp>)app displayID:(NSString *)displayID name:(NSString *)name icon:(NSImage *)icon
{
    if (self = [super init]) {
        _app = app;
        _displayID = [displayID copy];
        _name = [name copy];
        _icon = icon;
        _oldVolume = -1;
    }
    return self;
}

- (void)setCurrentVolume:(double)currentVolume
{
    _currentVolume = currentVolume;
    if (currentVolume < 0)
        return;
    [_app setVolume:currentVolume ofDisplay:_displayID];
}

- (void)refreshVolume:(void (^)(BOOL))completion
{
    [_app readVolumeOfDisplay:_displayID completion:^(BOOL ok, double volume) {
        self->_lastReadOK = ok;
        if (ok)
            self->_currentVolume = volume;
        if (completion) completion(ok);
    }];
}

@end

@interface PlayerApplication () <SBApplicationDelegate> {
    dispatch_queue_t _writeQueue;  // serial queue for ScriptingBridge writes
    BOOL             _writeInFlight; // YES while a write is executing on _writeQueue
    double           _pendingWrite;  // latest desired volume while write is in flight; -1 = none
    BOOL             _rampActive;    // YES while a key-hold ramp is in progress
    BOOL             _volumeReadTimedOut; // YES if the last -currentVolume read timed out
    double           _volumeReadTolerance; // a read closer than this to the cache keeps the cache
    _Atomic(BOOL)    _unresponsive;  // YES from an Apple Event timeout until the player answers again
    _Atomic(BOOL)    _probing;       // YES while the background probe is scheduled
    dispatch_queue_t _probeQueue;    // serial queue for probe Apple Events
    SBApplication   *_probePlayer;   // separate SBApplication, used only on _probeQueue
    id<SBApplicationDelegate> _probeFailureRecorder;
}
- (void)startProbing;
- (void)scheduleVolumeWrite:(double)volume;
- (void)scheduleVolumeVerification;
@property (nonatomic, assign) BOOL rampActive;
@end

@implementation PlayerApplication

@synthesize currentVolume = _currentVolume;
@synthesize icon = _icon;
@synthesize rampActive = _rampActive;

- (void) setCurrentVolume:(double)currentVolume
{
  /* We use setValue:forKey: (KVC) rather than calling setSoundVolume:
      directly because the generated headers declare soundVolume as
      NSInteger for Music/ Spotify/Doppler but as NSNumber * for
      Swinsian (whose sdef uses type="number").  The compiler would
      see conflicting method signatures and pick arbitrarily.  KVC
      bypasses that ambiguity by boxing the value as NSNumber
      regardless. */

    [self setDoubleVolume:currentVolume];

    // Negative sentinel values (e.g. -100 used during init) must not be
    // forwarded to the player — they are internal "unset" markers only.
    if (currentVolume >= 0) {
        [self scheduleVolumeWrite:currentVolume];
    }
}

// Sends `volume` to the ScriptingBridge player on a background serial queue.
// If a write is already in flight the new value is remembered and dispatched
// as soon as the in-flight write completes, so intermediate values are skipped
// rather than queued — keeping the player in sync with the latest position.
- (void) scheduleVolumeWrite:(double)volume
{
    if (_writeInFlight) {
        // A write is already on its way; just record the latest target.
        _pendingWrite = volume;
        return;
    }

    _writeInFlight = YES;
    _pendingWrite  = -1.0;

    dispatch_async(_writeQueue, ^{
        [self->musicPlayer setValue:@((NSInteger)round(volume)) forKey:@"soundVolume"];

        dispatch_async(dispatch_get_main_queue(), ^{
            self->_writeInFlight = NO;
            if (self->_pendingWrite >= 0) {
                double v = self->_pendingWrite;
                self->_pendingWrite = -1.0;
                [self scheduleVolumeWrite:v];
            } else {
#ifdef DEBUG
                // All writes have been flushed to the player.
                // Skip the verification read while a ramp is active: Apple Music on
                // Tahoe acknowledges Apple Events before applying them, so an
                // immediate SB read after write completion returns a stale value and
                // produces spurious ⚠️ warnings.  The ramp-end path calls
                // scheduleVolumeVerification with a delay instead.
                if (!self->_rampActive) {
                    double sbVol     = [[self->musicPlayer valueForKey:@"soundVolume"] doubleValue];
                    double cachedVol = [self doubleVolume];
                    NSLog(@"[VC] flush internal=%.2f  player SB=%.2f  delta=%.2f%@",
                          cachedVol, sbVol, sbVol - cachedVol,
                          (fabs(sbVol - cachedVol) >= self->_volumeReadTolerance) ? @"  ⚠️ MISMATCH" : @"");
                }
#endif
            }
        });
    });
}

// Called by AppDelegate when the key-hold ramp ends.  Waits 500 ms to give
// Apple Music time to apply the last write, then reads the actual volume and
// compares it with the internal cache.  The delay is intentional: on Tahoe,
// Apple Music acknowledges Apple Events before applying them, so an immediate
// read after write completion returns a stale value.
- (void)scheduleVolumeVerification
{
#ifdef DEBUG
    double expected = [self doubleVolume];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        // Skip if another ramp or write cycle started in the meantime.
        if (self->_writeInFlight || self->_pendingWrite >= 0) return;
        double sbVol = [[self->musicPlayer valueForKey:@"soundVolume"] doubleValue];
        NSLog(@"[VC] verify  internal=%.2f  player SB=%.2f  delta=%.2f%@",
              expected, sbVol, sbVol - expected,
              (fabs(sbVol - expected) >= self->_volumeReadTolerance) ? @"  ⚠️ MISMATCH" : @"");
    });
#endif
}

- (double) currentVolume
{
  /* We use valueForKey: rather than calling soundVolume directly
  because ScriptingBridge returns a scalar for integer-typed
  properties but an NSNumber * for Swinsian's number-typed
  soundVolume.  Reading a pointer as a scalar produces garbage
  (e.g. the memory address).  valueForKey: always returns id, so
  doubleValue gives the correct numeric value uniformly. */

  // An unresponsive player gets no Apple Event from here; it reads as a
  // timed-out read without the 2 s wait.
  if (atomic_load(&_unresponsive)) {
    _volumeReadTimedOut = YES;
    return 0;
  }

  _volumeReadTimedOut = NO;
  double vol = [[musicPlayer valueForKey:@"soundVolume"] doubleValue];

  if (fabs(vol-[self doubleVolume])<_volumeReadTolerance) {
    vol = [self doubleVolume];
  }

	return vol;
}

- (BOOL) volumeReadTimedOut
{
	return _volumeReadTimedOut;
}

// SBApplicationDelegate: ScriptingBridge calls this for every Apple Event
// that fails, and the event then returns nil (or 0 for a scalar).
- (id) eventDidFail:(const AppleEvent *)event withError:(NSError *)error
{
	if ([error code] == errAETimeout) {
		_volumeReadTimedOut = YES;
		atomic_store(&_unresponsive, YES);
		[self startProbing];
	}
	return nil;
}

- (BOOL) isUnresponsive
{
	return atomic_load(&_unresponsive);
}

// While the player is unresponsive, ask it for its player state every 3 s
// on _probeQueue. When it answers, or quits, clear _unresponsive so the
// main thread talks to it again.
- (void) startProbing
{
	BOOL expected = NO;
	if (!atomic_compare_exchange_strong(&_probing, &expected, YES))
		return;

	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), _probeQueue, ^{
		SBFailureRecorder *recorder = (SBFailureRecorder *)self->_probeFailureRecorder;
		recorder.failed = NO;
		BOOL running = [self->_probePlayer isRunning];
		if (running) {
			[self->_probePlayer valueForKey:@"playerState"];
		}
		atomic_store(&self->_probing, NO);
		if (!running || !recorder.failed) {
			atomic_store(&self->_unresponsive, NO);
		} else {
			[self startProbing];
		}
	});
}

- (void) nextTrack
{
	return [musicPlayer nextTrack];
}

- (void) previousTrack
{
	return [musicPlayer previousTrack];
}

- (void) playPause
{
	return [musicPlayer playPause];
}

- (BOOL) isRunning
{
	return [musicPlayer isRunning];
}

- (NSInteger) playerState
{
    /* enum behaves like an integer and the default C enum size (4
       bytes) doesn't match NSInteger's size on 64-bit (8 bytes). The
       valueForKey: sidesteps this entirely by never calling
       playerState as a typed method at the call site.  valueForKey
       retrieves an id and then we can query the integer value
       safely. */
    // An unresponsive player reads as not playing (0 is no player state),
    // so -runningPlayer falls back to the next player without waiting.
    if (atomic_load(&_unresponsive))
        return 0;
    return [[musicPlayer valueForKey:@"playerState"] integerValue];
}

-(id)initWithBundleIdentifier:(NSString*) bundleIdentifier andIcon:(NSImage*)icon {
	if (self = [super init])  {
        _bundleIdentifier = [bundleIdentifier copy];
        _playerStateScript = nil;
        _writeQueue    = dispatch_queue_create("io.alberti42.VolumeControl.sbWrite", DISPATCH_QUEUE_SERIAL);
        _writeInFlight = NO;
        _pendingWrite  = -1.0;
        // Spotify stores the volume as int(v * 655.35) and reports it divided
        // by 655.35 and truncated, so it mostly reads back one less than the
        // integer written: 50 -> 49, but 20 -> 20 (issue #43). With rounding
        // of the write, a read can differ from the cache by up to 1.5 while
        // both agree. A tolerance of 1 made volume up step 2 and volume down
        // step 3.38 at an increment of 3.125.
        _volumeReadTolerance = [bundleIdentifier isEqualToString:@"com.spotify.client"] ? 1.5 : 1.0;
		[self setCurrentVolume: -100];
		[self setOldVolume: -1];
		musicPlayer = [SBApplication applicationWithBundleIdentifier:bundleIdentifier];
        // Most Apple Events to the player are sent synchronously on the main
        // thread. With the default timeout (about 2 minutes), a player that
        // stops answering freezes the whole app, including the status item.
        // The timeout is in ticks (1/60 s): 120 ticks = 2 s.
        [(SBApplication *)musicPlayer setTimeout:120];
        [(SBApplication *)musicPlayer setDelegate:self];
        atomic_store(&_unresponsive, NO);
        atomic_store(&_probing, NO);
        _probeQueue = dispatch_queue_create("io.alberti42.VolumeControl.sbProbe", DISPATCH_QUEUE_SERIAL);
        _probePlayer = [SBApplication applicationWithBundleIdentifier:bundleIdentifier];
        [_probePlayer setTimeout:120];
        _probeFailureRecorder = [[SBFailureRecorder alloc] init];
        [_probePlayer setDelegate:_probeFailureRecorder];
        [self setIcon:icon];
	}
	return self;
}

@end

#pragma mark - Implementation AppDelegate

@implementation AppDelegate

// @synthesize AppleRemoteConnected=_AppleRemoteConnected;
@synthesize StartAtLogin=_StartAtLogin;
@synthesize Tapping=_Tapping;
@synthesize StayAheadOfOtherApps=_StayAheadOfOtherApps;
@synthesize ControlDisplayVolume=_ControlDisplayVolume;
@synthesize UseAppleCMDModifier=_UseAppleCMDModifier;
@synthesize LockSystemAndPlayerVolume=_LockSystemAndPlayerVolume;
@synthesize AppleCMDModifierPressed=_AppleCMDModifierPressed;
@synthesize AutomaticUpdates=_AutomaticUpdates;
@synthesize hideFromStatusBar = _hideFromStatusBar;
@synthesize hideVolumeWindow = _hideVolumeWindow;
@synthesize loadIntroAtStart = _loadIntroAtStart;
@synthesize statusBar = _statusBar;

@synthesize iTunesBtn = _iTunesBtn;
@synthesize spotifyBtn = _spotifyBtn;
@synthesize systemBtn = _systemBtn;
@synthesize dopplerBtn = _dopplerBtn;
@synthesize swinsianBtn = _swinsianBtn;
@synthesize spotifastBtn = _spotifastBtn;

@synthesize iTunesPerc = _iTunesPerc;
@synthesize spotifyPerc = _spotifyPerc;
@synthesize systemPerc = _systemPerc;
@synthesize dopplerPerc = _dopplerPerc;
@synthesize swinsianPerc = _swinsianPerc;
@synthesize spotifastPerc = _spotifastPerc;

@synthesize sparkle_updater = _sparkle_updater;

@synthesize statusMenu = _statusMenu;

static NSTimeInterval volumeRampTimeInterval=0.01f;
static NSTimeInterval statusBarHideDelay=10.0f;
static NSTimeInterval checkPlayerTimeout=0.3f;
//static NSTimeInterval volumeLockSyncInterval=1.0f;
static NSTimeInterval updateSystemVolumeInterval=0.1f;

- (NSString *)helperBundleID {
    return [[[NSBundle mainBundle] bundleIdentifier] stringByAppendingString:@"Helper"];
}

- (IBAction)terminate:(id)sender
{
    [self destroyEventTap];
    [_volumeKeyRemapper stop];
    
    [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:self];
    
    systemAudio = nil;
    iTunes = nil;
    spotify = nil;
    doppler = nil;
    swinsian = nil;
    spotifast = nil;
    
    _statusBar = nil;
    
    accessibilityDialog = nil;
    introWindowController = nil;
    
    [volumeRampTimer invalidate];
    volumeRampTimer = nil;
    
    [checkPlayerTimer invalidate];
    checkPlayerTimer = nil;
    
    [timerImgSpeaker invalidate];
    timerImgSpeaker = nil;
    
    [updateSystemVolumeTimer invalidate];
    updateSystemVolumeTimer = nil;
    
    preferences = nil;
    
    // IMPORTANT: Use [NSApp terminate:nil] for a clean exit.
    // This ensures AppKit tears down the NSStatusItem properly
    // and preserves the status bar icon position between launches.
    // Simply returning or calling exit() would skip this cleanup
    // and cause the icon to reset to the default position.
    [NSApp terminate:nil];
}

- (void)updateStartAtLoginMenuItem
{
    BOOL enabled = [self StartAtLogin];
    NSMenuItem* menuItem = [self.statusMenu itemWithTag:START_AT_LOGIN_ID];
    [menuItem setState:enabled ? NSControlStateValueOn : NSControlStateValueOff];
}

- (IBAction)toggleStartAtLogin:(id)sender {
    BOOL currentlyEnabled = [self StartAtLogin];
    
    if (currentlyEnabled) {
        // User clicked to disable
        [self setStartAtLogin:NO savePreferences:YES];
    } else {
        // User clicked to enable
        [self setStartAtLogin:YES savePreferences:YES];
        
        if (@available(macOS 13.0, *)) {
            SMAppService *service = [SMAppService loginItemServiceWithIdentifier:[self helperBundleID]];
            if (service.status == SMAppServiceStatusRequiresApproval) {
                // TODO: prompt user to open System Settings
                NSLog(@"Login item requires approval in System Settings → Login Items");
            }
        }
    }
    [self updateStartAtLoginMenuItem];
}

- (void)setStartAtLogin:(BOOL)enabled savePreferences:(BOOL)savePreferences
{
    NSString *helperBundleID = [self helperBundleID];
    
    if (@available(macOS 13.0, *)) {
        SMAppService *service = [SMAppService loginItemServiceWithIdentifier:helperBundleID];
        NSError *error = nil;
        
        if (enabled) {
            if (service.status != SMAppServiceStatusEnabled) {
                if (![service registerAndReturnError:&error]) {
                    NSLog(@"[Volume Control] Error registering login item: %@", error.localizedDescription);
                }
            }
        } else {
            if (service.status != SMAppServiceStatusNotRegistered) {
                if (![service unregisterAndReturnError:&error]) {
                    NSLog(@"[Volume Control] Error unregistering login item: %@", error.localizedDescription);
                }
            }
        }
    } else {
        // Legacy fallback (macOS 12 and older)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        if (!SMLoginItemSetEnabled((__bridge CFStringRef)helperBundleID, enabled)) {
            NSLog(@"[Volume Control] SMLoginItemSetEnabled failed.");
        }
#pragma clang diagnostic pop
    }
    
    if (savePreferences) {
        [preferences setBool:enabled forKey:@"StartAtLoginPreference"];
    }
    
    [self updateStartAtLoginMenuItem];
}

- (bool)StartAtLogin
{
    // Enabled → the login item is registered and will launch at login.
    // NotRegistered → no login item exists.
    // RequiresApproval → your app tried to register the login item, but the user hasn’t granted approval yet in System Settings
    //
    // sfltool dumpbtm → dump the entire macOS database of login authorizations for inspection from the command line.
    // sfltool resetbtm → reset the entire macOS database of login authorizations. Be careful: the reset applies to all apps, not only this one
    
    NSString *helperBundleID = [self helperBundleID];
    
    if (@available(macOS 13.0, *)) {
        SMAppService *service = [SMAppService loginItemServiceWithIdentifier:helperBundleID];
        
        // In case of RequiresApproval, it means the user requested to start the app at login, but the request has not been approved yet.
        // In this case, "Start at login" should be assumed to be checked because it would confuse the user to have click on the toggle
        // and see no changes.
        return (service.status == SMAppServiceStatusEnabled ||
                service.status == SMAppServiceStatusRequiresApproval);
    } else {
        return [preferences boolForKey:@"StartAtLoginPreference"];
    }
}

- (void)wasAuthorized
{
    [accessibilityDialog close];
    accessibilityDialog = nil;
    
    [self completeInitialization];
}

- (void)stopVolumeRampTimer
{
    [volumeRampTimer invalidate];
    volumeRampTimer=nil;
    [self emitAcousticFeedback];

    checkPlayerTimer = [NSTimer timerWithTimeInterval:checkPlayerTimeout target:self selector:@selector(resetCurrentPlayer:) userInfo:nil repeats:NO];
    [[NSRunLoop mainRunLoop] addTimer:checkPlayerTimer forMode:NSRunLoopCommonModes];

#ifdef DEBUG
    if ([currentPlayer isKindOfClass:[PlayerApplication class]]) {
        PlayerApplication *p = (PlayerApplication *)currentPlayer;
        p.rampActive = NO;
        [p scheduleVolumeVerification];
    }
#endif
}

- (void)rampVolumeUp:(NSTimer*)theTimer
{
    [self setVolumeUp:true];
}

- (void)rampVolumeDown:(NSTimer*)theTimer
{
    [self setVolumeUp:false];
}

- (void)checkAccessibilityTrust:(NSTimer *)timer {
    if (eventTap && ![self isTappingTrusted]) {
        // NSLog(@"Accessibility permission revoked during runtime. Cleaning up tap.");
        [self handleEventTapDisabledByUser];
    }
}

- (BOOL)isTappingTrusted {
    // Key must be a CFStringRef (no need to retain/release since it's a constant)
    const void *keys[]   = { kAXTrustedCheckOptionPrompt };
    // Value must be a CFBooleanRef
    const void *values[] = { kCFBooleanFalse };
    
    CFDictionaryRef options = CFDictionaryCreate(
                                                 kCFAllocatorDefault,   // allocator
                                                 keys,                  // keys
                                                 values,                // values
                                                 1,                     // number of keys/values
                                                 &kCFTypeDictionaryKeyCallBacks,    // standard key callbacks
                                                 &kCFTypeDictionaryValueCallBacks   // standard value callbacks
                                                 );
    
    BOOL trusted = AXIsProcessTrustedWithOptions(options);
    CFRelease(options);
    
    return trusted;
}

- (BOOL)tryCreateEventTap {
    BOOL trusted = [self isTappingTrusted];
    
    if (trusted) {
        if ([self createEventTap]) {
            return YES;
        }
    }
    return NO;
}

// Remove the tap, its run loop source and the trust timer. Also removes a tap
// whose port is no longer valid, which would otherwise stay registered.
- (void)destroyEventTap
{
    if (eventTap) {
        if (CFMachPortIsValid(eventTap)) {
            CFMachPortInvalidate(eventTap);
        }
        CFRelease(eventTap);
        eventTap = nil;
    }
    if (runLoopSource) {
        CFRunLoopSourceInvalidate(runLoopSource);
        CFRelease(runLoopSource);
        runLoopSource = nil;
    }
    if (accessibilityCheckTimer) {
        [accessibilityCheckTimer invalidate];
        accessibilityCheckTimer = nil;
    }
    _eventTapCreatedDate = nil;
}

- (bool)createEventTap
{
    [self destroyEventTap];
    
    CGEventMask eventMask = CGEventMaskBit(NX_SYSDEFINED);
    eventTap = CGEventTapCreate(kCGSessionEventTap,
                                kCGHeadInsertEventTap,
                                kCGEventTapOptionDefault,
                                eventMask,
                                event_tap_callback,
                                (__bridge void *)self);
    
    if (eventTap != nil) {
        _eventTapCreatedDate = [NSDate date];
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0);
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, kCFRunLoopCommonModes);
        
        // Start safety timer to monitor trust state
        accessibilityCheckTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                                   target:self
                                                                 selector:@selector(checkAccessibilityTrust:)
                                                                 userInfo:nil
                                                                  repeats:YES];
        
        return true;
    } else {
        return false;
    }
}

- (void)handleEventTapDisabledByUser {
    [self destroyEventTap];
    
    // Update toggle state to reflect reality
    [self setTapping:NO];
    
    dispatch_async(dispatch_get_main_queue(), ^{
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Accessibility Permission Revoked";
        alert.informativeText = @"Volume Control has lost permission to monitor keyboard events. "
        @"Keyboard input may stop working until you restore permission in "
        @"System Settings → Privacy & Security → Accessibility.";
        [alert runModal];
    });
}

- (void)handleAsynchronouslyTappedEventWithKeyCode:(int)keyCode
                                          keyState:(BOOL)keyState
                                       keyIsRepeat:(BOOL)keyIsRepeat
                                       keyModifier:(CGEventFlags)keyModifier
                                  keyboardModifier:(CGEventFlags)keyboardModifier
{
    // On some setups the volume key event arrives without the Command bit
    // although Command is held (seen on macOS 27 with a MacBookPro18,1), so
    // Command counts as pressed if either the event or the keyboard says so.
    BOOL eventCmd    = (keyModifier & NX_COMMANDMASK) == NX_COMMANDMASK;
    BOOL keyboardCmd = (keyboardModifier & kCGEventFlagMaskCommand) == kCGEventFlagMaskCommand;
    [self setAppleCMDModifierPressed:eventCmd || keyboardCmd];

    // The "not running" alert of Control display volume appears only for a
    // press, not for an auto-repeat (see -showDisplayAppMissing). The flag is
    // cleared after this method returns, whichever way it returns.
    _handlingFreshKeyPress = (keyState == 1 && !keyIsRepeat);
    if (_handlingFreshKeyPress)
        dispatch_async(dispatch_get_main_queue(), ^{ self->_handlingFreshKeyPress = NO; });

    // Record the initial press for the diagnostics report. -runningPlayer
    // caches its result, so the calls below use the same target.
    if (keyState == 1 && !keyIsRepeat) {
        _lastKeyPressDate        = [NSDate date];
        _lastKeyPressCode        = keyCode;
        _lastKeyPressEventCmd    = eventCmd;
        _lastKeyPressKeyboardCmd = keyboardCmd;
        _lastKeyPressTarget      = [self nameOfPlayer:[self runningPlayer]];
    }

    // If the resolved target is the system output and that device exposes no
    // controllable volume (e.g. many HDMI/DisplayPort displays), don't handle
    // the key ourselves and don't show the HUD. Re-post it so macOS performs
    // its own native handling instead.
    if (keyCode == NX_KEYTYPE_MUTE ||
        keyCode == NX_KEYTYPE_SOUND_UP ||
        keyCode == NX_KEYTYPE_SOUND_DOWN)
    {
        if ([self runningPlayer] == systemAudio && ![systemAudio hasControllableVolume])
        {
            // Without the event tap the key cannot be handed to macOS: posting
            // a key needs the permission the remapping avoids. macOS could not
            // change this device's volume either.
            if (![self usesEventTap])
                return;
            if (keyState == 1)
            {
                // Hand this key off to macOS: re-post the initial press (so a
                // single tap still registers), then flag it so the tap lets the
                // auto-repeat events and the release pass straight through until
                // the key is released, letting macOS ramp natively.
                atomic_store(&gPassThroughKeyCode, keyCode);
                [self repostSystemDefinedKey:keyCode keyDown:YES];
            }
            else
            {
                // Released before the tap saw the flag (fast tap) — clear it and
                // re-post the release so macOS sees a balanced key event.
                atomic_store(&gPassThroughKeyCode, -1);
                [self repostSystemDefinedKey:keyCode keyDown:NO];
            }
            return;
        }
    }

    switch (keyCode) {
        case NX_KEYTYPE_MUTE:
            if (_previousKeyCode != keyCode && self->volumeRampTimer) {
                [self stopVolumeRampTimer];
            }
            _previousKeyCode = keyCode;
            
            if (keyState == 1) {
                _muteDown = true;
                [self MuteVol];
            } else {
                _muteDown = false;
            }
            break;
            
        case NX_KEYTYPE_SOUND_UP:
        case NX_KEYTYPE_SOUND_DOWN:
            if (!_muteDown) {
                if (_previousKeyCode != keyCode && self->volumeRampTimer) {
                    [self stopVolumeRampTimer];
                }
                _previousKeyCode = keyCode;
                
                if (keyState == 1) {
                    if (!self->volumeRampTimer) {
                        BOOL increase = (keyCode == NX_KEYTYPE_SOUND_UP);
                        [self adjustVolumeUp:increase ramp:keyIsRepeat];
                    }
                } else {
                    if (self->volumeRampTimer) {
                        [self stopVolumeRampTimer];
                    }
                }
            }
            break;
    }
}

// A volume key caught by VolumeKeyRemapper. Option + a key used to go to
// macOS, which opens the Sound settings; Shift + Option + a volume key changed
// the system volume in quarter steps. Without the event tap Volume Control
// cannot hand a key to macOS, so it does both itself.
- (void)handleRemappedVolumeKey:(int)keyCode keyDown:(BOOL)keyDown isRepeat:(BOOL)isRepeat flags:(CGEventFlags)flags
{
    BOOL option = (flags & kCGEventFlagMaskAlternate) != 0;
    BOOL shift  = (flags & kCGEventFlagMaskShift) != 0;

    if (option && !(shift && keyCode != NX_KEYTYPE_MUTE)) {
        if (keyDown && !isRepeat)
            [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.Sound-Settings.extension"]];
        return;
    }

    if (keyDown && !isRepeat)
        _fineStepKeyHeld = option && shift;

    CGEventFlags keyModifier = (flags & kCGEventFlagMaskCommand) ? NX_COMMANDMASK : 0;
    [self handleAsynchronouslyTappedEventWithKeyCode:keyCode
                                            keyState:keyDown
                                         keyIsRepeat:isRepeat
                                         keyModifier:keyModifier
                                    keyboardModifier:flags];

    if (!keyDown)
        _fineStepKeyHeld = NO;
}

// Re-post a single system-defined volume/mute key so macOS handles it natively.
// The event is tagged (data2 == kPassThroughEventTag) so our own tap ignores
// it instead of re-catching it. Down and up are posted separately, mirroring the
// original events we consumed.
- (void)repostSystemDefinedKey:(int)keyCode keyDown:(BOOL)keyDown
{
    int stateNibble = keyDown ? 0xa : 0xb; // 0xa = key down, 0xb = key up

    NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeSystemDefined
                                     location:NSZeroPoint
                                modifierFlags:(keyDown ? 0xa00 : 0xb00)
                                    timestamp:0
                                 windowNumber:0
                                      context:nil
                                      subtype:NX_SUBTYPE_AUX_CONTROL_BUTTONS
                                        data1:((keyCode << 16) | (stateNibble << 8))
                                        data2:kPassThroughEventTag];

    CGEventPost(kCGHIDEventTap, ev.CGEvent);
}

-(void) sendMediaKey: (int)key {
    // create and send down key event
    NSEvent* key_event;
    
    key_event = [NSEvent otherEventWithType:NSEventTypeSystemDefined location:CGPointZero modifierFlags:0xa00 timestamp:0 windowNumber:0 context:0 subtype:8 data1:((key << 16) | (0xa << 8)) data2:-1];
    CGEventPost(0, key_event.CGEvent);
    // NSLog(@"%d keycode (down) sent",key);
    
    // create and send up key event
    key_event = [NSEvent otherEventWithType:NSEventTypeSystemDefined location:CGPointZero modifierFlags:0xb00 timestamp:0 windowNumber:0 context:0 subtype:8 data1:((key << 16) | (0xb << 8)) data2:-1];
    CGEventPost(0, key_event.CGEvent);
    // NSLog(@"%d keycode (up) sent",key);
}

/*
- (void)PlayPauseMusic
{
    [self sendMediaKey:NX_KEYTYPE_PLAY];
}

- (void)NextTrackMusic
{
    [self sendMediaKey:NX_KEYTYPE_NEXT];
}

- (void)PreviousTrackMusic
{
    [self sendMediaKey:NX_KEYTYPE_PREVIOUS];
}
 */

- (void)MuteVol
{
	id runningPlayerPtr = [self runningPlayer];

	// Muting stores the current volume to restore it later: read a display's
	// volume from BetterDisplay or Lunar first (see -setVolumeUp:).
	if ([runningPlayerPtr isKindOfClass:[DisplayVolumeTarget class]] &&
	    [runningPlayerPtr oldVolume] < 0 && !_displayVolumeJustRead) {
		[(DisplayVolumeTarget *)runningPlayerPtr refreshVolume:^(BOOL ok) {
			if (!ok)
				return;
			self->_displayVolumeJustRead = YES;
			[self MuteVol];
			self->_displayVolumeJustRead = NO;
		}];
		return;
	}

	if (runningPlayerPtr != nil)
	{
		if([runningPlayerPtr oldVolume]<0)
		{
			double volume = [runningPlayerPtr currentVolume];

			// A timed-out read returns 0; storing it as the volume to restore
			// would unmute the player to 0, so ignore the key press.
			if ([runningPlayerPtr isKindOfClass:[PlayerApplication class]] &&
				[(PlayerApplication *)runningPlayerPtr volumeReadTimedOut])
				return;

			[runningPlayerPtr setOldVolume:volume];
			[runningPlayerPtr setCurrentVolume:0];
			// A volume scalar of 0 is not silent on every setup (heard during
			// a Zoom call): set the device's mute flag too, as macOS's mute key
			// does. Unmuting sets a volume above 0, which clears the flag.
			if (runningPlayerPtr == systemAudio)
				[systemAudio setMuted:YES];
			if (runningPlayerPtr == spotifast && [spotifast volumeReadTimedOut])
				return;

			if (_LockSystemAndPlayerVolume && runningPlayerPtr != systemAudio) {
				[systemAudio setOldVolume:[systemAudio currentVolume]];
				[systemAudio setCurrentVolume:0];
				[systemAudio setMuted:YES];
			}

            if(!_hideVolumeWindow){
                if (@available(macOS 16.0, *)) {
                    // On Tahoe, show the new popover HUD.
                    [[TahoeVolumeHUD sharedManager] showHUDWithVolume:0 usingMusicPlayer:runningPlayerPtr andLabel:[self outputLabelForPlayer:runningPlayerPtr]  anchoredToStatusButton:([self hideFromStatusBar] ? nil : self.statusBar.button)];
                } else {
                    // On older systems, use the classic OSD.
                    id osdMgr = [self->OSDManager sharedManager];
                    if (osdMgr) {
                        [osdMgr showImage:OSDGraphicSpeakerMute onDisplayID:CGSMainDisplayID() priority:OSDPriorityDefault msecUntilFade:1000 filledChiclets:0 totalChiclets:(unsigned int)100 locked:NO];
                    }
                }
            }
		}
		else
		{
			[runningPlayerPtr setCurrentVolume:[runningPlayerPtr oldVolume]];
			if (runningPlayerPtr == spotifast && [spotifast volumeReadTimedOut])
				return;

			if (_LockSystemAndPlayerVolume && runningPlayerPtr != systemAudio) {
				[systemAudio setCurrentVolume:[systemAudio oldVolume]];
			}
            
            if(!_hideVolumeWindow)
            {
                if (@available(macOS 16.0, *)) {
                    // On Tahoe, show the new popover HUD.
                    [[TahoeVolumeHUD sharedManager] showHUDWithVolume:[runningPlayerPtr oldVolume] usingMusicPlayer:runningPlayerPtr andLabel:[self outputLabelForPlayer:runningPlayerPtr] anchoredToStatusButton:([self hideFromStatusBar] ? nil : self.statusBar.button)];
                } else {
                    // On older systems, use the classic OSD.
                    id osdMgr = [self->OSDManager sharedManager];
                    if (osdMgr) {
                        [osdMgr showImage:OSDGraphicSpeaker onDisplayID:CGSMainDisplayID() priority:OSDPriorityDefault msecUntilFade:1000 filledChiclets:(unsigned int)[runningPlayerPtr oldVolume] totalChiclets:(unsigned int)100 locked:NO];
                    }
                }
            }
            
			[runningPlayerPtr setOldVolume:-1];
		}

		if (runningPlayerPtr == iTunes)
			[self setItunesVolume:[runningPlayerPtr currentVolume]];
		else if (runningPlayerPtr == spotify)
			[self setSpotifyVolume:[runningPlayerPtr currentVolume]];
		else if (runningPlayerPtr == doppler)
			[self setDopplerVolume:[runningPlayerPtr currentVolume]];
		else if (runningPlayerPtr == swinsian)
			[self setSwinsianVolume:[runningPlayerPtr currentVolume]];
		else if (runningPlayerPtr == spotifast)
			[self setSpotifastVolume:[runningPlayerPtr currentVolume]];

		// Update system UI if system volume is affected or when locked
		if (_LockSystemAndPlayerVolume || runningPlayerPtr == systemAudio) {
			[self setSystemVolume:[systemAudio currentVolume]];
		}

	}
}

- (void)adjustVolumeUp:(BOOL)increase ramp:(BOOL)ramp {
    if (ramp) {
        [checkPlayerTimer invalidate];
        checkPlayerTimer = nil;

        SEL selector = increase ? @selector(rampVolumeUp:) : @selector(rampVolumeDown:);
        volumeRampTimer = [NSTimer timerWithTimeInterval:volumeRampTimeInterval * (NSTimeInterval)increment
                                                  target:self
                                                selector:selector
                                                userInfo:nil
                                                 repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:volumeRampTimer forMode:NSRunLoopCommonModes];

        if (timerImgSpeaker) {
            [timerImgSpeaker invalidate];
            timerImgSpeaker = nil;
        }

#ifdef DEBUG
        if ([currentPlayer isKindOfClass:[PlayerApplication class]]) {
            ((PlayerApplication *)currentPlayer).rampActive = YES;
        }
#endif
    } else {
        [self setVolumeUp:increase];
    }
}

- (id)init
{
	self = [super init];
	if(self)
	{
		self->eventTap = nil;
		menuIsVisible=false;
		currentPlayer=nil;

		updateSystemVolumeTimer=nil;
		volumeRampTimer=nil;
		timerImgSpeaker=nil;
		checkPlayerTimer=nil;
        
        // Explicitly initialize event tap state
        _previousKeyCode = 0;
        _muteDown = NO;
	}
	return self;
}

-(void)completeInitialization
{
	SPUUpdater* updater = [[self sparkle_updater] updater];
	[updater clearFeedURLFromUserDefaults];
	[[self sparkle_updater] userDriver];
	[updater setUpdateCheckInterval:60*60*24*7]; // look for new updates every 7 days

	//[[SUUpdater sharedUpdater] setFeedURL:[NSURL URLWithString:[NSString stringWithFormat: @"http://quantum-technologies.iap.uni-bonn.de/alberti/iTunesVolumeControl/VolumeControlCast.xml.php?version=%@&osxversion=%@",version,[operatingSystemVersionString stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]]]]];
	//[[SUUpdater sharedUpdater] setUpdateCheckInterval:60*60*24*7]; // look for new updates every 7 days

	// [self _loadBezelServices]; // El Capitan and probably older systems
    if (@available(macOS 16.0, *)) {
        // Running on Tahoe (2026) or newer
    } else {
        [[NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/OSD.framework"] load];
        self->OSDManager = NSClassFromString(@"OSDManager");
    }

    if (@available(macOS 16.0, *)) {
        iTunes = [[PlayerApplication alloc] initWithBundleIdentifier:@"com.apple.Music" andIcon:[NSImage imageNamed:@"AppleMusicTahoe"]];
    } else {
        iTunes = [[PlayerApplication alloc] initWithBundleIdentifier:@"com.apple.Music" andIcon:[NSImage imageNamed:@"AppleMusicSequoia"]];
    }
	
    spotify = [[PlayerApplication alloc] initWithBundleIdentifier:@"com.spotify.client" andIcon:[NSImage imageNamed:@"spotify"]];

    doppler = [[PlayerApplication alloc] initWithBundleIdentifier:@"co.brushedtype.doppler-macos" andIcon:[NSImage imageNamed:@"doppler"]];

    swinsian = [[PlayerApplication alloc] initWithBundleIdentifier:@"com.swinsian.Swinsian" andIcon:[NSImage imageNamed:@"swinsian"]];

    spotifast = [[SpotifastApplication alloc] init];

	// Force MacOS to ask for authorization to AppleEvents if this was not already given
	if([iTunes isRunning])
		[iTunes currentVolume];
	if([spotify isRunning])
		[spotify currentVolume];
	if([doppler isRunning])
		[doppler currentVolume];
	if([swinsian isRunning])
		[swinsian currentVolume];

	systemAudio = [[SystemApplication alloc] init];
	[self prefetchDisplayVolumeTarget];
	// The one observation of apps launching and quitting, whatever Enable is
	// set to (-runningApplicationsChanged). NSWorkspaceDidLaunchApplication-
	// Notification is not sent for agent apps (LSUIElement), and BetterDisplay
	// and Lunar are agent apps; runningApplications lists them.
	_displayAppWasRunning = [[self displayApp] isRunning];
	[[NSWorkspace sharedWorkspace] addObserver:self forKeyPath:@"runningApplications"
	                                   options:0 context:&kRunningApplicationsContext];

	// Look up the display as soon as the output device changes,
	// so the first key press afterwards already finds it. Without this, that
	// press started the lookup and went to macOS.
	AudioObjectPropertyAddress defaultOutput = {
		kAudioHardwarePropertyDefaultOutputDevice,
		kAudioObjectPropertyScopeGlobal,
		kAudioObjectPropertyElementMain
	};
	__weak AppDelegate *weakSelf = self;
	AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &defaultOutput, dispatch_get_main_queue(),
		^(UInt32 count, const AudioObjectPropertyAddress *addresses) {
			[weakSelf prefetchDisplayVolumeTarget];
		});

	// Install icon into the menu bar
	[self showInStatusBarWithCompletion:^{
		// This code will only run AFTER the icon has been created and is visible.

		// Initiate hiding it
		if([self hideFromStatusBar]) {
			// NSLog(@"Started hiding from status bar");
			[self setHideFromStatusBar:YES];
		}
	}];

	// NSString* iTunesVersion = [[NSString alloc] initWithString:[iTunes version]];
	// NSString* spotifyVersion = [[NSString alloc] initWithString:[spotify version]];

	[self initializePreferences];

	[self setStartAtLogin:[self StartAtLogin] savePreferences:false];

	volumeSound = [[NSSound alloc] initWithContentsOfFile:@"/System/Library/LoginPlugins/BezelServices.loginPlugin/Contents/Resources/volume.aiff" byReference:false];

	dispatch_async(dispatch_get_main_queue(), ^{
		[self showLogiOptionsNoticeIfNeeded];
	});
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
	// Sparkle disables the item while a check is running.
	if (menuItem.action == @selector(checkForUpdates:))
		return [[[self sparkle_updater] updater] canCheckForUpdates];
	//    if (menuItem.tag == USE_APPLE_CMD_MODIFIER_MENU_ID) { // CMD Modifier menu item
	//        return ![self LockSystemAndPlayerVolume]; // Disable when locked
	//    }
	return YES; // Default behavior
}

- (void)emitAcousticFeedback
{
	if([self PlaySoundFeedback] && (_AppleCMDModifierPressed != _UseAppleCMDModifier || [[self runningPlayer] isKindOfClass:[SystemApplication class]]))
	{
		if([volumeSound isPlaying])
			[volumeSound stop];
		[volumeSound play];
	}
}

- (void)applicationDidFinishLaunching:(NSNotification *)aNotification
{
	[[[NSWorkspace sharedWorkspace] notificationCenter] addObserver: self selector: @selector(receiveWakeNote:) name:NSWorkspaceDidWakeNotification object: NULL];

	signal(SIGTERM, handleSIGTERM);

	// The volume key mapping lasts until the next restart. Remove it if
	// Volume Control ends without going through -applicationWillTerminate:.
	atexit_b(^{ [VolumeKeyRemapper removeAllMappings]; });
	NSSetUncaughtExceptionHandler(&removeVolumeKeyMappingsOnException);

	if (![self usesEventTap] || ![self respondsToVolumeKeys] || [self tryCreateEventTap]) {
		[self completeInitialization];
	} else {
		// Not yet trusted, show helper dialog
		accessibilityDialog = [[AccessibilityDialog alloc] initWithWindowNibName:@"AccessibilityDialog"];
		[accessibilityDialog showWindow:self];
	}
    
    [TahoeVolumeHUD sharedManager].delegate = self;
}

- (void)applicationWillTerminate:(NSNotification *)notification
{
	[_volumeKeyRemapper stop];
}

// Volume Control catches the volume keys with an event tap only if the setting
// UseEventTap is on, which has no menu item; the README's troubleshooting
// section gives the command. Otherwise it remaps them (VolumeKeyRemapper),
// which needs no permission.
- (BOOL)usesEventTap
{
	return [[NSUserDefaults standardUserDefaults] boolForKey:@"UseEventTap"];
}

#pragma mark - Keyboard shortcuts

static NSString *shortcutPreferenceKey(int keyCode)
{
	switch (keyCode) {
		case NX_KEYTYPE_SOUND_UP:   return @"ShortcutVolumeUp";
		case NX_KEYTYPE_SOUND_DOWN: return @"ShortcutVolumeDown";
		default:                    return @"ShortcutMute";
	}
}

- (NSDictionary<NSNumber *, NSDictionary *> *)savedShortcuts
{
	NSMutableDictionary *shortcuts = [NSMutableDictionary dictionary];
	for (NSNumber *key in @[@(NX_KEYTYPE_SOUND_UP), @(NX_KEYTYPE_SOUND_DOWN), @(NX_KEYTYPE_MUTE)]) {
		NSDictionary *shortcut = [self shortcutForVolumeKey:key.intValue];
		if (shortcut)
			shortcuts[key] = shortcut;
	}
	return shortcuts;
}

- (IBAction)showKeyboardShortcuts:(id)sender
{
	if (!_keyboardShortcutsWindow)
		_keyboardShortcutsWindow = [[KeyboardShortcutsWindowController alloc] initWithDelegate:self];
	activateVolumeControl();
	[_keyboardShortcutsWindow showWindow:self];
}

// YES unless the user chose, in the Keyboard Shortcuts window, to leave the
// volume keys to macOS.
- (BOOL)respondsToVolumeKeys
{
	id value = [[NSUserDefaults standardUserDefaults] objectForKey:@"RespondToVolumeKeys"];
	return value ? [value boolValue] : YES;
}

- (void)setRespondsToVolumeKeys:(BOOL)respond
{
	[[NSUserDefaults standardUserDefaults] setBool:respond forKey:@"RespondToVolumeKeys"];
	[self setTapping:[self Tapping]];
}

- (nullable NSDictionary *)shortcutForVolumeKey:(int)keyCode
{
	NSDictionary *shortcut = [[NSUserDefaults standardUserDefaults] dictionaryForKey:shortcutPreferenceKey(keyCode)];
	return (shortcut[@"keyCode"] && shortcut[@"modifiers"]) ? shortcut : nil;
}

- (nullable NSString *)setShortcut:(nullable NSDictionary *)shortcut forVolumeKey:(int)keyCode
{
	NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
	NSString *key = shortcutPreferenceKey(keyCode);
	NSDictionary *previous = [self shortcutForVolumeKey:keyCode];
	if (shortcut)
		[defaults setObject:shortcut forKey:key];
	else
		[defaults removeObjectForKey:key];

	if (!_volumeKeyRemapper.running)
		return nil;

	// The shortcuts are paused while a field records; register them for the
	// check, then pause them again.
	BOOL paused = _volumeKeyRemapper.shortcutsPaused;
	_volumeKeyRemapper.shortcutsPaused = NO;
	_volumeKeyRemapper.shortcuts = [self savedShortcuts];
	BOOL accepted = !shortcut || [_volumeKeyRemapper isShortcutRegisteredForKey:keyCode];
	if (!accepted) {
		if (previous)
			[defaults setObject:previous forKey:key];
		else
			[defaults removeObjectForKey:key];
		_volumeKeyRemapper.shortcuts = [self savedShortcuts];
	}
	_volumeKeyRemapper.shortcutsPaused = paused;
	return accepted ? nil : [NSString stringWithFormat:@"macOS did not accept %@ as a shortcut. Choose another one.",
	                         VCShortcutDescription(shortcut)];
}

- (void)setRecordingShortcut:(BOOL)recording
{
	_volumeKeyRemapper.shortcutsPaused = recording;
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag
{
    if ([self hideFromStatusBar]) {
		// First, tell the status bar to show itself.
		[self showInStatusBarWithCompletion:^{
			// This code will only run AFTER the icon has been created and is visible.

			// Initiate hiding it
			[self setHideFromStatusBar:YES];

            // Actively show the popover to make sure user notices; delay it until status item has settled in its final position
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [self showHideFromStatusBarHintPopover];
            });
		}];
	}
	return false;
}

- (void)showInStatusBarWithCompletion:(void (^)(void))completion
{
	if (!self.statusBar) {
		// the status bar item needs a custom view so that we can show a NSPopover for the hide-from-status-bar hint
		// the view now reacts to the mouseDown event to show the menu
		self.statusBar = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
		self.statusBar.menu = self.statusMenu;
	}

	// Defer the button configuration to the next run loop cycle.
	// This allows the system to create and place the status item
	// before you try to modify its view hierarchy.
	dispatch_async(dispatch_get_main_queue(), ^{
		// Show the status bar item first.
		[self showStatusBarItem];

		NSImage *icon = [NSImage imageNamed:@"statusbar-icon"];
		icon.template = YES;

		if (self.statusBar.button) {
			self.statusBar.button.image = icon;
		}

		// Now that the UI work is complete, call the completion handler.
		if (completion) {
			completion();
		}
	});
}


- (void)updateSystemVolume:(NSTimer*)theTimer
{
	BOOL controllable = [systemAudio hasControllableVolume];

	// Keep the System check mark in sync with availability (see setSystemVolume:).
	[[self systemBtn] setState:controllable ? NSControlStateValueOn : NSControlStateValueOff];

	if(!controllable)
		[self showUncontrollableSystemPercentage];
	else if([systemAudio isMuted])
		[[self systemPerc] setStringValue:[NSString stringWithFormat:@"(%d%%)",0]];
	else
		[[self systemPerc] setStringValue:[NSString stringWithFormat:@"(%d%%)",(int)[systemAudio currentVolume]]];
}

- (void)initializePreferences
{
	preferences = [NSUserDefaults standardUserDefaults];
	NSDictionary *dict = [NSDictionary dictionaryWithObjectsAndKeys:
						  [NSNumber numberWithInt:2],      @"volumeIncrement",
						  [NSNumber numberWithBool:true] , @"TappingEnabled",
						  [NSNumber numberWithBool:false], @"UseAppleCMDModifier",
						  [NSNumber numberWithBool:false], @"LockSystemAndPlayerVolume",
						  [NSNumber numberWithBool:true],  @"AutomaticUpdates",
						  [NSNumber numberWithBool:false], @"hideFromStatusBarPreference",
						  [NSNumber numberWithBool:false], @"hideVolumeWindowPreference",
						  [NSNumber numberWithBool:true],  @"iTunesControl",
						  [NSNumber numberWithBool:true],  @"spotifyControl",
						  [NSNumber numberWithBool:true],  @"dopplerControl",
						  [NSNumber numberWithBool:true],  @"swinsianControl",
						  [NSNumber numberWithBool:true],  @"spotifastControl",
						  [NSNumber numberWithBool:true],  @"systemControl",
						  [NSNumber numberWithBool:true],  @"PlaySoundFeedback",
						  [NSNumber numberWithBool:false], @"StayAheadOfOtherApps",
						  [NSNumber numberWithBool:false], @"ControlDisplayVolume",
						  @"BetterDisplay",                @"DisplayVolumeApp",
						  nil ]; // terminate the list
	[preferences registerDefaults:dict];
    
	[self setTapping:[preferences boolForKey:              @"TappingEnabled"]];
	[self setUseAppleCMDModifier:[preferences boolForKey:  @"UseAppleCMDModifier"]];
	[self setLockSystemAndPlayerVolume:[preferences boolForKey:  @"LockSystemAndPlayerVolume"]];
	[self setAutomaticUpdates:[preferences boolForKey:     @"AutomaticUpdates"]];
	[self setHideFromStatusBar:[preferences boolForKey:    @"hideFromStatusBarPreference"]];
    [self setHideVolumeWindow:[preferences boolForKey:     @"hideVolumeWindowPreference"]];
	[[self iTunesBtn] setState:[preferences boolForKey:    @"iTunesControl"]];
	if (@available(macOS 10.15, *)) {
		[[self iTunesBtn] setTitle:@"Music"];
	}
	[[self iTunesBtn] setState:[preferences boolForKey:    @"iTunesControl"]];
	[[self spotifyBtn] setState:[preferences boolForKey:   @"spotifyControl"]];
	[[self dopplerBtn] setState:[preferences boolForKey:   @"dopplerControl"]];
	[[self swinsianBtn] setState:[preferences boolForKey:  @"swinsianControl"]];
	[[self spotifastBtn] setState:[preferences boolForKey: @"spotifastControl"]];
	[spotifast setEnabled:[preferences boolForKey:@"spotifastControl"]];
	//[[self systemBtn] setState:[preferences boolForKey:    @"systemControl"]];
	[[self systemBtn] setState:true];  // hard coded always to true
	[[self systemBtn] setEnabled:false];
	[self setPlaySoundFeedback:[preferences boolForKey:     @"PlaySoundFeedback"]];
	[self setStayAheadOfOtherApps:[preferences boolForKey:   @"StayAheadOfOtherApps"]];
	// Without the event tap, other apps' taps never see the volume keys, so
	// the option has nothing to do.
	[[_statusMenu itemWithTag:STAY_AHEAD_ID] setHidden:![self usesEventTap]];
	[self setControlDisplayVolume:[preferences boolForKey:   @"ControlDisplayVolume"]];

	NSInteger volumeIncSetting = [preferences integerForKey:@"volumeIncrement"];
	[self setVolumeInc:volumeIncSetting];

	[[self volumeIncrementsSlider] setIntegerValue: volumeIncSetting];
}

- (IBAction)toggleAutomaticUpdates:(id)sender
{
	[self setAutomaticUpdates:![self AutomaticUpdates]];
}

- (void) setAutomaticUpdates:(bool)enabled
{
	NSMenuItem* menuItem=[_statusMenu itemWithTag:AUTOMATIC_UPDATES_ID];
	[menuItem setState:enabled];

	[preferences setBool:enabled forKey:@"AutomaticUpdates"];
	[preferences synchronize];

	_AutomaticUpdates=enabled;

	[[[self sparkle_updater] updater] setAutomaticallyChecksForUpdates:enabled];
}

- (IBAction)togglePlaySoundFeedback:(id)sender
{
	[self setPlaySoundFeedback:![self PlaySoundFeedback]];
}

- (void)setPlaySoundFeedback:(bool)enabled
{
	[preferences setBool:enabled forKey:@"PlaySoundFeedback"];
	[preferences synchronize];

	NSMenuItem* menuItem=[_statusMenu itemWithTag:PLAY_SOUND_FEEDBACK_ID];
	[menuItem setState:enabled];

	_PlaySoundFeedback=enabled;
}

- (void) setUseAppleCMDModifier:(bool)enabled
{
	NSMenuItem* menuItem=[_statusMenu itemWithTag:USE_APPLE_CMD_MODIFIER_MENU_ID];
	[menuItem setState:enabled];

	[preferences setBool:enabled forKey:@"UseAppleCMDModifier"];
	[preferences synchronize];

	_UseAppleCMDModifier=enabled;
}

- (IBAction)toggleUseAppleCMDModifier:(id)sender
{
	[self setUseAppleCMDModifier:![self UseAppleCMDModifier]];
}

- (IBAction)toggleLockSystemAndPlayerVolume:(id)sender
{
	[self setLockSystemAndPlayerVolume:![self LockSystemAndPlayerVolume]];
}

/*
 - (void) syncSystemVolume:(NSTimer*)theTimer
 {
 id runningPlayerPtr = [self runningPlayer];

 if (runningPlayerPtr != nil && runningPlayerPtr != systemAudio)
 {
 double systemVolume = [systemAudio currentVolume];
 double volume = [runningPlayerPtr currentVolume];
 double diff = systemVolume - volume;
 if (diff<0) diff = -diff;
 if( diff>1E-3 ) {
 NSLog(@"EQUALIZING");
 NSLog(@"Player volume: %1.5f",volume);
 NSLog(@"Apple Music: %d",runningPlayerPtr == iTunes);
 NSLog(@"System volume: %1.5f",systemVolume);
 NSLog(@"Diff: %1.10f",diff);
 [systemAudio setCurrentVolume:volume];
 [self setSystemVolume:volume];
 }
 }
 }
 */

- (void) setLockSystemAndPlayerVolume:(bool)enabled
{
	NSMenuItem* menuItem=[_statusMenu itemWithTag:LOCK_SYSTEM_AND_PLAYER_VOLUME_ID];
	[menuItem setState:enabled];

	[preferences setBool:enabled forKey:@"LockSystemAndPlayerVolume"];
	[preferences synchronize];

	_LockSystemAndPlayerVolume=enabled;

	/*
	 if(_LockSystemAndPlayerVolume) {
	 volumeLockSyncTimer = [NSTimer timerWithTimeInterval:volumeLockSyncInterval target:self selector:@selector(syncSystemVolume:) userInfo:nil repeats:YES];
	 [[NSRunLoop mainRunLoop] addTimer:volumeLockSyncTimer forMode:NSRunLoopCommonModes];
	 } else {
	 [volumeLockSyncTimer invalidate];
	 volumeLockSyncTimer = nil;
	 }
	 */
}

- (void)setTapping:(bool)enabled {
    // Enabling always creates a new tap. A tap can stop receiving keys while
    // macOS still reports it valid and enabled (seen after sleep, issue #43);
    // re-enabling such a tap does not help, and only a new tap does. This is
    // also what the wake handler and the "Enable" menu item rely on.
    //
    // The remapper runs whenever the keys are enabled: it remaps the volume
    // keys unless the event tap catches them or the user leaves them to
    // macOS, and it catches the user's shortcuts. Calling -start again
    // applies the mapping again, as after wake.
    BOOL volumeKeys = [self respondsToVolumeKeys];
    if (enabled && volumeKeys && [self usesEventTap]) {
        if (![self createEventTap]) {
            NSLog(@"[Volume Control] Failed to create event tap.");
            enabled = NO;
        }
    } else {
        [self destroyEventTap];
    }

    if (enabled) {
        if (!_volumeKeyRemapper) {
            _volumeKeyRemapper = [[VolumeKeyRemapper alloc] init];
            __weak AppDelegate *weakSelf = self;
            _volumeKeyRemapper.handler = ^(int keyCode, BOOL keyDown, BOOL isRepeat, CGEventFlags flags) {
                [weakSelf handleRemappedVolumeKey:keyCode keyDown:keyDown isRepeat:isRepeat flags:flags];
            };
        }
        _volumeKeyRemapper.remapsVolumeKeys = volumeKeys && ![self usesEventTap];
        _volumeKeyRemapper.shortcuts = [self savedShortcuts];
        if (![_volumeKeyRemapper start]) {
            NSLog(@"[Volume Control] Failed to register the volume key hot keys.");
            [_volumeKeyRemapper stop];
            enabled = NO;
        }
    } else {
        [_volumeKeyRemapper stop];
    }
    // Reset key state tracking to avoid stale state after re-creation
    _previousKeyCode = 0;
    _muteDown = NO;
    
    NSMenuItem *menuItem = [_statusMenu itemWithTag:TAPPING_ID];
    [menuItem setState:enabled];

    [[[self statusBar] button] setAppearsDisabled:!enabled];

    [preferences setBool:enabled forKey:@"TappingEnabled"];
    [preferences synchronize];

    _Tapping = enabled;
}

- (IBAction)toggleStayAheadOfOtherApps:(id)sender
{
    if (![self StayAheadOfOtherApps]) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Keep Volume Control ahead of other apps?";
        alert.informativeText =
            @"Another app that handles the volume keys, such as BetterDisplay or MonitorControl, "
            @"can take them away from Volume Control. If you can, turn off that app's handling "
            @"of the volume keys instead of using this option.\n\n"
            @"When this option is on, Volume Control checks every second whether such an app "
            @"receives the system keys before it. If one does, Volume Control reconnects to the "
            @"keyboard, which puts it in front again. Each check takes about 30 µs.\n\n"
            @"If the other app also moves itself back in front, the two apps would keep taking "
            @"turns. Volume Control then turns this option off and tells you which app it is.";
        [alert addButtonWithTitle:@"Yes"];
        [alert addButtonWithTitle:@"No"];
        activateVolumeControl();
        if ([alert runModal] != NSAlertFirstButtonReturn)
            return;
    }
    [self setStayAheadOfOtherApps:![self StayAheadOfOtherApps]];
}

- (void)setStayAheadOfOtherApps:(bool)enabled
{
    NSMenuItem *menuItem = [_statusMenu itemWithTag:STAY_AHEAD_ID];
    [menuItem setState:enabled];

    [preferences setBool:enabled forKey:@"StayAheadOfOtherApps"];
    [preferences synchronize];

    _StayAheadOfOtherApps = enabled;

    [_stayAheadTimer invalidate];
    _stayAheadTimer = nil;
    // Only an event tap can fall behind another app's tap. With the remapping
    // (UseEventTap off) no app sees the volume keys, so the check is not run.
    if (enabled && [self usesEventTap]) {
        _stayAheadRecreations     = 0;
        _stayAheadFirstRecreation = nil;
        _stayAheadRecent          = [NSMutableArray array];
        _stayAheadStopReason      = nil;
        _stayAheadTimer = [NSTimer timerWithTimeInterval:kStayAheadCheckInterval
                                                  target:self
                                                selector:@selector(checkStayingAhead:)
                                                userInfo:nil
                                                 repeats:YES];
        _stayAheadTimer.tolerance = 0.2;
        [[NSRunLoop mainRunLoop] addTimer:_stayAheadTimer forMode:NSRunLoopCommonModes];
    }
}

// If another app's tap that can block system keys comes before ours, creates
// a new tap, which macOS puts in front (kCGHeadInsertEventTap). Only taps at
// the session level count: a tap at the HID level comes before every session
// tap, so a new tap of ours could never get ahead of it.
- (void)checkStayingAhead:(NSTimer *)timer
{
    if (![self Tapping] || eventTap == NULL)
        return;

    pid_t first = [self firstBlockingSystemKeyTapProcess];
    if (first == 0 || first == getpid())
        return;

    NSString *app = [self nameOfProcess:first];
    NSDate *now = [NSDate date];
    _stayAheadRecreations++;
    if (!_stayAheadFirstRecreation)
        _stayAheadFirstRecreation = now;
    [_stayAheadRecent addObject:@{@"date": now, @"app": app}];
    while (_stayAheadRecent.count > kStayAheadRaceCount)
        [_stayAheadRecent removeObjectAtIndex:0];

    if (_stayAheadRecent.count == kStayAheadRaceCount &&
        [now timeIntervalSinceDate:_stayAheadRecent.firstObject[@"date"]] <= kStayAheadRaceWindow) {
        [self stopStayingAheadBecauseOf:app];
        return;
    }

    NSLog(@"[Volume Control] %@ receives system keys before Volume Control; creating a new tap.", app);
    [self setTapping:YES];
}

- (void)stopStayingAheadBecauseOf:(NSString *)app
{
    [self setStayAheadOfOtherApps:NO];

    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"HH:mm:ss";
    _stayAheadStopReason = [NSString stringWithFormat:@"turned off at %@: %@ moved itself back in front %lu times within %.0f s",
                            [f stringFromDate:[NSDate date]], app,
                            (unsigned long)kStayAheadRaceCount, kStayAheadRaceWindow];
    NSLog(@"[Volume Control] Stay ahead of other apps %@.", _stayAheadStopReason);

    dispatch_async(dispatch_get_main_queue(), ^{
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Stay Ahead of Other Apps Is Off";
        alert.informativeText = [NSString stringWithFormat:
            @"%@ moved itself back in front of Volume Control %lu times within %.0f seconds, "
            @"so the two apps were taking turns with the volume keys. Volume Control turned the "
            @"option off.\n\n"
            @"To use the volume keys with Volume Control, turn off %@'s handling of the volume keys, "
            @"or quit %@.",
            app, (unsigned long)kStayAheadRaceCount, kStayAheadRaceWindow, app, app];
        [alert addButtonWithTitle:@"OK"];
        activateVolumeControl();
        [alert runModal];
    });
}

#pragma mark - Control display volume (BetterDisplay, Lunar)

// installed is passed in, so that one part of the dialog cannot show the app
// as installed and another as not, if LaunchServices changes its answer.
static NSString *DisplayAppState(id<DisplayVolumeApp> app, BOOL installed)
{
    return !installed         ? @"not installed"
         : [app isRunning]    ? @"installed and running"
                              : @"installed, not running";
}

- (id<DisplayVolumeApp>)displayAppNamed:(NSString *)name
{
    if ([name isEqualToString:@"Lunar"]) {
        if (!_lunar)
            _lunar = [[LunarClient alloc] init];
        return _lunar;
    }
    if (!_betterDisplay)
        _betterDisplay = [[BetterDisplayClient alloc] init];
    return _betterDisplay;
}

// The app chosen in the Control display volume dialog.
- (id<DisplayVolumeApp>)displayApp
{
    return [self displayAppNamed:[preferences stringForKey:@"DisplayVolumeApp"]];
}

- (NSArray<id<DisplayVolumeApp>> *)displayApps
{
    return @[[self displayAppNamed:@"BetterDisplay"], [self displayAppNamed:@"Lunar"]];
}

// YES while Volume Control handles the volume keys: Enable is on and
// "Respond to the volume keys" is ticked. Only then does a display app that
// handles the volume keys itself compete with Volume Control; otherwise the
// keys are left to macOS and to that app.
- (BOOL)catchesVolumeKeys
{
    return [self Tapping] && [self respondsToVolumeKeys];
}

// Why the volume keys may not reach Volume Control, or nil. Only while
// Volume Control handles them: BetterDisplay or Lunar runs and handles them
// itself (read from its settings), the key mapping shows another app
// (VolumeKeyRemapper -conflicts), or Logi Options+ runs (-logiOptionsWarning).
- (nullable NSString *)volumeKeysConflict
{
    if (![self catchesVolumeKeys])
        return nil;
    // Read the mapping now: macOS sends no notification when another app
    // changes it.
    [_volumeKeyRemapper check];
    for (id<DisplayVolumeApp> app in [self displayApps])
        if ([app isRunning] && [app listensToVolumeKeys])
            return [self volumeKeysWarningForApp:app];
    if (_volumeKeyRemapper.conflicts.count > 0)
        return @"Another app also catches the volume keys, so they may not reach Volume Control. "
               @"Copy Diagnostics lists its key mappings under \"Volume keys\".";
    return [self logiOptionsWarning];
}

// The troubleshooting entry for what -volumeKeysConflict returns, or nil.
- (nullable NSString *)volumeKeysConflictHelpURL
{
    NSString *warning = [self logiOptionsWarning];
    return warning && [[self volumeKeysConflict] isEqualToString:warning] ? kLogiOptionsHelpURL : nil;
}

// Marks "Keyboard Shortcuts..." with ⚠️ while another app takes, or may take,
// the volume keys; the tooltip, and the Keyboard Shortcuts window, say which.
- (void)updateKeyboardShortcutsMenuItem
{
    NSMenuItem *item = [_statusMenu itemWithTag:KEYBOARD_SHORTCUTS_ID];
    NSString *conflict = [self volumeKeysConflict];
    item.title = conflict ? @"⚠️ Keyboard Shortcuts..." : @"Keyboard Shortcuts...";
    item.toolTip = conflict;
}

- (NSString *)volumeKeysWarningForApp:(id<DisplayVolumeApp>)app
{
    return [NSString stringWithFormat:@"\"%@\" is on in %@'s settings. Turn it off, so that only "
                                      @"Volume Control handles the volume keys.", app.volumeKeysSetting, app.name];
}

// For the dialog: one row per app, with a radio button to choose it, its
// icon and name (a click on either also chooses it), whether it is installed
// and running, its website, and a warning if it handles the volume keys
// itself. The radio buttons share this view and an action, so AppKit lets
// only one of them be on. An app that is not installed cannot be chosen.
- (NSView *)displayAppChoiceViewWithRadios:(NSArray<NSButton *> * __autoreleasing *)radiosOut
{
    const CGFloat width = 440, iconSize = 32, iconX = 24, textX = iconX + iconSize + 10, rowGap = 14;
    NSFont *font = [NSFont systemFontOfSize:[NSFont systemFontSize]];
    NSFont *small = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    FlippedView *view = [[FlippedView alloc] initWithFrame:NSMakeRect(0, 0, width, 0)];
    NSMutableArray<NSButton *> *radios = [NSMutableArray array];

    NSArray<id<DisplayVolumeApp>> *apps = [self displayApps];
    id<DisplayVolumeApp> preferred = [self displayApp];
    if (![preferred isInstalled])
        for (id<DisplayVolumeApp> app in apps)
            if ([app isInstalled]) { preferred = app; break; }

    CGFloat y = 0;
    for (id<DisplayVolumeApp> app in apps) {
        BOOL installed = [app isInstalled];
        CGFloat rowTop = y;

        NSURL *url = [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:app.bundleID];
        NSImage *icon = installed && url ? [[NSWorkspace sharedWorkspace] iconForFile:url.path]
                                         : [[NSWorkspace sharedWorkspace] iconForContentType:UTTypeApplicationBundle];
        NSButton *radio = [NSButton radioButtonWithTitle:@"" target:self action:@selector(displayAppRadioChanged:)];
        radio.enabled = installed;
        radio.state = (app == preferred && installed) ? NSControlStateValueOn : NSControlStateValueOff;
        [radio sizeToFit];
        [radio setFrameOrigin:NSMakePoint(0, y + round((iconSize - NSHeight(radio.frame)) / 2))];
        [view addSubview:radio];
        [radios addObject:radio];

        NSImageView *iconView = [NSImageView imageViewWithImage:icon];
        iconView.imageScaling = NSImageScaleProportionallyUpOrDown;
        iconView.frame = NSMakeRect(iconX, y, iconSize, iconSize);
        iconView.alphaValue = installed ? 1.0 : 0.5;
        [view addSubview:iconView];

        NSTextField *name = [NSTextField labelWithString:app.name];
        name.font = [NSFont boldSystemFontOfSize:[NSFont systemFontSize]];
        name.textColor = installed ? [NSColor labelColor] : [NSColor disabledControlTextColor];
        [name sizeToFit];
        [name setFrameOrigin:NSMakePoint(textX, y)];
        [view addSubview:name];
        if (installed) {
            [iconView addGestureRecognizer:[[NSClickGestureRecognizer alloc] initWithTarget:radio action:@selector(performClick:)]];
            [name addGestureRecognizer:[[NSClickGestureRecognizer alloc] initWithTarget:radio action:@selector(performClick:)]];
        }
        y = NSMaxY(name.frame) + 1;

        // The state, then the link on the same line if it fits.
        const CGFloat indent = textX;
        NSTextField *state = [NSTextField labelWithString:DisplayAppState(app, installed)];
        state.font = font;
        state.textColor = [NSColor secondaryLabelColor];
        [state sizeToFit];
        [state setFrameOrigin:NSMakePoint(indent, y)];
        [view addSubview:state];

        LinkButton *link = [[LinkButton alloc] initWithURL:app.webURL
                                                     title:[app.webURL stringByReplacingOccurrencesOfString:@"https://" withString:@""]
                                                      font:font];
        CGFloat linkX = NSMaxX(state.frame) + 12;
        if (linkX + NSWidth(link.frame) <= width) {
            [link setFrameOrigin:NSMakePoint(linkX, y)];
            y = NSMaxY(state.frame);
        } else {
            y = NSMaxY(state.frame) + 2;
            [link setFrameOrigin:NSMakePoint(indent, y)];
            y = NSMaxY(link.frame);
        }
        [view addSubview:link];

        if (installed && [app listensToVolumeKeys] && [self catchesVolumeKeys]) {
            NSTextField *warning = [NSTextField wrappingLabelWithString:
                [NSString stringWithFormat:@"⚠️ %@", [self volumeKeysWarningForApp:app]]];
            warning.font = small;
            warning.preferredMaxLayoutWidth = width - indent;
            NSSize size = [warning.cell cellSizeForBounds:NSMakeRect(0, 0, width - indent, CGFLOAT_MAX)];
            warning.frame = NSMakeRect(indent, y + 4, width - indent, ceil(size.height));
            [view addSubview:warning];
            y = NSMaxY(warning.frame);
        }

        y = MAX(y, rowTop + iconSize) + rowGap;
    }
    [view setFrameSize:NSMakeSize(width, y - rowGap)];

    if (radiosOut)
        *radiosOut = radios;
    return view;
}

// Radio buttons need an action to be grouped; the choice is read when the
// dialog closes.
- (void)displayAppRadioChanged:(NSButton *)sender
{
}

- (IBAction)toggleControlDisplayVolume:(id)sender
{
    if ([self ControlDisplayVolume]) {
        [self setControlDisplayVolume:NO];
        return;
    }

    NSArray<id<DisplayVolumeApp>> *apps = [self displayApps];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Control Display Volume";
    alert.informativeText =
        @"Volume Control can change the volume of the speakers of most monitors and TVs, which "
        @"macOS cannot change. It does so through one of two third-party apps for managing "
        @"displays, either BetterDisplay or Lunar; the free version of either app is enough.\n\n"
        @"Volume Control uses the app when the volume keys act on the system volume and the audio "
        @"output is set to a display that the app controls.";
    NSArray<NSButton *> *radios = nil;
    alert.accessoryView = [self displayAppChoiceViewWithRadios:&radios];
    NSButton *turnOn = [alert addButtonWithTitle:@"Turn On"];
    [alert addButtonWithTitle:@"Cancel"];
    turnOn.enabled = NO;
    for (NSButton *radio in radios)
        if (radio.enabled)
            turnOn.enabled = YES;
    activateVolumeControl();
    if ([alert runModal] != NSAlertFirstButtonReturn)
        return;
    for (NSUInteger i = 0; i < radios.count; i++)
        if (radios[i].state == NSControlStateValueOn)
            [self useDisplayApp:apps[i]];
}

// Turns the option on with app. An app that runs must answer first. An app
// that does not run is chosen without a check: the dialog showed that it is
// not running, the menu item shows ⚠️, and the first key press on the display
// shows the "not running" alert. -runningApplicationsChanged looks the display
// up when the app starts.
- (void)useDisplayApp:(id<DisplayVolumeApp>)app
{
    if (![app isRunning]) {
        [self setDisplayVolumeApp:app.name];
        [self setControlDisplayVolume:YES];
        return;
    }
    [app checkAnswers:^(BOOL answered) {
        if (!answered) {
            NSAlert *alert = [[NSAlert alloc] init];
            alert.messageText = [NSString stringWithFormat:@"%@ Did Not Answer", app.name];
            alert.informativeText = app.notAnsweringAdvice;
            [alert addButtonWithTitle:@"OK"];
            activateVolumeControl();
            [alert runModal];
            return;
        }
        [self setDisplayVolumeApp:app.name];
        [self setControlDisplayVolume:YES];
    }];
}

- (void)setDisplayVolumeApp:(NSString *)name
{
    [preferences setObject:name forKey:@"DisplayVolumeApp"];
    [preferences synchronize];
}

- (void)setControlDisplayVolume:(bool)enabled
{
    NSMenuItem *menuItem = [_statusMenu itemWithTag:CONTROL_DISPLAY_VOLUME_ID];
    [menuItem setState:enabled];

    [preferences setBool:enabled forKey:@"ControlDisplayVolume"];
    [preferences synchronize];

    _ControlDisplayVolume = enabled;

    // Look the display up again on the next key press.
    _displayTarget = nil;
    _displayTargetDeviceUID = nil;
    _displayLookupDate = nil;
    _displayMatchNote = nil;
    if (enabled)
        [self prefetchDisplayVolumeTarget];
}

// Starts the display lookup ahead of the first key press, without the
// "not running" dialog. Called when the option is turned on, after launch,
// and when the display app starts.
- (void)prefetchDisplayVolumeTarget
{
    if (![self ControlDisplayVolume] || !systemAudio || [systemAudio hasControllableVolume] || ![[self displayApp] isRunning])
        return;
    NSString *uid = [systemAudio getDefaultOutputDeviceUID];
    if (uid && !_displayLookupInFlight && !(_displayTarget && [uid isEqualToString:_displayTargetDeviceUID]))
        [self lookUpDisplayForDeviceUID:uid name:[systemAudio getDefaultOutputDeviceName]];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context
{
    if (context != &kRunningApplicationsContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self runningApplicationsChanged];
    });
}

// An app launched or quit.
// - It may have written or removed a key mapping: the remapper checks its
//   own, now and once more after kCheckAfterAppLaunchDelay, since an app may
//   write its mapping a moment after it starts. -check does nothing while the
//   remapper is stopped.
// - The selected display app (BetterDisplay or Lunar) may have started: look
//   up the display.
// - Logi Options+ may have started: show its notice, once.
- (void)runningApplicationsChanged
{
    [_volumeKeyRemapper check];
    __weak VolumeKeyRemapper *remapper = _volumeKeyRemapper;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kCheckAfterAppLaunchDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [remapper check];
    });

    BOOL running = [[self displayApp] isRunning];
    BOOL started = running && !_displayAppWasRunning;
    _displayAppWasRunning = running;
    if ([self ControlDisplayVolume] && started) {
        // Give the app a moment to set up its integration.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            self->_displayTarget = nil;
            self->_displayTargetDeviceUID = nil;
            [self prefetchDisplayVolumeTarget];
        });
    }

    [self showLogiOptionsNoticeIfNeeded];
}

- (BOOL)isLogiOptionsRunning
{
    return [NSRunningApplication runningApplicationsWithBundleIdentifier:kLogiOptionsBundleID].count > 0;
}

// Why Logi Options+ may keep the volume keys from Volume Control, or nil. The
// user solves it with a shortcut for each volume key, set in Logi Options+ and
// here, or with the event tap, which receives posted keys too. Volume Control
// sees only whether its own three shortcuts are set: Logi Options+ keeps its
// assignments in a database of its own.
- (nullable NSString *)logiOptionsWarning
{
    if (![self catchesVolumeKeys] || [self usesEventTap] || [self savedShortcuts].count == 3 ||
        ![self isLogiOptionsRunning])
        return nil;
    return @"Logi Options+ is running. It can keep the volume keys of a Logitech keyboard from "
           @"Volume Control. To solve this, assign a keyboard shortcut to each volume key in Logi "
           @"Options+ and set the same shortcuts below. If you use Logi Options+ only for a mouse "
           @"and not for a keyboard, this is a false alarm and you can disregard it.";
}

// The same warning as a dialog, once: a user whose volume keys stopped
// working may not look in the menu.
- (void)showLogiOptionsNoticeIfNeeded
{
    NSString *warning = [self logiOptionsWarning];
    if (!warning || [preferences boolForKey:@"LogiOptionsNoticeShown"])
        return;
    [preferences setBool:YES forKey:@"LogiOptionsNoticeShown"];

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Logi Options+ May Take the Volume Keys";
    alert.informativeText =
        @"Logi Options+ is running. It can keep the volume keys of a Logitech keyboard from Volume "
        @"Control. They then change the system volume instead of the volume of your music player.\n\n"
        @"The Keyboard Shortcuts window explains how to solve this. If you use Logi Options+ only "
        @"for a mouse and not for a keyboard, this is a false alarm and you can disregard it.\n\n"
        @"This message is shown only once.";
    [alert addButtonWithTitle:@"Open Keyboard Shortcuts"];
    [alert addButtonWithTitle:@"Close"];
    activateVolumeControl();
    if ([alert runModal] == NSAlertFirstButtonReturn)
        [self showKeyboardShortcuts:self];
}

// The display target for the current output device, or nil to keep the system
// volume (and pass the key on to macOS, see -handleAsynchronouslyTapped...).
// Uses only cached results: a lookup runs in the background, so the first key
// press after the output changes still goes to macOS.
- (DisplayVolumeTarget *)displayVolumeTarget
{
    if (![self ControlDisplayVolume] || [systemAudio hasControllableVolume])
        return nil;

    if (![[self displayApp] isRunning]) {
        [self showDisplayAppMissing];
        _displayTarget = nil;
        _displayTargetDeviceUID = nil;
        return nil;
    }

    NSString *uid = [systemAudio getDefaultOutputDeviceUID];
    BOOL sameDevice = (uid && [uid isEqualToString:_displayTargetDeviceUID]);
    if (sameDevice && _displayTarget)
        return _displayTarget;
    // No display found for this device: look again after 10 s, in case
    // the app has meanwhile started controlling it.
    if (sameDevice && _displayLookupDate && -[_displayLookupDate timeIntervalSinceNow] < 10.0)
        return nil;
    if (uid && !_displayLookupInFlight)
        [self lookUpDisplayForDeviceUID:uid name:[systemAudio getDefaultOutputDeviceName]];
    return nil;
}

// Shown on each key press while the app is not running, so that a user who
// clicked OK without reading sees it again. It is not shown for auto-repeats,
// while it is open, or in the first second after it closes: the presses made
// while the alert is open reach Volume Control right after it closes.
- (void)showDisplayAppMissing
{
    if (!_handlingFreshKeyPress || _displayAppAlertOpen ||
        (_displayAppAlertClosed && -[_displayAppAlertClosed timeIntervalSinceNow] < 1.0))
        return;
    _displayAppAlertOpen = YES;
    NSString *app = [self displayApp].name;
    NSString *device = [systemAudio getDefaultOutputDeviceName];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:@"%@ Is Not Running", app];
        alert.informativeText = [NSString stringWithFormat:
            @"\"Control display volume\" is on, but %@ is not running, so Volume Control "
            @"cannot change the volume of %@. Start %@, or turn off \"Control display volume\" "
            @"if you do not want Volume Control to change the display's volume.\n\n"
            @"To have %@ start each time you log in, add it to the login items in System "
            @"Settings > General.",
            app, device, app, app];
        [alert addButtonWithTitle:@"OK"];
        [alert addButtonWithTitle:@"Turn Off Control Display Volume"];
        activateVolumeControl();
        NSModalResponse response = [alert runModal];
        self->_displayAppAlertOpen = NO;
        self->_displayAppAlertClosed = [NSDate date];
        if (response == NSAlertSecondButtonReturn)
            [self setControlDisplayVolume:NO];
    });
}

- (void)lookUpDisplayForDeviceUID:(NSString *)uid name:(NSString *)deviceName
{
    id<DisplayVolumeApp> app = [self displayApp];
    _displayLookupInFlight = YES;
    [app findDisplayForDeviceUID:uid name:deviceName
                      completion:^(NSString *displayID, NSString *displayName, NSString *note) {
        self->_displayLookupInFlight = NO;
        // The user chose the other app meanwhile.
        if (app != [self displayApp])
            return;
        self->_displayTargetDeviceUID = uid;
        self->_displayLookupDate = [NSDate date];
        self->_displayTarget = nil;
        self->_displayMatchNote = note;
        if (!displayID)
            return;

        DisplayVolumeTarget *target = [[DisplayVolumeTarget alloc] initWithApp:app
                                                                     displayID:displayID
                                                                          name:displayName
                                                                          icon:[self->systemAudio icon]];
        [target refreshVolume:^(BOOL ok) {
            if (![uid isEqualToString:self->_displayTargetDeviceUID] || app != [self displayApp])
                return;
            if (!ok) {
                self->_displayMatchNote = [note stringByAppendingFormat:@"; %@ could not read its volume", app.name];
                return;
            }
            self->_displayTarget = target;
        }];
    }];
}

// Marks the menu item with ⚠️ while the option is on but cannot work as
// intended; the tooltip says why.
- (void)updateControlDisplayVolumeMenuItem
{
    NSMenuItem *item = [_statusMenu itemWithTag:CONTROL_DISPLAY_VOLUME_ID];
    NSString *problem = nil;
    if ([self ControlDisplayVolume]) {
        id<DisplayVolumeApp> app = [self displayApp];
        if (![app isInstalled])
            problem = [NSString stringWithFormat:@"%@ is not installed.", app.name];
        else if (![app isRunning])
            problem = [NSString stringWithFormat:@"%@ is not running.", app.name];
        // An app that takes the volume keys is shown on "Keyboard Shortcuts..."
        // (-updateKeyboardShortcutsMenuItem).
    }
    item.title = problem ? @"⚠️ Control display volume..." : @"Control display volume...";
    item.toolTip = problem;
}

- (NSString *)controlDisplayVolumeDiagnostics
{
    NSMutableString *r = [NSMutableString string];
    [r appendFormat:@"Setting            : %@\n", [self ControlDisplayVolume] ? @"on" : @"off"];
    [r appendFormat:@"Selected app       : %@\n", [self displayApp].name];
    if ([self ControlDisplayVolume])
        [r appendFormat:@"Controlled display : %@\n", _displayMatchNote ?: @"not looked up yet"];

    // One subsection per app, with the labels padded to the longest one.
    NSArray<id<DisplayVolumeApp>> *apps = [self displayApps];
    NSUInteger width = @"Status".length;
    for (id<DisplayVolumeApp> app in apps)
        width = MAX(width, app.volumeKeysSetting.length);
    NSString *(^label)(NSString *) = ^(NSString *s) {
        return [s stringByPaddingToLength:width withString:@" " startingAtIndex:0];
    };
    for (id<DisplayVolumeApp> app in apps) {
        BOOL installed = [app isInstalled];
        [r appendFormat:@"\n### %@\n", app.name];
        if (installed)
            [r appendString:@"# The setting below must be set off, so that only Volume Control handles\n"
                            @"# the volume keys.\n"];
        [r appendFormat:@"\n%@ : %@\n", label(@"Status"), DisplayAppState(app, installed)];
        if (installed)
            [r appendFormat:@"%@ : %@\n", label(app.volumeKeysSetting), [app listensToVolumeKeys] ? @"on" : @"off"];
    }
    return r;
}

- (IBAction)toggleTapping:(id)sender
{
	[self setTapping:![self Tapping]];
}

- (IBAction)sliderValueChanged:(NSSliderCell*)slider
{
	NSInteger volumeIncSetting = [[self volumeIncrementsSlider] integerValue];

	[self setVolumeInc:volumeIncSetting];

	[preferences setInteger:volumeIncSetting forKey:@"volumeIncrement"];
	[preferences synchronize];

}

- (void) setVolumeInc:(NSInteger)volumeIncSetting
{
	switch(volumeIncSetting)
	{
		case 5:
			increment = 25;
			break;
		case 4:
			increment = 12.5;
			break;
		case 3:
			increment = 6.25;
			break;
		case 2:
			increment = 3.125;
			break;
		case 1:
		default:
			increment = 1.5625;
			break;

	}
}

- (IBAction)checkForUpdates:(id)sender
{
	activateVolumeControl();
	[[self sparkle_updater] checkForUpdates:sender];
}

- (IBAction)aboutPanel:(id)sender
{
    NSDictionary *infoDict = [[NSBundle mainBundle] infoDictionary];
    
    NSString *shortVersion = infoDict[@"CFBundleShortVersionString"]; // e.g. "1.7.7"
    NSString *buildNumber  = infoDict[@"CFBundleVersion"];            // e.g. "190"
    
    NSDictionary *options = @{NSAboutPanelOptionApplicationVersion: shortVersion, NSAboutPanelOptionVersion: buildNumber};
    
    activateVolumeControl();
    [[NSApplication sharedApplication] orderFrontStandardAboutPanelWithOptions:options];
    // In case the activation is declined all the same, order the panel to the
    // front. It is a plain NSPanel; the HUD is a HUDPanel, an NSPanel subclass.
    dispatch_async(dispatch_get_main_queue(), ^{
        for (NSWindow *window in [NSApp windows]) {
            if ([window class] == [NSPanel class] && window.isVisible) {
                [window makeKeyAndOrderFront:nil];
                [window orderFrontRegardless];
                break;
            }
        }
    });
}

#pragma mark - Diagnostics

static NSString * const kGitHubIssuesURL = @"https://github.com/alberti42/Volume-Control/issues";

// hw.model, e.g. "MacBookPro18,3".
- (NSString *)hardwareModel
{
    size_t len = 0;
    if (sysctlbyname("hw.model", NULL, &len, NULL, 0) != 0 || len == 0) {
        return @"(unknown)";
    }
    char *buf = malloc(len);
    NSString *model = @"(unknown)";
    if (sysctlbyname("hw.model", buf, &len, NULL, 0) == 0) {
        model = [NSString stringWithUTF8String:buf] ?: @"(unknown)";
    }
    free(buf);
    return model;
}

// Returned by -automationPermissionForBundleID: when macOS did not answer in
// time. Positive, so it cannot collide with an Apple Event error code.
static const OSStatus kAutomationCheckTimedOut = 1;

// Automation (Apple Events) permission for a target app, without prompting.
// Returns the raw OSStatus so callers can both display it and branch on it —
// -playerDiagnosticsLine:enabled: queries a player only on noErr, so building
// the report never sends an Apple Event that would stall or prompt. Returns
// errAEEventFailed if the address descriptor itself could not be built.
//
// AEDeterminePermissionToAutomateTarget can block for a long time: on
// macOS 27 it had not returned for Spotify, running or not, after 1 min 43 s,
// while it answered for Apple Music in 0.04 s. Called on the main thread, that froze Volume Control.
// The check therefore runs on a background queue, and the caller waits at most
// 1 s. A check that is still waiting from an earlier call is not started again;
// the caller gets kAutomationCheckTimedOut at once.
- (OSStatus)automationPermissionForBundleID:(NSString *)bundleID
{
    const char *cstr = [bundleID UTF8String];
    if (cstr == NULL) {
        return errAEEventFailed;
    }

    static NSMutableSet<NSString *> *pending;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ pending = [NSMutableSet set]; });

    @synchronized (pending) {
        if ([pending containsObject:bundleID])
            return kAutomationCheckTimedOut;
        [pending addObject:bundleID];
    }

    NSString *key = [bundleID copy];
    __block _Atomic(OSStatus) result = errAEEventFailed;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        const char *id = [key UTF8String];
        AEAddressDesc target;
        OSStatus status = AECreateDesc(typeApplicationBundleID, id, strlen(id), &target);
        if (status == noErr) {
            status = AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, false);
            AEDisposeDesc(&target);
        } else {
            status = errAEEventFailed;
        }
        atomic_store(&result, status);
        @synchronized (pending) {
            [pending removeObject:key];
        }
        dispatch_semaphore_signal(done);
    });

    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC))) != 0)
        return kAutomationCheckTimedOut;
    return atomic_load(&result);
}

- (NSString *)automationStatusForBundleID:(NSString *)bundleID
{
    OSStatus status = [self automationPermissionForBundleID:bundleID];

    switch (status) {
        case errAEEventFailed:                  return @"(check failed)";
        case noErr:                             return @"granted";
        case errAEEventNotPermitted:            return @"denied";
        case errAEEventWouldRequireUserConsent: return @"not yet requested";
        case procNotFound:                      return @"app not running";
        case kAutomationCheckTimedOut:          return @"macOS did not answer within 1 s";
        default:                                return [NSString stringWithFormat:@"unknown (%d)", (int)status];
    }
}

// State of the CGEventTap that intercepts the keyboard volume keys. Everything
// downstream (players, devices, HUD) is irrelevant if the tap never receives an
// event, so this distinguishes "the keys never reach us" from "we act on them
// but nothing changes".
- (NSString *)eventTapDiagnostics
{
    if (![self usesEventTap]) {
        NSMutableString *r = [NSMutableString string];
        [r appendFormat:@"Volume keys enabled (menu) : %@\n", [self Tapping] ? @"yes" : @"no"];
        [r appendString:@"Method                     : key remapping and hot keys (no permission needed)\n"];
        [r appendString:[_volumeKeyRemapper diagnostics] ?: @"Remapping running          : no\n"];
        return r;
    }

    BOOL created = (eventTap != NULL);
    BOOL valid   = created && CFMachPortIsValid(eventTap);
    BOOL live    = valid && CGEventTapIsEnabled(eventTap);

    NSString *createdText = (created && _eventTapCreatedDate)
        ? [NSString stringWithFormat:@"yes, %.0f s ago", -[_eventTapCreatedDate timeIntervalSinceNow]]
        : (created ? @"yes" : @"no");

    CFAbsoluteTime lastKey = atomic_load(&gLastTapKeyTime);
    NSString *lastKeyText = (lastKey == 0)
        ? @"none since Volume Control started"
        : [NSString stringWithFormat:@"%.0f s ago", CFAbsoluteTimeGetCurrent() - lastKey];

    NSMutableString *r = [NSMutableString string];
    [r appendFormat:@"Volume keys enabled (menu) : %@\n", [self Tapping] ? @"yes" : @"no"];
    [r appendFormat:@"Event tap created          : %@\n", createdText];
    [r appendFormat:@"Event tap port valid       : %@\n", valid   ? @"yes" : @"no"];
    [r appendFormat:@"Event tap enabled          : %@\n", live    ? @"yes" : @"no"];
    [r appendFormat:@"Last media key seen by tap : %@\n", lastKeyText];
    if (_volumeKeyRemapper.running)
        [r appendString:[_volumeKeyRemapper diagnostics]];

    // The telling combination: macOS says we are trusted, yet the tap is not
    // running. That is what a stale Accessibility record looks like after an
    // app update or a change of signing identity, and re-ticking the existing
    // entry does not fix it — it has to be removed and added again.
    if (!live && AXIsProcessTrusted() && [self Tapping]) {
        [r appendString:@"\n# The tap is not enabled even though Accessibility is granted.\n"
                        @"# The permission record is probably stale: quit Volume Control, remove it\n"
                        @"# from System Settings > Privacy & Security > Accessibility with the \"-\"\n"
                        @"# button, then add it again and relaunch.\n"];
    }

    return r;
}

- (NSString *)nameOfProcess:(pid_t)pid
{
    NSString *name = [[NSRunningApplication runningApplicationWithProcessIdentifier:pid] localizedName];
    if (!name) {
        char buf[2 * MAXCOMLEN] = {0};
        name = (proc_name(pid, buf, sizeof(buf)) > 0)
            ? [NSString stringWithUTF8String:buf] : @"unknown process";
    }
    return name;
}

// The process of the first enabled, session-level tap that can block
// NX_SYSDEFINED events (the system keys), in the order CGGetEventTapList
// returns them; 0 if there is none or the list is not available.
- (pid_t)firstBlockingSystemKeyTapProcess
{
    uint32_t count = 0;
    if (CGGetEventTapList(0, NULL, &count) != kCGErrorSuccess || count == 0)
        return 0;

    CGEventTapInformation *taps = calloc(count, sizeof(CGEventTapInformation));
    if (!taps)
        return 0;
    pid_t first = 0;
    if (CGGetEventTapList(count, taps, &count) == kCGErrorSuccess) {
        for (uint32_t i = 0; i < count; i++) {
            CGEventTapInformation t = taps[i];
            if (t.enabled && (t.eventsOfInterest & CGEventMaskBit(NX_SYSDEFINED)) &&
                t.options == kCGEventTapOptionDefault && t.tapPoint == kCGSessionEventTap) {
                first = t.tappingProcess;
                break;
            }
        }
    }
    free(taps);
    return first;
}

// State of "Stay ahead of other apps", for the diagnostics report.
- (NSString *)stayAheadDiagnostics
{
    NSMutableString *r = [NSMutableString string];
    if ([self StayAheadOfOtherApps])
        [r appendFormat:@"Setting                 : on, check every %.0f s\n", kStayAheadCheckInterval];
    else if (_stayAheadStopReason)
        [r appendFormat:@"Setting                 : off (%@)\n", _stayAheadStopReason];
    else
        [r appendString:@"Setting                 : off\n"];

    if (_stayAheadRecreations == 0)
        return r;

    [r appendFormat:@"Taps re-created         : %lu since the option was turned on\n", (unsigned long)_stayAheadRecreations];
    if (_stayAheadRecreations >= 2) {
        NSDate *last = [_stayAheadRecent.lastObject objectForKey:@"date"];
        [r appendFormat:@"Average time between    : %.1f s\n",
            [last timeIntervalSinceDate:_stayAheadFirstRecreation] / (double)(_stayAheadRecreations - 1)];
    }
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"HH:mm:ss";
    NSString *label = @"Last re-creations       : ";
    for (NSDictionary *e in [_stayAheadRecent reverseObjectEnumerator]) {
        [r appendFormat:@"%@%@ (%@ was ahead)\n", label, [f stringFromDate:e[@"date"]], e[@"app"]];
        label = @"                          ";
    }
    return r;
}

// Every enabled event tap that receives NX_SYSDEFINED events (the volume
// keys), in the order CGGetEventTapList returns them, with the owning
// process. A tap that can block and sits before ours can take the volume keys
// away from Volume Control while ours still receives other events (issue #43).
- (NSString *)volumeKeyTapsDiagnostics
{
    uint32_t count = 0;
    if (CGGetEventTapList(0, NULL, &count) != kCGErrorSuccess || count == 0)
        return @"(the list of event taps is not available)\n";

    CGEventTapInformation *taps = calloc(count, sizeof(CGEventTapInformation));
    if (!taps)
        return @"(the list of event taps is not available)\n";
    if (CGGetEventTapList(count, taps, &count) != kCGErrorSuccess) {
        free(taps);
        return @"(the list of event taps is not available)\n";
    }

    NSMutableString *r = [NSMutableString string];
    pid_t ownPid = getpid();
    int shown = 0;
    for (uint32_t i = 0; i < count; i++) {
        CGEventTapInformation t = taps[i];
        if (!t.enabled || !(t.eventsOfInterest & CGEventMaskBit(NX_SYSDEFINED)))
            continue;

        NSString *name = [self nameOfProcess:t.tappingProcess];
        if (t.tappingProcess == ownPid)
            name = [name stringByAppendingString:@" (this app)"];

        const char *point = (t.tapPoint == kCGHIDEventTap) ? "HID"
                          : (t.tapPoint == kCGSessionEventTap) ? "session"
                          : "app";
        [r appendFormat:@"%d. %@ (pid %d): %s, %s level\n", ++shown, name, t.tappingProcess,
            (t.options == kCGEventTapOptionListenOnly) ? "listens" : "can block", point];
    }
    free(taps);

    if (shown == 0)
        [r appendString:@"(none)\n"];
    return r;
}

// Human-readable player state, shared by all four players: Music, Spotify,
// Doppler and Swinsian all use the same four-char codes in their sdef.
- (NSString *)descriptionForPlayerState:(NSInteger)state
{
    switch (state) {
        case 'kPSP': return @"playing";
        case 'kPSp': return @"paused";
        case 'kPSS': return @"stopped";
        default:     return [NSString stringWithFormat:@"state %ld", (long)state];
    }
}

// One line per player: whether the volume keys are allowed to target it (the
// tick in the menu), whether it is running, and whether it is playing. The keys
// act on the first ticked player that is playing, falling back to System, so an
// unticked or non-playing player explains "the keys do nothing" just as well as
// a dead event tap.
- (NSString *)playerDiagnosticsLine:(PlayerApplication *)player
                            enabled:(BOOL)enabled
{
    NSMutableString *s = [NSMutableString stringWithString:enabled ? @"targeted" : @"NOT targeted"];

    if (![player isRunning]) {
        [s appendString:@", not running"];
        return s;
    }
    [s appendString:@", running"];

    if (player == spotifast) {
        NSInteger state = [spotifast playerState];
        [s appendFormat:@", %@", [spotifast controlStatus]];
        if ([spotifast playbackDeviceName].length)
            [s appendFormat:@", device: %@", [spotifast playbackDeviceName]];
        if (state)
            [s appendFormat:@", %@", [self descriptionForPlayerState:state]];
        return s;
    }

    // -playerState sends an Apple Event. Only ask when we know it is permitted,
    // so building the report can never stall on, or trigger, a consent prompt.
    if ([player isUnresponsive]) {
        [s appendString:@", not responding to Apple Events"];
    } else {
        OSStatus permission = [self automationPermissionForBundleID:[player bundleIdentifier]];
        if (permission == noErr) {
            [s appendFormat:@", %@", [self descriptionForPlayerState:[player playerState]]];
        } else if (permission == kAutomationCheckTimedOut) {
            [s appendString:@", state unknown (automation permission check did not answer)"];
        } else {
            [s appendString:@", state unknown (automation not granted)"];
        }
    }

    return s;
}

- (NSString *)playerTargetingDiagnostics
{
    NSMutableString *r = [NSMutableString string];
    [r appendFormat:@"Apple Music : %@\n", [self playerDiagnosticsLine:iTunes   enabled:[_iTunesBtn state]   != NSControlStateValueOff]];
    [r appendFormat:@"Spotify     : %@\n", [self playerDiagnosticsLine:spotify  enabled:[_spotifyBtn state]  != NSControlStateValueOff]];
    [r appendFormat:@"Spotifast   : %@\n", [self playerDiagnosticsLine:spotifast enabled:[_spotifastBtn state] != NSControlStateValueOff]];
    [r appendFormat:@"Doppler     : %@\n", [self playerDiagnosticsLine:doppler  enabled:[_dopplerBtn state]  != NSControlStateValueOff]];
    [r appendFormat:@"Swinsian    : %@\n", [self playerDiagnosticsLine:swinsian enabled:[_swinsianBtn state] != NSControlStateValueOff]];
    [r appendFormat:@"System      : %@\n", [systemAudio hasControllableVolume]
        ? @"targeted, volume controllable"
        : @"targeted, macOS cannot change the volume of the output device"];
    return r;
}

- (NSString *)outputLabelForPlayer:(id)player
{
    if (player == spotifast && [spotifast playbackDeviceName].length)
        return [spotifast playbackDeviceName];
    return [systemAudio getDefaultOutputDeviceName];
}

- (NSString *)nameOfPlayer:(id)player
{
    if (player == nil)         return @"none";
    if (player == iTunes)      return @"Apple Music";
    if (player == spotify)     return @"Spotify";
    if (player == doppler)     return @"Doppler";
    if (player == swinsian)    return @"Swinsian";
    if (player == spotifast)   return @"Spotifast";
    if (player == systemAudio) return @"System";
    return @"?";
}

// The last initial volume key press. The volume keys arrive as system-defined
// events; the app counts ⌘ as pressed if the flags stored on the event or the
// keyboard state say so. When the event arrives without the ⌘ bit, "on the
// event" reads "no" while "on the keyboard" reads "yes".
- (NSString *)lastKeyPressDiagnostics
{
    if (_lastKeyPressDate == nil)
        return @"No volume key pressed since Volume Control started.\n";

    NSString *key;
    switch (_lastKeyPressCode) {
        case NX_KEYTYPE_SOUND_UP:   key = @"volume up";   break;
        case NX_KEYTYPE_SOUND_DOWN: key = @"volume down"; break;
        case NX_KEYTYPE_MUTE:       key = @"mute";        break;
        default:                    key = [NSString stringWithFormat:@"key %d", _lastKeyPressCode]; break;
    }

    NSMutableString *r = [NSMutableString string];
    [r appendFormat:@"Key                    : %@, %.0f s ago\n", key, -[_lastKeyPressDate timeIntervalSinceNow]];
    [r appendFormat:@"Command on the event   : %@\n", _lastKeyPressEventCmd    ? @"yes" : @"no"];
    [r appendFormat:@"Command on the keyboard: %@\n", _lastKeyPressKeyboardCmd ? @"yes" : @"no"];
    [r appendFormat:@"Acted on               : %@\n", _lastKeyPressTarget];
    return r;
}

- (NSString *)settingsDiagnostics
{
    NSMutableString *r = [NSMutableString string];
    [r appendFormat:@"Command key inverts app/system : %@\n", [self UseAppleCMDModifier]       ? @"yes" : @"no"];
    [r appendFormat:@"Lock system and player volume  : %@\n", [self LockSystemAndPlayerVolume] ? @"yes" : @"no"];
    [r appendFormat:@"Volume HUD                     : %@\n", [self hideVolumeWindow]          ? @"hidden" : @"shown"];
    [r appendFormat:@"Hidden from status bar         : %@\n", [self hideFromStatusBar]         ? @"yes" : @"no"];
    [r appendFormat:@"Sound feedback                 : %@\n", [self PlaySoundFeedback]         ? @"on" : @"off"];
    [r appendFormat:@"Event tap (UseEventTap)        : %@\n", [self usesEventTap]              ? @"on" : @"off"];
    [r appendFormat:@"Respond to the volume keys     : %@\n", [self respondsToVolumeKeys]      ? @"yes" : @"no (left to macOS)"];
    return r;
}

// Builds the self-documenting plain-text diagnostics report placed on the
// clipboard. Sections are labelled and commented so the user can read it and
// remove anything they prefer not to share before posting.
- (NSString *)diagnosticsReport
{
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    NSString *shortVersion = info[@"CFBundleShortVersionString"] ?: @"?";
    NSString *buildNumber  = info[@"CFBundleVersion"] ?: @"?";
    NSString *osVersion    = [[NSProcessInfo processInfo] operatingSystemVersionString];

    NSMutableString *r = [NSMutableString string];
    [r appendString:@"# Volume Control — diagnostics\n"];
    [r appendString:@"# Plain text. Read it and delete any line you prefer not to share before posting.\n\n"];

    [r appendString:@"## Versions\n"];
    [r appendFormat:@"Volume Control : %@ (build %@)\n", shortVersion, buildNumber];
    [r appendFormat:@"macOS          : %@\n", osVersion];
    [r appendFormat:@"Mac model      : %@\n\n", [self hardwareModel]];

    [r appendString:@"## Permissions\n"];
    [r appendFormat:@"Accessibility (intercept volume keys) : %@%@\n", AXIsProcessTrusted() ? @"granted" : @"NOT granted",
        [self usesEventTap] ? @"" : @" (not required: UseEventTap is off)"];
    [r appendString:@"Automation (control music players):\n"];
    [r appendFormat:@"  Apple Music : %@\n", [self automationStatusForBundleID:@"com.apple.Music"]];
    [r appendFormat:@"  Spotify     : %@\n", [self automationStatusForBundleID:@"com.spotify.client"]];
    [r appendString:@"  Spotifast   : not required (local socket)\n"];
    [r appendFormat:@"  Doppler     : %@\n", [self automationStatusForBundleID:@"co.brushedtype.doppler-macos"]];
    [r appendFormat:@"  Swinsian    : %@\n\n", [self automationStatusForBundleID:@"com.swinsian.Swinsian"]];

    if ([self usesEventTap]) {
    [r appendString:@"## Event tap (keyboard volume keys)\n"];
    [r appendString:@"# The event tap is how Volume Control sees the volume keys at all. If it is\n"];
    [r appendString:@"# not receiving keys, nothing below matters: the keys go straight to macOS.\n"];
    [r appendString:@"# \"Last media key seen by tap\" updates on every volume key press. If it\n"];
    [r appendString:@"# does not, the keys do not reach Volume Control.\n\n"];
    } else {
    [r appendString:@"## Volume keys\n"];
    [r appendString:@"# Volume Control remaps the volume keys to F18-F20 and catches those with hot\n"];
    [r appendString:@"# keys. \"Last volume key received\" updates on every volume key press. If it\n"];
    [r appendString:@"# does not, the keys do not reach Volume Control. \"Mapping applied\" counts\n"];
    [r appendString:@"# how often Volume Control wrote the mapping to a keyboard. More than the\n"];
    [r appendString:@"# number of keyboards means another app or a reconnected keyboard replaced it.\n"];
    [r appendString:@"# \"Keyboards now\" shows each keyboard's mapping at the moment of this report;\n"];
    [r appendString:@"# \"Recent events\" the last 100 events (sleep, wake, mapping, hot keys).\n\n"];
    }
    [r appendString:[self eventTapDiagnostics]];
    [r appendFormat:@"Logi Options+              : %@\n", [self isLogiOptionsRunning] ? @"running" : @"not running"];
    [r appendString:@"\n"];

    [r appendString:@"## Apps that intercept system keys\n"];
    [r appendString:@"# System keys are the volume, brightness and media keys. Each app below\n"];
    [r appendString:@"# sees every system key press, in the order macOS lists them; which keys it\n"];
    [r appendString:@"# acts on depends on the app's settings. \"can block\" = it can stop a key\n"];
    [r appendString:@"# from reaching the apps after it; \"listens\" = it only watches.\n"];
    if ([self usesEventTap])
        [r appendString:@"# An app that can block, listed before Volume Control, may take the volume keys away.\n\n"];
    else {
        [r appendString:@"# While Volume Control runs, macOS turns the volume keys of a keyboard into\n"];
        [r appendString:@"# F18-F20 before any app sees them. Volume keys that an app such as Logi\n"];
        [r appendString:@"# Options+ posts stay volume keys: these apps receive them, Volume Control\n"];
        [r appendString:@"# does not.\n\n"];
    }
    [r appendString:[self volumeKeyTapsDiagnostics]];
    [r appendString:@"\n"];

    [r appendString:@"## Control display volume\n"];
    [r appendString:@"# When on, the volume keys change the volume of a display through the\n"];
    [r appendString:@"# third-party app BetterDisplay or Lunar when the system volume is the\n"];
    [r appendString:@"# target and macOS cannot change the volume of the output device.\n"];
    [r appendString:@"# \"Controlled display\" is the display that plays the audio output, as\n"];
    [r appendString:@"# the selected app knows it; the volume keys change its volume.\n\n"];
    [r appendString:[self controlDisplayVolumeDiagnostics]];
    [r appendString:@"\n"];

    if ([self usesEventTap]) {
    [r appendString:@"## Stay ahead of other apps\n"];
    [r appendString:@"# When on, Volume Control reconnects to the keyboard whenever another app\n"];
    [r appendString:@"# that can block system keys is listed before it. Re-creations a few seconds\n"];
    [r appendString:@"# apart mean the other app moves itself back in front as well.\n\n"];
    [r appendString:[self stayAheadDiagnostics]];
    [r appendString:@"\n"];
    }

    [r appendString:@"## Players targeted by the volume keys\n"];
    [r appendString:@"# \"targeted\" = ticked in the Volume Control menu. The keys act on the first\n"];
    [r appendString:@"# targeted player that is playing; if none is, they act on System.\n\n"];
    [r appendString:[self playerTargetingDiagnostics]];
    [r appendString:@"\n"];

    [r appendString:@"## Settings\n\n"];
    [r appendString:[self settingsDiagnostics]];
    [r appendString:@"\n"];

    [r appendString:@"## Last volume key press\n"];
    [r appendString:@"# To check the Command key: press Command + volume up, then create this report.\n\n"];
    [r appendString:[self lastKeyPressDiagnostics]];
    [r appendString:@"\n"];

    [r appendString:@"## Audio output devices\n"];
    [r appendString:@"# Each device below lists the volume controls (\"knobs\") that macOS can\n"];
    [r appendString:@"# change directly. \"master\" is one volume for all channels; \"per-channel\"\n"];
    [r appendString:@"# means separate volumes for the left and right channels. If a device\n"];
    [r appendString:@"# shows \"no\" on every line, macOS cannot change its volume. Volume Control\n"];
    [r appendString:@"# can still change the volume of a display if the menu option \"Control\n"];
    [r appendString:@"# display volume\" is on: it then uses the third-party app BetterDisplay or\n"];
    [r appendString:@"# Lunar. If neither macOS nor a third-party app can change the volume,\n"];
    if ([self usesEventTap]) {
        [r appendString:@"# Volume Control passes the volume keys on to macOS, so that other apps\n"];
        [r appendString:@"# can act on them.\n\n"];
    } else {
        [r appendString:@"# the volume keys do nothing.\n\n"];
    }
    [r appendString:[SystemApplication outputDevicesDiagnostics]];

    // Collapse the trailing blank line left by the per-device blocks into a
    // single newline.
    while ([r hasSuffix:@"\n"]) {
        [r deleteCharactersInRange:NSMakeRange(r.length - 1, 1)];
    }
    [r appendString:@"\n"];

    return r;
}

// The GitHub issues URL as a clickable link, for use as an NSAlert accessory
// view.
- (NSView *)diagnosticsLinkField
{
    return [self linkFieldWithURL:kGitHubIssuesURL];
}

// A clickable link for a dialog's accessory view.
- (NSView *)linkFieldWithURL:(NSString *)url
{
    return [[LinkButton alloc] initWithURL:url title:url font:[NSFont systemFontOfSize:[NSFont smallSystemFontSize]]];
}

- (IBAction)copyDiagnostics:(id)sender
{
    activateVolumeControl();

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Copy Diagnostics";
    alert.informativeText = @"Volume Control will copy a diagnostics report to your clipboard, "
                            @"replacing its current contents.\n\n"
                            @"Nothing is sent over the Internet — it is plain text you can read and "
                            @"edit before sharing, for example when opening a GitHub issue:";
    alert.accessoryView = [self diagnosticsLinkField];
    [alert addButtonWithTitle:@"Copy to Clipboard"]; // NSAlertFirstButtonReturn (default)
    [alert addButtonWithTitle:@"Cancel"];

    if ([alert runModal] != NSAlertFirstButtonReturn) {
        return;
    }

    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
    [pasteboard setString:[self diagnosticsReport] forType:NSPasteboardTypeString];

    NSAlert *done = [[NSAlert alloc] init];
    done.messageText = @"Diagnostics Copied";
    done.informativeText = @"The report is on your clipboard. Paste it into your GitHub issue.";
    [done addButtonWithTitle:@"Visit GitHub Issues Page"]; // NSAlertFirstButtonReturn
    [done addButtonWithTitle:@"Done"];

    if ([done runModal] == NSAlertFirstButtonReturn) {
        [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:kGitHubIssuesURL]];
    }
}

- (void) receiveWakeNote: (NSNotification*) note
{
	NSLog(@"Received WakeNote: %@", [note name]);
	[self setTapping:[self Tapping]];
}

- (void)resetCurrentPlayer:(NSTimer*)theTimer
{
	// Keep memory of the current player until this timeout is reached
	// After the timeout, it is forced to check again what the current player is
	[checkPlayerTimer invalidate];
	checkPlayerTimer = nil;
	currentPlayer = nil;
}

- (id)runningPlayer
{
	if (currentPlayer == spotifast && (![spotifast isRunning] || [spotifast isUnresponsive]))
		[self resetCurrentPlayer:nil];
	if(currentPlayer)
		return currentPlayer;

	checkPlayerTimer = [NSTimer timerWithTimeInterval:checkPlayerTimeout target:self selector:@selector(resetCurrentPlayer:) userInfo:nil repeats:NO];
	[[NSRunLoop mainRunLoop] addTimer:checkPlayerTimer forMode:NSRunLoopCommonModes];

	if(_AppleCMDModifierPressed == _UseAppleCMDModifier)
	{
		if([_iTunesBtn state] && [iTunes isRunning] && [iTunes playerState] == iTunesEPlSPlaying)
		{
			currentPlayer = iTunes;
		}
		else if([_spotifyBtn state] && [spotify isRunning] && (SpotifyEPlS)[spotify playerState] == SpotifyEPlSPlaying)
		{
			currentPlayer = spotify;
		}
		else if([_spotifastBtn state] && [spotifast isRunning] && [spotifast playerState] == SpotifyEPlSPlaying)
		{
			currentPlayer = spotifast;
		}
		else if([_dopplerBtn state] && [doppler isRunning] && (DopplerEPlS)[doppler playerState] == DopplerEPlSPlaying)
		{
			currentPlayer = doppler;
		}
		else if([_swinsianBtn state] && [swinsian isRunning] && (SwinsianPlayerState)[swinsian playerState] == SwinsianPlayerStatePlaying)
		{
			currentPlayer = swinsian;
		}
		else
		{
			// The System check mark only shows whether the output device has a
			// software volume control (see -setSystemVolume:). It must not decide
			// the target: without it, a key pressed while no player plays found no
			// target and was dropped instead of being passed on to macOS.
			currentPlayer = systemAudio;
		}
	}
	else
		currentPlayer = systemAudio;

	// A display whose volume BetterDisplay or Lunar controls takes the place of the
	// system volume, which Volume Control cannot change on such a display.
	if (currentPlayer == systemAudio) {
		DisplayVolumeTarget *display = [self displayVolumeTarget];
		if (display)
			currentPlayer = display;
	}

	return currentPlayer;
}

- (void)setVolumeUp:(bool)increase
{
	id runningPlayerPtr = [self runningPlayer];

	// A display's volume is read from BetterDisplay or Lunar before each key press, as
	// a player's is; the answer arrives asynchronously, so step in its
	// completion. During a ramp no read happens: the step starts from the
	// value just set, as for players. No answer: ignore the key press.
	if ([runningPlayerPtr isKindOfClass:[DisplayVolumeTarget class]] &&
	    self->volumeRampTimer == nil && !_displayVolumeJustRead) {
		[(DisplayVolumeTarget *)runningPlayerPtr refreshVolume:^(BOOL ok) {
			if (!ok)
				return;
			self->_displayVolumeJustRead = YES;
			[self setVolumeUp:increase];
			self->_displayVolumeJustRead = NO;
		}];
		return;
	}

	if (runningPlayerPtr != nil)
	{
        // During a ramp (key held) use the locally-cached doubleVolume for
        // PlayerApplication instances to avoid a blocking ScriptingBridge round-trip
        // on every tick.  The cache is always current because setCurrentVolume:
        // updates it synchronously, and the ramp cannot start before at least one
        // write has been issued (the initial key-down press calls setVolumeUp: once
        // before the timer starts).
        // SystemApplication reads CoreAudio in-process (no IPC), so it is fast
        // enough to use currentVolume directly — and it has no doubleVolume cache.
        double volume = (self->volumeRampTimer != nil && [runningPlayerPtr isKindOfClass:[PlayerApplication class]])
                      ? [(PlayerApplication *)runningPlayerPtr doubleVolume]
                      : [runningPlayerPtr currentVolume];

        // A timed-out read returns 0, not the player's volume. Stepping from
        // it would send the player 0 + increment once it answers again, so
        // ignore the key press. During a ramp no read happens, and the flag
        // still holds the result of the read made by the initial key press.
        if ([runningPlayerPtr isKindOfClass:[PlayerApplication class]] &&
            [(PlayerApplication *)runningPlayerPtr volumeReadTimedOut])
            return;

#ifdef DEBUG
        double dbgPrevVolume = volume; // internal belief before this step
#endif

		if([runningPlayerPtr oldVolume]<0) // if it was not mute
		{
			//volume=[musicProgramPnt soundVolume]+_volumeInc*(increase?1:-1);
			volume += (increase?1:-1)*(_fineStepKeyHeld ? increment/4.0 : increment);
		}
		else // if it was mute
		{
			// [volumeImageLayer setContents:imgVolOn];  // restore the image of the speaker from mute speaker
			volume=[runningPlayerPtr oldVolume];
			[runningPlayerPtr setOldVolume:-1];  // this says that it is not mute
		}
		if (volume<0) volume=0;
		if (volume>100) volume=100;

		if (runningPlayerPtr == spotifast) {
			[spotifast setCurrentVolume:volume];
			if ([spotifast volumeReadTimedOut])
				return;
		}
        
        OSDGraphic image = 0;
        NSInteger numFullBlks = 0;
        NSInteger numQrtsBlks = 0;
        
        if (@available(macOS 16.0, *)) {
            // On Tahoe, show the new popover HUD anchored to the status item.
        } else {
            image = (volume > 0)? OSDGraphicSpeaker : OSDGraphicSpeakerMute;
            numFullBlks = floor(volume/6.25);
            numQrtsBlks = round((volume-(double)numFullBlks*6.25)/1.5625);
        }

		//NSLog(@"%d %d",(int)numFullBlks,(int)numQrtsBlks);

        if(!_hideVolumeWindow)
        {
            if (@available(macOS 16.0, *)) {
                // On Tahoe, show the new popover HUD anchored to the status item.
                [[TahoeVolumeHUD sharedManager] showHUDWithVolume:volume usingMusicPlayer:runningPlayerPtr andLabel:[self outputLabelForPlayer:runningPlayerPtr] anchoredToStatusButton:([self hideFromStatusBar] ? nil : self.statusBar.button)];
            } else {
                if(image) {
                    id osdMgr = [self->OSDManager sharedManager];
                    if (osdMgr) {
                        [osdMgr showImage:image onDisplayID:CGSMainDisplayID() priority:OSDPriorityDefault msecUntilFade:1000 filledChiclets:(unsigned int)(round(((numFullBlks*4+numQrtsBlks)*1.5625)*100)) totalChiclets:(unsigned int)10000 locked:NO];
                    }
                }
            }
        }

#ifdef DEBUG
        NSLog(@"[VC] step  internal=%.2f  →  target=%.2f  (HUD: %@)",
              dbgPrevVolume,
              volume,
              _hideVolumeWindow ? @"hidden" : [NSString stringWithFormat:@"%.2f", volume]);
#endif

		if (runningPlayerPtr != spotifast)
			[runningPlayerPtr setCurrentVolume:volume];
		if (_LockSystemAndPlayerVolume && runningPlayerPtr != systemAudio) {
			[systemAudio setCurrentVolume:volume];
		}

		if(self->volumeRampTimer == nil)
			[self emitAcousticFeedback];

		if( runningPlayerPtr == iTunes)
			[self setItunesVolume:volume];
		else if( runningPlayerPtr == spotify)
			[self setSpotifyVolume:volume];
		else if (runningPlayerPtr == doppler)
			[self setDopplerVolume:volume];
		else if (runningPlayerPtr == swinsian)
			[self setSwinsianVolume:volume];
		else if (runningPlayerPtr == spotifast)
			[self setSpotifastVolume:volume];

		if(_LockSystemAndPlayerVolume || runningPlayerPtr == systemAudio)
			[self setSystemVolume:volume];

		[self refreshVolumeBar:(int)volume];
	}
}

- (void) setItunesVolume:(NSInteger)volume
{
	if (volume == -1)
		[[self iTunesPerc] setHidden:YES];
	else
	{
		[[self iTunesPerc] setHidden:NO];
		[[self iTunesPerc] setStringValue:[NSString stringWithFormat:@"(%d%%)",(int)volume]];
	}
}

- (void) setSpotifyVolume:(NSInteger)volume
{
	if (volume == -1)
		[[self spotifyPerc] setHidden:YES];
	else
	{
		[[self spotifyPerc] setHidden:NO];
		[[self spotifyPerc] setStringValue:[NSString stringWithFormat:@"(%d%%)",(int)volume]];
	}
}

- (void) setDopplerVolume:(NSInteger)volume
{
	if (volume == -1)
		[[self dopplerPerc] setHidden:YES];
	else
	{
		[[self dopplerPerc] setHidden:NO];
		[[self dopplerPerc] setStringValue:[NSString stringWithFormat:@"(%d%%)",(int)volume]];
	}
}

- (void) setSwinsianVolume:(NSInteger)volume
{
	if (volume == -1)
		[[self swinsianPerc] setHidden:YES];
	else
	{
		[[self swinsianPerc] setHidden:NO];
		[[self swinsianPerc] setStringValue:[NSString stringWithFormat:@"(%d%%)",(int)volume]];
	}
}

// The System line in the menu when the output device has no software volume
// control: the display's volume through BetterDisplay or Lunar if available, else n/a.
- (DisplayVolumeTarget *)menuDisplayTarget
{
	if (![self ControlDisplayVolume] || !_displayTarget || ![[self displayApp] isRunning])
		return nil;
	NSString *uid = [systemAudio getDefaultOutputDeviceUID];
	return (uid && [uid isEqualToString:_displayTargetDeviceUID]) ? _displayTarget : nil;
}

- (void)showUncontrollableSystemPercentage
{
	DisplayVolumeTarget *display = [self menuDisplayTarget];
	BOOL readable = display && display.lastReadOK;
	[[self systemBtn] setState:readable ? NSControlStateValueOn : NSControlStateValueOff];
	[[self systemPerc] setStringValue:readable ? [NSString stringWithFormat:@"(%d%%)", (int)round(display.currentVolume)] : @"(n/a)"];
}

// Reads the display's volume for the menu; the System line updates when
// BetterDisplay or Lunar answers.
- (void)refreshMenuDisplayVolume
{
	DisplayVolumeTarget *display = [self menuDisplayTarget];
	if (!display || [systemAudio hasControllableVolume])
		return;
	[display refreshVolume:^(BOOL ok) {
		if (![self->systemAudio hasControllableVolume])
			[self showUncontrollableSystemPercentage];
	}];
}

- (void) setSpotifastVolume:(NSInteger)volume
{
	if (volume == -1)
		[[self spotifastPerc] setHidden:YES];
	else
	{
		[[self spotifastPerc] setHidden:NO];
		[[self spotifastPerc] setStringValue:[NSString stringWithFormat:@"(%d%%)",(int)volume]];
	}
}

- (void) setSystemVolume:(NSInteger)volume
{
	if (volume == -1)
	{
		[[self systemPerc] setHidden:YES];
		return;
	}

	BOOL controllable = [systemAudio hasControllableVolume];

	// Reflect availability in the System check mark: unchecked when the output
	// device exposes no controllable volume, so the menu doesn't imply we can
	// change a volume we can't. The item stays disabled either way.
	[[self systemBtn] setState:controllable ? NSControlStateValueOn : NSControlStateValueOff];

	[[self systemPerc] setHidden:NO];
	if (controllable)
		[[self systemPerc] setStringValue:[NSString stringWithFormat:@"(%d%%)",(int)volume]];
	else
		[self showUncontrollableSystemPercentage];
}

// Shows "(n/a)" in the player's menu field when its last volume read
// timed out. Returns YES if it did.
- (BOOL) showNotAvailableForPlayer:(PlayerApplication*)player inField:(NSTextField*)field
{
	if (![player volumeReadTimedOut])
		return NO;
	[field setHidden:NO];
	[field setStringValue:@"(n/a)"];
	return YES;
}

- (void) updatePercentages
{
	if([iTunes isRunning]) {
		double volume = [iTunes currentVolume];
		if (![self showNotAvailableForPlayer:iTunes inField:[self iTunesPerc]])
			[self setItunesVolume:volume];
	} else
		[self setItunesVolume:-1];

	if([spotify isRunning]) {
		double volume = [spotify currentVolume];
		if (![self showNotAvailableForPlayer:spotify inField:[self spotifyPerc]])
			[self setSpotifyVolume:volume];
	} else
		[self setSpotifyVolume:-1];

	if ([doppler isRunning]) {
		double volume = [doppler currentVolume];
		if (![self showNotAvailableForPlayer:doppler inField:[self dopplerPerc]])
			[self setDopplerVolume:volume];
	} else
		[self setDopplerVolume:-1];

	if ([swinsian isRunning]) {
		double volume = [swinsian currentVolume];
		if (![self showNotAvailableForPlayer:swinsian inField:[self swinsianPerc]])
			[self setSwinsianVolume:volume];
	} else
		[self setSwinsianVolume:-1];

	if ([spotifast isRunning]) {
		double volume = [spotifast currentVolume];
		if (![self showNotAvailableForPlayer:spotifast inField:[self spotifastPerc]])
			[self setSpotifastVolume:volume];
	} else
		[self setSpotifastVolume:-1];

	[self setSystemVolume:[systemAudio currentVolume]];
}

- (void) refreshVolumeBar:(NSInteger)volume
{
	NSInteger doubleFullRectangles = (NSInteger)round(32.0f * volume / 100.0f);
	NSInteger fullRectangles=doubleFullRectangles>>1;

	[CATransaction begin];
	[CATransaction setAnimationDuration: 0.0];
	[CATransaction setDisableActions: TRUE];

	if(volume==0)
	{
		[volumeImageLayer setContents:imgVolOff];
	}
	else
	{
		[volumeImageLayer setContents:imgVolOn];
	}

	CGRect frame;

	for(NSInteger i=0; i<fullRectangles; i++)
	{
		frame = [volumeBar[i] frame];
		frame.size.width=9;
		[volumeBar[i] setFrame:frame];

		[volumeBar[i] setHidden:NO];
	}
	for(NSInteger i=fullRectangles; i<16; i++)
	{
		frame = [volumeBar[i] frame];
		frame.size.width=9;
		[volumeBar[i] setFrame:frame];

		[volumeBar[i] setHidden:YES];
	}

	if(fullRectangles*2 != doubleFullRectangles)
	{

		frame = [volumeBar[fullRectangles] frame];
		frame.size.width=5;

		[volumeBar[fullRectangles] setFrame:frame];
		[volumeBar[fullRectangles] setHidden:NO];
	}

	[CATransaction commit];
}


#pragma mark - Hide From Status Bar

- (IBAction)toggleHideFromStatusBar:(id)sender
{
	[self setHideFromStatusBar:![self hideFromStatusBar]];
	if ([self hideFromStatusBar])
		[self showHideFromStatusBarHintPopover];
}

- (void)setHideFromStatusBar:(bool)want_hide
{
	// NSLog(@"Will it hide: %d",want_hide);

	_hideFromStatusBar=want_hide;

	NSMenuItem* menuItem=[_statusMenu itemWithTag:HIDE_FROM_STATUS_BAR_ID];
	[menuItem setState:[self hideFromStatusBar]];

	[preferences setBool:want_hide forKey:@"hideFromStatusBarPreference"];
	[preferences synchronize];
    
    if(want_hide){
        // Pre-create the popover so it's ready when we need to show it
        if (! _hideFromStatusBarHintPopover)
        {
            CGRect popoverRect = (CGRect) {
                .size.width = 250,
                .size.height = 63
            };

            _hideFromStatusBarHintLabel = [[NSTextField alloc] initWithFrame:CGRectInset(popoverRect, 10, 10)];
            [_hideFromStatusBarHintLabel setFont:[NSFont systemFontOfSize:[NSFont smallSystemFontSize]]];
            [_hideFromStatusBarHintLabel setEditable:false];
            [_hideFromStatusBarHintLabel setSelectable:false];
            [_hideFromStatusBarHintLabel setBezeled:false];
            [_hideFromStatusBarHintLabel setBackgroundColor:[NSColor clearColor]];
            [_hideFromStatusBarHintLabel setAlignment:NSTextAlignmentCenter];

            _hintView = [[NSView alloc] initWithFrame:popoverRect];
            [_hintView addSubview:_hideFromStatusBarHintLabel];

            _hintVC = [[NSViewController alloc] init];
            [_hintVC setView:_hintView];

            _hideFromStatusBarHintPopover = [[NSPopover alloc] init];
            [_hideFromStatusBarHintPopover setContentViewController:_hintVC];
        }
    }

	if(want_hide && self.statusBar.isVisible)
	{
		if (![_statusBarHideTimer isValid] )
		{
			// NSLog(@"Start new timers");
			[self setHideFromStatusBarHintLabelWithSeconds:statusBarHideDelay];
			_statusBarHideTimer = [NSTimer timerWithTimeInterval:statusBarHideDelay target:self selector:@selector(doHideFromStatusBar:) userInfo:nil repeats:NO];
			[[NSRunLoop mainRunLoop] addTimer:_statusBarHideTimer forMode:NSRunLoopCommonModes];
			_hideFromStatusBarHintPopoverUpdateTimer = [NSTimer timerWithTimeInterval:0.1 target:self selector:@selector(updateHideFromStatusBarHintPopover:) userInfo:nil repeats:YES];
			[[NSRunLoop mainRunLoop] addTimer:_hideFromStatusBarHintPopoverUpdateTimer forMode:NSRunLoopCommonModes];
		}
	}
	else
	{
		// NSLog(@"INVALIDATE TIMERS");
		[_hideFromStatusBarHintPopover close];
		[_statusBarHideTimer invalidate];
		_statusBarHideTimer = nil;
		[_hideFromStatusBarHintPopoverUpdateTimer invalidate];
		_hideFromStatusBarHintPopoverUpdateTimer = nil;
	}
}

-(void)hideStatusBarItem {
	if (self.statusBar) {
		self.statusBar.visible = NO;
		// Force the underlying NSStatusBarWindow out of visibility too. Setting
		// visible=NO alone removes the item from the menu bar composite but leaves
		// button.window.isVisible == YES, which would otherwise mislead anchoring
		// code (e.g. the Tahoe HUD) into using a stale cached frame.
		[self.statusBar.button.window orderOut:nil];
		// self.statusBar.length = 0; // collapses to zero width, however, some space remains allocated by macOS
	}
}

- (void)showStatusBarItem {
	if (self.statusBar) {
		self.statusBar.visible = YES;
		[self.statusBar.button.window orderFront:nil];
		// self.statusBar.length = NSSquareStatusItemLength;
	}
}

- (void)doHideFromStatusBar:(NSTimer*)aTimer
{
	// NSLog(@"doHideFromStatusBar");
	[_hideFromStatusBarHintPopoverUpdateTimer invalidate];
	_hideFromStatusBarHintPopoverUpdateTimer = nil;

	[_statusBarHideTimer invalidate];
	_statusBarHideTimer = nil;

	[_hideFromStatusBarHintPopover close];
	[self hideStatusBarItem];
	[self setHideFromStatusBar:true];
}

- (void)showHideFromStatusBarHintPopover
{
	if ([_hideFromStatusBarHintPopover isShown]) return;

	// NSLog(@"Will show popover");

	NSStatusBarButton *statusBarButton = [[self statusBar] button];
	[_hideFromStatusBarHintPopover showRelativeToRect:[statusBarButton bounds] ofView:statusBarButton preferredEdge:NSMinYEdge];
}

- (void)updateHideFromStatusBarHintPopover:(NSTimer*)aTimer
{
	NSDate *now = [NSDate date];
	NSTimeInterval remaining = [[_statusBarHideTimer fireDate] timeIntervalSinceDate:now];
	NSUInteger rounded = (NSUInteger)ceil(remaining);
	[self setHideFromStatusBarHintLabelWithSeconds:rounded];
	// NSLog(@"Timer remaining: %lu s", (unsigned long)rounded);
}

- (void)setHideFromStatusBarHintLabelWithSeconds:(NSUInteger)seconds
{
	[_hideFromStatusBarHintLabel setStringValue:[NSString stringWithFormat:@"Volume Control will hide after %ld seconds. Launch the app again to make the icon reappear in the menu bar.",seconds]];
}

#pragma mark - Music players

- (IBAction)toggleMusicPlayer:(id)sender
{
	if (sender == _iTunesBtn) {
		[preferences setBool:[sender state] forKey:@"iTunesControl"];
	}
	else if (sender == _spotifyBtn)
	{
		[preferences setBool:[sender state] forKey:@"spotifyControl"];
	}
	else if (sender == _dopplerBtn)
	{
		[preferences setBool:[sender state] forKey:@"dopplerControl"];
	}
	else if (sender == _swinsianBtn)
	{
		[preferences setBool:[sender state] forKey:@"swinsianControl"];
	}

	else if (sender == _spotifastBtn)
	{
		[preferences setBool:[sender state] forKey:@"spotifastControl"];
		[spotifast setEnabled:[sender state] != NSControlStateValueOff];
		[self resetCurrentPlayer:nil];
	}

	[preferences synchronize];
}

#pragma mark - NSMenuDelegate

- (IBAction)toggleHideVolumeWindow:(id)sender
{
	[self setHideVolumeWindow:![self hideVolumeWindow]];
}

- (void)setHideVolumeWindow:(bool)enabled
{
	_hideVolumeWindow=enabled;

	NSMenuItem* menuItem=[_statusMenu itemWithTag:HIDE_VOLUME_WINDOW_ID];
	[menuItem setState:[self hideVolumeWindow]];

	[preferences setBool:enabled forKey:@"hideVolumeWindowPreference"];
	[preferences synchronize];
}

- (void)menuWillOpen:(NSMenu *)menu
{
	[self updatePercentages];
	[self updateControlDisplayVolumeMenuItem];
	[self updateKeyboardShortcutsMenuItem];
	[self refreshMenuDisplayVolume];

	if(!_Tapping)
	{
		updateSystemVolumeTimer = [NSTimer timerWithTimeInterval:updateSystemVolumeInterval target:self selector:@selector(updateSystemVolume:) userInfo:nil repeats:YES];
		[[NSRunLoop mainRunLoop] addTimer:updateSystemVolumeTimer forMode:NSRunLoopCommonModes];
	}

	[_hideFromStatusBarHintPopover close];
	menuIsVisible=true;
}

- (void)menuDidClose:(NSMenu *)menu
{
	menuIsVisible=false;
	if([[self statusBar] isVisible] && [self hideFromStatusBar])
	{
		[self showHideFromStatusBarHintPopover];
	}

	// Remove timer used to update volume bar status in the menu bar
	if(updateSystemVolumeTimer)
	{
		[updateSystemVolumeTimer invalidate];
		updateSystemVolumeTimer = nil;
	}
}

#pragma mark - TahoeVolumeHUDDelegate

- (void)hud:(TahoeVolumeHUD *)hud didChangeVolume:(double)volume forPlayer:(PlayerApplication*)controlledPlayer{
    // This method is called every time the user drags the slider in the HUD.
    // The received 'volume' is a value between 0.0 and 1.0.

    // 1. Convert the 0.0-1.0 scale to the 0-100 scale our app uses.
    double volumePercent = volume * 100.0;

    // 2. Get the currently active player, just like we do for the volume keys.
    id runningPlayerPtr = controlledPlayer;

    if (runningPlayerPtr != nil) {
        // 3. Set the volume for the active player.
        [runningPlayerPtr setCurrentVolume:volumePercent];
        if (runningPlayerPtr == spotifast && [spotifast volumeReadTimedOut])
            return;
        [self updateHUDVolume:volumePercent forPlayer:runningPlayerPtr];
    }
}

- (void)updateHUDVolume:(double)volumePercent forPlayer:(id)runningPlayerPtr {
    // 4. If volume is locked, also set the system volume.
    if (_LockSystemAndPlayerVolume && runningPlayerPtr != systemAudio) {
        [systemAudio setCurrentVolume:volumePercent];
    }

    // 5. Update the percentage labels in the status menu to reflect the change in real-time.
    if (runningPlayerPtr == iTunes) {
        [self setItunesVolume:volumePercent];
    } else if (runningPlayerPtr == spotify) {
        [self setSpotifyVolume:volumePercent];
    } else if (runningPlayerPtr == doppler) {
        [self setDopplerVolume:volumePercent];
    } else if (runningPlayerPtr == swinsian) {
        [self setSwinsianVolume:volumePercent];
    } else if (runningPlayerPtr == spotifast) {
        [self setSpotifastVolume:volumePercent];
    }

    if (_LockSystemAndPlayerVolume || runningPlayerPtr == systemAudio) {
        [self setSystemVolume:volumePercent];
    }
}

- (void)didChangeVolumeFinal:(TahoeVolumeHUD *)hud {
    [spotifast flushVolume];
    // The slider has been released; apply its final value before feedback.
    [self emitAcousticFeedback];
}


#pragma mark - Sparkle Delegates

// This is the Objective-C equivalent of the Swift property 'supportsGentleScheduledUpdateReminders'
// This is the correct way to opt-in and remove the warning.
- (BOOL)supportsGentleScheduledUpdateReminders {
	return YES;
}

@end
