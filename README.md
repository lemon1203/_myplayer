# MyPlayer

一个 iOS 上的直播流播放器。支持 RTMP / RTSP / HTTP-FLV / HLS，
用 VLCKit 做播放内核（内置 ffmpeg，纯软件解码），不依赖系统的视频显示层，
因此不会出现某些播放器在特定流上的画面撕裂。

## 功能

```
✅ RTMP / RTSP / HTTP-FLV / HLS 播放
✅ 播放列表：封面、名称、房间号、平台、热度
✅ 左滑删除、左滑复制导入链接
✅ URL Scheme 导入（支持单条与批量 JSON）
✅ 播放页：进度、±10 秒、倍速、静音、重连、复制地址
✅ 后台音频播放
✅ 深色界面，跟随系统 Dynamic Type
✅ 剪贴板读取默认关闭，不弹任何提示
```

暂未实现：

```
⏳ 画中画 PiP
⏳ 多窗口矩阵播放
⏳ 后台录制
⏳ 导出到相册
⏳ iCloud 同步（需 CloudKit 容器）
```

## 目录

```
.
├── project.yml                     XcodeGen 工程描述
├── Podfile                         依赖：MobileVLCKit
├── MyPlayer/
│   ├── MyPlayerApp.swift           入口 + URL Scheme 处理
│   ├── Models.swift                StreamItem 数据模型
│   ├── Store.swift                 列表持久化（Documents/streams.json）
│   ├── URLImport.swift             导入链接解析（Base64 + JSON）
│   ├── Theme.swift                 设计系统
│   ├── ListView.swift              列表页
│   ├── PlayerView.swift            播放页 + VLCKit 封装
│   ├── SettingsView.swift          设置页
│   └── Info.plist                  URL Scheme、ATS、后台音频
└── .github/workflows/build.yml     CI：编译并产出 ipa
```

## 编译

工程用 XcodeGen 生成，依赖用 CocoaPods 拉取，CI 在 macOS runner 上跑。

```bash
# 本地（需要 macOS + Xcode）
brew install xcodegen cocoapods
xcodegen generate
pod install
open MyPlayer.xcworkspace
```

或者直接 push 到 GitHub，Actions 会自动编译并产出 `MyPlayer.ipa`（Artifacts 里下载）。

## 安装

用 SideStore / Sideloadly 等工具签名安装。

```
Bundle ID：com.mu.myplayer
URL Scheme：iplayer2
```

## 导入链接格式

```
iplayer2://import?payload={Base64_URLEncode}
```

编码管线：JSON 字符串 → Base64（URL-safe）→ URLEncode。
支持单条对象 `{...}` 或数组 `[{...},{...}]`。

字段（未标注均为 String）：

```
核心：url[必填]  platform  remark  aesKey
房间：roomName  roomId  anchorName  anchorId
UI ：coverImage  hot  type  typeInfo  typeImage  typeColor  autoUpdateJS(Bool)
```

解析实现见 `MyPlayer/URLImport.swift`，同 URL 会按地址去重合并。

## 设计

界面按 Apple Human Interface Guidelines 的数值实现：

```
字号：全部语义样式（.body / .footnote / .caption2），跟随 Dynamic Type；最小 11pt
点击区：≥ 44×44pt
对比度：主文字 21:1，次级 6.4:1，装饰性文字 4.9:1
颜色：中性黑白灰 + 系统 tint；让封面图提供色彩
材质：卡片半透明叠加 + 淡描边
```

## 已知限制

```
· 多窗口矩阵播放：多个播放器实例并行，性能和内存吃紧，需单独优化
· 后台录制：iOS 后台仅保音频，画面录制会被系统挂起
· 延迟：走标准 RTMP/FLV，通常 1~3 秒，低于专用低延迟协议
```
