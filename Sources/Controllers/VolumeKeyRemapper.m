//
//  VolumeKeyRemapper.m
//  Volume Control
//

#import "VolumeKeyRemapper.h"
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/hid/IOHIDProperties.h>
#import <IOKit/hidsystem/ev_keymap.h>
#import <IOKit/hidsystem/IOHIDEventSystemClient.h>
#import <IOKit/hidsystem/IOHIDServiceClient.h>

// HID usages, as (page << 32) | usage. Consumer page 0x0C: Volume Increment
// 0xE9, Volume Decrement 0xEA, Mute 0xE2. Keyboard page 0x07: F18 0x6D,
// F19 0x6E, F20 0x6F.
#define HID_USAGE(page, usage) ((((uint64_t)(page)) << 32) | (uint64_t)(usage))

typedef struct {
    uint64_t src;      // the volume key
    uint64_t dst;      // the function key it becomes
    UInt32   virtualKey;
    int      nxKeyCode;
} VolumeKeyMapping;

static const VolumeKeyMapping kMappings[] = {
    { HID_USAGE(0x0C, 0xE9), HID_USAGE(0x07, 0x6F), kVK_F20, NX_KEYTYPE_SOUND_UP   },
    { HID_USAGE(0x0C, 0xEA), HID_USAGE(0x07, 0x6E), kVK_F19, NX_KEYTYPE_SOUND_DOWN },
    { HID_USAGE(0x0C, 0xE2), HID_USAGE(0x07, 0x6D), kVK_F18, NX_KEYTYPE_MUTE       },
};
static const int kMappingCount = sizeof(kMappings) / sizeof(kMappings[0]);

// Command, Shift, Option, Control: every combination gets its own hot key.
static const int kModifierCombinations = 16;

static const OSType kHotKeySignature = 'VCvk';

// Hot key IDs from this value on are the user's shortcuts; below it, the
// remapped volume keys.
static const UInt32 kShortcutHotKeyBase = 1000;

// The mapping is checked, and written where an entry is missing, only on
// events: start, a HID service appearing, wake, the session becoming active,
// an app launching or quitting (another app that sets UserKeyMapping replaces
// the whole list, which drops our entries), and -check, which AppDelegate
// calls when its menu or the Keyboard Shortcuts window opens. macOS sends no
// notification when a running app changes UserKeyMapping.

// An app may write its mapping a moment after it starts: check again then.
static const NSTimeInterval kCheckAfterAppLaunchDelay = 2.0;

static char kRunningApplicationsContext;

// Events kept for the diagnostics report.
static const NSUInteger kHistoryLength = 100;

static NSString *const kSrcKey = @kIOHIDKeyboardModifierMappingSrcKey;
static NSString *const kDstKey = @kIOHIDKeyboardModifierMappingDstKey;

static NSHashTable<VolumeKeyRemapper *> *gRunningRemappers;

@interface VolumeKeyRemapper ()
{
    IOHIDEventSystemClientRef _client;
    EventHotKeyRef _hotKeys[kMappingCount * kModifierCombinations];
    EventHotKeyRef _shortcutHotKeys[kMappingCount];   // index as kMappings
    BOOL _shortcutRegistered[kMappingCount];
    EventHandlerRef _hotKeyHandler;
    IONotificationPortRef _notifyPort;
    io_iterator_t _serviceIterator;
    NSTimer *_repeatTimer;
    BOOL _sessionActive;

    // For the diagnostics report.
    int _hotKeysRegistered;
    int _servicesMapped;
    NSArray<NSString *> *_conflicts;   // signs of another app catching the volume keys
    NSArray<NSString *> *_errors;      // mappings macOS did not accept
    NSDate *_lastKeyDate;
    NSMutableArray<NSString *> *_history;   // last kHistoryLength events, oldest first
    NSUInteger _mappingsReapplied;
    NSUInteger _servicesAppeared;   // counted for one line in the history, see -noteServicesAppeared:
    NSString *_burstLine;           // the history line of the current burst
}
- (void)handleHotKeyEvent:(EventRef)event;
- (void)applyMappings;
- (void)noteServicesAppeared:(NSUInteger)count;
- (void)record:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
@end

