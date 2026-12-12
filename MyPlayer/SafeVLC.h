#ifndef SafeVLC_h
#define SafeVLC_h

#import <Foundation/Foundation.h>
@class VLCMediaPlayer;

/// 安全调用 VLCKit 的截图接口。
///
/// `-[VLCMediaPlayer saveVideoSnapshotAt:withWidth:andHeight:]` 在视频输出
/// 尚未建立时会 `@throw` 一个 ObjC 异常（"No video output"）。
/// Swift 无法捕获 ObjC 异常，进程会直接终止，所以必须在这一层用 @try/@catch 兜住。
///
/// 返回 YES 表示调用完成且没抛异常（文件是否成功写出仍需调用方确认）。
BOOL VLCSaveSnapshotSafe(VLCMediaPlayer *player, NSString *path, int width, int height);

#endif
