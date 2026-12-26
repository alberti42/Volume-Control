//
//  KeyboardShortcutsWindowController.m
//  Volume Control
//

#import "KeyboardShortcutsWindowController.h"
#import "Volume_Control-Swift.h"
#import <Carbon/Carbon.h>
#import <IOKit/hidsystem/ev_keymap.h>

#pragma mark - Shortcut text

static BOOL isFunctionKey(UInt16 keyCode)
{
    switch (keyCode) {
        case kVK_F1: case kVK_F2: case kVK_F3: case kVK_F4: case kVK_F5:
        case kVK_F6: case kVK_F7: case kVK_F8: case kVK_F9: case kVK_F10:
        case kVK_F11: case kVK_F12: case kVK_F13: case kVK_F14: case kVK_F15:
        case kVK_F16: case kVK_F17: case kVK_F18: case kVK_F19: case kVK_F20:
            return YES;
        default:
            return NO;
    }
}

static NSString *keyName(UInt16 keyCode)
{
    switch (keyCode) {
        case kVK_F1: return @"F1";   case kVK_F2: return @"F2";   case kVK_F3: return @"F3";
        case kVK_F4: return @"F4";   case kVK_F5: return @"F5";   case kVK_F6: return @"F6";
        case kVK_F7: return @"F7";   case kVK_F8: return @"F8";   case kVK_F9: return @"F9";
        case kVK_F10: return @"F10"; case kVK_F11: return @"F11"; case kVK_F12: return @"F12";
        case kVK_F13: return @"F13"; case kVK_F14: return @"F14"; case kVK_F15: return @"F15";
        case kVK_F16: return @"F16"; case kVK_F17: return @"F17"; case kVK_F18: return @"F18";
        case kVK_F19: return @"F19"; case kVK_F20: return @"F20";
        case kVK_LeftArrow:  return @"←";
        case kVK_RightArrow: return @"→";
        case kVK_UpArrow:    return @"↑";
        case kVK_DownArrow:  return @"↓";
        case kVK_Return:     return @"↩";
        case kVK_ANSI_KeypadEnter: return @"⌤";
        case kVK_Tab:        return @"⇥";
        case kVK_Space:      return @"Space";
        case kVK_Delete:     return @"⌫";
        case kVK_ForwardDelete: return @"⌦";
        case kVK_Escape:     return @"⎋";
        case kVK_Home:       return @"↖";
        case kVK_End:        return @"↘";
        case kVK_PageUp:     return @"⇞";
        case kVK_PageDown:   return @"⇟";
        default: break;
    }

    // Other keys: the character the current keyboard layout gives the key.
    TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
    CFDataRef layoutData = source ? TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) : NULL;
    NSString *name = nil;
    if (layoutData) {
        const UCKeyboardLayout *layout = (const UCKeyboardLayout *)CFDataGetBytePtr(layoutData);
        UInt32 deadKeyState = 0;
        UniChar chars[4];
        UniCharCount length = 0;
        if (UCKeyTranslate(layout, keyCode, kUCKeyActionDisplay, 0, LMGetKbdType(),
                           kUCKeyTranslateNoDeadKeysBit, &deadKeyState, 4, &length, chars) == noErr && length > 0)
            name = [[NSString stringWithCharacters:chars length:length] uppercaseString];
    }
    if (source)
        CFRelease(source);
    return name.length ? name : [NSString stringWithFormat:@"key %u", keyCode];
}

static NSString *modifierSymbols(UInt32 modifiers)
{
    NSMutableString *s = [NSMutableString string];
    if (modifiers & controlKey) [s appendString:@"⌃"];
    if (modifiers & optionKey)  [s appendString:@"⌥"];
    if (modifiers & shiftKey)   [s appendString:@"⇧"];
    if (modifiers & cmdKey)     [s appendString:@"⌘"];
    return s;
}

NSString *VCShortcutDescription(NSDictionary *shortcut)
{
    return [modifierSymbols([shortcut[@"modifiers"] unsignedIntValue])
            stringByAppendingString:keyName([shortcut[@"keyCode"] unsignedShortValue])];
}

#pragma mark - Window

@interface KeyboardShortcutsWindowController ()
{
    __weak id<KeyboardShortcutsDelegate> _delegate;
    KeyboardShortcutsModel *_model;
}
@end

@implementation KeyboardShortcutsWindowController

static const int kKeys[] = { NX_KEYTYPE_SOUND_UP, NX_KEYTYPE_SOUND_DOWN, NX_KEYTYPE_MUTE };