static OSStatus hotKeyEventHandler(EventHandlerCallRef next, EventRef event, void *userData)
{
    [(__bridge VolumeKeyRemapper *)userData handleHotKeyEvent:event];
    return noErr;
}

static void serviceMatched(void *refcon, io_iterator_t iterator)
{
    // Drain the iterator to re-arm the notification.
    io_object_t service;
    NSUInteger count = 0;
    while ((service = IOIteratorNext(iterator))) {
        IOObjectRelease(service);
        count++;
    }

    // The HID service client for a new keyboard can appear a moment after
    // its IOKit service; apply the mapping now and once more shortly after.
    VolumeKeyRemapper *remapper = (__bridge VolumeKeyRemapper *)refcon;
    [remapper noteServicesAppeared:count];
    [remapper applyMappings];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [remapper applyMappings];
    });
}

static BOOL isOurSrc(uint64_t usage)
{
    for (int m = 0; m < kMappingCount; m++)
        if (kMappings[m].src == usage)
            return YES;
    return NO;
}

static BOOL isOurDst(uint64_t usage)
{
    for (int m = 0; m < kMappingCount; m++)
        if (kMappings[m].dst == usage)
            return YES;
    return NO;
}

// "F18" for keyboard-page usages 0x68-0x73 (F13-F24), else the usage in hex.
static NSString *usageName(uint64_t usage)
{
    if ((usage >> 32) == 0x07 && (usage & 0xFFFFFFFF) >= 0x68 && (usage & 0xFFFFFFFF) <= 0x73)
        return [NSString stringWithFormat:@"F%llu", (usage & 0xFFFFFFFF) - 0x68 + 13];
    return [NSString stringWithFormat:@"0x%llX", usage];
}

static BOOL entryIs(NSDictionary *entry, uint64_t src, uint64_t dst)
{
    return [entry[kSrcKey] unsignedLongLongValue] == src && [entry[kDstKey] unsignedLongLongValue] == dst;
}

@implementation VolumeKeyRemapper

- (instancetype)init
{
    if ((self = [super init])) {
        _sessionActive = YES;
        _remapsVolumeKeys = YES;
        _shortcuts = @{};
        _history = [NSMutableArray array];
        NSNotificationCenter *nc = [[NSWorkspace sharedWorkspace] notificationCenter];
        [nc addObserver:self selector:@selector(willSleep:)
                   name:NSWorkspaceWillSleepNotification object:nil];
        [nc addObserver:self selector:@selector(didWake:)
                   name:NSWorkspaceDidWakeNotification object:nil];
        [nc addObserver:self selector:@selector(screensDidSleep:)
                   name:NSWorkspaceScreensDidSleepNotification object:nil];
        [nc addObserver:self selector:@selector(screensDidWake:)
                   name:NSWorkspaceScreensDidWakeNotification object:nil];
        // NSWorkspaceDidLaunchApplicationNotification is not sent for agent
        // apps (LSUIElement), such as BetterDisplay; runningApplications lists
        // them too.
        [[NSWorkspace sharedWorkspace] addObserver:self forKeyPath:@"runningApplications"
                                           options:0 context:&kRunningApplicationsContext];
        [nc addObserver:self selector:@selector(sessionDidResignActive:)
                   name:NSWorkspaceSessionDidResignActiveNotification object:nil];
        [nc addObserver:self selector:@selector(sessionDidBecomeActive:)
                   name:NSWorkspaceSessionDidBecomeActiveNotification object:nil];
    }
    return self;
}

