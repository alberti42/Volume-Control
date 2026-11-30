#import "AppDelegate.h"

// Spotifast implements the same player interface over its local socket.
// It does not expose the Apple Events used by the other music players.
@interface SpotifastApplication : PlayerApplication

@property (assign, nonatomic) BOOL enabled;
@property (copy, nonatomic, readonly) NSString *controlStatus;
@property (copy, nonatomic, readonly) NSString *playbackDeviceName;

// Sends the volume that -setCurrentVolume: is still holding back, if any.
- (void)flushVolume;

@end
