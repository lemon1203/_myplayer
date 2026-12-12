#ifndef PiPDrawable_h
#define PiPDrawable_h

#import <UIKit/UIKit.h>
@class VLCMediaPlayer;

/// 同时充当 VLCKit 的渲染目标与画中画代理。
///
/// 接法完全照 VLCKit 官方示例 Examples/iOS/VLCPictureInPicture：
/// 一个类同时实现 VLCDrawable + VLCPictureInPictureDrawable +
/// VLCPictureInPictureMediaControlling，把它设成 player.drawable，
/// VLCKit 会通过 pictureInPictureReady 回传系统 PiP 控制器。
@interface MPPiPDrawable : NSObject

- (instancetype)initWithContainer:(UIView *)container player:(VLCMediaPlayer *)player;

/// 是否已经拿到系统 PiP 控制器（拿到之前调用无效）
- (BOOL)isReady;

/// 进入画中画；返回 NO 表示当前不可用
- (BOOL)startPictureInPicture;
- (void)stopPictureInPicture;
- (BOOL)isPictureInPictureActive;

@end

#endif