- (void)dealloc
{
    [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:self];
    [[NSWorkspace sharedWorkspace] removeObserver:self forKeyPath:@"runningApplications"
                                          context:&kRunningApplicationsContext];
    [self stop];
    if (_client)
        CFRelease(_client);
}

#pragma mark - Start and stop

- (BOOL)start
{
    if (!_client)
        _client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault);

    if (!_running) {
        _running = YES;
        if (!gRunningRemappers)
            gRunningRemappers = [NSHashTable weakObjectsHashTable];
        [gRunningRemappers addObject:self];

        EventTypeSpec types[] = {
            { kEventClassKeyboard, kEventHotKeyPressed },
            { kEventClassKeyboard, kEventHotKeyReleased },
        };
        InstallApplicationEventHandler(NewEventHandlerUPP(hotKeyEventHandler), 2, types,
                                       (__bridge void *)self, &_hotKeyHandler);
        [self registerHotKeys];
        [self watchForNewServices];

    }

    [self record:@"start: volume keys %@, %d of %d hot keys, %lu shortcut(s)",
        _remapsVolumeKeys ? @"remapped" : @"left to macOS", _hotKeysRegistered,
        kMappingCount * kModifierCombinations, (unsigned long)_shortcuts.count];
    if (_remapsVolumeKeys)
        [self applyMappings];
    else
        [self removeMappings];
    return !_remapsVolumeKeys || _hotKeysRegistered > 0;
}

- (void)stop
{
    if (!_running)
        return;
    _running = NO;
    [self record:@"stop"];
    [gRunningRemappers removeObject:self];

    [self cancelRepeat];

    if (_serviceIterator) {
        IOObjectRelease(_serviceIterator);
        _serviceIterator = 0;
    }
    if (_notifyPort) {
        IONotificationPortDestroy(_notifyPort);
        _notifyPort = NULL;
    }

    [self unregisterHotKeys];
    if (_hotKeyHandler) {
        RemoveEventHandler(_hotKeyHandler);
        _hotKeyHandler = NULL;
    }

    [self removeMappings];
}

+ (void)removeAllMappings
{
    for (VolumeKeyRemapper *remapper in gRunningRemappers.allObjects)
        [remapper removeMappings];
}

#pragma mark - Session

// The mapping applies to all users. While another user's session is in front
// (fast user switching), their volume keys must work as usual.
- (void)willSleep:(NSNotification *)note     { [self record:@"Mac goes to sleep"]; }
- (void)didWake:(NSNotification *)note       { [self record:@"Mac woke"]; [self applyMappings]; }
- (void)screensDidSleep:(NSNotification *)note { [self record:@"screens sleep"]; }
- (void)screensDidWake:(NSNotification *)note  { [self record:@"screens wake"]; }

- (void)sessionDidResignActive:(NSNotification *)note
{
    [self record:@"session became inactive"];
    _sessionActive = NO;
    [self cancelRepeat];
    [self removeMappings];
}

- (void)sessionDidBecomeActive:(NSNotification *)note
{
    [self record:@"session became active"];
    _sessionActive = YES;
    if (_running)
        [self applyMappings];
}

#pragma mark - Mapping

- (NSArray *)keyboardServices
{
    // A new client each time: a simple client's list of services is not
    // updated after it is created. On wake, Karabiner creates its virtual
    // keyboard again under a new registry ID; a client from before the sleep
    // still listed the old one, so the new one got no mapping and the volume
    // keys passed through to macOS (macOS 27.3, 2026-12-21).
    IOHIDEventSystemClientRef client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault);
    if (client) {
        if (_client)
            CFRelease(_client);
        _client = client;
    }
    NSArray *all = CFBridgingRelease(IOHIDEventSystemClientCopyServices(_client));
    NSMutableArray *result = [NSMutableArray array];
    for (id s in all) {
        IOHIDServiceClientRef service = (__bridge IOHIDServiceClientRef)s;
        if (IOHIDServiceClientConformsTo(service, kHIDPage_GenericDesktop, kHIDUsage_GD_Keyboard) ||
            IOHIDServiceClientConformsTo(service, kHIDPage_Consumer, kHIDUsage_Csmr_ConsumerControl))
            [result addObject:s];
    }
    return result;
}

