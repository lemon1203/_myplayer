#ifndef SafeVLC_h
#define SafeVLC_h

#import <Foundation/Foundation.h>
@class VLCMediaPlayer;

/// 安全调用 VLCKit 的截图接口。
///
/// `-[VLCMediaPlayer saveVideoSnapshotAt:withWidth:andHeight:]` 在视频输出
/// 尚未建立时会 `@throw` 一个 ObjC 异常（"No video output"）。
/// Swift 无法捕获 ObjC 异常，进程会直接终止，所以必须在这一层用 @try/@catch 兜住。
BOOL VLCSaveSnapshotSafe(VLCMediaPlayer *player, NSString *path, int width, int height);

/// 设置画面比例。
///
/// MobileVLCKit 3.7.5 里这个属性的类型是 `char *`（不是 NSString），
/// Swift 无法直接赋值，所以放在 ObjC 层处理。
/// 传 nil 或空字符串表示恢复默认（完整显示）。
void VLCSetAspectRatio(VLCMediaPlayer *player, NSString *ratio);

#endif
