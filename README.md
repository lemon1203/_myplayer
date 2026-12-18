# MyPlayer

iOS 直播流播放器。播放内核 **MobileVLCKit**（内置 ffmpeg，软解），
支持 RTMP / RTSP / HTTP-FLV / HLS，不依赖系统视频显示层。

## 功能

```
播放
  ✅ RTMP / RTSP / HTTP-FLV / HLS
  ✅ 点播进度条、倍速、静音
  ✅ 播放页锁定（锁上后只留一个锁图标）

列表
  ✅ 封面：添加时后台静默拉流抓帧，按设置定时刷新
  ✅ 在线状态：http 走 HEAD，rtmp/rtsp 走 TCP 端口探测
  ✅ 排列：按添加时间 / 名称 / 最近播放
  ✅ 分组显示（按平台）、隐藏项、编辑模式
  ✅ 长按：复制导入链接 / 复制播放地址 / 隐藏 / 删除

录制
  ✅ 单路边播边录（写 Documents/rec/*.ts）
  ✅ 矩阵 2×2 / 3×3 整体录制、单格录制
  ✅ 后台录播（设置开启且正在录制时保持音频会话）
  ✅ 截图 → 截图册，长按/预览页可导出相册

导入
  ✅ myplayer://import?payload=… 自动添加（单条与批量）
  ✅ 读取剪贴板默认关闭，关闭时完全不触碰剪贴板
```

## 不支持（如实标注，界面上已禁用）

```
❌ 画中画 PiP —— VLCKit 不暴露 CMSampleBuffer，无法交给 AVPictureInPictureController
❌ iCloud 同步 —— 需要 CloudKit 容器权限，自签安装拿不到
```

## 目录

```
.
├── project.yml                     XcodeGen 工程描述
├── Podfile                         MobileVLCKit
├── MyPlayer/
│   ├── MyPlayerApp.swift           入口、URL Scheme、剪贴板、旋转
│   ├── Models.swift                StreamItem
│   ├── Store.swift                 持久化、定时任务、在线探测
│   ├── URLImport.swift             payload 解析
│   ├── Theme.swift                 设计 token、Liquid Glass 修饰符
│   ├── ThemeManager.swift          强调色与外观
│   ├── RootView.swift              底部 tab
│   ├── ListView.swift              媒体库、添加页
│   ├── PlayerView.swift            播放页、PlayerHolder（播放/录制/后台）
│   ├── MatrixView.swift            矩阵播放与录制
│   ├── CapturesView.swift          截图册、录像库、预览
│   ├── CoverProbe.swift            后台抓帧做封面
│   ├── SafeVLC.h / SafeVLC.m       ObjC 包装：捕获 saveVideoSnapshot 的异常
│   ├── MyPlayer-Bridging-Header.h  Swift ↔ ObjC 桥接
│   └── Info.plist                  URL Scheme、ATS、后台音频
└── .github/workflows/build.yml     CI（macos-26 = Xcode 26 + iOS 26 SDK）
```

## 编译

push 到 GitHub 后 Actions 自动编译，产出 `MyPlayer.ipa`（Artifacts 下载）。

本机需要 macOS + Xcode：

```bash
brew install xcodegen cocoapods
xcodegen generate
pod install
open MyPlayer.xcworkspace
```

## 安装

SideStore / Sideloadly 签名安装。

```
Bundle ID：com.mu.myplayer
URL Scheme：myplayer
```

## 录制实现说明

按 VLCKit 官方 `Sources/sout/VLCStreamOutput.m` 的格式拼接 sout 选项：

```
#duplicate{dst=display,dst="#std{mux=ts,dst=/path/rec.ts,access=file}"}
```

要点：非转码时内层必须带 `#` 前缀；`dst` 的值必须加引号，
否则 libvlc 的 sout 解析器会静默失败（表现为录制不出文件）。

## 设计

Apple HIG 数值：

```
字号：语义样式，跟随 Dynamic Type，最小 11pt
点击区：≥ 44×44pt
对比度：主 21:1，次 6.4:1
材质：iOS 26 用系统 glassEffect，低版本退回自绘玻璃
```

## 已知限制

```
· 矩阵 9 路并发对性能要求高，建议先测 2×2
· 后台录播依赖 iOS 不挂起进程，真机表现需实测
· 部分直播流不支持帧快照，此类流不会有自动封面
```
