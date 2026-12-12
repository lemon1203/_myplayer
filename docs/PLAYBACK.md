# 播放管线：反编译依据与实现对照

本文件记录 MyPlayer 原生内核（`用原生内核播放`）的实现依据。
结论不是推断，来自对 iPlayer 2.0.1 二进制的静态分析。

## 一、iPlayer 的实际结构（实测）

Mach-O 分析（Ghidra 12.2 headless，32721 个函数，已 strip，Swift + ObjC）：

```
链接库：AgoraRtcKit / Agoraffmpeg / video_dec / aosl / AgoraSoundTouch
        AudioToolbox AVFoundation CoreMedia VideoToolbox AVFAudio AVKit …

ObjC 选择子（__objc_methname，1435 个）里与渲染相关的：
  enqueueSampleBuffer:
  appendSampleBuffer:
  displayLayer
  initWithSampleBufferDisplayLayer:playbackDelegate:
  isReadyForMoreMediaData
  stopRequestingMediaData
  flush

Swift 类（_TtC7iPlayer*，178 个）里播放栈的分层：
  PXFPManager       拉流/解封装与整体泵
  PXVideoDecoder    解码
  PXVideoRenderer   渲染（入队显示层）
  PXAudioDecoder / PXAudioRenderer / PXAudioResampler
  PXSynchronizer / PXStateMachine
  PXFastPacketQueue / PXFastSampleQueue / PXGOPCache
  PXStreamSanitizer / PXFLVInterceptor
```

## 二、决定性的一段反编译（FUN_10000ac1c）

```c
dVar21 = (double)_CACurrentMediaTime();
dVar21 = dVar21 * 1000.0;
auVar22 = CMTime(value: Int64(dVar21), timescale: 1000);   // PTS = 当前时刻

local_110 = kCMTimeInvalid;      // duration = invalid
…（PTS 段）
…（DTS 段 = kCMTimeInvalid）

CMVideoFormatDescriptionCreateForImageBuffer(alloc, pixelBuffer, &fmt);
CMSampleBufferCreateReadyWithImageBuffer(alloc, pixelBuffer, fmt, &timing, &sb);
if (sb != 0 && status(layer) != 2) {
    enqueueSampleBuffer(layer, sb);
}
```

要点：**每帧的呈现时间戳取"当前时刻"，duration/DTS 填 invalid。**
这样系统不会把帧判成"迟到"，画面不会被丢弃——与 VLC（按流内时间戳调度、
落后即丢）根本不同。这也是同一条流 VLC 冻住、iPlayer 正常的全部原因。

泵机制（PXVideoRenderer / PXAudioRenderer）：

```c
while (isReadyForMoreMediaData(layer)) {
    enqueueSampleBuffer(layer, sample);
}
// 停止时：
stopRequestingMediaData(layer);
flush(layer);
```

## 三、本工程的实现位置

| iPlayer | MyPlayer | 说明 |
|---|---|---|
| PXStreamSanitizer / PXFLVInterceptor | `RTMPClient.swift` | RTMP 握手、分块、AMQP(AMF0)、FLV 标签解析 |
| PXFPManager（拉流） | `RTMPClient.readLoop` | 收包、拼 message、分发音视频 |
| PXVideoDecoder | `LivePlayer.decodeToPicture` | `CMVideoFormatDescription` + `VTDecompressionSession` |
| PXVideoRenderer | `LivePlayer.present` | 建 `CMSampleBuffer`（PTS=now）→ `enqueue` |
| PXAudioDecoder | `LivePlayer.decodeAAC` | `AudioConverter`（AAC→PCM float） |
| PXAudioRenderer | `LivePlayer` + `AVAudioEngine` | `AVAudioPlayerNode` 播放 PCM |
| PXSynchronizer | 不实现 | 时间戳取"当前时刻"，天然不需要音画同步器 |
| PXGOPCache | 未实现 | 起播等待首个 IDR；可从流里请求关键帧后续补 |

## 四、关键实现细节（与反编译一致）

```
1. 视频：avcC → CMVideoFormatDescriptionCreateFromH264ParameterSets
         NALU（长度前缀）→ CMBlockBuffer → CMSampleBufferCreateReady
         → VTDecompressionSessionDecodeFrame
2. 呈现：CMVideoFormatDescriptionCreateForImageBuffer
         + CMSampleBufferCreateReadyWithImageBuffer
         timing.duration = .invalid
         timing.presentationTimeStamp = CMTime(CACurrentMediaTime()*1000, 1000)
         timing.decodeTimeStamp = .invalid
         → layer.enqueue（队列忙则只留最新一帧，空闲补发）
3. 音频：ASC 作为 magic cookie → AudioConverter → float32 PCM
         → AVAudioPCMBuffer → AVAudioPlayerNode
4. 恢复：连续 6 次解码失败或画面尺寸变化 → 重建 VT 会话
5. 断流：12 秒无视频包 → 关闭；3 秒无包 → stalled 提示
```

## 五、与 iPlayer 的已知差距

```
· GOP 缓存：我们从 play 点开始等 IDR，起播可能比 iPlayer 慢 1 个 GOP
· 声网通道（连麦/推流）未实现——那是另一条业务线，与本播放管线无关
· 画中画：需要额外实现 AVSampleBufferDisplayLayer + AVPictureInPictureController
  （iPlayer 的 initWithSampleBufferDisplayLayer:playbackDelegate: 就是这个用途）
```