// The registry ID in hex, as hidutil lists it.
static NSString *registryID(IOHIDServiceClientRef service)
{
    NSNumber *rid = (__bridge NSNumber *)IOHIDServiceClientGetRegistryID(service);
    return [NSString stringWithFormat:@"0x%llx", rid.unsignedLongLongValue];
}

static NSString *serviceName(IOHIDServiceClientRef service)
{
    NSString *product = CFBridgingRelease(IOHIDServiceClientCopyProperty(service, CFSTR(kIOHIDProductKey)));
    return product ?: @"(no name)";
}

- (void)applyMappings
{
    if (!_running || !_sessionActive || !_client || !_remapsVolumeKeys)
        return;

    int mapped = 0;
    NSMutableArray *conflicts = [NSMutableArray array];
    NSMutableArray *errors = [NSMutableArray array];
    NSMutableArray *written = [NSMutableArray array];
    for (id s in [self keyboardServices]) {
        IOHIDServiceClientRef service = (__bridge IOHIDServiceClientRef)s;
        id current = CFBridgingRelease(IOHIDServiceClientCopyProperty(service, CFSTR(kIOHIDUserKeyUsageMapKey)));
        NSMutableArray *entries = [current isKindOfClass:[NSArray class]] ? [current mutableCopy] : [NSMutableArray array];

        BOOL changed = NO;
        for (int m = 0; m < kMappingCount; m++) {
            NSDictionary *existing = nil;
            for (NSDictionary *entry in entries) {
                if ([entry isKindOfClass:[NSDictionary class]] &&
                    [entry[kSrcKey] unsignedLongLongValue] == kMappings[m].src) {
                    existing = entry;
                    break;
                }
            }
            if (existing) {
                // Another app or the user maps this volume key already: leave it.
                if (!entryIs(existing, kMappings[m].src, kMappings[m].dst))
                    [conflicts addObject:[NSString stringWithFormat:@"%@: 0x%llX is mapped to %@ by another app",
                                          serviceName(service), kMappings[m].src,
                                          usageName([existing[kDstKey] unsignedLongLongValue])]];
                continue;
            }
            [entries addObject:@{ kSrcKey: @(kMappings[m].src), kDstKey: @(kMappings[m].dst) }];
            changed = YES;
        }

        if (changed) {
            NSString *name = [NSString stringWithFormat:@"%@ %@", serviceName(service), registryID(service)];
            if (IOHIDServiceClientSetProperty(service, CFSTR(kIOHIDUserKeyUsageMapKey), (__bridge CFArrayRef)entries)) {
                _mappingsReapplied++;
                [written addObject:name];
            } else {
                [errors addObject:[NSString stringWithFormat:@"%@: setting the mapping failed", serviceName(service)]];
                [self record:@"mapping NOT accepted by %@", name];
            }
        }

        // Another key mapped to F18-F20: the app that mapped it catches that
        // function key as well, and may get it first (BetterDisplay maps the
        // keyboard-page volume keys 0x700000080/81 to F20/F19).
        for (NSDictionary *entry in entries) {
            if (![entry isKindOfClass:[NSDictionary class]])
                continue;
            uint64_t src = [entry[kSrcKey] unsignedLongLongValue];
            uint64_t dst = [entry[kDstKey] unsignedLongLongValue];
            if (!isOurSrc(src) && isOurDst(dst))
                [conflicts addObject:[NSString stringWithFormat:@"%@: 0x%llX is mapped to %@ by another app, which catches %@ too",
                                      serviceName(service), src, usageName(dst), usageName(dst)]];
        }
        mapped++;
    }
    if (written.count)
        [self record:@"mapping written to %@", [written componentsJoinedByString:@", "]];
    if (conflicts.count != _conflicts.count)
        [self record:@"signs of another app: %lu", (unsigned long)conflicts.count];
    _servicesMapped = mapped;
    _conflicts = conflicts;
    _errors = errors;
}

