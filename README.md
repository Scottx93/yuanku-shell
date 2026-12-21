# 源库壳 App (YuanKuShell)

WKWebView 加载用户在设置里填写的源库服务器地址（如 http://192.168.1.10:8765/），拦截视频链接播放。
2.0 播放结构：VLC（VLCKit 4）只负责画面和声音；独立 FFmpeg 音频管线打开同一媒体、只解码音频、带真实 PTS 喂端侧识别器做实时 AI 字幕翻译（保留预热），可独立 seek/取消，拖动时间轴不被画面缓冲拖累。源库（媒体协议 URL + 登录 Cookie + Range 分段缓存）、SMB（range 读取）、本机档案都支持；FFmpeg 打开失败时自动回退 VLC sout 音频通道。缓存管理为 dd 式：影片预缓存 Wi-Fi/行动数据上限可调、图片缓存上限可调、用量/进度/清理。支持画中画和广格式。
FFmpeg 二进制来自 FFmpegBuild（LGPL-2.1，动态框架），VLCKit 为 LGPL。

## 限制（重要）
- 本机是 Linux，没有 Xcode，**无法在此编译出可安装 IPA**。这里提供完整 Xcode 工程源码。
- 未签名 IPA 即使打包也不能直接侧载，必须用你的 Apple ID 签名。

## 在 Mac 上构建 IPA
1. 打开 YuanKuShell/YuanKuShell.xcodeproj（需在 Xcode 新建工程后导入 Swift 文件，或用下方脚本生成工程）。
   更简单：Xcode 新建 iOS App 工程，Bundle ID 改 com.scott.yuanku，替换 ContentView.swift / App 文件，Info.plist 加 NSAllowsArbitraryLoads + NSLocalNetworkUsageDescription。
2. Signing & Capabilities 选你的 Personal Team。
3. Product > Archive > Distribute > Development/Ad Hoc，导出 IPA。
   或命令行: xcodebuild -scheme YuanKuShell -archivePath build.xcarchive archive

## SideStore / AltStore 侧载
1. 手机装 SideStore/AltStore，电脑装 AltServer（或 SideStore 配对文件）。
2. 把导出的 IPA 传到手机，在 SideStore 里 + 选择 IPA，用你的 Apple ID 签名安装。
3. 免费 Apple ID 签名 7 天过期，SideStore 可自动续签（需在同一 Wi-Fi / VPN）。
4. 首次打开允许「本地网络」权限，否则连不上局域网服务器。
5. 服务端（源库网页）更新不影响壳 App，无需重装。

## 注意
- 服务器在局域网时需同一 Wi-Fi（或 VPN 回家）使用。
- MKV/WMV/TS 等格式由 VLC 解码播放。
