# MyPlayer

iOS 上的直播流播放器，用来接「多彩」跳转过来的直播地址。

自己写的版本，播放内核用 **VLCKit**（内置 ffmpeg，纯软件解码），
不依赖系统 `AVSampleBufferDisplayLayer`，所以不会有 iPlayer 2.1.x 那个画面撕裂问题。

## 功能

```
✅ RTMP / RTSP / HTTP-FLV / HLS 播放
✅ 列表管理：封面、名称、房间号、平台、热度，左滑删除、左滑复制链接
✅ 多彩跳转：iplayer2://import?payload=… 自动添加（支持单条与批量）
✅ 读取剪贴板：默认关闭，连系统"允许粘贴"弹窗都不会出现
✅ 播放页：进度、±10 秒、倍速、静音、重连、复制地址
✅ 后台音频播放
✅ 深色界面，跟随系统 Dynamic Type
```

暂未实现（后续可加）：

```
⏳ 画中画 PiP
⏳ 多任务矩阵（3×3 并发）
⏳ 后台录播
⏳ 文件导出到相册
⏳ iCloud 同步（需开发者账号配 CloudKit 容器）
❌ JS 脚本引擎（原版是私有接口，无法复刻）
```

## 目录

```
_myplayer\
├── project.yml                     XcodeGen 工程描述（生成 xcodeproj）
├── Podfile                         依赖：MobileVLCKit
├── MyPlayer\
│   ├── MyPlayerApp.swift           入口 + URL Scheme 处理
│   ├── Models.swift                StreamItem 数据模型（字段对齐 iplayer2 规范）
│   ├── Store.swift                 列表持久化（Documents/streams.json）
│   ├── URLImport.swift             payload 解析（Base64 + JSON）
│   ├── Theme.swift                 设计系统（颜色、材质、间距、组件）
│   ├── ListView.swift              列表页
│   ├── PlayerView.swift            播放页 + VLCKit 封装
│   ├── SettingsView.swift          设置页
│   └── Info.plist                  URL Scheme、ATS、后台音频
└── .github\workflows\build.yml     GitHub Actions 编译出 ipa
```

## 编译

```powershell
cd G:\BAK\IOS\2-iPlayer\_myplayer

git init
git add .
git commit -m "MyPlayer"
git branch -M main
git remote add origin https://github.com/你的用户名/myplayer.git
git push -u origin main
```

push 后去仓库 **Actions** 页面，约 10~15 分钟跑完
（第一次要拉 MobileVLCKit，约 200 MB），下载 artifact `MyPlayer-ipa` 解压得到 `MyPlayer.ipa`。

## 安装

用 SideStore / Sideloadly 签名安装。

**注意**：本 app 的 bundle id 是 `com.mu.myplayer`，URL Scheme 是 `iplayer2`——
和 iPlayer 相同。如果两个 app 都装着，系统会问你用哪个打开。

## URL Scheme 规范

```
iplayer2://import?payload={Base64_URLEncode}
```

编码管线：JSON 字符串 → Base64 → URLEncode。
支持单条对象 `{...}` 或数组 `[{...},{...}]`。

字段（未标注均为 String）：

```
核心：url[必填]  platform  remark  aesKey
房间：roomName  roomId  anchorName  anchorId
UI ：coverImage  hot  type  typeInfo  typeImage  typeColor  autoUpdateJS(Bool)
```

## 设计说明

界面按 Apple HIG 的数值实现（`references` 来自 [apple-design-skill](https://github.com/dickwu/apple-design-skill)）：

```
字号：全部走语义样式（.body / .footnote / .caption2），自动跟随 Dynamic Type
点击区：≥ 44×44pt
对比度：主文字 21:1，次级 7:1，均高于 4.5:1
颜色：一种强调色（青蓝 #4FD1C5）+ 灰度图标，避免视觉杂乱
材质：卡片用半透明叠加 + 淡描边，不用实心色块
```

## 已知限制

```
· 3×3 矩阵播放：多个 VLCKit 实例并行，手机性能和内存吃紧，需要单独优化
· 后台录播：iOS 后台只保音频，画面录制会被系统挂起
· 与 iPlayer 的 Agora 低延迟协议不同：本版走标准 RTMP/FLV，延迟通常 1~3 秒
```