- (void)removeMappings
{
    if (!_client)
        return;
    for (id s in [self keyboardServices]) {
        IOHIDServiceClientRef service = (__bridge IOHIDServiceClientRef)s;
        id current = CFBridgingRelease(IOHIDServiceClientCopyProperty(service, CFSTR(kIOHIDUserKeyUsageMapKey)));
        if (![current isKindOfClass:[NSArray class]])
            continue;
        // An entry identical to ours stays if another key on the same
        // keyboard maps to the same function key: then another app catches
        // that key and may have written the identical entry too (BetterDisplay
        // does). Removing it would take the volume key from that app.
        NSMutableSet<NSNumber *> *dstsUsedByOthers = [NSMutableSet set];
        for (NSDictionary *entry in current)
            if ([entry isKindOfClass:[NSDictionary class]] && !isOurSrc([entry[kSrcKey] unsignedLongLongValue]))
                [dstsUsedByOthers addObject:@([entry[kDstKey] unsignedLongLongValue])];

        NSMutableArray *entries = [NSMutableArray array];
        for (NSDictionary *entry in current) {
            BOOL ours = NO;
            if ([entry isKindOfClass:[NSDictionary class]])
                for (int m = 0; m < kMappingCount; m++)
                    if (entryIs(entry, kMappings[m].src, kMappings[m].dst) &&
                        ![dstsUsedByOthers containsObject:@(kMappings[m].dst)])
                        ours = YES;
            if (!ours)
                [entries addObject:entry];
        }
        if (entries.count != [current count]) {
            IOHIDServiceClientSetProperty(service, CFSTR(kIOHIDUserKeyUsageMapKey), (__bridge CFArrayRef)entries);
            [self record:@"mapping removed from %@ %@", serviceName(service), registryID(service)];
        }
    }
}

- (NSArray<NSString *> *)conflicts
{
    return (_running && _remapsVolumeKeys) ? (_conflicts ?: @[]) : @[];
}

- (void)check
{
    [self applyMappings];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context
{
    if (context != &kRunningApplicationsContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self applicationLaunchedOrQuit];
    });
}

// An app launched or quit: it may have written or removed a mapping.
- (void)applicationLaunchedOrQuit
{
    if (self.runningApplicationsChanged)
        self.runningApplicationsChanged();
    if (!_running)
        return;
    [self applyMappings];
    __weak VolumeKeyRemapper *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kCheckAfterAppLaunchDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf applyMappings];
    });
}

- (void)watchForNewServices
{
    _notifyPort = IONotificationPortCreate(MACH_PORT_NULL);
    if (!_notifyPort)
        return;
    CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(_notifyPort), kCFRunLoopCommonModes);
    kern_return_t kr = IOServiceAddMatchingNotification(_notifyPort, kIOFirstMatchNotification,
                                                        IOServiceMatching("IOHIDEventService"),
                                                        serviceMatched, (__bridge void *)self, &_serviceIterator);
    if (kr == KERN_SUCCESS) {
        // Drain the services that exist now, which arms the notification.
        io_object_t service;
        while ((service = IOIteratorNext(_serviceIterator)))
            IOObjectRelease(service);
    }
}

#pragma mark - Hot keys

