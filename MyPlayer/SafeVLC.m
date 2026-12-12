#import "SafeVLC.h"
@import MobileVLCKit;

BOOL VLCSaveSnapshotSafe(VLCMediaPlayer *player, NSString *path, int width, int height)
{
    if (player == nil || path == nil) {
        return NO;
    }

    // 这里只做一件事：把可能抛出的 ObjC 异常接住。
    //
    // 之前额外加了 videoSize > 0 和 state == playing 的前置判断，结果把正常截图
    // 也挡掉了——VLCKit 在 iOS 上走 OpenGL ES drawable，videoSize 经常报 0，
    // 所以那两个判断不可靠：有视频输出时它也可能是 0，没输出时它也可能是 0。
    // 判断交给 @try/@catch，抛异常就返回 NO，调用方静默跳过即可。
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