- (instancetype)initWithDelegate:(id<KeyboardShortcutsDelegate>)delegate
{
    // Like macOS's settings windows: the form runs under a transparent title
    // bar, without a line between them.
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 440, 300)
                                                   styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                             NSWindowStyleMaskFullSizeContentView
                                                     backing:NSBackingStoreBuffered
                                                       defer:YES];
    window.title = @"Keyboard Shortcuts";
    window.titlebarAppearsTransparent = YES;
    window.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
    window.releasedWhenClosed = NO;
    if ((self = [super initWithWindow:window])) {
        _delegate = delegate;
        _model = [[KeyboardShortcutsModel alloc] init];
        __weak KeyboardShortcutsWindowController *weakSelf = self;
        _model.onRespondsToVolumeKeysChanged = ^(BOOL respond) {
            [weakSelf setRespondsToVolumeKeys:respond];
        };
        _model.onShortcut = ^BOOL(NSDictionary *shortcut, int32_t keyCode) {
            return [weakSelf acceptShortcut:shortcut forVolumeKey:keyCode];
        };
        _model.onRecordingChanged = ^(BOOL recording) {
            KeyboardShortcutsWindowController *strongSelf = weakSelf;
            if (strongSelf)
                [strongSelf->_delegate setRecordingShortcut:recording];
        };
        window.contentViewController = [_model makeViewController];
        window.delegate = self;
        [self reload];
        [window center];
    }
    return self;
}

// The delegate may have changed the settings while the window was closed.
- (void)reload
{
    _model.respondsToVolumeKeys = [_delegate respondsToVolumeKeys];
    [self updateWarning];
    _model.status = @"";
    for (int i = 0; i < 3; i++) {
        NSDictionary *shortcut = [_delegate shortcutForVolumeKey:kKeys[i]];
        [_model setShortcutText:(shortcut ? VCShortcutDescription(shortcut) : nil) forKey:kKeys[i]];
    }
}

- (void)updateWarning
{
    _model.warning = [_delegate volumeKeysConflict] ?: @"";
    _model.warningHelpURL = [_delegate volumeKeysConflictHelpURL] ?: @"";
}

- (void)showWindow:(id)sender
{
    [self reload];
    [super showWindow:sender];
    [self.window makeFirstResponder:nil];
    // In case macOS declines the activation that precedes this call, as
    // SpaceJumper does for its Settings window.
    [self.window makeKeyAndOrderFront:nil];
    [self.window orderFrontRegardless];
}

- (void)setRespondsToVolumeKeys:(BOOL)respond
{
    [_delegate setRespondsToVolumeKeys:respond];
    _model.respondsToVolumeKeys = [_delegate respondsToVolumeKeys];
    [self updateWarning];
    _model.status = @"";
}

// Checks the shortcut, then hands it to the delegate. Shows the reason when
// it is refused.
- (BOOL)acceptShortcut:(nullable NSDictionary *)shortcut forVolumeKey:(int)keyCode
{
    if (shortcut) {
        UInt16 key = [shortcut[@"keyCode"] unsignedShortValue];
        UInt32 modifiers = [shortcut[@"modifiers"] unsignedIntValue];
        NSString *text = VCShortcutDescription(shortcut);
        if (!(modifiers & (cmdKey | optionKey | controlKey)) && !isFunctionKey(key)) {
            _model.status = [NSString stringWithFormat:@"%@ needs ⌘, ⌥ or ⌃: without them, the key could no longer be typed.", text];
            return NO;
        }
        if ([_delegate respondsToVolumeKeys] &&
            (key == kVK_F18 || key == kVK_F19 || key == kVK_F20)) {
            _model.status = [NSString stringWithFormat:@"%@ is used for the volume keys while Volume Control responds to them.", text];
            return NO;
        }
        for (int i = 0; i < 3; i++) {
            if (kKeys[i] != keyCode && [[_delegate shortcutForVolumeKey:kKeys[i]] isEqualToDictionary:shortcut]) {
                _model.status = [NSString stringWithFormat:@"%@ is already used for another action.", text];
                return NO;
            }
        }
    }

    NSString *error = [_delegate setShortcut:shortcut forVolumeKey:keyCode];
    if (error) {
        _model.status = error;
        return NO;
    }
    [_model setShortcutText:(shortcut ? VCShortcutDescription(shortcut) : nil) forKey:keyCode];
    _model.status = @"";
    // The warning about Logi Options+ goes away once all shortcuts are set.
    [self updateWarning];
    return YES;
}

// The user may have changed BetterDisplay's or Lunar's setting meanwhile.
- (void)windowDidBecomeKey:(NSNotification *)notification
{
    [self updateWarning];
}

- (void)windowWillClose:(NSNotification *)notification
{
    [self.window makeFirstResponder:nil];
    [_delegate setRecordingShortcut:NO];
}

@end