- (void)registerHotKeys
{
    _hotKeysRegistered = 0;
    if (_remapsVolumeKeys) {
        for (int m = 0; m < kMappingCount; m++) {
            for (UInt32 c = 0; c < kModifierCombinations; c++) {
                UInt32 modifiers = ((c & 1) ? cmdKey : 0) | ((c & 2) ? shiftKey : 0) |
                                   ((c & 4) ? optionKey : 0) | ((c & 8) ? controlKey : 0);
                EventHotKeyID hotKeyID = { kHotKeySignature, (UInt32)(m * kModifierCombinations + c) };
                EventHotKeyRef ref = NULL;
                if (RegisterEventHotKey(kMappings[m].virtualKey, modifiers, hotKeyID,
                                        GetApplicationEventTarget(), 0, &ref) == noErr) {
                    _hotKeys[m * kModifierCombinations + c] = ref;
                    _hotKeysRegistered++;
                }
            }
        }
    }

    for (int m = 0; m < kMappingCount; m++) {
        _shortcutRegistered[m] = NO;
        NSDictionary *shortcut = _shortcuts[@(kMappings[m].nxKeyCode)];
        if (!shortcut || _shortcutsPaused)
            continue;
        EventHotKeyID hotKeyID = { kHotKeySignature, kShortcutHotKeyBase + (UInt32)m };
        EventHotKeyRef ref = NULL;
        if (RegisterEventHotKey([shortcut[@"keyCode"] unsignedIntValue], [shortcut[@"modifiers"] unsignedIntValue],
                                hotKeyID, GetApplicationEventTarget(), 0, &ref) == noErr) {
            _shortcutHotKeys[m] = ref;
            _shortcutRegistered[m] = YES;
        }
    }
}

- (void)unregisterHotKeys
{
    [self cancelRepeat];
    for (int i = 0; i < kMappingCount * kModifierCombinations; i++) {
        if (_hotKeys[i]) {
            UnregisterEventHotKey(_hotKeys[i]);
            _hotKeys[i] = NULL;
        }
    }
    _hotKeysRegistered = 0;
    for (int m = 0; m < kMappingCount; m++) {
        if (_shortcutHotKeys[m]) {
            UnregisterEventHotKey(_shortcutHotKeys[m]);
            _shortcutHotKeys[m] = NULL;
        }
    }
}

- (void)reregisterHotKeys
{
    if (!_running)
        return;
    [self unregisterHotKeys];
    [self registerHotKeys];
}

- (void)setRemapsVolumeKeys:(BOOL)remapsVolumeKeys
{
    if (_remapsVolumeKeys == remapsVolumeKeys)
        return;
    _remapsVolumeKeys = remapsVolumeKeys;
    [self record:@"volume keys %@", remapsVolumeKeys ? @"remapped" : @"left to macOS"];
    [self reregisterHotKeys];
    if (!_running)
        return;
    if (remapsVolumeKeys)
        [self applyMappings];
    else
        [self removeMappings];
}

- (void)setShortcuts:(NSDictionary<NSNumber *, NSDictionary *> *)shortcuts
{
    _shortcuts = [shortcuts copy] ?: @{};
    [self reregisterHotKeys];
    if (_running)
        [self record:@"shortcuts set: %lu", (unsigned long)_shortcuts.count];
}

- (void)setShortcutsPaused:(BOOL)shortcutsPaused
{
    if (_shortcutsPaused == shortcutsPaused)
        return;
    _shortcutsPaused = shortcutsPaused;
    [self reregisterHotKeys];
}

- (BOOL)isShortcutRegisteredForKey:(int)keyCode
{
    for (int m = 0; m < kMappingCount; m++)
        if (kMappings[m].nxKeyCode == keyCode)
            return _shortcutRegistered[m];
    return NO;
}

