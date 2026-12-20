//
//  KeyboardShortcutsWindowController.m
//  Volume Control
//

#import "KeyboardShortcutsWindowController.h"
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

static UInt32 carbonModifiers(NSEventModifierFlags flags)
{
    return ((flags & NSEventModifierFlagCommand) ? cmdKey : 0) |
           ((flags & NSEventModifierFlagOption)  ? optionKey : 0) |
           ((flags & NSEventModifierFlagControl) ? controlKey : 0) |
           ((flags & NSEventModifierFlagShift)   ? shiftKey : 0);
}

#pragma mark - Shortcut field

// Shows a shortcut; click it and press keys to record a new one. Escape
// cancels, Delete removes the shortcut.
@interface VCShortcutField : NSView
@property (nonatomic, copy, nullable) NSDictionary *shortcut;
@property (nonatomic, readonly) BOOL recording;
/// Called with the keys pressed while recording (nil for Delete). Returns
/// YES when they are accepted, which ends the recording.
@property (nonatomic, copy) BOOL (^onShortcut)(NSDictionary * _Nullable shortcut);
@property (nonatomic, copy) void (^onRecordingChanged)(BOOL recording);
@end

@implementation VCShortcutField
{
    UInt32 _liveModifiers;
}

- (NSSize)intrinsicContentSize { return NSMakeSize(170, 24); }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)canBecomeKeyView { return YES; }

- (BOOL)becomeFirstResponder
{
    _recording = YES;
    _liveModifiers = 0;
    if (self.onRecordingChanged) self.onRecordingChanged(YES);
    self.needsDisplay = YES;
    return YES;
}

- (BOOL)resignFirstResponder
{
    _recording = NO;
    if (self.onRecordingChanged) self.onRecordingChanged(NO);
    self.needsDisplay = YES;
    return YES;
}

- (void)mouseDown:(NSEvent *)event
{
    [self.window makeFirstResponder:self];
}

- (void)endRecording
{
    if (self.window.firstResponder == self)
        [self.window makeFirstResponder:nil];
}

- (void)flagsChanged:(NSEvent *)event
{
    _liveModifiers = carbonModifiers(event.modifierFlags);
    self.needsDisplay = YES;
}

- (BOOL)performKeyEquivalent:(NSEvent *)event
{
    // Shortcuts with Command arrive here rather than in -keyDown:.
    if (!_recording)
        return [super performKeyEquivalent:event];
    [self keyDown:event];
    return YES;
}

- (void)keyDown:(NSEvent *)event
{
    if (!_recording) {
        [super keyDown:event];
        return;
    }
    UInt32 modifiers = carbonModifiers(event.modifierFlags);
    if (modifiers == 0 && event.keyCode == kVK_Escape) {
        [self endRecording];
        return;
    }
    if (modifiers == 0 && (event.keyCode == kVK_Delete || event.keyCode == kVK_ForwardDelete)) {
        if (self.onShortcut(nil))
            [self endRecording];
        return;
    }
    NSDictionary *shortcut = @{ @"keyCode": @(event.keyCode), @"modifiers": @(modifiers) };
    if (self.onShortcut(shortcut))
        [self endRecording];
}

- (void)drawRect:(NSRect)dirtyRect
{
    NSRect box = NSInsetRect(self.bounds, 1, 1);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:box xRadius:6 yRadius:6];
    [[NSColor controlBackgroundColor] setFill];
    [path fill];
    [(_recording ? [NSColor controlAccentColor] : [NSColor separatorColor]) setStroke];
    path.lineWidth = _recording ? 2 : 1;
    [path stroke];

    NSString *text;
    NSColor *color = [NSColor labelColor];
    if (_recording) {
        text = _liveModifiers ? modifierSymbols(_liveModifiers) : @"Type the shortcut";
        color = [NSColor secondaryLabelColor];
    } else if (self.shortcut) {
        text = VCShortcutDescription(self.shortcut);
    } else {
        text = @"Click to record";
        color = [NSColor tertiaryLabelColor];
    }
    NSMutableParagraphStyle *style = [[NSMutableParagraphStyle alloc] init];
    style.alignment = NSTextAlignmentCenter;
    NSDictionary *attributes = @{ NSFontAttributeName: [NSFont systemFontOfSize:13],
                                  NSForegroundColorAttributeName: color,
                                  NSParagraphStyleAttributeName: style };
    NSSize size = [text sizeWithAttributes:attributes];
    NSRect textRect = NSMakeRect(box.origin.x, NSMidY(box) - size.height / 2, box.size.width, size.height);
    [text drawInRect:textRect withAttributes:attributes];
}

