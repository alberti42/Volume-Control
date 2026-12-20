//
//  KeyboardShortcutsWindowController.h
//  Volume Control
//
//  The "Keyboard Shortcuts..." window: a shortcut for volume up, volume down
//  and mute, and whether Volume Control responds to the volume keys.
//
//  A shortcut is @{@"keyCode": virtual key code, @"modifiers": Carbon
//  modifiers (cmdKey, optionKey, controlKey, shiftKey)}, as VolumeKeyRemapper
//  takes it.
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@protocol KeyboardShortcutsDelegate <NSObject>
- (BOOL)respondsToVolumeKeys;
- (void)setRespondsToVolumeKeys:(BOOL)respond;
- (nullable NSDictionary *)shortcutForVolumeKey:(int)keyCode;
/// Saves and registers the shortcut (nil removes it). Returns nil when macOS
/// accepted it, otherwise the reason; the previous shortcut then stays.
- (nullable NSString *)setShortcut:(nullable NSDictionary *)shortcut forVolumeKey:(int)keyCode;
/// YES while a shortcut field records: the shortcuts must not be caught.
- (void)setRecordingShortcut:(BOOL)recording;
@end

@interface KeyboardShortcutsWindowController : NSWindowController <NSWindowDelegate>

- (instancetype)initWithDelegate:(id<KeyboardShortcutsDelegate>)delegate;

@end

/// The shortcut as text, e.g. "⌃⌘↑".
NSString *VCShortcutDescription(NSDictionary *shortcut);

NS_ASSUME_NONNULL_END