- (void)handleHotKeyEvent:(EventRef)event
{
    EventHotKeyID hotKeyID;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL,
                          sizeof(hotKeyID), NULL, &hotKeyID) != noErr ||
        hotKeyID.signature != kHotKeySignature)
        return;

    int m;
    CGEventFlags flags = 0;
    if (hotKeyID.id >= kShortcutHotKeyBase) {
        // A shortcut of the user's acts as the volume key without modifiers.
        m = (int)(hotKeyID.id - kShortcutHotKeyBase);
    } else {
        m = (int)(hotKeyID.id / kModifierCombinations);
        UInt32 c = hotKeyID.id % kModifierCombinations;
        flags = ((c & 1) ? kCGEventFlagMaskCommand : 0) | ((c & 2) ? kCGEventFlagMaskShift : 0) |
                ((c & 4) ? kCGEventFlagMaskAlternate : 0) | ((c & 8) ? kCGEventFlagMaskControl : 0);
    }
    if (m < 0 || m >= kMappingCount)
        return;
    int keyCode = kMappings[m].nxKeyCode;
    BOOL keyDown = (GetEventKind(event) == kEventHotKeyPressed);

    _lastKeyDate = [NSDate date];
    if (keyDown) {
        static const char *names[] = { "volume up", "volume down", "mute" };
        [self record:@"hot key: %s%s%s%s%s%s", names[m],
            hotKeyID.id >= kShortcutHotKeyBase ? " (shortcut)" : "",
            (flags & kCGEventFlagMaskCommand) ? " cmd" : "", (flags & kCGEventFlagMaskShift) ? " shift" : "",
            (flags & kCGEventFlagMaskAlternate) ? " opt" : "", (flags & kCGEventFlagMaskControl) ? " ctrl" : ""];
    }
    [self cancelRepeat];

    if (self.handler)
        self.handler(keyCode, keyDown, NO, flags);

    // A hot key sends one press and one release, without auto-repeats. The
    // volume keys ramp while held: send one repeat after the system's
    // key-repeat delay, as a tapped key event would. The mute key does not
    // repeat.
    if (keyDown && keyCode != NX_KEYTYPE_MUTE) {
        __weak VolumeKeyRemapper *weakSelf = self;
        _repeatTimer = [NSTimer timerWithTimeInterval:[NSEvent keyRepeatDelay] repeats:NO block:^(NSTimer *t) {
            VolumeKeyRemapper *strongSelf = weakSelf;
            if (strongSelf && strongSelf.handler)
                strongSelf.handler(keyCode, YES, YES, flags);
        }];
        [[NSRunLoop mainRunLoop] addTimer:_repeatTimer forMode:NSRunLoopCommonModes];
    }
}

- (void)cancelRepeat
{
    [_repeatTimer invalidate];
    _repeatTimer = nil;
}

#pragma mark - Diagnostics

- (void)record:(NSString *)format, ...
{
    va_list args;
    va_start(args, format);
    NSString *text = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    static NSDateFormatter *formatter;
    if (!formatter) {
        formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"MM-dd HH:mm:ss";
    }
    [_history addObject:[NSString stringWithFormat:@"%@  %@", [formatter stringFromDate:[NSDate date]], text]];
    if (_history.count > kHistoryLength)
        [_history removeObjectAtIndex:0];
}

// Services appear in bursts (4-9 within a second, seen on 2026-12-22); one
// line per burst, written at its first notification and counted up for half
// a second, keeps them from pushing older events out of the history.
- (void)noteServicesAppeared:(NSUInteger)count
{
    if (count == 0)
        return;
    NSUInteger line = (_servicesAppeared > 0) ? [_history indexOfObjectIdenticalTo:_burstLine] : NSNotFound;
    _servicesAppeared += count;
    NSString *text = [NSString stringWithFormat:@"%lu HID service%@ appeared",
                      (unsigned long)_servicesAppeared, _servicesAppeared == 1 ? @"" : @"s"];
    if (line != NSNotFound) {
        // Same burst: update the line written at its first notification, so
        // it stays before the mapping that the burst caused.
        NSString *old = _history[line];
        NSString *updated = [[old substringToIndex:[old rangeOfString:@"  "].location + 2] stringByAppendingString:text];
        _history[line] = updated;
        _burstLine = updated;
        return;
    }
    _servicesAppeared = count;
    [self record:@"%@", text];
    _burstLine = _history.lastObject;
    __weak VolumeKeyRemapper *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        VolumeKeyRemapper *strongSelf = weakSelf;
        if (strongSelf) {
            strongSelf->_servicesAppeared = 0;
            strongSelf->_burstLine = nil;
        }
    });
}

