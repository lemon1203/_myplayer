#import "PiPDrawable.h"
@import MobileVLCKit;

@interface MPPiPDrawable () <VLCDrawable,
                              VLCPictureInPictureDrawable,
                              VLCPictureInPictureMediaControlling>
@property (nonatomic, weak) UIView *container;
@property (nonatomic, weak) VLCMediaPlayer *player;
@property (nonatomic, weak) id<VLCPictureInPictureWindowControlling> pipController;
@end

@implementation MPPiPDrawable

- (instancetype)initWithContainer:(UIView *)container player:(VLCMediaPlayer *)player
{
    if (self = [super init]) {
        _container = container;
        _player = player;
    }
    return self;
}

- (BOOL)isReady
{
    return self.pipController != nil;
}

- (BOOL)startPictureInPicture
{
    id<VLCPictureInPictureWindowControlling> c = self.pipController;
    if (c == nil) {
        return NO;
    }
    [c startPictureInPicture];
    return YES;
}

- (void)stopPictureInPicture
{
    [self.pipController stopPictureInPicture];
}

- (BOOL)isPictureInPictureActive
{
    id<VLCPictureInPictureWindowControlling> c = self.pipController;
    if (c && [c respondsToSelector:@selector(isPictureInPictureActive)]) {
        return c.isPictureInPictureActive;
    }
    return NO;
}

#pragma mark - VLCDrawable

- (void)addSubview:(VLCView *)view
{
    view.frame = self.container.bounds;
    view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.container addSubview:view];
}

- (CGRect)bounds
{
    return self.container.bounds;
}

#pragma mark - VLCPictureInPictureDrawable

- (id<VLCPictureInPictureMediaControlling>)mediaController
{
    return self;
}

- (void (^)(id<VLCPictureInPictureWindowControlling>))pictureInPictureReady
{
    __weak typeof(self) weakSelf = self;
    return ^(id<VLCPictureInPictureWindowControlling> pipController) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) {
            strongSelf.pipController = pipController;
        }
    };
}

#pragma mark - VLCPictureInPictureMediaControlling

- (int64_t)mediaTime
{
    if (self.player == nil) {
        return 0;
    }
    return self.player.time.value.integerValue;
}

- (int64_t)mediaLength
{
    if (self.player == nil || self.player.media == nil) {
        return 0;
    }
    return self.player.media.length.value.integerValue;
}

- (void)play
{
    [self.player play];
}

- (void)pause
{
    [self.player pause];
}

- (void)seekBy:(int64_t)offset completion:(dispatch_block_t)completion
{
    [self.player jumpWithOffset:(int)offset completion:completion];
}

- (BOOL)isMediaSeekable
{
    return self.player.isSeekable;
}

- (BOOL)isMediaPlaying
{
    return self.player.isPlaying;
}

@end
