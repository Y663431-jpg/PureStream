# PureStream

极简暗黑风格的自托管 HLS/M3U8 与标准苹果 CMS（MacCMS）纯单机原生 iOS 媒体播放器（iOS 16.0+ / Swift 5.9+ / SwiftUI / 零第三方依赖）。

## 核心特性

- **多源管理**：可视化新增 / 编辑 / 删除 / 启用禁用 M3U/TXT 直播源与标准 MacCMS JSON 接口源，支持按源配置自定义 `User-Agent`、`Referer` 与「HLS 切片清洗」开关，内置苹果官方 BipBop 测试流。
- **本地轻量 HLS 代理**：基于原生 `Network.framework`（`NWListener`）仅监听 `127.0.0.1`，拉取 `.m3u8` 时自动重写相对分片为直连绝对 URL，并智能剔除被 `#EXT-X-DISCONTINUITY` 夹在中间、总时长 3~25 秒的异常插播短分段。
- **原生硬件解码播放器**：基于 `AVPlayer` + `AVPlayerViewController`，支持画中画（PiP）、自动横竖屏切换、0.75x~2.0x 倍速、多线路/多集切换、`AVURLAssetHTTPHeaderFieldsKey` 请求头透传。
- **隐私与本地化**：Face ID / Touch ID 生物识别隐私锁（切后台自动模糊遮罩），本地收藏夹、播放历史与磁盘图片缓存管理。
- **云端免 Mac 自动出包**：内置 GitHub Actions 工作流（`macos-15` + `XcodeGen`），推送到 `main` 分支即可自动生成未签名 `PureStream-unsigned.ipa`。
