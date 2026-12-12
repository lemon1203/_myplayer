#import "SafeVLC.h"
@import MobileVLCKit;

BOOL VLCSaveSnapshotSafe(VLCMediaPlayer *player, NSString *path, int width, int height)
{
    if (player == nil || path == nil) {
        return NO;
    }
    // 先确认有视频输出，绝大多数情况在这里就能挡掉
    CGSize size = player.videoSize;
    if (size.width <= 0 || size.height <= 0) {
        return NO;
    }
    if (player.state != VLCMediaPlayerStatePlaying) {
        return NO;
    }

    BOOL ok = NO;
    @try {
        [player saveVideoSnapshotAt:path withWidth:width andHeight:height];
        ok = YES;
    }
    @catch (NSException *exception) {
        NSLog(@"[SafeVLC] snapshot exception: %@ - %@", exception.name, exception.reason);
        ok = NO;
    }
    return ok;
}