// Every keyboard and consumer-control device now, read with a fresh client,
// and which of Volume Control's three entries it has.
- (NSString *)keyboardsNow
{
    NSMutableString *r = [NSMutableString string];
    for (id s in [self keyboardServices]) {
        IOHIDServiceClientRef service = (__bridge IOHIDServiceClientRef)s;
        id current = CFBridgingRelease(IOHIDServiceClientCopyProperty(service, CFSTR(kIOHIDUserKeyUsageMapKey)));
        NSArray *entries = [current isKindOfClass:[NSArray class]] ? current : @[];
        NSMutableString *state = [NSMutableString string];
        static const char *names[] = { "up", "down", "mute" };
        for (int m = 0; m < kMappingCount; m++) {
            NSString *mark = @"-";
            for (NSDictionary *entry in entries)
                if ([entry isKindOfClass:[NSDictionary class]] &&
                    [entry[kSrcKey] unsignedLongLongValue] == kMappings[m].src)
                    mark = entryIs(entry, kMappings[m].src, kMappings[m].dst)
                        ? usageName(kMappings[m].dst) : usageName([entry[kDstKey] unsignedLongLongValue]);
            [state appendFormat:@" %s=%@", names[m], mark];
        }
        [r appendFormat:@"  %@ (%@):%@\n", serviceName(service), registryID(service), state];
    }
    return r;
}

- (NSString *)diagnostics
{
    NSMutableString *r = [NSMutableString string];
    [r appendFormat:@"Remapper running           : %@\n", _running ? @"yes" : @"no"];
    [r appendFormat:@"Volume keys remapped       : %@\n", _remapsVolumeKeys ? @"yes" : @"no (left to macOS)"];
    [r appendFormat:@"Session active             : %@\n", _sessionActive ? @"yes" : @"no"];
    [r appendFormat:@"Keyboard services mapped   : %d\n", _servicesMapped];
    [r appendFormat:@"Mapping applied (times)    : %lu\n", (unsigned long)_mappingsReapplied];
    [r appendFormat:@"Hot keys registered        : %d of %d\n", _hotKeysRegistered, kMappingCount * kModifierCombinations];
    [r appendFormat:@"Last volume key received   : %@\n", _lastKeyDate
        ? [NSString stringWithFormat:@"%.0f s ago", -[_lastKeyDate timeIntervalSinceNow]]
        : @"none since Volume Control started"];
    static const char *names[] = { "volume up", "volume down", "mute" };
    for (int m = 0; m < kMappingCount; m++) {
        NSDictionary *shortcut = _shortcuts[@(kMappings[m].nxKeyCode)];
        if (!shortcut)
            continue;
        [r appendFormat:@"Shortcut for %-13s : key code %@, modifiers 0x%X, %@\n", names[m],
            shortcut[@"keyCode"], [shortcut[@"modifiers"] unsignedIntValue],
            _shortcutRegistered[m] ? @"registered" : (_shortcutsPaused ? @"paused" : @"NOT registered")];
    }
    for (NSString *conflict in _conflicts)
        [r appendFormat:@"Other app's mapping        : %@\n", conflict];
    [r appendString:@"Keyboards now (volume up/down/mute -> key; - = not mapped):\n"];
    [r appendString:[self keyboardsNow]];
    [r appendString:@"Recent events (oldest first):\n"];
    for (NSString *line in _history)
        [r appendFormat:@"  %@\n", line];
    for (NSString *error in _errors)
        [r appendFormat:@"Error                      : %@\n", error];
    return r;
}

@end
