//
//  AppDelegate.h
//  iTunes Volume Control
//
//  Created by Andrea Alberti on 25.12.12.
//  Copyright (c) 2012 Andrea Alberti. All rights reserved.
//

#import <Cocoa/Cocoa.h>
#import <QuartzCore/CoreAnimation.h>

#import <Sparkle/Sparkle.h>

#import "TahoeVolumeHUD.h"
#import "iTunes.h"
// #import "Music.h"
#import "Spotify.h"
#import "Doppler.h"
#import "Swinsian.h"

@class IntroWindowController, AccessibilityDialog, StatusBarItem, PlayerApplication, SystemApplication, SpotifastApplication;

@interface AppDelegate : NSObject <NSApplicationDelegate, NSMenuItemValidation, SPUUpdaterDelegate, SPUStandardUserDriverDelegate, TahoeVolumeHUDDelegate> {
    CALayer *volumeImageLayer;
    CALayer *volumeBar[16];
    
    NSImage *imgVolOn,*imgVolOff;
    
    NSUserDefaults *preferences;
    
    CABasicAnimation *fadeOutAnimation;
    CABasicAnimation *fadeInAnimation;
    
    CFMachPortRef eventTap;
    CFRunLoopSourceRef runLoopSource;

    bool menuIsVisible;
    
    NSInteger oldVolumeSetting;
    
    NSInteger osxVersion;
    
    double increment;
    
    id currentPlayer;
    
    Class OSDManager;
    
    NSSound* volumeSound;
    
@public
    PlayerApplication* iTunes;
    PlayerApplication* spotify;
    SystemApplication* systemAudio;
    PlayerApplication* doppler;
    PlayerApplication* swinsian;
    SpotifastApplication* spotifast;

    IntroWindowController *introWindowController;
    AccessibilityDialog *accessibilityDialog;
}

@property (nonatomic, assign) IBOutlet NSMenu* statusMenu;
@property (nonatomic, assign) IBOutlet NSSliderCell* volumeIncrementsSlider;

@property (nonatomic, assign) IBOutlet NSButton* iTunesBtn;
@property (nonatomic, assign) IBOutlet NSButton* spotifyBtn;
@property (nonatomic, assign) IBOutlet NSButton* systemBtn;
@property (nonatomic, assign) IBOutlet NSButton* dopplerBtn;
@property (nonatomic, assign) IBOutlet NSButton* swinsianBtn;
@property (nonatomic, assign) IBOutlet NSButton* spotifastBtn;

@property (nonatomic, assign) IBOutlet NSTextField* iTunesPerc;
@property (nonatomic, assign) IBOutlet NSTextField* spotifyPerc;
@property (nonatomic, assign) IBOutlet NSTextField* systemPerc;
@property (nonatomic, assign) IBOutlet NSTextField* dopplerPerc;
@property (nonatomic, assign) IBOutlet NSTextField* swinsianPerc;
@property (nonatomic, assign) IBOutlet NSTextField* spotifastPerc;

@property (assign, nonatomic) IBOutlet SPUStandardUpdaterController* sparkle_updater;

@property (nonatomic, strong) NSStatusItem *statusBar;

@property (assign, nonatomic) NSInteger volumeInc;
@property (assign, nonatomic) bool AppleRemoteConnected;
@property (assign, nonatomic) bool StartAtLogin;
@property (assign, nonatomic) bool PlaySoundFeedback;
@property (assign, nonatomic) bool Tapping;
@property (assign, nonatomic) bool StayAheadOfOtherApps;
@property (assign, nonatomic) bool ControlDisplayVolume;
@property (assign, nonatomic) bool UseAppleCMDModifier;
@property (assign, nonatomic) bool LockSystemAndPlayerVolume;
@property (assign, nonatomic) bool AppleCMDModifierPressed;
@property (assign, nonatomic) bool AutomaticUpdates;
@property (assign, nonatomic) bool hideFromStatusBar;
@property (assign, nonatomic) bool hideVolumeWindow;
@property (assign, nonatomic) bool loadIntroAtStart;

- (IBAction)toggleUseAppleCMDModifier:(id)sender;
- (IBAction)toggleLockSystemAndPlayerVolume:(id)sender;
- (IBAction)toggleAutomaticUpdates:(id)sender;
- (IBAction)toggleHideFromStatusBar:(id)sender;
- (IBAction)toggleHideVolumeWindow:(id)sender;
- (IBAction)toggleStartAtLogin:(id)sender;
- (IBAction)togglePlaySoundFeedback:(id)sender;
- (IBAction)toggleTapping:(id)sender;
- (IBAction)toggleStayAheadOfOtherApps:(id)sender;
- (IBAction)toggleControlDisplayVolume:(id)sender;
- (IBAction)aboutPanel:(id)sender;
- (IBAction)checkForUpdates:(id)sender;
- (IBAction)copyDiagnostics:(id)sender;
- (IBAction)showKeyboardShortcuts:(id)sender;
- (IBAction)sliderValueChanged:(NSSliderCell*)slider;
//- (IBAction)showIntroWindow:(id)sender;
- (IBAction)terminate:(id)sender;
- (BOOL)tryCreateEventTap;

// - (void)appleRemoteButton: (AppleRemoteEventIdentifier)buttonIdentifier pressedDown: (BOOL) pressedDown clickCount: (unsigned int) count;
- (void)wasAuthorized;
- (void)handleAsynchronouslyTappedEventWithKeyCode:(int)keyCode
                                          keyState:(BOOL)keyState
                                       keyIsRepeat:(BOOL)keyIsRepeat
                                       keyModifier:(CGEventFlags)keyModifier
                                  keyboardModifier:(CGEventFlags)keyboardModifier;

@end

@interface PlayerApplication : NSObject {
    id musicPlayer;
    NSString *_bundleIdentifier;
    NSAppleScript *_playerStateScript;
}

- (BOOL) isRunning;
- (NSInteger) playerState;
- (BOOL) volumeReadTimedOut;
- (BOOL) isUnresponsive;

@property (assign, nonatomic) double currentVolume;
@property (assign, nonatomic) double oldVolume;
@property (assign, nonatomic) double doubleVolume;
@property (assign, nonatomic) NSImage* icon;
@property (copy, nonatomic, readonly) NSString* bundleIdentifier;

@end
