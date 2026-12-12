#import "SafeVLC.h"
@import MobileVLCKit;

BOOL VLCSaveSnapshotSafe(VLCMediaPlayer *player, NSString *path, int width, int height)
{
    if (player == nil || path == nil) {
        return NO;
    }

    // 只做一件事：把可能抛出的 ObjC 异常接住。
    // 不要在这里加 videoSize / state 之类的前置判断——那些属性在 iOS 上
    // 并不可靠（videoSize 走 libvlc_video_get_size，没 vout 时返回 0），
    // 会把正常截图挡掉。要判断就判断 hasVideoOut（调用方负责）。
    BOOL ok = NO;
    @try {
        [player saveVideoSnapshotAt:path withWidth:width andHeight:height];
        ok = YES;
    }
    @catch (NSException *exception) {
        NSLog(@"[SafeVLC] snapshot failed: %@ - %@", exception.name, exception.reason);
        ok = NO;
    }
    return ok;
}

void VLCSetAspectRatio(VLCMediaPlayer *player, NSString *ratio)
{
    if (player == nil) {
        return;
    }
    if (ratio == nil || ratio.length == 0) {
        player.videoAspectRatio = NULL;
        return;
    }
    // 3.7.5 的 videoAspectRatio 是 char *，libvlc 可能长期持有这个指针，
    // 所以复制一份并且不释放（每次切换最多几十字节，可忽略）。
    player.videoAspectRatio = strdup(ratio.UTF8String);
}
