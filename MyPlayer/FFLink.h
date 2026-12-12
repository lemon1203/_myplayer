#ifndef FFLink_h
#define FFLink_h

#include <stdint.h>

/// 直接声明 IJK 里那份 ffmpeg 的函数原型。
/// 目的只有一个：验证这些符号是不是对外导出、能被我们链接调用。
/// 如果链接通过，下一步就用它做 iPlayer 同款管线：
///   avformat 拉流 → VideoToolbox 解码 → AVSampleBufferDisplayLayer 按到达上屏
unsigned avformat_version(void);
const char *avformat_configuration(void);
const char *av_version_info(void);

#endif