@end

#pragma mark - Window

@interface KeyboardShortcutsWindowController ()
{
    __weak id<KeyboardShortcutsDelegate> _delegate;
    NSButton *_volumeKeysCheckbox;
    NSTextField *_statusLabel;
    NSMutableDictionary<NSNumber *, VCShortcutField *> *_fields;
}
@end

@implementation KeyboardShortcutsWindowController

static const int kKeys[] = { NX_KEYTYPE_SOUND_UP, NX_KEYTYPE_SOUND_DOWN, NX_KEYTYPE_MUTE };

- (instancetype)initWithDelegate:(id<KeyboardShortcutsDelegate>)delegate
{
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 360, 200)
                                                   styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                     backing:NSBackingStoreBuffered
                                                       defer:YES];
    window.title = @"Keyboard Shortcuts";
    window.releasedWhenClosed = NO;
    if ((self = [super initWithWindow:window])) {
        _delegate = delegate;
        _fields = [NSMutableDictionary dictionary];
        window.delegate = self;
        [self buildContent];
        [window center];
    }
    return self;
}

static NSTextField *wrappingLabel(NSString *text)
{
    NSTextField *label = [NSTextField wrappingLabelWithString:text];
    label.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    label.textColor = [NSColor secondaryLabelColor];
    label.preferredMaxLayoutWidth = 320;
    return label;
}

- (void)buildContent
{
    _volumeKeysCheckbox = [NSButton checkboxWithTitle:@"Respond to the volume keys"
                                               target:self action:@selector(toggleVolumeKeys:)];
    _volumeKeysCheckbox.state = [_delegate respondsToVolumeKeys] ? NSControlStateValueOn : NSControlStateValueOff;
    NSTextField *volumeKeysNote = wrappingLabel(@"When off, macOS handles the volume keys, and Volume Control responds only to the shortcuts below.");

    // One row per action: label, field, remove button, centred vertically.
    // The labels share the width of the widest one, so the fields line up.
    NSArray *titles = @[@"Volume up:", @"Volume down:", @"Mute:"];
    CGFloat labelWidth = 0;
    for (NSString *t in titles)
        labelWidth = MAX(labelWidth, ceil([NSTextField labelWithString:t].fittingSize.width));

    NSMutableArray *rows = [NSMutableArray array];
    for (int i = 0; i < 3; i++) {
        int keyCode = kKeys[i];
        NSTextField *title = [NSTextField labelWithString:titles[i]];
        title.alignment = NSTextAlignmentRight;
        VCShortcutField *field = [[VCShortcutField alloc] initWithFrame:NSMakeRect(0, 0, 170, 24)];
        field.shortcut = [_delegate shortcutForVolumeKey:keyCode];
        __weak KeyboardShortcutsWindowController *weakSelf = self;
        field.onShortcut = ^BOOL(NSDictionary *shortcut) {
            return [weakSelf acceptShortcut:shortcut forVolumeKey:keyCode];
        };
        field.onRecordingChanged = ^(BOOL recording) {
            [weakSelf recordingChanged];
        };
        _fields[@(keyCode)] = field;

        NSButton *clear = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"xmark.circle.fill"
                                                              accessibilityDescription:@"Remove shortcut"]
                                             target:self action:@selector(clearShortcut:)];
        clear.bordered = NO;
        clear.tag = keyCode;
        clear.toolTip = @"Remove shortcut";
        clear.contentTintColor = [NSColor tertiaryLabelColor];

        NSStackView *row = [NSStackView stackViewWithViews:@[title, field, clear]];
        row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        row.alignment = NSLayoutAttributeCenterY;
        row.spacing = 8;
        [NSLayoutConstraint activateConstraints:@[
            [title.widthAnchor constraintEqualToConstant:labelWidth],
            [field.widthAnchor constraintEqualToConstant:170],
            [field.heightAnchor constraintEqualToConstant:24],
        ]];
        [rows addObject:row];
    }
    NSStackView *grid = [NSStackView stackViewWithViews:rows];
    grid.orientation = NSUserInterfaceLayoutOrientationVertical;
    grid.alignment = NSLayoutAttributeLeading;
    grid.spacing = 8;

    NSTextField *rules = wrappingLabel(@"Click a field and press the keys. A shortcut needs ⌘, ⌥ or ⌃, unless its key is a function key. Escape cancels; Delete removes the shortcut. Holding a shortcut changes the volume continuously, as holding a volume key does.");

    _statusLabel = wrappingLabel(@"");
    _statusLabel.textColor = [NSColor systemRedColor];
    _statusLabel.hidden = YES;   // the stack view leaves out hidden views

    NSStackView *stack = [NSStackView stackViewWithViews:@[_volumeKeysCheckbox, volumeKeysNote, grid, rules, _statusLabel]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 12;
    [stack setCustomSpacing:4 afterView:_volumeKeysCheckbox];
    [stack setCustomSpacing:16 afterView:volumeKeysNote];
    stack.edgeInsets = NSEdgeInsetsMake(20, 20, 20, 20);
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    NSView *content = self.window.contentView;
    [content addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:content.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [stack.widthAnchor constraintEqualToConstant:360],
    ]];
    self.window.initialFirstResponder = _volumeKeysCheckbox;
}

- (void)showWindow:(id)sender
{
    // The delegate may have changed while the window was closed.
    _volumeKeysCheckbox.state = [_delegate respondsToVolumeKeys] ? NSControlStateValueOn : NSControlStateValueOff;
    for (NSNumber *key in _fields)
        _fields[key].shortcut = [_delegate shortcutForVolumeKey:key.intValue];
    [self setStatus:@""];
    [super showWindow:sender];
    [self.window makeFirstResponder:nil];
}

- (void)setStatus:(NSString *)text
{
    _statusLabel.stringValue = text;
    _statusLabel.hidden = (text.length == 0);
}

- (void)toggleVolumeKeys:(NSButton *)sender
{
    [_delegate setRespondsToVolumeKeys:(sender.state == NSControlStateValueOn)];
    [self setStatus:@""];
}

- (void)clearShortcut:(NSButton *)sender
{
    [self acceptShortcut:nil forVolumeKey:(int)sender.tag];
}

- (void)recordingChanged
{
    BOOL recording = NO;
    for (NSNumber *key in _fields)
        recording = recording || _fields[key].recording;
    [_delegate setRecordingShortcut:recording];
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
            [self setStatus:[NSString stringWithFormat:@"%@ needs ⌘, ⌥ or ⌃: without them, the key could no longer be typed.", text]];
            return NO;
        }
        if ([_delegate respondsToVolumeKeys] &&
            (key == kVK_F18 || key == kVK_F19 || key == kVK_F20)) {
            [self setStatus:[NSString stringWithFormat:@"%@ is used for the volume keys while Volume Control responds to them.", text]];
            return NO;
        }
        for (NSNumber *other in _fields) {
            if (other.intValue != keyCode && [_fields[other].shortcut isEqualToDictionary:shortcut]) {
                [self setStatus:[NSString stringWithFormat:@"%@ is already used for another action.", text]];
                return NO;
            }
        }
    }

    NSString *error = [_delegate setShortcut:shortcut forVolumeKey:keyCode];
    if (error) {
        [self setStatus:error];
        return NO;
    }
    _fields[@(keyCode)].shortcut = shortcut;
    _fields[@(keyCode)].needsDisplay = YES;
    [self setStatus:@""];
    return YES;
}

- (void)windowWillClose:(NSNotification *)notification
{
    [self.window makeFirstResponder:nil];
    [_delegate setRecordingShortcut:NO];
}

@end
